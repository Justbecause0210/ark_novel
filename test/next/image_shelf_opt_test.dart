import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ark_novel/data/wenku8/wenku8_client.dart' show isWenku8Background;
import 'package:ark_novel/data/wenku8/wenku8_exceptions.dart';
import 'package:ark_novel/models/cat_chapter.dart';
import 'package:ark_novel/models/cat_volume.dart';
import 'package:ark_novel/models/custom_exception.dart';
import 'package:ark_novel/models/novel_cover.dart';
import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/avatar.dart';
import 'package:ark_novel/next/data.dart';
import 'package:ark_novel/next/fonts.dart';
import 'package:ark_novel/next/history.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/pages/bookshelf_page.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/shelf_3d.dart';
import 'package:ark_novel/next/shelf_spine.dart';
import 'package:ark_novel/next/spine/jacket.dart';
import 'package:ark_novel/next/swipe.dart';
import 'package:ark_novel/next/theme_squire.dart';
import 'package:ark_novel/next/volumes.dart';
import 'package:ark_novel/next/widgets.dart';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive.dart';

const _url = 'https://img.example/cover.png';
const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');
const _upscale = MethodChannel('ark/upscale');
final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==');
final _books = [for (var i = 1; i <= 6; i++) LibBook(aid: '$i', title: '书 $i', img: '', added: 10 - i)];

class _Guest extends SessionController {
  @override
  SessionState build() => const SessionLoggedOut();
}

class _BlockedApi extends Fake implements Api {
  _BlockedApi({required this.denied});

  final bool denied;
  final requests = <(String, bool)>[];

  @override
  Future<NovelPage> novel(String aid, {CancelToken? cancelToken}) async {
    requests.add((aid, isWenku8Background));
    if (requests.length == 1) throw StateError('单本目录损坏');
    if (denied) throw const Wenku8HttpException(403);
    throw CloudflareChallengeException(requestOptions: RequestOptions(path: aid));
  }
}

class _ScannedDirectory extends Fake implements Directory {
  _ScannedDirectory(this.dir, this.scan);

  final Directory dir;
  final Stream<FileSystemEntity> Function() scan;

  @override
  String get path => dir.path;

  @override
  Future<Directory> create({bool recursive = false}) async => this;

  @override
  Future<bool> exists() => dir.exists();

  @override
  Stream<FileSystemEntity> list({bool recursive = false, bool followLinks = true}) => scan();
}

class _Network implements HttpClientAdapter {
  final urls = <String>[];
  FutureOr<Uint8List> Function(String url)? respond;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    urls.add(options.path);
    final data = await respond?.call(options.path) ?? _png;
    return ResponseBody.fromBytes(data, 200);
  }

  @override
  void close({bool force = false}) {}
}

final class _Picked extends PlatformFile {
  _Picked(this.path);

  @override
  final String path;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Picker extends FilePickerPlatform {
  String? path;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    if (path == null || (type == FileType.custom && !allowedExtensions!.contains(path!.split('.').last))) return null;
    return _Picked(path!);
  }
}

/// 两个字体目录共用同一组表，第二个目录位于表数据之后，表偏移仍相对于集合文件头。
Future<ByteData> _fontCollection(int version) async {
  final font = await File(version == 1 ? 'assets/fonts/LXGWWenKaiLite.ttf' : 'assets/fonts/NotoSerifSC.otf').readAsBytes();
  final count = ByteData.sublistView(font).getUint16(4);
  final directorySize = 12 + 16 * count;
  final first = version == 1 ? 20 : 32;
  final second = (first + font.length + 3) & ~3;
  final data = ByteData(second + directorySize)
    ..setUint32(0, 0x74746366)
    ..setUint32(4, version << 16)
    ..setUint32(8, 2)
    ..setUint32(12, first)
    ..setUint32(16, second);
  final bytes = data.buffer.asUint8List()..setAll(first, font);
  for (var i = 0; i < count; i++) {
    final pos = first + 12 + 16 * i + 8;
    data.setUint32(pos, first + data.getUint32(pos));
  }
  bytes.setRange(second, second + directorySize, bytes, first);
  return data;
}

Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 300 && !ready(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(ready(), isTrue);
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  // 真机编解码和临时文件 I/O 不随测试时钟推进，等待实际完成信号。
  final timeout = Stopwatch()..start();
  while (!done()) {
    if (timeout.elapsed > const Duration(seconds: 6)) fail('图片操作未完成');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 4)));
    await tester.pump(const Duration(milliseconds: 16));
  }
}

Future<Uint8List> _largePng() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const Color(0xff123456), BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(40, 605);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final picker = _Picker();
  final originalPicker = FilePickerPlatform.instance;
  late Directory root;
  late Box box;
  late _Network network;
  late ProviderContainer container;
  ImageStore images() => container.read(imageStoreProvider);

  ProviderContainer makeContainer({ImageChallengeFallback? challenge}) {
    final dio = Dio(BaseOptions(responseType: ResponseType.bytes))..httpClientAdapter = network;
    return ProviderContainer(overrides: [
      imageDioProvider.overrideWithValue(dio),
      if (challenge != null) imageChallengeProvider.overrideWithValue(challenge),
    ]);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('image_shelf_opt');
    messenger.setMockMethodCallHandler(_pathChannel, (_) async => root.path);
    FilePickerPlatform.instance = picker;
    box = await Hive.openBox('session', bytes: Uint8List(0));
    network = _Network();
    container = makeContainer();
  });

  tearDown(() async {
    container.dispose();
    ImageStore.debugSrSupported = null;
    CoverImage.clearFailed();
    PaintingBinding.instance.imageCache.clear();
    messenger.setMockMethodCallHandler(_pathChannel, null);
    messenger.setMockMethodCallHandler(_upscale, null);
    FilePickerPlatform.instance = originalPicker;
    await Hive.close();
    await root.delete(recursive: true);
  });

  for (final clear in [false, true]) {
    final operation = clear ? 'clearDisk' : 'remove';

    test('$operation 阻止旧的原图、缩略图写回，紧接着的同地址请求正常', () async {
      final store = images();
      final running = Completer<void>(), release = Completer<Uint8List>();
      network.respond = (_) {
        if (running.isCompleted) return _png;
        running.complete();
        return release.future;
      };
      final old = store.load(_url);
      final oldThumb = store.loadThumb('$_url#crop=0,0,1,1');
      await running.future;
      final stopped = [
        expectLater(old, throwsA(isA<ImageCancelled>())),
        expectLater(oldThumb, throwsA(isA<ImageCancelled>())),
      ];
      final cleanup = clear ? store.clearDisk() : store.remove(['http://img.example/cover.png#sr']);
      final next = store.load(_url);
      release.complete(Uint8List.fromList([0xff, 0xd8, 0xff, 1]));
      await Future.wait([...stopped, cleanup]);
      expect(await next, _png);
      expect(store.peek(_url), _png);
      expect(store.peekThumb('$_url#crop=0,0,1,1'), isNull);
      expect(await store.diskBytes(), _png.length);
      expect(network.urls, [_url, _url]);
    });

    test('$operation 取消排队和原生在途超分，返回的旧结果不落盘、不通知', () async {
      ImageStore.debugSrSupported = true;
      final started = Completer<void>(), release = Completer<Uint8List>();
      var calls = 0;
      messenger.setMockMethodCallHandler(_upscale, (_) {
        calls++;
        started.complete();
        return release.future;
      });
      final store = images();
      await store.load('$_url#sr');
      await started.future;
      final version = store.srVersion.value;
      for (var i = 0; i < 20; i++) {
        store.ensureSr('$_url#sr');
      }
      store.ensureSr('${_url}2#sr');
      await (clear ? store.clearDisk() : store.remove([_url, '${_url}2']));
      release.complete(_png);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, 1);
      expect(store.srVersion.value, version);
      expect(store.peek('$_url#sr'), isNull);
      expect(await store.diskBytes(), 0);
    });
  }

  test('后台预取中止立即释放过盾限制，旧请求完成不清掉同地址新请求的限制', () async {
    final store = images();
    final gates = [Completer<Uint8List>(), Completer<Uint8List>()];
    network.respond = (_) => gates[network.urls.length - 1].future;
    store.prefetch([_url]);
    await _until(() => network.urls.isNotEmpty);
    expect(store.debugBackgroundRequestCount, 1);
    store.cancelPrefetch();
    expect(store.debugBackgroundRequestCount, 0);
    store.prefetch([_url]);
    await _until(() => network.urls.length == 2);
    gates.first.complete(_png);
    await Future<void>.delayed(Duration.zero);
    expect(store.debugBackgroundRequestCount, 1);
    await store.remove([_url]);
    gates.last.complete(_png);
    expect(store.debugBackgroundRequestCount, 0);
    expect(await store.diskBytes(), 0);
  });

  test('滚动时先限流再取原图，撤销窗口内最后一个监听会移除排队的缩略图', () async {
    final store = images();
    final gate = Completer<Uint8List>();
    network.respond = (_) => gate.future;
    final urls = [for (var i = 0; i < 60; i++) '$_url$i'];
    final pending = [for (final url in urls) store.loadThumb(url, lowPriority: true)];
    await _until(() => network.urls.length == ImageStore.maxNet);
    final kept = urls.indexOf(network.urls.first);
    final shared = store.loadThumb(urls[kept]);
    final stopped = [for (var i = 0; i < pending.length; i++) if (i != kept) expectLater(pending[i], throwsA(isA<ImageCancelled>()))];
    for (final url in urls) {
      store.cancelThumb(url);
    }
    gate.complete(_png);
    await Future.wait(stopped);
    expect(await pending[kept], _png);
    expect(await shared, _png);
    expect(network.urls.length, ImageStore.maxNet);
  });

  test('同图床六张缩略图等待验证时，本地原图和其他图床仍能生成缩略图', () async {
    final gate = Completer<Uint8List>();
    container.dispose();
    container = makeContainer(challenge: (_) => gate.future);
    final store = images();
    await store.load(_url);
    store.onMemoryPressure();
    network.respond = (url) => url.contains('blocked.example') && !gate.isCompleted ? utf8.encode('<html>cloudflare</html>') : _png;
    final blocked = [for (var i = 0; i < ImageStore.maxNet; i++) store.loadThumb('https://blocked.example/$i')];
    await _until(() => network.urls.length == ImageStore.maxNet + 1);
    const other = 'https://other.example/img.png';
    final local = store.loadThumb(_url), remote = store.loadThumb(other);
    try {
      await _until(() => store.peekThumb(_url) != null && store.peekThumb(other) != null);
      expect(network.urls.where((url) => url == _url), hasLength(1));
    } finally {
      gate.complete(_png);
      await Future.wait([...blocked, local, remote]);
    }
  });

  test('首次删除扫描缩略图目录期间另一本书完成写入，随后仍能按地址删除', () async {
    final thumb = await Directory('${root.path}/imgthumb').create();
    final scanning = Completer<void>(), resume = Completer<void>(), source = Completer<Uint8List>();
    network.respond = (_) => source.future;
    final listed = _ScannedDirectory(thumb, () async* {
      final snapshot = thumb.listSync();
      scanning.complete();
      await resume.future;
      yield* Stream.fromIterable(snapshot);
    });
    final parent = Zone.current;
    await IOOverrides.runZoned(() async {
      final store = images();
      final writing = store.loadThumb(_url);
      await _until(() => network.urls.isNotEmpty);
      final deleting = store.remove(['${_url}A']);
      await scanning.future;
      source.complete(_png);
      await writing;
      expect(thumb.listSync(), hasLength(1));
      resume.complete();
      await deleting;
      await store.remove([_url]);
      expect(thumb.listSync(), isEmpty);
    }, createDirectory: (path) => path == thumb.path ? listed : parent.run(() => Directory(path)));
  });

  test('占用统计只算启用目录的顶层图片，跳过临时文件、子目录和链接', () async {
    final store = images();
    final original = Directory('${root.path}/imgcache');
    final thumb = Directory('${root.path}/imgthumb');
    final sr = Directory('${root.path}/imgsr');
    ImageStore.debugSrSupported = false;
    expect(await store.diskBytes(), 0);
    expect(await original.exists(), isTrue);
    expect(await thumb.exists(), isTrue);
    expect(await sr.exists(), isFalse);

    final cover = await File('${original.path}/cover').writeAsBytes(_png);
    await File('${thumb.path}/thumb').writeAsBytes([1, 2]);
    await File('${thumb.path}/partial.tmp').writeAsBytes(_png);
    final nested = await Directory('${original.path}/sub').create();
    await File('${nested.path}/hidden').writeAsBytes(_png);
    if (!Platform.isWindows) await Link('${thumb.path}/link').create(cover.path);
    await sr.create();
    await File('${sr.path}/upscaled').writeAsBytes([1, 2, 3]);
    expect(await store.diskBytes(), _png.length + 2);
    ImageStore.debugSrSupported = true;
    expect(await store.diskBytes(), _png.length + 5);

    await original.delete(recursive: true);
    expect(await store.diskBytes(), 5);
    expect(await original.exists(), isFalse);
  });

  test('已缓存的目录变成普通文件时上报错误，不提前创建后续目录，恢复后能重试', () async {
    ImageStore.debugSrSupported = false;
    expect(await images().diskBytes(), 0);
    final original = Directory('${root.path}/imgcache');
    final sr = Directory('${root.path}/imgsr');
    await original.delete();
    final conflict = await File(original.path).create();
    ImageStore.debugSrSupported = true;
    await expectLater(images().diskBytes(), throwsA(isA<FileSystemException>()));
    expect(await sr.exists(), isFalse);

    await conflict.delete();
    await original.create();
    await File('${original.path}/cover').writeAsBytes(_png);
    expect(await images().diskBytes(), _png.length);
    expect(await sr.exists(), isTrue);
  }, skip: Platform.isWindows);

  test('占用统计容忍文件和目录在扫描中被删，其他 I/O 错误继续上报', () async {
    final original = await Directory('${root.path}/imgcache').create();
    final thumb = await Directory('${root.path}/imgthumb').create();
    final kept = await File('${original.path}/kept').writeAsBytes(_png);
    final thumbnail = await File('${thumb.path}/thumb').writeAsBytes([1, 2]);
    final gone = File('${original.path}/gone');
    var failure = false;
    final dirs = {
      original.path: _ScannedDirectory(original, () => Stream.fromIterable([gone, kept])),
      thumb.path: _ScannedDirectory(thumb, () async* {
        yield thumbnail;
        if (failure) throw const FileSystemException('I/O');
        throw PathNotFoundException(thumb.path, const OSError());
      }),
    };
    final parent = Zone.current;
    await IOOverrides.runZoned(() async {
      expect(await images().diskBytes(), _png.length + 2);
      failure = true;
      await expectLater(images().diskBytes(), throwsA(isA<FileSystemException>().having((e) => e.message, 'message', 'I/O')));
    }, createDirectory: (path) => dirs[path] ?? parent.run(() => Directory(path)));
    // 离开 IOOverrides 后仍应使用已经缓存的目录对象。
    await expectLater(images().diskBytes(), throwsA(isA<FileSystemException>().having((e) => e.message, 'message', 'I/O')));
  });

  test('预热窗口只启动两本，淘汰旧任务、保留相交任务、限制候选数', () async {
    final window = ImagePrecacheWindow();
    final started = <int>[], cancelled = <int>[];
    final gate = Completer<void>();
    void replace(int start) => window.replace({
      for (var i = start; i < start + 60; i++)
        '$i': (active) async {
          started.add(i);
          active.addListener(() => cancelled.add(i));
          await gate.future;
        },
    });
    replace(0);
    expect(started, [0, 1]);
    replace(1);
    expect(cancelled, [0]);
    expect(started, [0, 1, 2]);
    replace(80);
    expect(cancelled, [0, 1, 2]);
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    expect(started.skip(3), List.generate(12, (i) => 80 + i));
    window.clear();
  });

  for (final disk in [false, true]) {
    test('普通缩略图${disk ? "磁盘" : "内存"}命中后仍进入自动超分，处理中只调用一次原生接口', () async {
      ImageStore.debugSrSupported = true;
      await images().loadThumb(_url, skipSr: true);
      if (disk) {
        container.dispose();
        container = makeContainer();
      }
      final store = images();
      await AppPrefs.write(P.coverSr, 0);
      store.allowAutoSr(_url);
      final version = container.listen(srVersionForProvider(_url), (_, _) {});
      expect(version.read(), 0);
      final release = Completer<Uint8List>();
      var calls = 0;
      messenger.setMockMethodCallHandler(_upscale, (_) {
        calls++;
        return release.future;
      });
      await store.loadThumb(_url);
      await _until(() => calls == 1);
      for (var i = 0; i < 5; i++) {
        await store.loadThumb(_url);
        store.ensureSr('$_url#sr');
      }
      release.complete(_png);
      await _until(() => store.srVersion.value > 0);
      await container.pump();
      expect(version.read(), greaterThan(0));
      expect(store.srVersionFor(_url), version.read());
      version.close();
      await container.pump();
      expect(store.debugSrNotifierCount, 0);
      expect(store.thumbKey(_url), '$_url#sr');
      expect(calls, 1);
      expect(network.urls, [_url]);
    });
  }

  test('自动超分跳过大图后，手动超分仍然可以执行', () async {
    ImageStore.debugSrSupported = true;
    await AppPrefs.write(P.coverSr, 0);
    final store = images();
    final large = await _largePng();
    network.respond = (_) => large;
    var calls = 0;
    messenger.setMockMethodCallHandler(_upscale, (_) async {
      calls++;
      return _png;
    });
    store.allowAutoSr(_url);
    await store.load(_url);
    // 第二个手动任务处理完时，队首的大图尺寸检查必然已完成。
    store.ensureSr('${_url}other#sr');
    await _until(() => store.srVersion.value == 1);
    expect(store.thumbKey(_url), _url);
    await store.load('$_url#sr');
    await _until(() => store.srVersion.value == 2);
    expect(calls, 2);
    expect(store.peek('$_url#sr'), _png);
  });

  test('自动超分只用本地原图，切回手动后停止排队任务，手动请求优先', () async {
    ImageStore.debugSrSupported = true;
    await AppPrefs.write(P.coverSr, 0);
    final store = images()..pauseSr();
    final manual = await _largePng();
    const chosen = '${_url}manual', missing = '${_url}missing';
    network.respond = (url) => url == chosen ? manual : _png;
    final calls = <int>[];
    messenger.setMockMethodCallHandler(_upscale, (call) async {
      calls.add((call.arguments['bytes'] as Uint8List).length);
      await AppPrefs.write(P.coverSr, 1);
      store.notifySrModeChanged();
      return _png;
    });
    store.allowAutoSr(missing);
    store.ensureSr(missing);
    store.allowAutoSr(_url);
    await store.load(_url);
    store.ensureSr('$chosen#sr');
    store.resumeSr();
    await _until(() => store.peek('$chosen#sr') != null);
    expect(calls, [manual.length]);
    expect(network.urls, [_url, chosen]);
    expect(store.peek('$_url#sr'), _png);
    expect(store.thumbKey('$_url#sr'), _url);
  });

  test('自动超分队列有上限，不回源已淘汰的封面，保存最近可用的候选', () async {
    ImageStore.debugSrSupported = true;
    await AppPrefs.write(P.coverSr, 0);
    final store = images()..pauseSr();
    var calls = 0;
    messenger.setMockMethodCallHandler(_upscale, (_) async {
      calls++;
      return _png;
    });
    for (var i = 0; i < 80; i++) {
      final url = '$_url$i';
      store.allowAutoSr(url);
      await store.load(url);
    }
    final gone = '${_url}gone';
    store.allowAutoSr(gone);
    await store.load(gone);
    await File(await store.path(gone)).delete();
    store.onMemoryPressure();
    store.allowAutoSr(_url);
    await store.load(_url);
    store.resumeSr();
    await _until(() => store.thumbKey(_url) == '$_url#sr');
    expect(calls, inInclusiveRange(2, 32));
    expect(store.thumbKey('${_url}0'), '${_url}0');
    expect(store.thumbKey('${_url}79'), '${_url}79#sr');
    expect(network.urls, hasLength(82));
  });

  test('自动超分失败后允许一次手动请求，处理中重复请求只调用一次', () async {
    ImageStore.debugSrSupported = true;
    await AppPrefs.write(P.coverSr, 0);
    final store = images();
    var calls = 0;
    messenger.setMockMethodCallHandler(_upscale, (_) async => ++calls == 1 ? null : _png);
    store.allowAutoSr(_url);
    await store.load(_url);
    await _until(() => calls == 1);
    store.ensureSr('${_url}wait#sr');
    await _until(() => store.srVersion.value == 1);
    for (var i = 0; i < 10; i++) {
      store.ensureSr('$_url#sr');
    }
    await _until(() => store.thumbKey('$_url#sr') == '$_url#sr');
    expect(calls, 3);
  });

  test('同一次手动超分失败不会在重建时循环，明确重试可再次处理', () async {
    ImageStore.debugSrSupported = true;
    final store = images();
    var calls = 0;
    messenger.setMockMethodCallHandler(_upscale, (_) async => ++calls == 1 ? null : _png);
    await store.load('$_url#sr');
    store.ensureSr('${_url}wait#sr');
    await _until(() => store.srVersion.value == 1);
    for (var i = 0; i < 10; i++) {
      await store.load('$_url#sr');
    }
    expect(calls, 2);
    await store.loadWithPriority('$_url#sr', forceRetry: true);
    await _until(() => store.thumbKey('$_url#sr') == '$_url#sr');
    expect(calls, 3);
  });

  for (final invalidation in ['remove', 'clearDisk', 'sr']) {
    testWidgets('预解码内存命中后遇到 $invalidation，旧字节不写入新解码键', (tester) async {
      ImageStore.debugSrSupported = invalidation == 'sr';
      final store = images();
      await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const MaterialApp(home: Scaffold())));
      final context = tester.element(find.byType(Scaffold));
      final cache = PaintingBinding.instance.imageCache;
      await tester.runAsync(() async {
        final url = invalidation == 'sr' ? '$_url#sr' : _url;
        final subscription = container.listen(srVersionForProvider(url), (_, _) {});
        await store.loadThumb(url, skipSr: true);
        final before = cache.currentSize;
        final pending = NetImage.precache(context, url, const Size(80, 100), thumbnail: true, cachedOnly: true);
        switch (invalidation) {
          case 'remove':
            await store.remove([url]);
          case 'clearDisk':
            await store.clearDisk();
          case 'sr':
            store.notifySrModeChanged();
        }
        await pending;
        subscription.close();
        expect(cache.currentSize, before);
        expect(cache.pendingImageCount, 0);
      });
    });
  }

  testWidgets('预热先判断窗口有效性，批量查超分版本不创建通知器或下载', (tester) async {
    ImageStore.debugSrSupported = true;
    final store = images();
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const MaterialApp(home: Scaffold())));
    final context = tester.element(find.byType(Scaffold));
    await tester.runAsync(() async {
      for (var i = 0; i < 40; i++) {
        await NetImage.precache(context, '$_url$i#sr', const Size(80, 100), thumbnail: true, cachedOnly: true);
      }
      await NetImage.precache(context, _url, const Size(80, 100), thumbnail: true, shouldDecode: () => false);
    });
    expect(store.debugSrNotifierCount, 0);
    expect(network.urls, isEmpty);
  });

  testWidgets('缩略图首帧损坏只淘汰派生文件，保留离线原图并能重新生成缩略图', (tester) async {
    await tester.runAsync(() async {
      await images().loadThumb(_url);
      container.dispose();
      container = makeContainer();
      final thumb = (await Directory('${root.path}/imgthumb').list().single) as File;
      await thumb.writeAsBytes(_png.take(46).toList());
    });
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const MaterialApp(home: Scaffold())));
    final context = tester.element(find.byType(Scaffold));
    final cache = PaintingBinding.instance.imageCache;
    await tester.runAsync(() async {
      final previous = cache.currentSize;
      await NetImage.precache(context, _url, const Size(80, 100));
      await NetImage.precache(context, _url, const Size(400, 500));
      expect(cache.currentSize, previous + 2);
      await NetImage.precache(context, _url, const Size(80, 100), thumbnail: true);
      expect(await images().cached(_url), _png);
      expect(cache.currentSize, previous);
      expect(cache.pendingImageCount, 0);
      expect(await images().diskBytes(), _png.length);
      expect(await images().loadThumb(_url), _png);
      expect(await images().diskBytes(), 2 * _png.length);
      expect(network.urls, [_url]);
    });
  });

  testWidgets('超分首帧损坏保留离线原图，下次从本地原图重新超分', (tester) async {
    ImageStore.debugSrSupported = true;
    final store = images();
    var calls = 0;
    messenger.setMockMethodCallHandler(_upscale, (_) async => ++calls == 1 ? Uint8List.fromList(_png.take(46).toList()) : _png);
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const MaterialApp(home: Scaffold())));
    final context = tester.element(find.byType(Scaffold));
    await tester.runAsync(() async {
      await store.load('$_url#sr');
      await _until(() => store.srVersion.value > 0);
      await NetImage.precache(context, '$_url#sr', const Size(80, 100));
      expect(await store.cached(_url), _png);
      expect(await store.diskBytes(), _png.length);
      await store.load('$_url#sr');
      await _until(() => store.thumbKey('$_url#sr') == '$_url#sr');
      expect(store.peek('$_url#sr'), _png);
      expect(network.urls, [_url]);
      expect(calls, 2);
    });
  });

  testWidgets('外部移除同址缓存后，仍挂载的插图保留手动重试', (tester) async {
    final store = images();
    final gate = Completer<Uint8List>();
    network.respond = (_) => gate.future;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: Scaffold(
          body: NetImage(_url, error: const SizedBox.shrink(), errorBuilder: (retry) => TextButton(onPressed: retry, child: const Text('重试插图'))),
        ),
      ),
    ));
    await _pumpUntil(tester, () => network.urls.isNotEmpty);
    await tester.runAsync(() => store.remove([_url]));
    gate.complete(_png);
    await tester.pumpAndSettle();
    expect(find.text('重试插图'), findsOneWidget);
    await tester.tap(find.text('重试插图'));
    await _pumpUntil(tester, () => find.byType(RawImage).evaluate().isNotEmpty);
    expect(network.urls, [_url, _url]);
  });

  testWidgets('缓存首帧损坏只自动重取一次，清掉原图、缩略图和所有解码尺寸', (tester) async {
    final store = images();
    var now = DateTime(2026);
    CoverImage.clock = () => now;
    addTearDown(() => CoverImage.clock = DateTime.now);
    final broken = Uint8List.fromList(_png.take(46).toList());
    network.respond = (_) => broken;
    await tester.runAsync(() async {
      expect((await imageSize(broken)).width, 1);
      await store.loadThumb(_url);
    });
    Widget view(int key) => UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: Center(child: SizedBox.square(dimension: 80, child: CoverImage(_url, key: ValueKey(key), thumbnail: true)))),
    );
    await tester.pumpWidget(view(0));
    await _pumpUntil(tester, () => network.urls.length >= 2 && find.byIcon(Icons.menu_book_outlined).evaluate().isNotEmpty && store.peek(_url) == null);
    await _pumpUntil(tester, () => ['imgcache', 'imgthumb'].every((dir) => Directory('${root.path}/$dir').listSync().isEmpty));
    await tester.pumpAndSettle();
    expect(network.urls, [_url, _url]);
    now = now.add(const Duration(seconds: 29));
    expect(CoverImage.isMarkedFailed('http://img.example/cover.png#sr'), isTrue);
    now = now.add(const Duration(seconds: 1));
    expect(CoverImage.isMarkedFailed(_url), isFalse);
    expect(store.peek(_url), isNull);
    expect(store.peekThumb(_url), isNull);
    expect(PaintingBinding.instance.imageCache.pendingImageCount, 0);
    expect(await tester.runAsync(store.diskBytes), 0);
    network.respond = (_) => _png;
    await tester.pumpWidget(view(1));
    await _pumpUntil(tester, () => find.byType(RawImage).evaluate().isNotEmpty);
    expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNotNull);
    expect(CoverImage.isMarkedFailed(_url), isFalse);
    expect(network.urls, hasLength(3));
  });

  test('无效头像和路径错误都保留原配置和图片，成功后才清除旧文件', () async {
    final dir = await Directory('${root.path}/avatar').create();
    final old = await File('${dir.path}/old.png').writeAsBytes(_png);
    final other = await File('${dir.path}/keep.png').writeAsBytes(_png);
    await box.putAll({'avatar': old.path, 'avatar:ts': 41});
    final controller = container.read(avatarProvider.notifier);
    final picked = File('${root.path}/pick.png');
    picker.path = picked.path;
    await controller.pick();
    await picked.writeAsBytes(_png.take(46).toList());
    await controller.pick();
    expect(container.read(avatarProvider), old.path);
    expect(box.get('avatar'), old.path);
    expect(box.get('avatar:ts'), 41);
    expect(await old.readAsBytes(), _png);
    expect(dir.listSync(), hasLength(2));
    await picked.writeAsBytes(_png);
    await controller.pick();
    final result = container.read(avatarProvider)!;
    expect(result, isNot(old.path));
    expect(box.get('avatar'), result);
    expect(box.get('avatar:ts'), greaterThan(41));
    expect((await imageSize(await File(result).readAsBytes())).width, 1);
    expect(old.existsSync(), isFalse);
    expect(other.existsSync(), isTrue);
  });

  test('清除头像仅删除当前托管文件，保留同目录其他头像和外部文件', () async {
    final dir = await Directory('${root.path}/avatar').create();
    final old = await File('${dir.path}/old.png').writeAsBytes(_png);
    final other = await File('${dir.path}/other.png').writeAsBytes(_png);
    final external = await File('${root.path}/outside.png').writeAsBytes(_png);
    await box.putAll({'avatar': old.path, 'avatar:ts': 41});
    final controller = container.read(avatarProvider.notifier);
    await controller.clear();
    expect(container.read(avatarProvider), isNull);
    expect(box.get('avatar'), isNull);
    expect(box.get('avatar:ts'), greaterThan(41));
    expect(old.existsSync(), isFalse);
    expect(other.existsSync(), isTrue);
    await box.put('avatar', external.path);
    await controller.clear();
    expect(external.existsSync(), isTrue);
  });

  test('重叠表、坏 head、空字形或损坏的 loca 与 CFF 不替换原字体', () async {
    final dir = await Directory('${root.path}/font').create();
    final old = await File('${dir.path}/old.ttf').writeAsString('keep');
    await box.putAll({'font:path': old.path, 'font:family': 'old'});
    final picked = File('${root.path}/candidate.ttf');
    picker.path = picked.path;
    Future<void> rejected(ByteData data) async {
      await picked.writeAsBytes(data.buffer.asUint8List());
      expect(await FontStore.pick(), isFalse);
      expect(box.get('font:path'), old.path);
      expect(FontStore.customFamily, 'old');
      expect(await old.readAsString(), 'keep');
      expect(dir.listSync(), hasLength(1));
    }

    final fake = ByteData(93)..setUint32(0, 0x10000)..setUint16(4, 5);
    for (final (i, tag) in ['head', 'maxp', 'name', 'cmap', 'glyf'].indexed) {
      final at = 12 + 16 * i;
      fake.buffer.asUint8List().setAll(at, tag.codeUnits);
      fake.setUint32(at + 8, 92);
      fake.setUint32(at + 12, 1);
    }
    await rejected(fake);
    for (final (file, tag, offset) in [
      ('LXGWWenKaiLite.ttf', 'head', 12),
      ('LXGWWenKaiLite.ttf', 'maxp', 4),
      ('LXGWWenKaiLite.ttf', 'loca', 0),
      ('NotoSerifSC.otf', 'CFF ', 0),
      ('NotoSerifSC.otf', 'CFF ', 3),
    ]) {
      final bytes = await File('assets/fonts/$file').readAsBytes();
      final data = ByteData.sublistView(bytes);
      final entry = [for (var i = 0; i < data.getUint16(4); i++) 12 + 16 * i].firstWhere((i) => String.fromCharCodes(bytes, i, i + 4) == tag);
      data.setUint16(data.getUint32(entry + 8) + offset, tag == 'loca' ? 0xffff : 0);
      await rejected(data);
    }
  });

  test('TTC 1.0 和 2.0 支持多个字体共享绝对偏移的表', () async {
    final picked = File('${root.path}/candidate.ttc');
    picker.path = picked.path;
    for (final version in [1, 2]) {
      final data = await _fontCollection(version);
      await picked.writeAsBytes(data.buffer.asUint8List());
      expect(await FontStore.pick(), isTrue, reason: 'TTC $version.0');
      expect(box.get('font:path'), endsWith('.ttc'));
      expect(FontStore.resolve(2).family, FontStore.customFamily);
    }
  });

  test('TTC 头、非首个目录或表偏移损坏时保留已选字体', () async {
    final data = await _fontCollection(2);
    final picked = File('${root.path}/candidate.ttc');
    picker.path = picked.path;
    final first = data.getUint32(12), second = data.getUint32(16);
    await box.putAll({'font:path': 'old.ttf', 'font:family': 'old'});
    for (final (at, value) in [
      (4, 0x30000), (8, 0), (8, 0xffffffff), (12, 16), (16, first), (16, second + 1),
      (20, 0x44534947), (second, 0), (second + 20, first), (second + 20, data.lengthInBytes),
    ]) {
      final old = data.getUint32(at);
      data.setUint32(at, value);
      await picked.writeAsBytes(data.buffer.asUint8List());
      expect(await FontStore.pick(), isFalse, reason: '$at -> $value');
      expect(box.get('font:path'), 'old.ttf');
      expect(FontStore.customFamily, 'old');
      data.setUint32(at, old);
    }
  });

  test('损坏字体不替换原文件，成功加载后同时提交字体名和路径', () async {
    final dir = await Directory('${root.path}/font').create();
    final old = await File('${dir.path}/old.ttf').writeAsString('original');
    await box.putAll({'font:path': old.path, 'font:family': 'old'});
    picker.path = (await File('${root.path}/new.ttf').writeAsBytes([0, 1, 0, 0, 0, 1, ...List.filled(7, 0)])).path;
    expect(await FontStore.pick(), isFalse);
    expect(box.get('font:path'), old.path);
    expect(FontStore.customFamily, 'old');
    expect(await old.readAsString(), 'original');
    expect(dir.listSync(), hasLength(1));
    picker.path = 'assets/fonts/LXGWWenKaiLite.ttf';
    expect(await FontStore.pick(), isTrue);
    expect(FontStore.customFamily, startsWith('ReaderFont'));
    expect(FontStore.resolve(2).family, FontStore.customFamily);
    expect(File(box.get('font:path') as String).existsSync(), isTrue);
    expect(old.existsSync(), isFalse);
  });

  test('自选字体丢失时会话内只尝试一次，更换路径后重新加载', () async {
    await box.putAll({'font:path': '${root.path}/missing.ttf', 'font:family': 'missing'});
    var attempts = 0;
    void changed() {
      if (!FontStore.ready.value) attempts++;
    }
    FontStore.ready.value = true;
    FontStore.ready.addListener(changed);
    addTearDown(() => FontStore.ready.removeListener(changed));
    await FontStore.ensureLoaded();
    for (var i = 0; i < 30; i++) {
      expect(FontStore.resolve(2).family, isNull);
      await FontStore.ensureLoaded();
    }
    expect(attempts, 1);
    await box.put('font:path', 'assets/fonts/NotoSerifSC.otf');
    await FontStore.ensureLoaded();
    expect(attempts, 2);
    expect(FontStore.resolve(2).family, 'missing');
  });

  Future<void> showShelf(WidgetTester tester, ShelfOptions options, {GoRouter? router, Api? api}) async {
    await box.putAll({'lib:books': {for (final b in _books) b.aid: b.toMap()}, 'shelfOpts': options.toMap()});
    await tester.pumpWidget(ProviderScope(
      overrides: [sessionProvider.overrideWith(_Guest.new), if (api != null) apiProvider.overrideWithValue(api)],
      child: router == null ? const MaterialApp(home: BookshelfPage()) : MaterialApp.router(routerConfig: router),
    ));
    await tester.pumpAndSettle();
  }

  CatVolume volume(String title, String cid, {bool illus = false}) =>
      CatVolume(title: title, chapters: [CatChapter(title: '正文', cid: cid), if (illus) CatChapter(title: '插图', cid: '90')]);

  for (final denied in [false, true]) {
    testWidgets('书架批量下载在后台取目录，跳过普通失败，遇到${denied ? '拒绝访问' : '验证'}就暂停', (tester) async {
      final api = _BlockedApi(denied: denied);
      await showShelf(tester, const ShelfOptions(display: 2), api: api);
      await tester.longPress(find.text('书 1'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('全选'));
      await tester.pumpAndSettle();
      final toolbar = find.ancestor(of: find.byTooltip('全选'), matching: find.byType(Row)).first;
      await tester.tap(find.descendant(of: toolbar, matching: find.byType(PopupMenuButton<VoidCallback>)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('下载'));
      await tester.pumpAndSettle();
      expect(api.requests, [('1', true), ('2', true)]);
      expect(find.textContaining('批量下载已暂停'), findsOneWidget);
      expect(find.textContaining('验证'), denied ? findsNothing : findsOneWidget);
      if (denied) expect(find.textContaining('403'), findsOneWidget);
    });
  }

  testWidgets('书架未读筛选随跳过插图的卷结构变化即时更新，总章数不变也会重排', (tester) async {
    await box.putAll({'read:1': ['11'], 'updates:known': {'1': 2}});
    await Volumes.saveCatalogue('1', [volume('卷一', '11', illus: true)]);
    await showShelf(tester, const ShelfOptions(display: 2, unread: 1));
    expect(find.text('书 1'), findsNothing);
    await Volumes.saveCatalogue('1', [
      CatVolume(title: '卷一', chapters: [CatChapter(title: '正文', cid: '11'), CatChapter(title: '尾声', cid: '90')]),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('书 1'), findsOneWidget);
    await box.put('read:1', ['11', '90']);
    await tester.pumpAndSettle();
    expect(find.text('书 1'), findsNothing);
  });

  testWidgets('宽屏快速反复开关搜索时，标签栏始终只有一处，滚动控制器只挂一次', (tester) async {
    await tester.binding.setSurfaceSize(const Size(720, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await showShelf(tester, const ShelfOptions(display: 2));
    for (var i = 0; i < 6; i++) {
      await tester.tap(find.byTooltip(i.isEven ? '搜索书架' : '关闭搜索'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      final strip = find.byWidgetPredicate((w) => w is ReorderableListView && w.scrollDirection == Axis.horizontal, skipOffstage: false);
      expect(strip, findsOneWidget);
      expect(tester.widget<ReorderableListView>(strip).scrollController!.positions, hasLength(1));
      expect(tester.takeException(), isNull);
    }
    await tester.pumpAndSettle();
  });

  testWidgets('倒序自定义书架拖动后保存正序，重排结果仍与手势一致', (tester) async {
    await box.put('shelfOrder:lib:', [for (final b in _books) b.aid]);
    await showShelf(tester, const ShelfOptions(display: 2, sort: ShelfSort.custom, reverse: true));
    final list = find.byWidgetPredicate((w) => w is ReorderableListView && w.scrollDirection == Axis.vertical);
    final reorder = tester.widget<ReorderableListView>(list);
    reorder.onReorderItem!(0, 2);
    await tester.pumpAndSettle();
    expect(box.get('shelfOrder:lib:'), ['1', '2', '3', '6', '4', '5']);
    expect(tester.getTopLeft(find.text('书 5')).dy, lessThan(tester.getTopLeft(find.text('书 4')).dy));
    expect(tester.getTopLeft(find.text('书 4')).dy, lessThan(tester.getTopLeft(find.text('书 6')).dy));
  });

  testWidgets('从继续阅读条返回时，已开始筛选根据最新进度立即重排', (tester) async {
    await AppPrefs.write(P.resumeBar, true);
    await ReadingHistory.record('1', '书 1', '', '10', '第一章');
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => const BookshelfPage()),
      GoRoute(path: '/reader/:aid/:cid', builder: (_, _) => const Scaffold(body: Text('阅读中'))),
    ]);
    addTearDown(router.dispose);
    await showShelf(tester, const ShelfOptions(display: 2, started: 2), router: router);
    Finder firstRow() => find.ancestor(of: find.text('书 1'), matching: find.byType(ListTile));
    expect(firstRow(), findsOneWidget);
    await tester.tap(find.byTooltip('继续阅读'));
    await tester.pumpAndSettle();
    expect(find.text('阅读中'), findsOneWidget);
    await box.put('progress:1', ['10', 0, 1000]);
    router.pop();
    await tester.pumpAndSettle();
    expect(firstRow(), findsNothing);
    expect(find.text('书 2'), findsOneWidget);
  });

  testWidgets('列表行不响应其他书的历史、已知章数或更新列表变化', (tester) async {
    await showShelf(tester, const ShelfOptions(display: 2));
    Widget row(String name) => tester.widget(find.ancestor(of: find.text(name), matching: find.byType(ListTile)));
    final first = row('书 1'), second = row('书 2');
    await ReadingHistory.record('2', '书 2', '', '20', '第二章');
    await tester.pumpAndSettle();
    expect(row('书 1'), same(first));
    expect(row('书 2'), same(second));
    await box.putAll({
      'updates:known': {'2': 12},
      'updates': [
        {'aid': '2', 'title': '书 2', 'img': '', 'cid': '20', 'chapter': '第二章', 'time': 1000},
      ],
    });
    await tester.pumpAndSettle();
    expect(row('书 1'), same(first));
    expect(row('书 2'), isNot(same(second)));
    expect(find.textContaining('未读 12 章'), findsOneWidget);
  });

  for (final refresh in [true, false]) {
    testWidgets('分页网格${refresh ? "刷新" : "追加"}失败后重试原页', (tester) async {
      final pages = <int>[];
      var refreshes = 0;
      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: PagedNovelGrid(
              onRefresh: () => refreshes++,
              fetch: (page) async {
                pages.add(page);
                if (pages.length == 2) throw StateError('offline');
                return PageResult([NovelCover('书 $page', '', '$page')], refresh ? 1 : 2);
              },
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      if (refresh) {
        await tester.widget<RefreshIndicator>(find.byType(RefreshIndicator)).onRefresh();
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('加载失败，点击重试'));
      await tester.pumpAndSettle();
      expect(pages, refresh ? [1, 1, 1] : [1, 2, 2]);
      expect(refreshes, refresh ? 2 : 0);
      expect(find.text('书 1'), findsOneWidget);
    });
  }

  Widget stage(bool spine, {String Function(LibBook)? cover, void Function(String)? onAction, bool reduce = false}) {
    String coverOf(LibBook b) => cover?.call(b) ?? '';
    final shelf = spine
        ? ShelfSpineView(
            books: _books,
            selected: const {},
            heroEnabled: true,
            preloadEnabled: false,
            coverOf: coverOf,
            badgeOf: (_) => null,
            subtitleOf: (_) => '简介',
            actionOf: (_) => (label: '继续读', cid: '11'),
            onOpen: (_) => onAction?.call('open'),
            onRead: (_, _) => onAction?.call('read'),
            onToggleSelect: (_) {},
            menuButtonOf: (_) => IconButton(onPressed: () => onAction?.call('menu'), icon: const Icon(Icons.more_horiz)),
          )
        : Shelf3DView(
            books: _books,
            selected: const {},
            heroEnabled: true,
            coverOf: coverOf,
            badgeOf: (_) => null,
            subtitleOf: (_) => '简介',
            actionOf: (_) => (label: '继续读', cid: '11'),
            onOpen: (_) {},
            onRead: (_, _) {},
            onToggleSelect: (_) {},
          );
    return ProviderScope(
      child: MaterialApp(
        home: MediaQuery(data: MediaQueryData(disableAnimations: reduce), child: Scaffold(body: shelf)),
      ),
    );
  }

  for (final spine in [true, false]) {
    final layout = spine ? '书脊' : '立体';

    testWidgets('$layout 书架换卷序立即读取新首卷，已展开的角标响应同步和已读集合', (tester) async {
      final first = volume('上卷', '11'), second = volume('下卷', '12');
      await Volumes.saveCatalogue('1', [first, second]);
      String? shown;
      await tester.pumpWidget(stage(spine, cover: (b) {
        if (b.aid == '1') shown = Volumes.of('1').first.title;
        return '';
      }));
      await tester.pumpAndSettle();
      expect(shown, '上卷');
      await Volumes.saveCatalogue('1', [second, first]);
      await tester.pumpAndSettle();
      expect(shown, '下卷');
      await tester.pumpWidget(const SizedBox.shrink());
      await showShelf(tester, ShelfOptions(display: spine ? 5 : 4));
      await box.put('updates:known', {'1': 17});
      await tester.pumpAndSettle();
      expect(find.text('17'), findsOneWidget);
      await box.put('read:1', ['11']);
      await tester.pumpAndSettle();
      expect(find.text('16'), findsOneWidget);
    });

    testWidgets('$layout 书架拖动时复用封面，跨过中点仍保持挂载', (tester) async {
      var reads = 0;
      await tester.pumpWidget(stage(spine, cover: (_) {
        reads++;
        return '';
      }));
      await tester.pumpAndSettle();
      final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
      final step = pc.position.viewportDimension * pc.viewportFraction;
      final first = find.byWidgetPredicate((w) => w is Hero && w.tag == 'vols:1');
      Element netImage() => tester.element(find.descendant(of: first, matching: find.byType(NetImage)));
      final original = netImage();
      pc.jumpTo(step * .32);
      await tester.pump();
      await tester.pump(); // 异步题材缓存就绪。此处不能 settle，否则物理吸附会先合上邻书。
      expect(pc.page, closeTo(.32, .001));
      final before = reads;
      for (final fraction in [.34, .36, .38, .40]) {
        pc.jumpTo(step * fraction);
        await tester.pump();
        expect(netImage(), same(original));
      }
      expect(reads, before);
      for (final fraction in [.51, .75, .47]) {
        pc.jumpTo(step * fraction);
        await tester.pump();
        expect(netImage(), same(original));
        final front = find.descendant(of: find.byWidgetPredicate((w) => w is HeroMode && w.enabled), matching: find.byType(Hero));
        expect(tester.widget<Hero>(front).tag, fraction > .5 ? 'vols:2' : 'vols:1');
      }
    });

    testWidgets('$layout 书架等幅滚轮连续翻书，反向响应，衰减惯性不重复翻书', (tester) async {
      await tester.pumpWidget(stage(spine, reduce: true));
      await tester.pumpAndSettle();
      final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
      final center = tester.getCenter(find.byKey(ValueKey(spine ? 'shelf-spine-stage' : 'shelf-3d-stage')));
      Future<void> tick(double dy, int ms) async {
        tester.binding.handlePointerEvent(PointerScrollEvent(position: center, scrollDelta: Offset(0, dy), timeStamp: Duration(milliseconds: ms)));
        await tester.pump(const Duration(milliseconds: 80));
      }
      for (var i = 1; i <= 7; i++) {
        await tick(40, 80 * i);
      }
      expect(pc.page, 3);
      await tick(-40, 640);
      expect(pc.page, 2);
      for (var i = 1; i <= 7; i++) {
        await tick(-40.0 + i * 5, 640 + i * 80);
      }
      expect(pc.page, 2);
    });
  }

  testWidgets('焦点离开书脊舞台后，续读和菜单按钮各自处理回车', (tester) async {
    final actions = <String>[];
    await tester.pumpWidget(stage(true, onAction: actions.add));
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'shelf-spine');
    for (final child in [find.text('继续读'), find.byIcon(Icons.more_horiz)]) {
      Focus.of(tester.element(child)).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
    }
    expect(actions, ['read', 'menu']);
  });

  testWidgets('书脊卷数和未读标记在本书卷信息到达时更新，不重建其他书', (tester) async {
    var count = 0, unread = 0;
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Row(
          children: [
            for (final book in _books.take(2))
              SizedBox(
                width: 60,
                height: 400,
                child: BookSpineJacket(
                  book: book,
                  coverOf: (_) => '',
                  volumeCountOf: (_) => count,
                  unreadOf: (_) => unread,
                ),
              ),
          ],
        ),
      ),
    ));
    await tester.pumpAndSettle();
    IllustratedSpine jacket(int i) => tester.widget<IllustratedSpine>(find.byType(IllustratedSpine).at(i));
    final other = jacket(1);
    expect(jacket(0).volumeCount, 0);
    expect(jacket(0).unread, isFalse);
    count = 5;
    unread = 7;
    Volumes.notifyAid('1');
    await tester.pumpAndSettle();
    expect(jacket(0).volumeCount, 5);
    expect(jacket(0).unread, isTrue);
    expect(jacket(1), same(other));
    await box.put('vdone:1', <String, int>{});
    count = 6;
    await Volumes.saveCatalogue('1', [volume('新增卷', '61')]);
    await tester.pumpAndSettle();
    expect(jacket(0).volumeCount, 6);
    unread = 0;
    await box.put('read:1', ['11']);
    await tester.pumpAndSettle();
    expect(jacket(0).unread, isFalse);
    unread = 3;
    await box.put('updates:known', {'1': 13});
    await tester.pumpAndSettle();
    expect(jacket(0).unread, isTrue);
    expect(jacket(1), same(other));
  });

  for (final bookmark in [true, false]) {
    testWidgets('${bookmark ? "书签" : "已读"}操作完成时行已${bookmark ? "复用" : "卸载"}，不通知过期回调', (tester) async {
      var changed = 0;
      Widget row(String cid) => ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: ChapterSwipe(aid: '1', book: '书', cid: cid, title: '章 $cid', onChanged: () => changed++, child: const SizedBox.expand()),
            ),
          ),
        ),
      );
      await tester.pumpWidget(row('10'));
      final detector = tester.widget<GestureDetector>(find.descendant(of: find.byType(ChapterSwipe), matching: find.byType(GestureDetector)).first);
      final delta = bookmark ? -200.0 : 200.0;
      detector.onHorizontalDragStart!(DragStartDetails());
      detector.onHorizontalDragUpdate!(DragUpdateDetails(globalPosition: Offset.zero, delta: Offset(delta, 0), primaryDelta: delta));
      // 暂停写盘后的异步回调，先让同一个 State 换章或卸载。
      final tasks = <VoidCallback>[];
      runZoned(
        () => detector.onHorizontalDragEnd!(DragEndDetails()),
        zoneSpecification: ZoneSpecification(scheduleMicrotask: (_, _, _, task) => tasks.add(task)),
      );
      expect(tasks, isNotEmpty);
      await tester.pumpWidget(bookmark ? row('11') : const SizedBox.shrink());
      while (tasks.isNotEmpty) {
        tasks.removeAt(0)();
      }
      await tester.pumpAndSettle();
      expect(changed, 0);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  Future<Uint8List?> pixels(WidgetTester tester, GlobalKey key) => tester.runAsync(() async {
    final layer = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await layer.toImage();
    final data = await image.toByteData();
    image.dispose();
    return data!.buffer.asUint8List();
  });

  testWidgets('遗迹云带跨 90 秒时逐像素连续移动', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(MaterialApp(
      home: Center(child: RepaintBoundary(key: key, child: const SizedBox(width: 400, height: 160, child: RuinsScene(ceiling: .5)))),
    ));
    await tester.pump(const Duration(milliseconds: 89940));
    final before = (await pixels(tester, key))!;
    await tester.pump(const Duration(milliseconds: 120));
    final after = (await pixels(tester, key))!;
    var differences = 0;
    for (var i = 0; i < before.length; i += 4) {
      if ((before[i] - after[i]).abs() > 5) differences++;
    }
    expect(differences, inExclusiveRange(0, 1400));
  });

  testWidgets('遗迹云带运行一小时后调整窗口宽度，原有区域不会横跳', (tester) async {
    final key = GlobalKey();
    Widget scene(double width) => MaterialApp(
      home: Align(
        alignment: Alignment.topLeft,
        child: RepaintBoundary(key: key, child: SizedBox(width: width, height: 160, child: const RuinsScene(ceiling: .5))),
      ),
    );
    await tester.pumpWidget(scene(400));
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(seconds: 89));
      await tester.pump(const Duration(seconds: 1));
    }
    final before = (await pixels(tester, key))!;
    for (final width in [401, 520]) {
      await tester.pumpWidget(scene(width.toDouble()));
      final after = (await pixels(tester, key))!;
      var differences = 0;
      for (var y = 42; y < 78; y++) {
        for (var x = 0; x < 400; x++) {
          if ((before[(y * 400 + x) * 4] - after[(y * width + x) * 4]).abs() > 5) differences++;
        }
      }
      expect(differences, lessThan(400), reason: '窗口宽 $width');
    }
  });
}

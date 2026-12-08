import 'dart:io';

import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/pages/bookshelf_page.dart';
import 'package:ark_novel/next/pages/volumes_page.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/shelf_tabs.dart';
import 'package:ark_novel/next/widgets.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

final _png1x1 = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

class _Guest extends SessionController {
  @override
  SessionState build() => const SessionLoggedOut();
}

class _SpyImageStore extends Fake implements ImageStore {
  _SpyImageStore(this._cachedThumbs);

  final Map<String, Uint8List> _cachedThumbs;
  final cachedThumbCalls = <String>[];
  final loadThumbCalls = <String>[];
  final loadCalls = <String>[];

  @override
  final srVersion = ValueNotifier<int>(0);

  @override
  Uint8List? peekThumb(String rawUrl) => _cachedThumbs[rawUrl];

  @override
  Uint8List? peek(String rawUrl) => _cachedThumbs[rawUrl];

  @override
  Future<Uint8List?> loadCachedThumb(String rawUrl) async {
    cachedThumbCalls.add(rawUrl);
    return _cachedThumbs[rawUrl];
  }

  @override
  Future<Uint8List> loadThumb(String rawUrl, {bool lowPriority = false, bool forceRetry = false, bool skipSr = false}) async {
    loadThumbCalls.add(rawUrl);
    return _cachedThumbs[rawUrl] ?? _png1x1;
  }

  @override
  Future<Uint8List> load(String rawUrl) async {
    loadCalls.add(rawUrl);
    return _cachedThumbs[rawUrl] ?? _png1x1;
  }

  @override
  Future<Uint8List?> cached(String rawUrl) async => _cachedThumbs[rawUrl];

  @override
  bool isThumbBaked(String rawUrl) => true;

  @override
  bool wasLoadedFromNetwork(String rawUrl) => false;

  @override
  void allowAutoSr(String rawUrl) {}

  @override
  Future<void> warm(Iterable<String> urls, {bool thumbnail = false}) async {
    for (final _ in urls) {}
  }

  @override
  void cancelThumb(String rawUrl) {}

  @override
  void cancel(String rawUrl) {}
}

class _RejectNetAdapter implements HttpClientAdapter {
  int requests = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<List<int>>? requestStream, Future<void>? cancelFuture) async {
    requests++;
    throw StateError('unexpected network fetch');
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  testWidgets('NetImage.precache(cachedOnly: true) 不触发联网或烘焙且跳过已解码缓存', (tester) async {
    PaintingBinding.instance.imageCache.clear();
    addTearDown(PaintingBinding.instance.imageCache.clear);

    const hitUrl = 'https://img.example/cached.jpg';
    const missUrl = 'https://img.example/missing.jpg';
    final store = _SpyImageStore({hitUrl: _png1x1});

    late BuildContext ctx;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [imageStoreProvider.overrideWithValue(store)],
        child: MaterialApp(
          home: Builder(
            builder: (context) {
              ctx = context;
              return const SizedBox();
            },
          ),
        ),
      ),
    );

    await tester.runAsync(() async {
      await NetImage.precache(ctx, missUrl, const Size(90, 120), thumbnail: true, lowPriority: true, cachedOnly: true);
    });
    expect(store.cachedThumbCalls, [missUrl]);
    expect(store.loadThumbCalls, isEmpty);
    expect(store.loadCalls, isEmpty);
    expect(PaintingBinding.instance.imageCache.currentSize, 0);

    await tester.runAsync(() async {
      await NetImage.precache(ctx, hitUrl, const Size(90, 120), thumbnail: true, lowPriority: true, maxDecodeWidth: 120, cachedOnly: true);
    });
    expect(store.cachedThumbCalls, [missUrl, hitUrl]);
    expect(store.loadThumbCalls, isEmpty);
    expect(store.loadCalls, isEmpty);
    expect(PaintingBinding.instance.imageCache.currentSize, 1);

    // 同一尺寸参数再次 pre-decode：ImageCache 已命中时直接短路，不再读缓存
    await tester.runAsync(() async {
      await NetImage.precache(ctx, hitUrl, const Size(90, 120), thumbnail: true, lowPriority: true, maxDecodeWidth: 120, cachedOnly: true);
    });
    expect(store.cachedThumbCalls, [missUrl, hitUrl]);
  });

  test('ImageStore.loadCachedThumb 仅读取本地 imgthumb/ 缓存而不回源下载', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final dir = await Directory.systemTemp.createTemp('cached_thumb_test_');
    addTearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), null);
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );

    final net = _RejectNetAdapter();
    final dio = Dio(BaseOptions(responseType: ResponseType.bytes))..httpClientAdapter = net;
    final c = ProviderContainer(overrides: [imageDioProvider.overrideWithValue(dio)]);
    addTearDown(c.dispose);
    final store = c.read(imageStoreProvider);

    const url = 'https://img.example/not_on_disk.jpg';
    expect(await store.loadCachedThumb(url), isNull);
    expect(net.requests, 0);
  });

  testWidgets('卷册模式切换分类页时非活跃页后置露边直接使用真卷封面并纯本地预解码相邻页', (tester) async {
    PaintingBinding.instance.imageCache.clear();
    addTearDown(PaintingBinding.instance.imageCache.clear);
    final box = await Hive.openBox('session', bytes: Uint8List(0));
    addTearDown(Hive.close);

    final b1 = LibBook(aid: '1', title: '完结书', img: 'site1', done: true);
    final b2 = LibBook(aid: '2', title: '连载书', img: 'site2', done: false);
    await box.putAll({
      'shelfDisplay': 3,
      'p.${P.lastTab}': doneShelfTab,
      'lib:books': {b1.aid: b1.toMap(), b2.aid: b2.toMap()},
      'vols:1': [
        {'t': '完结卷1', 'c': ['c1'], 'i': 'i1'},
        {'t': '完结卷2', 'c': ['c2'], 'i': 'i2'},
      ],
      'vcover2:1': {'完结卷1': 'https://img.example/b1_v1.jpg', '完结卷2': 'https://img.example/b1_v2.jpg'},
      'vols:2': [
        {'t': '连载卷1', 'c': ['c1'], 'i': 'i1'},
        {'t': '连载卷2', 'c': ['c2'], 'i': 'i2'},
        {'t': '连载卷3', 'c': ['c3'], 'i': 'i3'},
        {'t': '连载卷4', 'c': ['c4'], 'i': 'i4'},
        {'t': '连载卷5', 'c': ['c5'], 'i': 'i5'},
      ],
      'vcover2:2': {
        '连载卷1': 'https://img.example/b2_v1.jpg',
        '连载卷2': 'https://img.example/b2_v2.jpg',
        '连载卷3': 'https://img.example/b2_v3.jpg',
      },
    });

    final store = _SpyImageStore({
      'https://img.example/b1_v1.jpg': _png1x1,
      'https://img.example/b1_v2.jpg': _png1x1,
      'https://img.example/b2_v1.jpg': _png1x1,
      'https://img.example/b2_v2.jpg': _png1x1,
      'https://img.example/b2_v3.jpg': _png1x1,
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionProvider.overrideWith(_Guest.new),
          imageStoreProvider.overrideWithValue(store),
        ],
        child: const MaterialApp(home: BookshelfPage()),
      ),
    );
    await tester.pumpAndSettle();

    // 停稳 180ms 后，当前激活在「完结」页，应自动用 cachedOnly 预解码左侧相邻「连载」页的主封面与后置露边，且绝不联网
    await tester.pump(const Duration(milliseconds: 220));
    for (var i = 0; i < 40 && store.cachedThumbCalls.length < 3; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }

    expect(store.loadThumbCalls, isEmpty);
    expect(store.loadCalls, isEmpty);
    expect(
      store.cachedThumbCalls,
      containsAll(['https://img.example/b2_v1.jpg', 'https://img.example/b2_v2.jpg', 'https://img.example/b2_v3.jpg']),
    );

    // 向右轻拖 TabBarView 拉出左侧非活跃「连载」页（activeTab 尚未切换）：其 VolumeStack 后置露边应已是真实 2~3 卷而非首卷
    final gesture = await tester.startGesture(const Offset(100, 400));
    await gesture.moveBy(const Offset(30, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(120, 0));
    await tester.pump();

    final stacks = tester.widgetList<VolumeStack>(find.byType(VolumeStack)).toList();
    final ongoingStack = stacks.where((s) => s.aid == '2').firstOrNull;
    expect(ongoingStack, isNotNull);
    expect(ongoingStack!.cover, 'https://img.example/b2_v1.jpg');
    expect(ongoingStack.behind, ['https://img.example/b2_v2.jpg', 'https://img.example/b2_v3.jpg']);

    await gesture.up();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 220));
    expect(tester.takeException(), isNull);
  });
}

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ark_novel/models/content.dart';
import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/bangumi.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/data.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/unlock.dart';
import 'package:ark_novel/next/volume_covers.dart';
import 'package:ark_novel/next/volumes.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

/// 假接口：取插图章节一律失败，记下取了几次
class _FailingApi implements Api {
  int calls = 0;

  @override
  Future<Content> chapter(String aid, String cid) async {
    calls++;
    throw Exception('network');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ToggleApi implements Api {
  bool fail = true;
  int calls = 0;
  Completer<void>? blocker;

  @override
  Future<Content> chapter(String aid, String cid) async {
    calls++;
    if (blocker != null) await blocker!.future;
    if (fail) throw Exception('blocked');
    return Content(text: '', images: ['https://pic.wenku8.com/$aid/1.jpg']);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LockedApi extends Fake implements Api {
  int calls = 0;

  @override
  Future<Content> chapter(String aid, String cid) async {
    calls++;
    throw const ChapterLockedException('受限');
  }
}

class _FakeBangumi implements BangumiCovers {
  int calls = 0;
  bool offline = false;
  final Map<String, BgmSeries> seriesMap;
  _FakeBangumi(this.seriesMap);

  @override
  Future<BgmSeries?> series(String aid) async {
    calls++;
    if (offline) throw const SocketException('offline');
    return seriesMap[aid];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeImageStore implements ImageStore {
  final calls = <String>[];
  final local = <String>{};
  bool cacheValid = true;
  Future<Uint8List?> Function(String)? onCached;
  Future<void> Function(String)? onLoad;

  static final _png1x1 = Uint8List.fromList([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
  ]);

  @override
  bool Function() decodeGuard(String rawUrl) => () => cacheValid;

  @override
  Future<Uint8List?> cached(String rawUrl) async {
    calls.add('缓存 $rawUrl');
    if (onCached != null) return onCached!(rawUrl);
    return local.contains(rawUrl) ? _png1x1 : null;
  }

  @override
  Future<Uint8List> load(String rawUrl) async {
    calls.add(rawUrl);
    await onLoad?.call(rawUrl);
    return _png1x1;
  }

  @override
  void allowAutoSr(String url) {}

  @override
  Future<void> remove(Iterable<String> urls) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// 临时封面在原站队列结束后仍可能解码中。等待指定书目的发布通知，不限定解码速度。
Future<void> _waitForCover(VolumeCoverQueue queue, String aid, String url, {String? title}) async {
  final ready = Completer<void>();
  void check() {
    final cover = title == null ? queue.cachedBookCover(aid, '') : Volumes.cover(aid, title);
    if (!ready.isCompleted && cover == url) ready.complete();
  }

  Volumes.changes.addListener(check);
  try {
    check();
    await ready.future.timeout(const Duration(seconds: 5));
  } finally {
    Volumes.changes.removeListener(check);
  }
}

void main() {
  test('只读查询命中第一卷，缺卷封面时不会安排正式或备用来源', () async {
    final box = await Hive.openBox('session', bytes: Uint8List(0));
    addTearDown(Hive.close);
    await box.putAll({
      'lib:books': {for (final aid in ['1', '2']) aid: {'aid': aid, 'title': aid, 'img': 'site'}},
      for (final aid in ['1', '2']) 'vols:$aid': [
        {'t': '卷一', 'c': <String>[]},
        {'t': '卷二', 'c': <String>[]},
      ],
      'vcover2:1': {'卷二': 'second', '卷一': 'first'},
    });
    final api = _FailingApi();
    final bgm = _FakeBangumi({});
    final container = ProviderContainer(overrides: [apiProvider.overrideWithValue(api), bangumiProvider.overrideWithValue(bgm)]);
    addTearDown(container.dispose);
    final queue = container.read(volumeCoverQueueProvider);
    expect(queue.cachedBookCover('1', 'site'), 'first');
    expect(queue.cachedBookCover('2', 'site'), 'site');
    await Future<void>.delayed(Duration.zero);
    // 有目录、无插图的卷一旦入队，泵会保存空标记并尝试 Bangumi。
    expect(Volumes.cover('2', '卷一'), isNull);
    expect(api.calls, 0);
    expect(bgm.calls, 0);
  });

  test('只读分卷查询与后置露边列表按卷数截断、缺卷回退首卷且不触发补图', () async {
    final box = await Hive.openBox('session', bytes: Uint8List(0));
    addTearDown(Hive.close);
    List<Map<String, Object>> makeVols(int count) => [
      for (var i = 1; i <= count; i++) {'t': '卷$i', 'c': <String>[], 'i': 'illus$i'},
    ];
    await box.putAll({
      'lib:books': {
        for (final aid in ['1', '2', '3', '4']) aid: {'aid': aid, 'title': aid, 'img': 'site$aid'},
      },
      'vols:1': makeVols(10),
      'vcover2:1': {'卷1': 'v1', '卷2': 'v2', '卷4': 'v4'},
      'vols:2': makeVols(5),
      'vcover2:2': {'卷2': 'b2v2', '卷3': 'b2v3'},
      'vols:3': makeVols(2),
      'vcover2:3': {'卷1': 'b3v1', '卷2': ''},
      'vols:4': makeVols(1),
      'vcover2:4': {'卷1': 'b4v1'},
      'vols:99': makeVols(3),
      'vcover2:99': {'卷2': 'secret'},
    });
    final api = _FailingApi();
    final bgm = _FakeBangumi({});
    final container = ProviderContainer(overrides: [apiProvider.overrideWithValue(api), bangumiProvider.overrideWithValue(bgm)]);
    addTearDown(container.dispose);
    final queue = container.read(volumeCoverQueueProvider);

    expect(queue.cachedVolCover('1', '卷2', 'site1'), 'v2');
    expect(queue.cachedVolCover('1', '卷3', 'site1'), 'v1');
    expect(queue.cachedVolCover('2', '卷4', 'site2'), 'site2');
    expect(queue.cachedVolCover('99', '卷2', 'site99'), 'site99');

    expect(queue.cachedStackBehindCovers('1', 'site1'), ['v2', 'v1', 'v4']);
    expect(queue.cachedStackBehindCovers('2', 'site2'), ['b2v2', 'b2v3']);
    expect(queue.cachedStackBehindCovers('3', 'site3'), ['b3v1']);
    expect(queue.cachedStackBehindCovers('4', 'site4'), isEmpty);
    expect(queue.cachedStackBehindCovers('99', 'site99'), isEmpty);

    await Future<void>.delayed(Duration.zero);
    expect(Volumes.cover('1', '卷3'), isNull);
    expect(api.calls, 0);
    expect(bgm.calls, 0);
  });

  test('大书架预取已齐的首卷封面时保留正在使用的分卷和封面缓存', () async {
    final box = await Hive.openBox('session', bytes: Uint8List(0));
    addTearDown(Hive.close);
    addTearDown(Volumes.evictMemory);
    final aids = [for (var i = 0; i < 512; i++) '$i'];
    await box.putAll({
      for (final aid in aids) 'vols:$aid': [
        {'t': '第一卷', 'c': ['1']},
        {'t': '第二卷', 'c': ['2']},
      ],
      for (final aid in aids) 'vcover2:$aid': {'第一卷': 'cover$aid'},
    });
    final volumes = Volumes.of(aids.first);
    final covers = Volumes.covers(aids.first);
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(volumeCoverQueueProvider).prefetchAll(aids);

    expect(Volumes.of(aids.first), same(volumes));
    expect(Volumes.covers(aids.first), same(covers));
  });

  test('预取跳过坏卷和已尝试的空封面，恢复后只补首个有效卷', () async {
    final dir = await Directory.systemTemp.createTemp('vqueue_first');
    addTearDown(() => dir.delete(recursive: true));
    Hive.init(dir.path);
    final box = await Hive.openBox('session');
    addTearDown(Hive.close);
    await ChapterCache.open();
    await box.putAll({
      'lib:books': {for (final aid in ['1', '2', '3']) aid: {'aid': aid, 'title': aid, 'img': 'site'}},
      'vols:1': [
        {'t': '坏章节', 'c': ['a', 1]},
        {'t': '坏插图', 'c': ['b'], 'i': 2},
        {'t': '首卷', 'c': ['i1'], 'i': 'i1'},
        {'t': '后卷', 'c': ['c']},
      ],
      'vcover2:1': {'坏章节': 'ignored'},
      'vols:2': [
        {'t': '首卷', 'c': ['i2'], 'i': 'i2'},
      ],
      'vcover2:2': {'首卷': ''},
      'vols:3': [
        {'t': '无插图', 'c': ['d']},
      ],
    });
    for (final aid in ['1', '2']) {
      await ChapterCache.put(aid, 'i$aid', Content(text: '', images: ['https://example.invalid/$aid.png']));
    }
    final api = _FailingApi();
    final bgm = _FakeBangumi({});
    final container = ProviderContainer(
      overrides: [
        apiProvider.overrideWithValue(api),
        bangumiProvider.overrideWithValue(bgm),
        imageStoreProvider.overrideWithValue(_FakeImageStore()),
      ],
    );
    addTearDown(container.dispose);
    final queue = container.read(volumeCoverQueueProvider)..pauseBackground();
    await queue.prefetchAll(['1', '2', '3', '1', '缺目录']);
    expect(Volumes.cover('1', '首卷'), isNull);
    expect(Volumes.cover('3', '无插图'), isNull);

    queue.resumeBackground();
    await queue.prefetchAll(const []); // 等待已入队的任务完成，不再添加书目。
    await Future<void>.delayed(Duration.zero); // 无插图的卷会另起微任务尝试 Bangumi。
    expect(Volumes.cover('1', '首卷'), 'https://example.invalid/1.png');
    expect(Volumes.cover('1', '后卷'), isNull);
    expect(Volumes.cover('2', '首卷'), '');
    expect(Volumes.cover('3', '无插图'), '');
    expect(api.calls, 0);
    expect(bgm.calls, 1);
  });

  group('Bangumi 按需补图', () {
    late Box box;
    late VolumeCoverQueue queue;
    late _LockedApi api;
    late _FakeBangumi bgm;
    late _FakeImageStore images;

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('vqueue_bgm');
      addTearDown(() => dir.delete(recursive: true));
      Hive.init(dir.path);
      box = await Hive.openBox('session');
      addTearDown(Hive.close);
      addTearDown(Volumes.evictMemory);
      await box.putAll({
        'lib:books': {'1': {'aid': '1', 'title': '测试', 'img': 'site'}},
        'vols:1': [for (var i = 1; i <= 4; i++) {'t': '第$i卷', 'c': ['$i']}],
        'vcover2:1': {for (var i = 1; i <= 4; i++) '第$i卷': ''},
      });
      api = _LockedApi();
      bgm = _FakeBangumi({
        '1': (id: 1, name: '测试', vols: [for (var i = 1; i <= 4; i++) (name: '测试 ($i)', img: 'img$i')], extras: const []),
      });
      images = _FakeImageStore();
      final container = ProviderContainer(overrides: [
        apiProvider.overrideWithValue(api),
        bangumiProvider.overrideWithValue(bgm),
        imageStoreProvider.overrideWithValue(images),
      ]);
      addTearDown(container.dispose);
      queue = container.read(volumeCoverQueueProvider);
    });

    Future<void> waitFor(List<int> numbers) async {
      for (final i in numbers) {
        await _waitForCover(queue, '1', 'img$i', title: '第$i卷');
      }
      await Future<void>.delayed(Duration.zero);
    }

    Future<void> refresh() async {
      await queue.prefetchAll(['1']);
      for (final v in Volumes.of('1')) {
        queue.volCover('1', v, 'site');
      }
      await Future<void>.delayed(Duration.zero);
    }

    DioException imageError(String url, int status) {
      final options = RequestOptions(path: url);
      return DioException.badResponse(statusCode: status, requestOptions: options, response: Response(requestOptions: options, statusCode: status));
    }

    test('受限书保留首图与手选图，紧接着发布请求卷的缓存，跳过它的普通加载', () async {
      await ChapterCache.open();
      // 没标卷号时只有拿完整目录去匹配，才能在已有手选图的情况下正确对上后卷。
      bgm.seriesMap['1'] = (id: 1, name: '测试', vols: [for (var i = 1; i <= 4; i++) (name: '无卷号', img: 'img$i')], extras: const []);
      await box.put('vols:1', [for (var i = 1; i <= 4; i++) {'t': '第$i卷', 'c': ['$i'], 'i': '$i'}]);
      await box.put('vcover2:1', {'第2卷': 'manual'});
      await box.put('vpick:1', ['第2卷']);

      images.local.add('img4');
      images.onLoad = (url) async {
        if (url == 'img3') expect(Volumes.cover('1', '第4卷'), 'img4');
      };
      expect(queue.volCover('1', Volumes.of('1').last, 'site'), 'site');
      await waitFor([1, 3, 4]);
      expect(images.calls, ['img1', '缓存 img4', 'img3']);
      expect(Volumes.cover('1', '第2卷'), 'manual');
      expect(api.calls, 1);
      expect(bgm.calls, 1);
    });

    test('同书合并请求，首卷兜底不抢位，跳过未匹配和重复卷名，其余保持原顺序', () async {
      await box.put('vols:1', [
        ...(box.get('vols:1') as List),
        {'t': '第4卷', 'c': ['5']},
        {'t': '特典', 'c': ['6']},
        {'t': '第2.5卷', 'c': ['7']},
      ]);
      bgm.seriesMap['1']!.vols.add((name: '测试 (2.5)', img: 'extra'));
      await Volumes.setCovers('1', {'特典': '', '第2.5卷': ''});
      final vols = Volumes.of('1');
      images.local.addAll(['img3', 'img4']);
      queue.pauseBackground();
      queue.bookCover('1', 'site');
      for (final index in [5, 4, 2, 3]) {
        queue.volCover('1', vols[index], 'site');
      }
      queue.resumeBackground();
      await waitFor([1, 2, 3, 4]);
      expect(images.calls, ['extra', '缓存 img4', '缓存 img3', 'img1', 'img2']);
      expect(Volumes.cover('1', '特典'), '');
      expect(bgm.calls, 1);
    });

    test('补图中新增请求紧接在当前图之后，下载期间手选的封面不会被覆盖', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      images.local.add('img4');
      images.onLoad = (url) async {
        if (url == 'img1') {
          started.complete();
          await release.future;
        }
      };
      queue.bookCover('1', 'site');
      await started.future.timeout(const Duration(seconds: 5));
      queue.volCover('1', Volumes.of('1').last, 'site');
      await Volumes.setCover('1', '第1卷', 'manual', picked: true);
      release.complete();
      await waitFor([2, 3, 4]);
      expect(images.calls, ['img1', '缓存 img4', 'img2', 'img3']);
      expect(Volumes.cover('1', '第1卷'), 'manual');
      expect(bgm.calls, 1);
    });

    test('读取缓存时插图章变动，丢弃旧结果并跳过已手选的后续卷', () async {
      images.onCached = (url) async {
        await box.put('vols:1', [
          ...(box.get('vols:1') as List).take(3),
          {'t': '第4卷', 'c': ['new'], 'i': 'new'},
        ]);
        await Volumes.setCover('1', '第2卷', 'manual', picked: true);
        return _FakeImageStore._png1x1;
      };
      queue.volCover('1', Volumes.of('1').last, 'site');
      await waitFor([1, 3]);
      expect(images.calls, ['img1', '缓存 img4', 'img3']);
      expect(Volumes.cover('1', '第4卷'), '');
      expect(Volumes.cover('1', '第2卷'), 'manual');
    });

    test('移除书籍时清掉排队目标，重新加入后不抢新请求的位置', () async {
      images.local.addAll(['img3', 'img4']);
      queue.pauseBackground();
      queue.volCover('1', Volumes.of('1').last, 'site');
      final covers = Volumes.covers('1');
      final books = box.get('lib:books');
      await box.delete('lib:books');
      await queue.forget('1');
      await box.putAll({'lib:books': books, 'vcover2:1': covers});
      queue.volCover('1', Volumes.of('1')[2], 'site');
      queue.resumeBackground();
      await waitFor([1, 2, 3, 4]);
      expect(images.calls, ['img1', '缓存 img3', 'img2', 'img4']);
      expect(bgm.calls, 1);
    });

    test('读取缓存期间手选目标图，保留手选内容', () async {
      images.onCached = (url) async {
        await Volumes.setCover('1', '第4卷', 'manual', picked: true);
        return _FakeImageStore._png1x1;
      };
      queue.volCover('1', Volumes.of('1').last, 'site');
      await waitFor([1, 2, 3]);
      expect(images.calls, ['img1', '缓存 img4', 'img2', 'img3']);
      expect(Volumes.cover('1', '第4卷'), 'manual');
    });

    for (final failure in ['未命中', '磁盘异常', '无效数据', '解码失败', '读取期间被清除']) {
      test('缓存$failure 时仍按原顺序下载，重读目标不重复查缓存', () async {
        final last = Volumes.of('1').last;
        images.onCached = (url) async {
          if (failure == '读取期间被清除') {
            images.cacheValid = false;
            return _FakeImageStore._png1x1;
          }
          return switch (failure) {
            '磁盘异常' => throw const FileSystemException('read'),
            '无效数据' => Uint8List.fromList([1]),
            '解码失败' => _FakeImageStore._png1x1.sublist(0, 8),
            _ => null,
          };
        };
        images.onLoad = (url) async => queue.volCover('1', last, 'site');
        queue.volCover('1', last, 'site');
        await waitFor([1, 2, 3, 4]);
        expect(images.calls, ['img1', '缓存 img4', 'img2', 'img3', 'img4']);
        expect(bgm.calls, 1);
      });
    }

    for (final auto in [false, true]) {
      test('${auto ? '开启自动超分' : '地址带 #sr'} 时由普通加载选择版本并裁剪', () async {
        ImageStore.debugSrSupported = true;
        addTearDown(() => ImageStore.debugSrSupported = null);
        await AppPrefs.write(P.coverSr, auto ? 0 : 1);
        await Volumes.setCover('1', '第1卷', 'img4#sr', picked: true);
        final img = auto ? 'img4' : 'img4#sr';
        bgm.seriesMap['1']!.vols[3] = (name: '测试 (4)', img: img);
        images.local.add(img);
        queue.volCover('1', Volumes.of('1').last, 'site');
        await _waitForCover(queue, '1', img, title: '第4卷');
        expect(images.calls, ['img2', 'img3', img]);
        expect(Volumes.cover('1', '第1卷'), 'img4#sr');
      });
    }

    test('系列断线不遗留旧目标，刷新后按新请求补齐', () async {
      bgm.offline = true;
      queue.volCover('1', Volumes.of('1').last, 'site');
      await Future<void>.delayed(Duration.zero);
      expect(bgm.calls, 1);
      expect(images.calls, isEmpty);
      bgm.offline = false;
      images.local.addAll(['img3', 'img4']);
      await queue.prefetchAll(const []);
      queue.volCover('1', Volumes.of('1')[2], 'site');
      await waitFor([1, 2, 3, 4]);
      expect(images.calls, ['img1', '缓存 img3', 'img2', 'img4']);
      expect(bgm.calls, 2);
    });

    for (final limited in [false, true]) {
      test('图片${limited ? '限流' : '断线'}立即停止，多轮预取刷新保留整批尝试标记，清理会话后可再取', () async {
        images.onLoad = (url) async {
          if (!limited) throw const SocketException('offline');
          throw imageError(url, 429);
        };
        queue.volCover('1', Volumes.of('1').last, 'site');
        await Future<void>.delayed(Duration.zero);
        for (var i = 0; i < 3; i++) {
          await refresh();
        }
        expect(bgm.calls, 1);
        expect(images.calls, ['img1']);
        expect(Volumes.covers('1').values, everyElement(isEmpty));
        images.onLoad = null;
        await refresh();
        expect(bgm.calls, 1);
        queue.evictSessionCaches();
        queue.volCover('1', Volumes.of('1').last, 'site');
        await waitFor([1, 2, 3, 4]);
        expect(images.calls, ['img1', 'img1', '缓存 img4', 'img2', 'img3', 'img4']);
        expect(bgm.calls, 2);
      });
    }

    for (final status in [404, 429, null]) {
      test('未缓存的末卷${status ?? '断线'} 不影响前面各卷，重新进入与刷新不额外请求', () async {
        final failed = Completer<void>();
        images.onLoad = (url) async {
          if (url != 'img4') return;
          failed.complete();
          if (status == null) throw const SocketException('offline');
          throw imageError(url, status);
        };
        queue.volCover('1', Volumes.of('1').last, 'site');
        await failed.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(Duration.zero);
        await refresh();
        expect(images.calls, ['img1', '缓存 img4', 'img2', 'img3', 'img4']);
        expect(bgm.calls, 1);
        expect(Volumes.covers('1'), {'第1卷': 'img1', '第2卷': 'img2', '第3卷': 'img3', '第4卷': ''});
      });
    }
  });

  test('文库失败时临时用 Bangumi 封面兜底且不落库，恢复并重刷后换回原站封面且过程不闪烁', () async {
    final dir = await Directory.systemTemp.createTemp('vqueue_bgm_recover');
    addTearDown(() => dir.delete(recursive: true));
    Hive.init(dir.path);
    final box = await Hive.openBox('session');
    addTearDown(Hive.close);
    await ChapterCache.open();

    await box.put('lib:books', {
      '1': {'aid': '1', 'title': '测试轻小说', 'img': 'https://img.wenku8.com/1.jpg'},
    });
    await box.put('vols:1', [
      {'t': '第一卷', 'c': ['c1'], 'i': 'i1'},
    ]);

    final api = _ToggleApi();
    final bgm = _FakeBangumi({
      '1': (id: 101, name: '测试轻小说', vols: [(name: '测试轻小说 (1)', img: 'https://lain.bgm.tv/pic/cover/l/1.jpg')], extras: const []),
    });
    final c = ProviderContainer(
      overrides: [
        apiProvider.overrideWithValue(api),
        bangumiProvider.overrideWithValue(bgm),
        imageStoreProvider.overrideWithValue(_FakeImageStore()),
      ],
    );
    addTearDown(c.dispose);

    final queue = c.read(volumeCoverQueueProvider);
    await queue.prefetchAll(['1']);
    await _waitForCover(queue, '1', 'https://lain.bgm.tv/pic/cover/l/1.jpg');

    // 临时兜底不写入持久化 vcover2，且 bookCover/get 返回 Bangumi 封面
    expect(Volumes.cover('1', '第一卷'), isNull);
    expect(queue.bookCover('1', 'https://img.wenku8.com/1.jpg'), 'https://lain.bgm.tv/pic/cover/l/1.jpg');

    // 网络恢复，开始重新预取：在原站取到之前继续展示 Bangumi 封面不回退成站点小图
    api.fail = false;
    api.blocker = Completer<void>();
    final refresh = queue.prefetchAll(['1']);
    expect(queue.bookCover('1', 'https://img.wenku8.com/1.jpg'), 'https://lain.bgm.tv/pic/cover/l/1.jpg');

    api.blocker!.complete();
    await refresh;

    // 原站成功后写入持久化记录，并切回原站高清封面
    expect(Volumes.cover('1', '第一卷'), 'https://pic.wenku8.com/1/1.jpg');
    expect(queue.bookCover('1', 'https://img.wenku8.com/1.jpg'), 'https://pic.wenku8.com/1/1.jpg');
  });

  test('连着失败 3 本熔断后，剩余书架书直接走 Bangumi 临时兜底', () async {
    final dir = await Directory.systemTemp.createTemp('vqueue_breaker');
    addTearDown(() => dir.delete(recursive: true));
    Hive.init(dir.path);
    final box = await Hive.openBox('session');
    addTearDown(Hive.close);
    await ChapterCache.open();

    final aids = [for (var i = 0; i < 5; i++) '$i'];
    await box.put('lib:books', {
      for (final aid in aids) aid: {'aid': aid, 'title': '书$aid', 'img': 'https://img.wenku8.com/$aid.jpg'},
    });
    for (final aid in aids) {
      await box.put('vols:$aid', [
        {'t': '第一卷', 'c': ['c$aid'], 'i': 'i$aid'},
      ]);
    }
    final api = _FailingApi();
    final bgm = _FakeBangumi({
      for (final aid in aids) aid: (id: int.parse(aid) + 1, name: '书$aid', vols: [(name: '书$aid (1)', img: 'https://lain.bgm.tv/$aid.jpg')], extras: const []),
    });
    final c = ProviderContainer(
      overrides: [
        apiProvider.overrideWithValue(api),
        bangumiProvider.overrideWithValue(bgm),
        imageStoreProvider.overrideWithValue(_FakeImageStore()),
      ],
    );
    addTearDown(c.dispose);

    final queue = c.read(volumeCoverQueueProvider);
    await queue.prefetchAll(aids);
    await _waitForCover(queue, '4', 'https://lain.bgm.tv/4.jpg');

    expect(api.calls, 3);
    expect(queue.bookCover('4', 'https://img.wenku8.com/4.jpg'), 'https://lain.bgm.tv/4.jpg');
    expect(Volumes.cover('4', '第一卷'), isNull);
  });

  test('已有持久化文库封面但下载失败时，reportCoverFailed 临时切到 Bangumi，重刷清空失败记录重试原站', () async {
    final dir = await Directory.systemTemp.createTemp('vqueue_report');
    addTearDown(() => dir.delete(recursive: true));
    Hive.init(dir.path);
    final box = await Hive.openBox('session');
    addTearDown(Hive.close);
    await ChapterCache.open();

    await box.put('lib:books', {
      '1': {'aid': '1', 'title': '测试轻小说', 'img': 'https://img.wenku8.com/1.jpg'},
    });
    await box.put('vols:1', [
      {'t': '第一卷', 'c': ['c1'], 'i': 'i1'},
    ]);
    await Volumes.setCover('1', '第一卷', 'https://pic.wenku8.com/1/1.jpg');

    final bgm = _FakeBangumi({
      '1': (id: 101, name: '测试轻小说', vols: [(name: '测试轻小说 (1)', img: 'https://lain.bgm.tv/pic/cover/l/1.jpg')], extras: const []),
    });
    final c = ProviderContainer(
      overrides: [
        bangumiProvider.overrideWithValue(bgm),
        imageStoreProvider.overrideWithValue(_FakeImageStore()),
      ],
    );
    addTearDown(c.dispose);

    final queue = c.read(volumeCoverQueueProvider);
    expect(queue.bookCover('1', 'https://img.wenku8.com/1.jpg'), 'https://pic.wenku8.com/1/1.jpg');

    queue.reportCoverFailed('1', 'https://pic.wenku8.com/1/1.jpg');
    await _waitForCover(queue, '1', 'https://lain.bgm.tv/pic/cover/l/1.jpg');
    expect(queue.bookCover('1', 'https://img.wenku8.com/1.jpg'), 'https://lain.bgm.tv/pic/cover/l/1.jpg');

    await queue.prefetchAll(['1']);
    expect(queue.bookCover('1', 'https://img.wenku8.com/1.jpg'), 'https://pic.wenku8.com/1/1.jpg');
  });
}

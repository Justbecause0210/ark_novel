import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ark_novel/models/content.dart';
import 'package:ark_novel/next/bangumi.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/data.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/volume_covers.dart';
import 'package:ark_novel/next/volumes.dart';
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

class _FakeBangumi implements BangumiCovers {
  int calls = 0;
  final Map<String, BgmSeries> seriesMap;
  _FakeBangumi(this.seriesMap);

  @override
  Future<BgmSeries?> series(String aid) async {
    calls++;
    return seriesMap[aid];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeImageStore implements ImageStore {
  static final _png1x1 = Uint8List.fromList([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
  ]);

  @override
  Future<Uint8List> load(String rawUrl) async => _png1x1;

  @override
  void allowAutoSr(String url) {}

  @override
  Future<void> remove(Iterable<String> urls) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// 临时封面在原站队列结束后仍可能解码中。等待指定书目的发布通知，不限定解码速度。
Future<void> _waitForCover(VolumeCoverQueue queue, String aid, String url) async {
  final ready = Completer<void>();
  void check() {
    if (!ready.isCompleted && queue.cachedBookCover(aid, '') == url) ready.complete();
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

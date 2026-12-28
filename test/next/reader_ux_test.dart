import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ark_novel/data/wenku8/wenku8_client.dart';
import 'package:ark_novel/data/wenku8/wenku8_exceptions.dart';
import 'package:ark_novel/models/content.dart';
import 'package:ark_novel/data/wenku8/wenku8_urls.dart';
import 'package:ark_novel/models/common/charset_type.dart';
import 'package:ark_novel/models/cat_chapter.dart';
import 'package:ark_novel/models/cat_volume.dart';
import 'package:ark_novel/models/common/wenku8_node.dart';
import 'package:ark_novel/next/app.dart';
import 'package:ark_novel/data/wenku8/wenku8_parser.dart' show Wenku8NovelDetail;
import 'package:ark_novel/next/data.dart' show NovelPage;
import 'package:ark_novel/next/net_state.dart';
import 'package:ark_novel/next/reader/paginator.dart' show PaginateCache;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/bookmarks.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/characters.dart';
import 'package:ark_novel/next/progress.dart';
import 'package:ark_novel/next/volumes.dart';
import 'package:ark_novel/next/rules.dart' show Mark, ReplaceRule, ReplaceRules, RuleKind, RuleNotes;
import 'package:ark_novel/next/highlights.dart' show HighlightStore;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:ark_novel/next/hant.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/pages/novel_page.dart';
import 'package:ark_novel/next/reader/page_curl.dart';
import 'package:ark_novel/next/reader/reader_body.dart';
import 'package:ark_novel/next/reader/reader_gallery.dart';
import 'package:ark_novel/next/reader/reader_page.dart';
import 'package:ark_novel/next/reader/reader_sheets.dart';
import 'package:ark_novel/next/reader/reader_stats_dialog.dart';
import 'package:ark_novel/next/reader/reader_tts.dart';
import 'package:ark_novel/next/reader/tts_notice.dart';
import 'package:ark_novel/next/reader/reader_chrome.dart';
import 'package:ark_novel/next/router.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/settings.dart' show readerPrefsProvider;
import 'package:ark_novel/next/text.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart' as material show Text;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey, MethodChannel, StandardMessageCodec, SystemUiOverlayStyle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive.dart';

class _ChapterClient extends Fake implements Wenku8Client {
  final requests = <String>[];
  final interactive = <bool>[];
  int failures = 0;
  bool denied = false;
  bool needsReaderTransport = false;
  Completer<void>? pending;

  @override
  Future<String> getPage(
    String url, {
    bool charsetParam = true, String? referer, CancelToken? cancelToken, bool retryTransient = true,
    bool allowChallengeFallback = true, bool deduplicate = true,
  }) async {
    final cid = Uri.parse(url).queryParameters['cid']!;
    requests.add(cid);
    interactive.add(allowChallengeFallback);
    if (denied || (needsReaderTransport && !allowChallengeFallback)) throw const Wenku8HttpException(403);
    if (failures > 0) {
      failures--;
      throw const SocketException('临时断网');
    }
    if (pending != null) await pending!.future;
    return '<div id="content">${'这是第$cid章。' * 260}</div>';
  }
}

class _DeniedChapterClient extends Fake implements Wenku8Client {
  final started = Completer<void>();
  final response = Completer<String>();
  int requests = 0;

  @override
  Future<String> getPage(
    String url, {
    bool charsetParam = true,
    String? referer,
    CancelToken? cancelToken,
    bool retryTransient = true,
    bool allowChallengeFallback = true,
    bool deduplicate = true,
  }) {
    requests++;
    if (!started.isCompleted) started.complete();
    return response.future;
  }
}

class _StubImageStore implements ImageStore {
  static final png1x1 = Uint8List.fromList([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
  ]);

  @override
  final srVersion = ValueNotifier<int>(0);

  @override
  Uint8List? peek(String rawUrl) => png1x1;

  @override
  Future<Uint8List> load(String rawUrl) async => png1x1;

  @override
  void cancel(String rawUrl) {}

  @override
  void prefetch(Iterable<String> urls) {}

  @override
  void cancelPrefetch([Iterable<String>? urls]) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoopTtsEngine implements TtsEngine {
  @override
  void setCompletionHandler(void Function() handler) {}
  @override
  void setErrorHandler(void Function(dynamic message) handler) {}
  @override
  Future<void> setLanguage(String language) async {}
  @override
  Future<void> setPitch(double pitch) async {}
  @override
  Future<void> setSpeechRate(double rate) async {}
  @override
  Future<void> setVoice(Map<String, String> voice) async {}
  @override
  Future<void> speak(String text) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<List<TtsVoice>> zhVoices() async => const [];
}

class _SlowStop extends _NoopTtsEngine {
  final stopped = Completer<void>();

  @override
  Future<void> stop() => stopped.future;
}

class _FailStart extends _NoopTtsEngine {
  @override
  Future<void> setLanguage(String language) async => throw StateError('启动失败');
}

class _NoopNotice implements TtsNoticePort {
  @override
  void clearCallbacks() {}
  @override
  Future<void> hide() async {}
  @override
  Future<void> show({
    required String book,
    required String chapter,
    String? cover,
    required bool playing,
    required VoidCallback onPlay,
    required VoidCallback onPause,
    required VoidCallback onStop,
    required VoidCallback onNext,
    required VoidCallback onPrev,
  }) async {}
}

class _StubSession extends SessionController {
  @override
  SessionState build() => const SessionLoggedOut();
}

class _StubNode extends NodeController {
  @override
  Wenku8Node build() => Wenku8Node.wwwWenku8Net;
}

void main() {
  test('本章估时按剩余字数计算，速度不足时只显示本章进度', () {
    expect(formatChapterEta(4000, 1000, null), '本章 25%');
    expect(formatChapterEta(4000, 1000, 99), '本章 25%');
    expect(formatChapterEta(0, 0, 500), '本章 0%');
    expect(formatChapterEta(4000, 1000, 500), '本章约 6 分钟');
    expect(formatChapterEta(4000, 4000, 500), '本章即将读完');
  });

  test('朗读停止后同步释放正文及句表', () async {
    final tts = ReaderTtsController(engine: _NoopTtsEngine(), notice: _NoopNotice(), requestNotificationPermission: () {});
    addTearDown(tts.dispose);
    await tts.start('测试一句。第二句。');
    tts.pause();
    expect(tts.sentenceCount, greaterThan(0));
    final stopped = tts.stop();
    expect(tts.text, isEmpty);
    expect(tts.sentenceCount, 0);
    expect(tts.sentenceIndex, 0);
    await stopped;
  });
  test('启动异常释放正文和句表', () async {
    final tts = ReaderTtsController(engine: _FailStart(), notice: _NoopNotice(), requestNotificationPermission: () {});
    addTearDown(tts.dispose);
    await expectLater(tts.start('测试正文。'), throwsStateError);
    expect(tts.text, isEmpty);
    expect(tts.sentenceCount, 0);
    expect(tts.isSpeaking, isFalse);
  });

  testWidgets('通知初始化完成前退出，不重新绑定旧按钮', (t) async {
    final ready = Completer<TtsNotice?>();
    final handler = TtsNotice();
    var requested = false;
    final tts = ReaderTtsController(
      engine: _NoopTtsEngine(),
      notice: SystemTtsNoticePort(initialize: () { requested = true; return ready.future; }),
      resolveNoticeMeta: () async => (book: '书', chapter: '章', cover: null),
      requestNotificationPermission: () {},
    );
    await tts.start('一句。');
    expect(requested, isTrue);
    tts.dispose();
    ready.complete(handler);
    // 若上一轮绑定过系统通知，释放时还会等待原生端收到暂停和停止。
    await t.pump(const Duration(milliseconds: 350));
    expect(handler.onPlay, isNull);
    expect(handler.mediaItem.value, isNull);
    expect(tts.text, isEmpty);
  });

  testWidgets('旧停止异步收尾期间新会话继续接收通知按钮', (t) async {
    final handler = TtsNotice();
    final slow = _SlowStop();
    ReaderTtsController controller(String title, TtsEngine engine) => ReaderTtsController(
      engine: engine,
      notice: SystemTtsNoticePort(initialize: () async => handler),
      resolveNoticeMeta: () async => (book: '书', chapter: title, cover: null),
      requestNotificationPermission: () {},
    );
    final first = controller('旧章', slow), second = controller('新章', _NoopTtsEngine());
    await first.start('第一章正文。');
    final stopping = first.stop();
    await second.start('第二章正文。');
    slow.stopped.complete();
    first.dispose();
    await t.pump(const Duration(milliseconds: 350));
    await stopping;
    expect(handler.mediaItem.value?.title, '新章');
    await handler.pause();
    expect(second.isPaused, isTrue);
    second.dispose();
    await t.pump(const Duration(milliseconds: 350));
  });

  testWidgets('全库阅读速度快照在统计未改动时复用，统计写入合并采样', (t) async {
    final cache = ReaderPaceCache();
    final now = DateTime(2026);
    final first = cache.read(1, now);
    expect(cache.read(1, now.add(const Duration(hours: 1))), same(first));
    expect(cache.read(2, now.add(const Duration(seconds: 30))), same(first));
    expect(cache.read(2, now.add(const Duration(minutes: 2))), isNot(same(first)));
  });
  late Directory tempDir;

  setUpAll(() async {
    tempDir = Directory.systemTemp.createTempSync('ark_reader_ux_test');
    Hive.init(tempDir.path);
    // UI 写入的规则和偏好在测试时钟内完成，避免磁盘回调留在已结束的 FakeAsync 中。
    // 正文和页面缓存仍使用临时目录，覆盖离线读写与无痕模式。
    await Hive.openBox('session', bytes: Uint8List(0));
    await ChapterCache.open();
    // 在真实事件循环初始化共享的缓存队列，避免队列绑定到某一用例的 fakeAsync。
    await ChapterCache.get('startup', '0');
  });

  setUp(() async {
    await Hive.box('session').clear();
    await AppPrefs.write('r.tapHintShown', true);
  });

  tearDownAll(() async {
    await Hive.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  testWidgets('全书插图按卷展示缓存，普通返回保留位置，去原文返回卷内当前图的章节和序号', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 800);
    addTearDown(t.view.reset);
    const aid = 'gallery';
    const pictures = ['https://example.test/a', 'https://example.test/b'];
    const text = '格式化后的正文';
    final volumes = [
      for (var i = 1; i < 13; i++) CatVolume(title: '第 $i 卷', chapters: []),
      CatVolume(title: '第 13 卷', chapters: [CatChapter(cid: 'earlier', title: '插图')]),
      CatVolume(title: '第 14 卷', chapters: [
        CatChapter(cid: 'body', title: '正文'),
        CatChapter(cid: 'illus', title: '插图'),
        CatChapter(cid: 'locked', title: '插画'),
      ]),
    ];
    await t.runAsync(() async {
      await ChapterCache.put(aid, 'earlier', Content(text: '', images: ['https://example.test/old']));
      await ChapterCache.put(aid, 'body', Content(text: text, images: pictures));
    });
    final loads = <String>[];
    final saves = <GallerySource>[];
    await t.pumpWidget(ProviderScope(
      overrides: [
        imageStoreProvider.overrideWithValue(_StubImageStore()),
        chapterProvider((aid, 'body')).overrideWith((_) async => const Chapter(text: text, images: pictures, marks: [])),
        for (final cid in ['illus', 'locked'])
          chapterProvider((aid, cid)).overrideWith((_) async {
            loads.add(cid);
            return Chapter(text: '', images: cid == 'locked' ? [] : ['https://example.test/c'], marks: [], locked: cid == 'locked');
          }),
      ],
      child: MaterialApp(home: Builder(builder: (context) => Scaffold(body: TextButton(
        child: const material.Text('打开'),
        onPressed: () async {
          final source = await Navigator.of(context).push<GallerySource>(MaterialPageRoute(
            builder: (_) => ReaderGallery(aid: aid, volumes: volumes, currentCid: 'body'),
          ));
          if (source != null) saves.add(source);
        },
      )))),
    ));
    Future<void> open() async {
      await t.tap(find.text('打开'));
      await t.pumpAndSettle();
    }
    await open();
    expect(find.text('第 14 卷').hitTestable(), findsOneWidget);
    expect(find.text('第 1 卷').hitTestable(), findsNothing);
    expect(loads, isEmpty);
    final missing = find.text('本卷插图未缓存，点击加载');
    expect(missing, findsNWidgets(2));
    await t.tap(missing.first);
    await t.pumpAndSettle();
    expect(loads, ['illus']);
    await t.tap(missing);
    await t.pumpAndSettle();
    expect(find.text('章节受限'), findsOneWidget);
    final scroll = t.widget<ListView>(find.byType(ListView)).controller!;
    final position = scroll.offset;
    await t.tap(find.bySemanticsLabel('插图 1').last);
    await t.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(scroll.offset, position);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(saves, isEmpty);
    expect(find.text('打开'), findsOneWidget);

    await open();
    await t.tap(find.bySemanticsLabel('插图 1').last);
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await t.tap(find.text('去原文'));
    await t.pumpAndSettle();
    expect(saves, [(cid: 'body', imageIndex: 1, offset: text.length + 2)]);
    expect(find.text('打开'), findsOneWidget);
  });

  test('无痕阅读更新标记时复用已打开的正文，不再联网，不落盘', () async {
    await Hive.box('session').put('incognito', true);
    final client = _ChapterClient();
    final c = ProviderContainer(retry: (_, _) => null, overrides: [
      wenku8ClientProvider.overrideWithValue(client),
      wenku8UrlsProvider.overrideWithValue(Wenku8Urls('https://example.test', CharsetType.gbk)),
    ]);
    addTearDown(c.dispose);
    final provider = chapterProvider(('current-ink', '1'));
    final sub = c.listen(provider, (_, _) {});
    addTearDown(sub.close);
    final original = await c.read(provider.future);
    client.denied = true;
    await ReplaceRules.save([const ReplaceRule(pattern: '这是', replacement: '', kind: RuleKind.color, aid: 'current-ink')]);
    await c.pump();
    final updated = await c.read(provider.future);
    expect(updated.text, original.text);
    expect(updated.ink, isNotEmpty);
    expect(client.requests, ['1']);
    expect(ChapterCache.count('current-ink'), 0);
  });

  for (final cachedFirst in [true, false]) {
    test('403 与同章缓存先后到达都恢复正文（缓存先到 $cachedFirst）', () async {
      final client = _DeniedChapterClient();
      final c = ProviderContainer(retry: (_, _) => null, overrides: [
        wenku8ClientProvider.overrideWithValue(client),
        wenku8UrlsProvider.overrideWithValue(Wenku8Urls('https://example.test', CharsetType.gbk)),
      ]);
      addTearDown(c.dispose);
      final cid = cachedFirst ? '901' : '902';
      final provider = chapterProvider(('90', cid));
      final subscription = c.listen(provider, (_, _) {});
      addTearDown(subscription.close);
      final loading = c.read(provider.future);
      await Future.any([client.started.future, loading.then<void>((_) => fail('意外命中缓存'))]);
      final body = Content(text: '已经预取的正文', images: []);
      if (cachedFirst) await ChapterCache.put('90', cid, body);
      client.response.completeError(const Wenku8HttpException(403));
      if (!cachedFirst) {
        await expectLater(loading, throwsA(isA<Wenku8HttpException>()));
        await ChapterCache.put('90', 'other', body);
        await c.pump();
        expect(c.read(provider).hasError, isTrue);
        await ChapterCache.put('90', cid, body);
        await c.pump();
      }
      expect((await c.read(provider.future)).text, contains(body.text));
      expect(client.requests, 1);
    });
  }

  group('正文绕开 UiHant', () {
    final hant = Hant.parse('简\t簡\n体\t體\n阅\t閱\n读\t讀\n章\t章\n软\t軟\n件\t件\n', '');
    const style = TextStyle(fontSize: 18, height: 1.8, color: Colors.black);
    const bodyText = '　　这是简体阅读软件正文，不应被界面繁体误伤。';
    const chapter = Chapter(text: bodyText, images: [], marks: []);

    testWidgets('ScrollBody 正文与章节标题不经过 UiHant，界面按钮照常转换', (t) async {
      await t.pumpWidget(
        UiHant(
          hant: hant,
          child: MaterialApp(
            home: Scaffold(
              body: ScrollBody(
                chapter: chapter,
                title: '简体章节标题',
                spanOf: (a, b) => TextSpan(text: chapter.text.substring(a, b), style: style),
                style: style,
                margin: 16,
                startOffset: 0,
                onOffset: (_) {},
                onEnd: () {},
                onNext: () {},
                nextLabel: '继续阅读',
                wrap: (w) => w,
                onTapZone: () {},
                onMark: (_) {},
                hasSelection: () => false,
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();

      // 正文与章节标题保持简体（material.Text / material.Text.rich）
      expect(find.textContaining('简体阅读软件正文', findRichText: true), findsOneWidget);
      expect(find.textContaining('簡體閱讀軟體正文', findRichText: true), findsNothing);
      expect(find.text('简体章节标题'), findsOneWidget);
      // 按钮文字走 UiHant，正常转为繁体
      expect(find.text('继续閱讀'), findsOneWidget);
    });

    testWidgets('PagedBody 正文与章节标题不经过 UiHant', (t) async {
      await t.pumpWidget(
        UiHant(
          hant: hant,
          child: MaterialApp(
            home: Scaffold(
              body: PagedBody(
                chapter: chapter,
                title: '简体章节标题',
                spanOf: (a, b) => TextSpan(text: chapter.text.substring(a, b), style: style),
                style: style,
                margin: 16,
                curl: false,
                background: Colors.white,
                color: Colors.black,
                startOffset: 0,
                onOffset: (_) {},
                onEnd: () {},
                onPrev: null,
                onNext: null,
                wrap: (w) => w,
                onTapZone: () {},
                onMark: (_) {},
                hasSelection: () => false,
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();

      expect(find.textContaining('简体阅读软件正文', findRichText: true), findsOneWidget);
      expect(find.textContaining('簡體閱讀軟體正文', findRichText: true), findsNothing);
      expect(find.text('简体章节标题'), findsOneWidget);
    });
  });

  group('PageCurl 翻页动画 RepaintBoundary 缓存', () {
    testWidgets('翻页动画多帧内不重复重建 under/turning，状态通知变化时失效缓存', (t) async {
      final controller = PageCurlController();
      final status = ValueNotifier<String>('20:00');
      addTearDown(status.dispose);
      final animBuilds = <int, int>{};

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PageCurl(
              controller: controller,
              pageCount: 3,
              initialIndex: 0,
              background: Colors.white,
              cacheKey: 'v1',
              cacheInvalidator: status,
              pageBuilder: (_, i, live) {
                if (!live) animBuilds[i] = (animBuilds[i] ?? 0) + 1;
                return Center(child: material.Text('第 $i 页 · ${status.value}'));
              },
            ),
          ),
        ),
      );
      await t.pump();
      expect(animBuilds, isEmpty);

      // 触发仿真翻页动画并推进 4 帧：第 0/1 页各只构建 1 次
      controller.next();
      await t.pump();
      await t.pump(const Duration(milliseconds: 40));
      await t.pump(const Duration(milliseconds: 40));
      await t.pump(const Duration(milliseconds: 40));

      expect(animBuilds[0], 1);
      expect(animBuilds[1], 1);
      expect(find.byType(RepaintBoundary), findsWidgets);

      // 分钟变化触发失效后，下一动画帧重新构建缓存子树
      status.value = '20:01';
      await t.pump(const Duration(milliseconds: 40));
      expect(animBuilds[0], 2);
      expect(animBuilds[1], 2);

      await t.pumpAndSettle();
    });
  });

  group('ScrollWheelTurnFilter macOS 触控板惯性防连翻', () {
    test('单次 1.5 秒触控板惯性衰减流最多翻 1 页', () {
      final filter = ScrollWheelTurnFilter();
      var now = DateTime(2026, 1, 1, 12, 0, 0);
      final deltas = <double>[
        10, 22, 36, 32, 26, 21, 17, 13, 10, 8, 6, 5, 4, 3, 2.5, 2, 1.5, 1, 1, 0.8, 0.5, 0.5,
        0.5, 0.5, 0.4, 0.3, 0.3, 0.2, 0.2, 0.2, 0.1, 0.1,
      ];
      final turns = <int>[];
      for (final d in deltas) {
        final r = filter.feed(d, now, kind: PointerDeviceKind.trackpad);
        if (r != 0) turns.add(r);
        now = now.add(const Duration(milliseconds: 16));
      }
      expect(turns, [1]);

      // 停顿超过手势间隔后再次轻滑，可以翻下一页
      now = now.add(const Duration(milliseconds: 200));
      expect(filter.feed(18, now, kind: PointerDeviceKind.trackpad), 0);
      now = now.add(const Duration(milliseconds: 16));
      expect(filter.feed(18, now, kind: PointerDeviceKind.trackpad), 1);
    });

    test('方向反转、惯性尾声重新加速与离散鼠标滚轮正常响应，微小抖动被忽略', () {
      final filter = ScrollWheelTurnFilter();
      var now = DateTime(2026, 1, 1, 12, 0, 0);

      // 微小抖动不触发
      expect(filter.feed(3, now, kind: PointerDeviceKind.trackpad), 0);
      now = now.add(const Duration(milliseconds: 16));
      expect(filter.feed(4, now, kind: PointerDeviceKind.trackpad), 0);

      // 离散鼠标滚轮逐格翻页
      now = now.add(const Duration(milliseconds: 300));
      expect(filter.feed(40, now, kind: PointerDeviceKind.mouse), 1);
      now = now.add(const Duration(milliseconds: 300));
      expect(filter.feed(40, now, kind: PointerDeviceKind.mouse), 1);
      now = now.add(const Duration(milliseconds: 300));
      expect(filter.feed(-40, now, kind: PointerDeviceKind.mouse), -1);

      // 触控板惯性衰减到很低后用户再次猛滑：允许触发新翻页
      now = now.add(const Duration(milliseconds: 300));
      expect(filter.feed(35, now, kind: PointerDeviceKind.trackpad), 1);
      for (final d in [20.0, 12.0, 5.0, 2.0]) {
        now = now.add(const Duration(milliseconds: 60));
        expect(filter.feed(d, now, kind: PointerDeviceKind.trackpad), 0);
      }
      now = now.add(const Duration(milliseconds: 60));
      expect(filter.feed(32, now, kind: PointerDeviceKind.trackpad), 1);
    });
  });

  test('combineReaderColorMatrix 与三层叠加 ColorFilter 数值一致', () {
    expect(combineReaderColorMatrix(warm: 0, grayscale: false, invert: false), isNull);

    List<double> apply(List<double> m, List<double> rgba) => [
      for (var r = 0; r < 4; r++) m[r * 5] * rgba[0] + m[r * 5 + 1] * rgba[1] + m[r * 5 + 2] * rgba[2] + m[r * 5 + 3] * rgba[3] + m[r * 5 + 4],
    ];

    const warm = 0.4;
    final mWarm = [1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1 - 0.6 * warm, 0.0, 0.0, 0.0, 0.0, 0.0, 1 - 1.4 * warm, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0];
    const mGray = [0.2126, 0.7152, 0.0722, 0.0, 0.0, 0.2126, 0.7152, 0.0722, 0.0, 0.0, 0.2126, 0.7152, 0.0722, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0];
    const mInv = [-1.0, 0.0, 0.0, 0.0, 255.0, 0.0, -1.0, 0.0, 0.0, 255.0, 0.0, 0.0, -1.0, 0.0, 255.0, 0.0, 0.0, 0.0, 1.0, 0.0];

    final combined = combineReaderColorMatrix(warm: warm, grayscale: true, invert: true)!;
    const sample = [180.0, 120.0, 60.0, 255.0];
    final expected = apply(mInv, apply(mGray, apply(mWarm, sample)));
    final actual = apply(combined, sample);
    for (var i = 0; i < 4; i++) {
      expect(actual[i], closeTo(expected[i], 1e-6));
    }
  });

  group('ReaderPage 加载态返回、canPop 兜底与深浅主题同步', () {
    // 实际计时跨过一秒时，退出阅读页会异步写 Hive。界面测试用无痕模式，避免磁盘操作悬在已结束测试的 fakeAsync zone 中。
    setUp(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMessageHandler(
        'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
        (_) async => const StandardMessageCodec().encodeMessage([null]),
      );
      return Hive.box('session').put('incognito', true);
    });

    Future<void> openChapters(WidgetTester t, String aid, _ChapterClient client, {
      int count = 2, bool skip = false, bool wifi = false, bool private = true, bool book = false, int mode = 3, bool animate = false,
    }) async {
      const detail = Wenku8NovelDetail(
        title: '旅行', author: '作者', status: '连载中', lastUpdate: '', imgUrl: '', introduce: '', tags: [], heat: '', trending: '', isAnimated: false,
      );
      final novel = NovelPage(detail, [
        CatVolume(title: '第一卷', chapters: [for (var i = 1; i <= 5; i++) CatChapter(cid: '$i', title: '第$i章')]),
      ]);
      await t.runAsync(() => Hive.box('session').putAll({
        'incognito': private, 'r.mode': mode, 'r.pageAnim': animate, 'r.font': 0, 'r.prefetch': count, 'r.prefetchWifi': wifi, 'r.prefetchBook': book,
        if (skip) ...{'r.skipRead': true, 'read:$aid': ['2', '3']},
      }));
      final first = Chapter(text: '起点。' * 2400, images: const [], marks: const []);
      await t.pumpWidget(ProviderScope(
        retry: (_, _) => null,
        overrides: [
          chapterProvider((aid, '1')).overrideWith((_) async => first),
          readerNovelProvider(aid).overrideWith((_) async => novel),
          wenku8ClientProvider.overrideWithValue(client),
          wenku8UrlsProvider.overrideWithValue(Wenku8Urls('https://example.test', CharsetType.gbk)),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
          sessionProvider.overrideWith(_StubSession.new),
          nodeProvider.overrideWith(_StubNode.new),
        ],
        child: MaterialApp(home: ReaderPage(aid: aid, cid: '1')),
      ));
      await t.pumpAndSettle();
    }

    PagedBody paged(WidgetTester t) => t.widget<PagedBody>(find.byType(PagedBody));

    // Hive 在真实事件循环读写，完成回调则由测试帧推进。
    Future<void> pumpIoUntil(WidgetTester t, bool Function() ready) async {
      for (var i = 0; i < 200 && !ready(); i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await t.pump();
      }
      expect(ready(), isTrue);
    }

    Future<void> closeChapters(WidgetTester t, String aid) async {
      await t.pumpWidget(const SizedBox());
      var flushed = false;
      await t.runAsync(() async {
        unawaited(Future.wait([Hive.flush(), ChapterCache.putBatch(aid, {})]).then((_) => flushed = true));
      });
      await pumpIoUntil(t, () => flushed);
    }

    for (final mode in [1, 2, 3]) {
      testWidgets('Mac 翻页方式 $mode 的触控板横向手势只翻一屏，纵向手势仍可回翻', (t) async {
        final aid = 'trackpad-$mode';
        await openChapters(t, aid, _ChapterClient(), count: 0, mode: mode, animate: true);
        final nav = paged(t).nav!;
        final center = t.getCenter(find.byType(PagedBody));
        Future<void> pan(Offset delta) async {
          final gesture = await t.createGesture(kind: PointerDeviceKind.trackpad);
          await gesture.panZoomStart(center);
          for (var i = 1; i <= 4; i++) {
            await gesture.panZoomUpdate(center, pan: delta * i.toDouble(), timeStamp: Duration(milliseconds: i * 30));
            await t.pump(const Duration(milliseconds: 30));
          }
          await gesture.panZoomEnd(timeStamp: const Duration(milliseconds: 140));
          await t.pumpAndSettle();
        }
        await pan(const Offset(-66, 0));
        expect(nav.page.value.$1, 1);
        await pan(const Offset(0, 45));
        expect(nav.page.value.$1, 0);
        await closeChapters(t, aid);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
    }

    for (final entry in ['下一章按钮', '目录', '章末翻页']) {
      testWidgets('Mac 关闭全本缓存，停留三分钟后断网从$entry进入下一章不再加载', (t) async {
        final aid = 'stay-$entry';
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(1100, 760);
        addTearDown(t.view.reset);
        final client = _ChapterClient()..needsReaderTransport = true;
        await openChapters(t, aid, client, private: false, mode: 2, animate: true);
        await t.pump(const Duration(minutes: 3));
        await t.pumpAndSettle();
        expect(paged(t).nextChapter?.title, '第2章');
        await pumpIoUntil(t, () => ChapterCache.has(aid, '2'));
        client.denied = true;
        if (entry == '章末翻页') {
          final nav = paged(t).nav!;
          nav.toPage!(nav.page.value.$2 - 1);
          await t.pumpAndSettle();
          await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        } else {
          await t.tapAt(t.getCenter(find.byType(PagedBody)));
          await t.pumpAndSettle();
          if (entry == '目录') {
            await t.tap(find.byKey(const ValueKey('reader_sidebar_toggle')));
            await t.pumpAndSettle();
            await t.tap(find.descendant(of: find.byType(ReaderCataloguePanel), matching: find.text('第2章')));
          } else {
            await t.tap(find.text('下一章'));
          }
        }
        for (var i = 0; i < 35; i++) {
          await t.pump(const Duration(milliseconds: 16));
          expect(find.text('正在加载章节…'), findsNothing);
        }
        await t.pumpAndSettle();
        expect(paged(t).title, '第2章');
        expect(client.requests.where((id) => id == '2'), hasLength(1));
        await closeChapters(t, aid);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
    }

    testWidgets('预加载后两章时连续翻章，每次都能接到下一章且无痕不落盘', (t) async {
      final client = _ChapterClient();
      await openChapters(t, 'continuous', client);
      for (final i in [2, 3, 4, 5]) {
        expect(paged(t).nextChapter?.title, '第$i章');
        paged(t).onNext!();
        await t.pump();
        expect(paged(t).title, '第$i章');
        await t.pumpAndSettle();
      }
      expect(client.requests, ['2', '3', '4', '5']);
      expect(ChapterCache.count('continuous'), 0);
    });

    testWidgets('长章开头就准备好下一章排版，无需等到最后两页', (t) async {
      await openChapters(t, 'layout', _ChapterClient());
      final body = paged(t);
      expect(body.nav!.page.value.$2, greaterThan(2));
      final next = body.nextChapter!;
      expect(PaginateCache.peek(
        text: next.chapter.text, title: next.title, style: body.style, size: PagedBody.lastLayout!.$1,
        options: body.titleOptions, paragraphSpacing: body.paragraphSpacing, indent: body.indent, textAlign: body.textAlign,
      ), isNotNull);
    });

    testWidgets('自动跳过已读时预取真正要翻到的正文', (t) async {
      final client = _ChapterClient();
      await openChapters(t, 'skip', client, skip: true);
      expect(paged(t).nextChapter?.title, '第4章');
      expect(client.requests, ['4']);
    });

    testWidgets('预取短暂失败后，可在本章内重新准备下一章且不会无限重试', (t) async {
      final client = _ChapterClient()..failures = 1;
      await openChapters(t, 'retry', client);
      await t.pump(const Duration(seconds: 4));
      await t.pumpAndSettle();
      expect(paged(t).nextChapter?.title, '第2章');
      expect(client.requests, ['2', '2']);
    });

    testWidgets('断网时预取只重试一次，手动翻入后仍能正常请求', (t) async {
      final client = _ChapterClient()..failures = 2;
      await openChapters(t, 'offline', client);
      for (var i = 0; i < 3; i++) {
        await t.pump(const Duration(seconds: 5));
      }
      expect(client.requests, ['2', '2']);
      paged(t).onNext!();
      await pumpIoUntil(t, () => client.requests.length >= 3);
      await t.pumpAndSettle();
      expect(paged(t).title, '第2章');
      expect(client.requests.where((cid) => cid == '2'), hasLength(3));
    });

    testWidgets('普通模式预取后两章，第二章翻入时第三章已经准备好', (t) async {
      final client = _ChapterClient();
      await openChapters(t, 'regular', client, private: false);
      expect(client.requests, ['2', '3']);
      // 立即翻入第二章，此时第三章已下载，但尚未写完缓存。
      expect(paged(t).nextChapter?.title, '第2章');
      paged(t).onNext!();
      await t.pumpAndSettle();
      expect(paged(t).title, '第2章');
      final prepared = paged(t).nextChapter?.title;
      await pumpIoUntil(t, () => ChapterCache.count('regular') == 3);
      await closeChapters(t, 'regular');
      expect(prepared, '第3章');
      expect(client.requests, ['2', '3', '4']);
    });

    testWidgets('全本缓存先让下一章可读，再逐章补齐，关闭预加载或无痕时不启动', (t) async {
      final client = _ChapterClient()..pending = Completer<void>();
      await openChapters(t, 'book', client, private: false, book: true, count: 1);
      expect(client.requests, ['2']);
      client.pending!.complete();
      await pumpIoUntil(t, () => ChapterCache.count('book') == 4);
      expect(paged(t).nextChapter?.title, '第2章');
      expect(client.requests, ['2', '3', '4', '5']);
      await closeChapters(t, 'book');

      final disabled = _ChapterClient();
      await openChapters(t, 'no-window', disabled, private: false, book: true, count: 0);
      expect(disabled.requests, isEmpty);
      await closeChapters(t, 'no-window');

      final incognito = _ChapterClient();
      await openChapters(t, 'private-book', incognito, book: true);
      expect(incognito.requests, ['2']);
      expect(ChapterCache.count('private-book'), 0);
      await closeChapters(t, 'private-book');
    });

    testWidgets('章节下载途中翻入会接手同一份请求', (t) async {
      final client = _ChapterClient()..pending = Completer<void>();
      await openChapters(t, 'share', client, count: 1);
      expect(client.requests, ['2']);
      paged(t).onNext!();
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      client.pending!.complete();
      await t.pumpAndSettle();
      expect(paged(t).title, '第2章');
      expect(client.requests.where((cid) => cid == '2'), hasLength(1));
    });

    testWidgets('预加载遇到访问限制不重复请求，退出后取消尚未执行的重试', (t) async {
      final client = _ChapterClient()..denied = true;
      await openChapters(t, 'denied', client);
      await t.pump(const Duration(seconds: 5));
      expect(client.interactive, [false]);
      await t.pumpWidget(const SizedBox());
      final disconnected = _ChapterClient()..failures = 1;
      await openChapters(t, 'disposed', disconnected);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
      expect(disconnected.requests, ['2']);
    });

    testWidgets('关闭预加载或仅限 Wi-Fi 且使用移动网络时不请求未打开的章节', (t) async {
      final client = _ChapterClient();
      resetNetStateCache(check: () async => [ConnectivityResult.mobile]);
      addTearDown(resetNetStateCache);
      await openChapters(t, 'off', client, count: 0);
      expect(client.requests, isEmpty);
      await t.pumpWidget(const SizedBox());
      await openChapters(t, 'wifi', client, wifi: true, private: false, book: true);
      expect(client.requests, isEmpty);
      await closeChapters(t, 'wifi');
    });

    testWidgets('普通模式下一章明确拒绝访问时不反复请求，也不启动全本缓存', (t) async {
      final client = _ChapterClient()..denied = true;
      await openChapters(t, 'forbidden', client, count: 1, private: false, book: true);
      await t.pump(const Duration(minutes: 3));
      expect(client.requests, ['2']);
      expect(ChapterCache.count('forbidden'), 0);
      expect(paged(t).nextChapter, isNull);
      await closeChapters(t, 'forbidden');
    });

    testWidgets('阅读器外也能从帮助菜单打开阅读快捷键', (t) async {
      final router = GoRouter(routes: [GoRoute(path: '/', builder: (_, _) => const Scaffold(body: TextField()))]);
      addTearDown(router.dispose);
      await t.pumpWidget(ProviderScope(overrides: [routerProvider.overrideWithValue(router)], child: const NextApp()));
      await t.pumpAndSettle();
      final menus = t.widget<PlatformMenuBar>(find.byType(PlatformMenuBar)).menus;
      final help = menus.whereType<PlatformMenu>().singleWhere((menu) => menu.label == '帮助');
      help.menus.singleWhere((item) => item.label == '阅读快捷键').onSelected!();
      await t.pumpAndSettle();
      expect(find.text('快捷键'), findsOneWidget);
      expect(find.textContaining('Shift+空格'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    const repeated = 'Anna 见到了 Anna。';
    Future<void> openSelectionReader(WidgetTester t, String aid, {int mode = 2, String text = repeated, bool dual = false}) async {
      await t.runAsync(() async {
        await Hive.box('session').putAll({'r.mode': mode, 'r.font': 0, 'r.dual': dual, 'r.theme': 0, 'r.prefetch': 0});
        await ChapterCache.put(aid, '401', Content(text: text, images: []));
      });
      await t.pumpWidget(ProviderScope(
        overrides: [
          novelProvider(aid).overrideWith((_) => const Stream.empty()),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
          sessionProvider.overrideWith(_StubSession.new),
          nodeProvider.overrideWith(_StubNode.new),
        ],
        child: MaterialApp(home: ReaderPage(aid: aid, cid: '401')),
      ));
      await pumpIoUntil(t, () => find.textContaining(text, findRichText: true).evaluate().isNotEmpty);
      await t.pumpAndSettle();
    }

    final paragraph = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(repeated));
    Future<void> selectLastWord(WidgetTester t) async {
      final render = t.renderObject<RenderParagraph>(paragraph.first);
      final offset = render.text.toPlainText().lastIndexOf('Anna');
      final box = render.getBoxesForSelection(TextSelection(baseOffset: offset, extentOffset: offset + 4)).first.toRect();
      final cursor = render.localToGlobal(box.center);
      await t.tapAt(cursor, kind: PointerDeviceKind.mouse, buttons: 2);
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('reader_selection_mac')), findsOneWidget);
      expect(find.text('Anna'), findsOneWidget);
    }

    testWidgets('Mac 右键选择常用字色与高亮可以叠加，换色保留高亮，清除只影响本书这一项', (t) async {
      const aid = 'quick-color';
      await openSelectionReader(t, aid);
      Future<void> apply(String action) async {
        await selectLastWord(t);
        final revision = ReplaceRules.changes.value;
        await t.tap(find.byKey(ValueKey(action)), kind: PointerDeviceKind.mouse);
        await t.pump();
        expect(ReplaceRules.changes.value, isNot(revision));
        final container = ProviderScope.containerOf(t.element(find.byType(ReaderPage)));
        await pumpIoUntil(t, () => !container.read(chapterProvider((aid, '401'))).isLoading);
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('reader_selection_mac')), findsNothing);
      }

      await apply('reader_color_0');
      final first = ReplaceRules.all().single;
      expect((first.aid, first.kind, first.pattern), (aid, RuleKind.color, 'Anna'));
      await apply('reader_highlight_1');
      final highlight = ReplaceRules.all().singleWhere((r) => r.kind == RuleKind.highlight);
      await apply('reader_color_3');
      final changed = ReplaceRules.all().singleWhere((r) => r.kind == RuleKind.color);
      expect(changed.id, first.id);
      expect(changed.color, isNot(first.color));
      expect(ReplaceRules.all().length, 2);
      final marked = t.widget<RichText>(paragraph.first).text as TextSpan;
      final text = marked.toPlainText();
      for (final offset in [text.indexOf('Anna'), text.lastIndexOf('Anna')]) {
        final word = marked.getSpanForPosition(TextPosition(offset: offset + 1));
        expect(word?.style?.color, Color(changed.color), reason: marked.toStringDeep());
        expect(word?.style?.backgroundColor, Color(highlight.color).withValues(alpha: 0.11));
      }
      await apply('reader_color_clear');
      expect(ReplaceRules.all().single.id, highlight.id);
      await closeChapters(t, aid);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('Mac 双页直接右键取消全局人名变色仅影响本书，重新着色后也可从调色盘取消', (t) async {
      const aid = 'local-over-global';
      const line = '八奈见出门。八奈见回来。';
      const global = ReplaceRule(pattern: '八奈见', replacement: '', kind: RuleKind.color, color: 0xFF1E88E5, id: 'global');
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1207, 781);
      addTearDown(t.view.reset);
      await t.runAsync(() => ReplaceRules.save([global]));
      await openSelectionReader(t, aid, text: line, dual: true);
      final para = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(line)).first;
      Future<void> select({bool drag = false}) async {
        final render = t.renderObject<RenderParagraph>(para);
        final start = render.text.toPlainText().lastIndexOf('八奈见');
        final box = render.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: start + 3)).first.toRect();
        if (drag) {
          final g = await t.startGesture(render.localToGlobal(box.centerLeft + const Offset(1, 0)), kind: PointerDeviceKind.mouse);
          await g.moveTo(render.localToGlobal(box.centerRight - const Offset(1, 0)));
          await g.up();
          await t.pumpAndSettle();
        }
        await t.tapAt(render.localToGlobal(box.center), kind: PointerDeviceKind.mouse, buttons: 2);
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('reader_selection_mac')), findsOneWidget);
      }

      Future<void> apply(Finder action) async {
        final revision = ReplaceRules.changes.value;
        await t.tap(action, kind: PointerDeviceKind.mouse);
        await t.pump();
        expect(ReplaceRules.changes.value, isNot(revision));
        await t.pumpAndSettle();
      }

      void checkCleared() {
        expect(paged(t).chapter.ink, isEmpty);
        final span = t.widget<RichText>(para).text;
        final text = span.toPlainText();
        for (final i in [text.indexOf('八奈见'), text.lastIndexOf('八奈见')]) {
          expect(span.getSpanForPosition(TextPosition(offset: i + 1))?.style?.color, isNot(Color(global.color)));
        }
        final original = ReplaceRules.all().singleWhere((r) => r.aid.isEmpty);
        expect((original.id, original.enabled, original.color), (global.id, true, global.color));
        expect(Chapter.marked(line, const [], 'other').ink, hasLength(2));
      }

      expect(paged(t).chapter.ink, hasLength(2));
      await select();
      final clear = find.byKey(const ValueKey('reader_color_clear'));
      expect(t.widget<InkWell>(clear).onTap, isNotNull);
      await apply(clear);
      checkCleared();
      await select(drag: true);
      expect(t.widget<InkWell>(clear).onTap, isNull);
      await apply(find.byKey(const ValueKey('reader_color_0')));
      expect(paged(t).chapter.ink, hasLength(2));
      expect(paged(t).chapter.ink.first.rule.color, isNot(global.color));
      await select(drag: true);
      await t.tap(find.byKey(const ValueKey('reader_color_custom')));
      await t.pumpAndSettle();
      await apply(find.text('取消变色'));
      checkCleared();
      await closeChapters(t, aid);
      await openSelectionReader(t, aid, text: line, dual: true);
      checkCleared();
      await select();
      expect(find.text('全局变色 · 八奈见'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('reader_global_color')));
      await t.pumpAndSettle();
      expect(find.text('停用全局变色？'), findsOneWidget);
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      checkCleared();
      await closeChapters(t, aid);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('Mac 本书已取消后仍可切换全局变色，先确认所有匹配词，保留各书例外和高亮', (t) async {
      const aid = 'global-toggle';
      const global = ReplaceRule(pattern: 'Anna|Anne', replacement: '', kind: RuleKind.color, id: 'global');
      const local = ReplaceRule(pattern: 'Anna', replacement: '', kind: RuleKind.color, aid: aid, id: 'local', enabled: false);
      const note = ReplaceRule(pattern: 'Anna', replacement: '', kind: RuleKind.highlight, id: 'note');
      await t.runAsync(() => ReplaceRules.save([local, note, global]));
      await openSelectionReader(t, aid);
      Future<void> open() async {
        await selectLastWord(t);
        await t.tap(find.byKey(const ValueKey('reader_global_color')));
        await t.pumpAndSettle();
        expect(find.textContaining('所有书籍'), findsOneWidget);
        expect(find.textContaining(global.pattern), findsOneWidget);
      }
      Future<void> confirm(String action) async {
        final revision = ReplaceRules.changes.value;
        await t.tap(find.widgetWithText(FilledButton, action));
        await t.pump();
        expect(ReplaceRules.changes.value, isNot(revision));
        await t.pumpAndSettle();
        expect(paged(t).chapter.ink, isEmpty);
        expect(paged(t).chapter.marks, hasLength(2));
        expect(ReplaceRules.all().first.enabled, isFalse);
      }
      await open();
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(ReplaceRules.all().last.enabled, isTrue);
      await open();
      await confirm('停用');
      expect(Chapter.marked('Anna Anne', const [], 'other').ink, isEmpty);
      await open();
      await confirm('启用');
      expect(Chapter.marked('Anna Anne', const [], 'other').ink, hasLength(2));
      await closeChapters(t, aid);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('Mac 取消高亮编辑不留下规则，关闭再启用高亮保留备注', (t) async {
      const aid = 'note-mark';
      await openSelectionReader(t, aid);
      Future<void> custom() async {
        await selectLastWord(t);
        await t.tap(find.byKey(const ValueKey('reader_highlight_custom')));
        await t.pumpAndSettle();
        expect(find.text('高亮与备注'), findsOneWidget);
        await t.enterText(find.byType(TextFormField), '旅行同伴');
      }

      await custom();
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(ReplaceRules.all(), isEmpty);
      await custom();
      await t.tap(find.text('保存'));
      await pumpIoUntil(t, () => RuleNotes.keysView(aid).isNotEmpty);
      await t.pumpAndSettle();
      final id = ReplaceRules.all().single.id;
      for (final enabled in [false, true]) {
        await selectLastWord(t);
        final revision = ReplaceRules.changes.value;
        await t.tap(find.byKey(ValueKey(enabled ? 'reader_highlight_3' : 'reader_highlight_clear')));
        await t.pump();
        expect(ReplaceRules.changes.value, isNot(revision));
        await t.pumpAndSettle();
        final mark = ReplaceRules.all().single;
        expect((mark.id, mark.enabled), (id, enabled));
        expect(RuleNotes.get(aid, id), '旅行同伴');
      }
      await closeChapters(t, aid);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    for (final mode in [2, 0]) {
      testWidgets('Mac 划线摘录命中重复词的第二处，重复操作不新增（模式 $mode）', (t) async {
        final aid = 'excerpt-$mode';
        await openSelectionReader(t, aid, mode: mode);
        await selectLastWord(t);
        await t.tap(find.text('划线摘录'), kind: PointerDeviceKind.mouse);
        await pumpIoUntil(t, () => HighlightStore.forChapter(aid, '401').isNotEmpty);
        await t.pumpAndSettle();
        final entry = HighlightStore.forChapter(aid, '401').single;
        final text = t.widget<RichText>(paragraph.first).text.toPlainText();
        expect(entry.start, text.lastIndexOf('Anna'));
        expect(entry.end, entry.start + 4);
        expect(entry.quote, 'Anna');
        expect(ReplaceRules.all(), isEmpty);
        await selectLastWord(t);
        await t.tap(find.text('编辑摘录'), kind: PointerDeviceKind.mouse);
        await t.pumpAndSettle();
        expect(HighlightStore.forChapter(aid, '401').single.id, entry.id);
        expect(find.byType(AlertDialog), findsOneWidget);
        await t.tap(find.text('取消'));
        await t.pumpAndSettle();
        await closeChapters(t, aid);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
    }

    for (final platform in [TargetPlatform.android, TargetPlatform.macOS]) {
      testWidgets('选字后先关闭选区，再退出阅读器（$platform）', (t) async {
        await t.runAsync(() => Hive.box('session').putAll({'r.mode': 1, 'r.font': 0, 'r.dual': false}));
        final router = GoRouter(
          initialLocation: Routes.bookshelf,
          routes: [
            GoRoute(path: Routes.bookshelf, builder: (_, _) => const Scaffold(body: material.Text('书架首页'))),
            GoRoute(path: '/reader', builder: (_, _) => const ReaderPage(aid: '1', cid: '401')),
          ],
        );
        addTearDown(router.dispose);
        await t.pumpWidget(ProviderScope(
          overrides: [
            chapterProvider(('1', '401')).overrideWith((_) async => const Chapter(text: '旅行日记', images: [], marks: [])),
            novelProvider('1').overrideWith((_) => const Stream.empty()),
            imageStoreProvider.overrideWithValue(_StubImageStore()),
            sessionProvider.overrideWith(_StubSession.new),
            nodeProvider.overrideWith(_StubNode.new),
          ],
          child: MaterialApp.router(routerConfig: router),
        ));
        await t.pumpAndSettle();
        unawaited(router.push<void>('/reader'));
        await t.pumpAndSettle();
        final word = find.text('旅行日记', findRichText: true).first;
        final point = t.getTopLeft(word) + const Offset(10, 10);
        if (platform == TargetPlatform.macOS) {
          await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await t.sendKeyEvent(LogicalKeyboardKey.slash);
          await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await t.pumpAndSettle();
          expect(find.text('快捷键'), findsOneWidget);
          await t.tap(find.text('关闭'));
          await t.pumpAndSettle();
          await t.tapAt(point, kind: PointerDeviceKind.mouse, buttons: 2);
        } else {
          await t.longPressAt(point);
        }
        await t.pumpAndSettle();
        expect(find.text('复制'), findsOneWidget);
        Future<void> back() async {
          if (platform == TargetPlatform.macOS) {
            await t.sendKeyEvent(LogicalKeyboardKey.escape);
          } else {
            await t.binding.handlePopRoute();
          }
          await t.pumpAndSettle();
        }
        await back();
        expect(find.text('复制'), findsNothing);
        expect(find.byType(ReaderPage), findsOneWidget);
        expect(t.widget<PagedBody>(find.byType(PagedBody)).hasSelection(), isFalse);
        await back();
        expect(find.text('书架首页'), findsOneWidget);
      }, variant: TargetPlatformVariant.only(platform));
    }

    testWidgets('纯插图章内去原文后，⌘[ 回到同章原图页，不跳到上一章', (t) async {
      const aid = 'gallery-illus';
      final afterword = Chapter(text: List.generate(80, (i) => '后记第$i段。').join('\n'), images: const [], marks: const []);
      final illus = Chapter(text: '', images: [for (var i = 0; i < 12; i++) 'https://example.test/$i'], marks: const []);
      await t.runAsync(() async {
        await Hive.box('session').putAll({'r.mode': 1, 'r.dual': false, 'r.font': 0});
        await Volumes.saveCatalogue(aid, [
          CatVolume(title: '第十四卷', chapters: [CatChapter(cid: 'after', title: '后记'), CatChapter(cid: 'illus', title: '插图')]),
        ]);
        await ChapterCache.put(aid, 'illus', Content(text: illus.text, images: illus.images));
      });
      await t.pumpWidget(ProviderScope(
        overrides: [
          chapterProvider((aid, 'after')).overrideWith((_) async => afterword),
          chapterProvider((aid, 'illus')).overrideWith((_) async => illus),
          novelProvider(aid).overrideWith((_) => const Stream.empty()),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
          sessionProvider.overrideWith(_StubSession.new),
          nodeProvider.overrideWith(_StubNode.new),
        ],
        child: const MaterialApp(home: ReaderPage(aid: aid, cid: 'illus')),
      ));
      await t.pumpAndSettle();
      PagedBody body() => t.widget<PagedBody>(find.byType(PagedBody));
      expect(body().chapter, same(illus));
      final originalPage = body().nav!.page.value;
      await t.tapAt(t.getCenter(find.byType(PagedBody)));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('reader_mac_more')));
      await t.pumpAndSettle();
      await t.tap(find.text('全书插图'));
      await t.pumpAndSettle();
      await t.tap(find.bySemanticsLabel('插图 10'));
      await t.pumpAndSettle();
      await t.tap(find.text('去原文'));
      await t.pumpAndSettle();
      expect(body().chapter, same(illus));
      expect(body().nav!.page.value.$1, 9);
      await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
      await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await t.pumpAndSettle();
      expect(body().chapter, same(illus));
      expect(body().nav!.page.value, originalPage);
    });

    testWidgets('阅读器看旧卷插图普通返回不保存进度，去原文后可用快捷键回到原页', (t) async {
      const aid = 'gallery-reader';
      const old = Chapter(text: '旧章', images: ['https://example.test/first', 'https://example.test/second'], marks: []);
      final current = Chapter(text: List.generate(600, (i) => '旅行日记第$i段。').join('\n'), images: const [], marks: const []);
      await t.runAsync(() async {
        await Hive.box('session').putAll({'progress:$aid': ['current', 1500, 123], 'r.mode': 1, 'r.dual': false, 'r.font': 0});
        await Volumes.saveCatalogue(aid, [
          CatVolume(title: '旧卷', chapters: [CatChapter(cid: 'old', title: '插图')]),
          CatVolume(title: '当前卷', chapters: [CatChapter(cid: 'current', title: '正文')]),
        ]);
        await ChapterCache.put(aid, 'old', Content(text: old.text, images: old.images));
      });
      await t.pumpWidget(ProviderScope(
        overrides: [
          chapterProvider((aid, 'current')).overrideWith((_) async => current),
          chapterProvider((aid, 'old')).overrideWith((_) async => old),
          novelProvider(aid).overrideWith((_) => const Stream.empty()),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
          sessionProvider.overrideWith(_StubSession.new),
          nodeProvider.overrideWith(_StubNode.new),
        ],
        child: const MaterialApp(home: ReaderPage(aid: aid, cid: 'current')),
      ));
      await t.pumpAndSettle();
      PagedBody body() => t.widget<PagedBody>(find.byType(PagedBody));
      final originalPage = body().nav!.page.value;
      expect(originalPage.$1, greaterThan(0));
      await t.tapAt(t.getCenter(find.byType(PagedBody)));
      await t.pumpAndSettle();
      await t.runAsync(() => Hive.box('session').put('incognito', false));
      final originalTime = ReadingProgress.lastRead(aid);
      final originalOffset = ReadingProgress.of(aid)!.offset;
      Future<void> view() async {
        await t.tap(find.byKey(const ValueKey('reader_mac_more')));
        await t.pumpAndSettle();
        await t.tap(find.text('全书插图'));
        await t.pumpAndSettle();
        await t.tap(find.bySemanticsLabel('插图 2'));
        await t.pumpAndSettle();
      }
      await view();
      await t.tap(find.byTooltip('关闭'));
      await t.pumpAndSettle();
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(body().nav!.page.value, originalPage);
      expect(ReadingProgress.lastRead(aid), originalTime);
      expect(ReadingProgress.of(aid)!.offset, originalOffset);
      await t.runAsync(() => Hive.box('session').put('incognito', true));
      await view();
      await t.tap(find.text('去原文'));
      await t.pumpAndSettle();
      expect(body().chapter, same(old));
      expect(body().nav!.page.value.$1, 2);
      expect(body().startOffset, old.text.length + 2);
      await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
      await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await t.pumpAndSettle();
      expect(body().chapter, same(current));
      expect(body().nav!.page.value, originalPage);
    });

    testWidgets('手机底栏切换夜间，设置首行调字号后原句仍在当前页', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(360, 800);
      addTearDown(t.view.reset);
      final box = Hive.box('session');
      await t.runAsync(() => box.putAll({'r.mode': 1, 'r.dual': false, 'r.font': 0, 'r.theme': 0, 'r.fontSize': 31.0}));
      final chapter = Chapter(text: List.generate(80, (i) => '第$i段的旅行日记。').join('\n'), images: const [], marks: const []);
      await t.pumpWidget(ProviderScope(
        overrides: [
          chapterProvider(('1', '401')).overrideWith((_) async => chapter),
          novelProvider('1').overrideWith((_) => const Stream.empty()),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
          sessionProvider.overrideWith(_StubSession.new),
          nodeProvider.overrideWith(_StubNode.new),
        ],
        child: const MaterialApp(home: ReaderPage(aid: '1', cid: '401')),
      ));
      await t.pumpAndSettle();
      final body = find.byType(PagedBody);
      final nav = t.widget<PagedBody>(body).nav!;
      nav.toPage!(4);
      await t.pumpAndSettle();
      final anchor = nav.previewOffset!(nav.page.value.$1.toDouble())!;
      await t.tapAt(t.getCenter(body));
      await t.pumpAndSettle();
      Future<void> press(String label) async {
        await t.runAsync(() async {
          await t.tap(find.text(label).hitTestable());
          await box.flush();
        });
        await t.pumpAndSettle();
      }

      await press('夜间');
      expect(box.get('r.theme'), 2);
      expect(t.widget<PagedBody>(body).imageTint, Colors.black.withValues(alpha: 0.2));
      await press('日间');
      expect(box.get('r.theme'), 0);
      expect(t.widget<PagedBody>(body).imageTint, isNull);
      await press('设置');
      expect(find.text('仅深色主题生效'), findsOneWidget);
      expect(find.byIcon(Icons.check), findsOneWidget);
      await press('A＋');
      expect(box.get('r.fontSize'), 32.0);
      expect(t.widget<TextButton>(find.widgetWithText(TextButton, 'A＋')).onPressed, isNull);
      final page = nav.page.value.$1;
      expect(nav.previewOffset!(page.toDouble()), lessThanOrEqualTo(anchor));
      expect(nav.previewOffset!(page + 1.0), greaterThan(anchor));
      await press('排版');
      expect(t.widget<material.Text>(find.text('霞鹜文楷')).style?.fontFamily, 'LXGWWenKai');
      expect(t.widget<material.Text>(find.text('思源宋体')).style?.fontFamily, 'NotoSerifSCBundled');
      expect(t.widget<material.Text>(find.text('自选字体')).style?.fontFamily, isNull);
      await press('翻页');
      await press('A−');
      expect(box.get('r.fontSize'), 31.0);
    });

    for (final platform in [TargetPlatform.windows, TargetPlatform.macOS]) {
      testWidgets('Mac 菜单改成悬浮胶囊，设置都在右上角，统计弹窗可打开；Windows 仍是上下栏（$platform）', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(1100, 760);
        addTearDown(t.view.reset);
        await t.runAsync(() => Hive.box('session').putAll({'r.mode': 1, 'r.dual': false, 'r.font': 0, 'r.wideSidebar': false}));
        final chapter = Chapter(text: List.generate(80, (i) => '第$i段的旅行日记。').join('\n'), images: const [], marks: const []);
        await t.pumpWidget(ProviderScope(
          overrides: [
            chapterProvider(('1', '402')).overrideWith((_) async => chapter),
            novelProvider('1').overrideWith((_) => const Stream.empty()),
            imageStoreProvider.overrideWithValue(_StubImageStore()),
            sessionProvider.overrideWith(_StubSession.new),
            nodeProvider.overrideWith(_StubNode.new),
          ],
          child: const MaterialApp(home: ReaderPage(aid: '1', cid: '402')),
        ));
        await t.pumpAndSettle();
        await t.tapAt(t.getCenter(find.byType(PagedBody)));
        await t.pumpAndSettle();
        final mac = platform == TargetPlatform.macOS;
        expect(find.byKey(const ValueKey('reader_mac_top')), mac ? findsOneWidget : findsNothing);
        expect(find.byKey(const ValueKey('reader_mac_bottom')), mac ? findsOneWidget : findsNothing);
        expect(find.byKey(const ValueKey('reader_top_bar')), mac ? findsNothing : findsOneWidget);
        expect(find.byKey(const ValueKey('reader_bottom_bar')), mac ? findsNothing : findsOneWidget);
        if (!mac) return;

        // 进度框居中、不占满整行，下面一行是本章页码和全书进度
        final progress = t.getRect(find.byKey(const ValueKey('reader_mac_progress')));
        expect(progress.width, lessThan(1100 - 40));
        expect((progress.center.dx - 550).abs(), lessThan(1));
        expect(find.text('上一章'), findsOneWidget);
        expect(find.text('读完了'), findsOneWidget); // 测试里没有目录，没有下一章
        expect(find.textContaining('全书 '), findsOneWidget);
        // 右上角：朗读、统计、夜间、排版、更多
        for (final key in ['reader_mac_tts', 'reader_mac_stats', 'reader_mac_settings', 'reader_mac_more']) {
          expect(t.getRect(find.byKey(ValueKey(key))).top, lessThan(60), reason: key);
          expect(t.getRect(find.byKey(ValueKey(key))).left, greaterThan(550), reason: key);
        }
        await t.tap(find.byKey(const ValueKey('reader_mac_more')));
        await t.pumpAndSettle();
        for (final label in ['添加书签', '书内搜索', '全书插图', '人物词典', '自动阅读', '更多设置']) {
          expect(find.text(label), findsOneWidget, reason: label);
        }
        await t.tap(find.byKey(const ValueKey('reader_mac_more')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('reader_mac_stats')));
        await t.pumpAndSettle();
        expect(find.byType(ReaderStatsDialog), findsOneWidget);
        for (final label in ['已读章节', '累计时长', '阅读天数', '单日阅读最久', '笔记数量', '每日阅读']) {
          expect(find.text(label), findsOneWidget, reason: label);
        }
        await t.tap(find.byTooltip('关闭'));
        await t.pumpAndSettle();
        expect(find.byType(ReaderStatsDialog), findsNothing);
      }, variant: TargetPlatformVariant.only(platform));
    }

    testWidgets('手机菜单改成悬浮圆角块：顶部返回和书名、加书签、搜索和更多，朗读按钮浮在底部卡片上，底部卡片里是进度和目录书签夜间设置', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(400, 860);
      t.view.padding = const FakeViewPadding(top: 32, bottom: 24);
      addTearDown(t.view.reset);
      await t.runAsync(() => Hive.box('session').putAll({'r.mode': 1, 'r.dual': false, 'r.font': 0, 'r.wideSidebar': false}));
      final chapter = Chapter(text: List.generate(80, (i) => '第$i段的旅行日记。').join('\n'), images: const [], marks: const []);
      await t.pumpWidget(ProviderScope(
        overrides: [
          chapterProvider(('1', '407')).overrideWith((_) async => chapter),
          novelProvider('1').overrideWith((_) => const Stream.empty()),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
          sessionProvider.overrideWith(_StubSession.new),
          nodeProvider.overrideWith(_StubNode.new),
        ],
        child: const MaterialApp(home: ReaderPage(aid: '1', cid: '407')),
      ));
      await t.pumpAndSettle();
      await t.tapAt(const Offset(200, 430));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('reader_top_bar')), findsNothing);
      expect(find.byKey(const ValueKey('reader_bottom_bar')), findsNothing);
      // 顶部：返回和标题在左，加书签、搜索和更多在右，都在状态栏下面
      final titlePill = t.getRect(find.byKey(const ValueKey('reader_mac_title')));
      expect(titlePill.top, greaterThanOrEqualTo(32));
      expect(titlePill.left, lessThan(20));
      final more = t.getRect(find.byKey(const ValueKey('reader_mac_more')));
      expect(more.right, greaterThan(360));
      expect(more.width, greaterThanOrEqualTo(44), reason: '手机按钮至少 44，手指好点');
      expect(find.byKey(const ValueKey('reader_mac_stats')), findsNothing, reason: '统计收进更多');
      expect(find.byKey(const ValueKey('reader_mac_settings')), findsNothing, reason: '设置在底部');
      for (final key in ['reader_phone_bookmark', 'reader_phone_search']) {
        final rect = t.getRect(find.byKey(ValueKey(key)));
        expect(rect.top, lessThan(titlePill.bottom), reason: key);
        expect(rect.left, greaterThan(200), reason: key);
      }
      // 底部卡片：留出手势条，里面是进度和四个常用按钮
      final card = t.getRect(find.byKey(const ValueKey('reader_mac_progress')));
      expect(card.bottom, lessThanOrEqualTo(860 - 24));
      expect(card.width, lessThan(400));
      for (final label in ['目录', '书签', '夜间', '设置']) {
        expect(t.getRect(find.text(label)).top, greaterThan(card.top), reason: label);
      }
      // 朗读：浮在底部卡片右上方的圆形按钮
      final tts = t.getRect(find.byKey(const ValueKey('reader_mac_tts')));
      expect(tts.bottom, lessThanOrEqualTo(card.top));
      expect(tts.right, greaterThan(card.right - 60));
      // 顶部的书签按钮加当前页书签，再点取消
      await t.runAsync(() async {
        await t.tap(find.byKey(const ValueKey('reader_phone_bookmark')));
        await Hive.box('session').flush();
      });
      await t.pumpAndSettle();
      expect(Bookmarks.all('1'), hasLength(1));
      expect(find.byIcon(Icons.bookmark), findsOneWidget);
      // 更多：插图、人物、自动阅读、阅读统计；搜索已经放到顶部
      await t.tap(find.byKey(const ValueKey('reader_mac_more')));
      await t.pumpAndSettle();
      for (final label in ['全书插图', '人物词典', '自动阅读', '阅读统计', '更多设置']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      expect(find.text('书内搜索'), findsNothing);
      expect(find.text('快捷键'), findsNothing);
      await t.tap(find.text('阅读统计'));
      await t.pumpAndSettle();
      expect(find.byType(ReaderStatsDialog), findsOneWidget);
      await t.tap(find.byTooltip('关闭'));
      await t.pumpAndSettle();
      // 目录弹窗：图标切换和书本卡片，没有文字标签页
      await t.tap(find.text('目录'));
      await t.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(t.widget<ReaderCataloguePanel>(find.byType(ReaderCataloguePanel)).floatingHeader, isNotNull);
      expect(find.byType(TabBar), findsNothing);
      expect(find.byTooltip('收起侧栏'), findsNothing, reason: '弹窗下拉关闭，不放关闭按钮');
      await t.tap(find.byKey(const ValueKey('reader_sidebar_tab_1')));
      await t.pumpAndSettle();
      expect(find.text('第0段的旅行日记。'), findsWidgets, reason: '书签页列出刚加的书签');
      Navigator.of(t.element(find.byType(ReaderCataloguePanel))).pop();
      await t.pumpAndSettle();
      // 底部「书签」直接打开书签页
      await t.tap(find.text('书签'));
      await t.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(t.widget<ReaderCataloguePanel>(find.byType(ReaderCataloguePanel)).initialTab, 1);
      expect(find.textContaining('第0段的旅行日记'), findsWidgets);
    });

    Future<List<bool>> pumpMacReader(WidgetTester t, {String cid = '403'}) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1100, 760);
      addTearDown(t.view.reset);
      await t.runAsync(() => Hive.box('session').putAll({'r.mode': 1, 'r.dual': false, 'r.font': 0, 'r.theme': 0}));
      final lights = <bool>[];
      const channel = MethodChannel('ark/reader_window');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'trafficLights') lights.add(call.arguments['visible'] as bool);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final chapter = Chapter(text: List.generate(80, (i) => '第$i段的旅行日记。').join('\n'), images: const [], marks: const []);
      await t.pumpWidget(ProviderScope(
        overrides: [
          chapterProvider(('1', cid)).overrideWith((_) async => chapter),
          novelProvider('1').overrideWith((_) => const Stream.empty()),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
          sessionProvider.overrideWith(_StubSession.new),
          nodeProvider.overrideWith(_StubNode.new),
        ],
        child: MaterialApp(home: ReaderPage(aid: '1', cid: cid)),
      ));
      await t.pumpAndSettle();
      return lights;
    }

    testWidgets('Mac 阅读时收起红绿灯，鼠标移到上下边缘唤出菜单，移开后自动收起', (t) async {
      final lights = await pumpMacReader(t);
      expect(lights.last, isFalse, reason: '进阅读页先收起红绿灯');
      final top = find.byKey(const ValueKey('reader_mac_title'));
      expect(top, findsNothing);
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: const Offset(550, 380));
      await t.pump();
      expect(top, findsNothing, reason: '鼠标在正文中间不唤出菜单');
      for (final edge in [const Offset(550, 8), const Offset(300, 752)]) {
        await mouse.moveTo(edge);
        await t.pumpAndSettle();
        expect(top, findsOneWidget, reason: '$edge');
        expect(find.byKey(const ValueKey('reader_mac_progress')), findsOneWidget);
        expect(lights.last, isTrue, reason: '菜单出来时红绿灯也出来');
        // 停在菜单上不收起
        await mouse.moveTo(t.getCenter(find.byKey(const ValueKey('reader_mac_settings'))));
        await t.pump(const Duration(seconds: 2));
        await t.pumpAndSettle();
        expect(top, findsOneWidget);
        await mouse.moveTo(const Offset(550, 380));
        await t.pump(const Duration(seconds: 1));
        await t.pumpAndSettle();
        expect(top, findsNothing, reason: '移回正文后自动收起');
        expect(lights.last, isFalse);
      }
      // 点出来的菜单不会因为鼠标移开就收起
      await t.tapAt(const Offset(550, 380));
      await t.pumpAndSettle();
      expect(top, findsOneWidget);
      await mouse.moveTo(const Offset(560, 400));
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(top, findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('Mac 排版设置从右上角弹出悬浮面板，背景用大卡片选，右下角能拖大', (t) async {
      await pumpMacReader(t, cid: '404');
      await t.tapAt(const Offset(550, 380));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('reader_mac_settings')));
      await t.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      final cards = find.byKey(const ValueKey('reader_theme_card_2'));
      expect(cards, findsOneWidget);
      final panel = t.getRect(find.ancestor(of: cards, matching: find.byType(AnimatedContainer)).last);
      expect(panel.right, closeTo(1100 - 12, 1), reason: '贴着右上角');
      expect(panel.top, closeTo(56, 1));
      for (final tab in ['显示', '排版', '翻页']) {
        expect(find.text(tab), findsOneWidget);
      }
      await t.runAsync(() async {
        await t.tap(cards);
        await Hive.box('session').flush();
      });
      await t.pumpAndSettle();
      expect(Hive.box('session').get('r.theme'), 2);
      await t.drag(find.byKey(const ValueKey('reader_settings_resize')), const Offset(0, 60));
      await t.pumpAndSettle();
      final bigger = t.getRect(find.ancestor(of: cards, matching: find.byType(AnimatedContainer)).last);
      expect(bigger.height, greaterThan(panel.height + 30));
      expect(bigger.width, panel.width);
      // 点面板外面关闭
      await t.tapAt(const Offset(100, 400));
      await t.pumpAndSettle();
      expect(cards, findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('Mac 右上角切夜间再切回日间，回到原来选的背景（跟随应用也不丢）', (t) async {
      await pumpMacReader(t, cid: '406');
      final box = Hive.box('session');
      for (final day in [3, 1]) {
        if (find.byKey(const ValueKey('reader_mac_title')).evaluate().isEmpty) {
          await t.tapAt(const Offset(550, 380));
          await t.pumpAndSettle();
        }
        // 在排版面板里选一个日间背景
        await t.tap(find.byKey(const ValueKey('reader_mac_settings')));
        await t.pumpAndSettle();
        await t.runAsync(() async {
          await t.tap(find.byKey(ValueKey('reader_theme_card_$day')));
          await box.flush();
        });
        await t.pumpAndSettle();
        await t.tapAt(const Offset(100, 400)); // 关掉面板
        await t.pumpAndSettle();
        expect(box.get('r.theme'), day);
        for (final expected in [2, day]) {
          await t.runAsync(() async {
            await t.tap(find.byTooltip(expected == 2 ? '夜间模式' : '日间模式'));
            await box.flush();
          });
          await t.pumpAndSettle();
          expect(box.get('r.theme'), expected, reason: '从 $day 切换');
        }
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('Mac 目录侧栏浮在左边，图标切换分页，点外面收起', (t) async {
      final lights = await pumpMacReader(t, cid: '405');
      final body = t.getRect(find.byType(PagedBody));
      await t.tapAt(const Offset(550, 380));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('reader_sidebar_toggle')));
      await t.pumpAndSettle();
      final sidebar = find.byKey(const ValueKey('reader_floating_sidebar'));
      expect(sidebar, findsOneWidget);
      expect(find.byKey(const ValueKey('reader_mac_title')), findsNothing, reason: '打开侧栏时收起菜单');
      expect(lights.last, isTrue, reason: '侧栏打开时显示红绿灯');
      final rect = t.getRect(sidebar);
      expect(rect.left, 10);
      expect(rect.top, 40);
      expect(t.getRect(find.byType(PagedBody)), body, reason: '不挤压正文');
      expect(t.widget<ReaderCataloguePanel>(find.byType(ReaderCataloguePanel)).floatingHeader, isNotNull);
      expect(find.byType(TabBar), findsNothing);
      await t.tap(find.byKey(const ValueKey('reader_sidebar_tab_1')));
      await t.pumpAndSettle();
      expect(find.text('还没有书签'), findsOneWidget);
      await t.tapAt(const Offset(900, 400));
      await t.pumpAndSettle();
      expect(sidebar, findsNothing);
      expect(lights.last, isFalse);
      // Esc 也能收起
      await t.tapAt(const Offset(550, 380));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('reader_sidebar_toggle')));
      await t.pumpAndSettle();
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(sidebar, findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('两次主动跳页后可以逐次后退和前进，普通翻页不占历史', (t) async {
      await t.runAsync(() => Hive.box('session').putAll({'r.mode': 1, 'r.dual': false, 'r.font': 0}));
      final chapter = Chapter(text: List.generate(600, (i) => '旅行日记第$i段。').join('\n'), images: const [], marks: const []);
      await t.pumpWidget(ProviderScope(
        overrides: [
          chapterProvider(('1', '401')).overrideWith((_) async => chapter),
          novelProvider('1').overrideWith((_) => const Stream.empty()),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
          sessionProvider.overrideWith(_StubSession.new),
          nodeProvider.overrideWith(_StubNode.new),
        ],
        child: const MaterialApp(home: ReaderPage(aid: '1', cid: '401')),
      ));
      await t.pumpAndSettle();
      await t.tapAt(t.getCenter(find.byType(PagedBody)));
      await t.pumpAndSettle();
      int current() => t.widget<PagedBody>(find.byType(PagedBody)).nav!.page.value.$1;
      for (final page in [2, 4]) {
        final slider = t.widget<Slider>(find.byType(Slider));
        slider.onChanged!(page.toDouble());
        slider.onChangeEnd!(page.toDouble());
        await t.pumpAndSettle();
        expect(current(), page);
      }
      await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      for (final (key, page) in [(LogicalKeyboardKey.arrowLeft, 2), (LogicalKeyboardKey.arrowLeft, 0), (LogicalKeyboardKey.arrowRight, 2)]) {
        await t.sendKeyEvent(key);
        await t.pumpAndSettle();
        expect(current(), page);
      }
      await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await t.pumpAndSettle();
      expect(current(), 3);
      await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await t.pumpAndSettle();
      expect(current(), 0);
    });

    testWidgets('无返回栈冷启动在加载态可点返回直达书架，不抛 GoError，且可轻触唤出顶栏', (t) async {
      final pending = Completer<Chapter>();
      final router = GoRouter(
        initialLocation: '/reader/1/100',
        routes: [
          GoRoute(path: Routes.bookshelf, builder: (_, _) => const Scaffold(body: Center(child: material.Text('BOOKSHELF_HOME')))),
          GoRoute(path: '/reader/:aid/:cid', builder: (_, s) => ReaderPage(aid: s.pathParameters['aid']!, cid: s.pathParameters['cid']!)),
        ],
      );
      addTearDown(router.dispose);

      await t.pumpWidget(
        ProviderScope(
          overrides: [
            chapterProvider(('1', '100')).overrideWith((ref) => pending.future),
            novelProvider('1').overrideWith((ref) => const Stream.empty()),
            imageStoreProvider.overrideWithValue(_StubImageStore()),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await t.pump();

      expect(find.text('正在加载章节…'), findsOneWidget);
      // 加载态左上角常驻返回按钮可见
      expect(find.byIcon(Icons.arrow_back), findsWidgets);

      // 菜单收起时：顶部和底部的悬浮菜单彻底卸载，不保留屏幕外 SlideTransition / Slider
      expect(find.descendant(of: find.byKey(const ValueKey('reader_mac_top')), matching: find.byType(SlideTransition)), findsNothing);
      expect(find.descendant(of: find.byKey(const ValueKey('reader_mac_bottom')), matching: find.byType(SlideTransition)), findsNothing);
      expect(find.byType(Slider), findsNothing);

      // 轻触中央唤出菜单栏（加载中含无限旋转指示器，不能用 pumpAndSettle；需先起帧再推进 300ms 完成滑入）
      await t.tap(find.text('正在加载章节…'));
      await t.pump();
      // 滑入动画中途：顶栏应从上方滑下（dy < 0），底栏应从下方滑上（dy > 0），不可错位复用状态
      await t.pump(const Duration(milliseconds: 60));
      final topSlideBox = t.widget<SlideTransition>(find.descendant(of: find.byKey(const ValueKey('reader_mac_top')), matching: find.byType(SlideTransition)).first);
      final bottomSlideBox = t.widget<SlideTransition>(find.descendant(of: find.byKey(const ValueKey('reader_mac_bottom')), matching: find.byType(SlideTransition)).first);
      expect(topSlideBox.position.value.dy, lessThan(0));
      expect(bottomSlideBox.position.value.dy, greaterThan(0));

      await t.pump(const Duration(milliseconds: 300));
      expect(find.text('目录'), findsOneWidget);
      expect(find.text('朗读设置'), findsNothing); // 非朗读时已精简底栏槽位

      // 再次轻触中央收起菜单：退场动画结束后彻底卸载顶栏与底栏
      await t.tap(find.text('正在加载章节…'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(find.descendant(of: find.byKey(const ValueKey('reader_mac_top')), matching: find.byType(SlideTransition)), findsNothing);
      expect(find.descendant(of: find.byKey(const ValueKey('reader_mac_bottom')), matching: find.byType(SlideTransition)), findsNothing);
      expect(find.text('目录'), findsNothing);

      // 点击加载态左上角返回：无上层路由时不崩，安全回到书架
      await t.tap(find.byIcon(Icons.arrow_back).first);
      await t.pumpAndSettle();
      expect(find.text('BOOKSHELF_HOME'), findsOneWidget);
    });

    test('摘取进度预览时保留完整增补字符，遇到插图偏移时仅保留页码', () {
      final chapter = Chapter(text: '🌙台词\n下一句', marks: const [], images: const ['cover']);
      expect(chapter.excerptAt(1), '🌙台词 下一句');
      expect(chapter.excerptAt(chapter.text.length + 1), isEmpty);
      expect(const Chapter(text: '', images: ['cover'], marks: []).excerptAt(0), isEmpty);
    });

    group('手机阅读进度', () {
      final android = TargetPlatformVariant.only(TargetPlatform.android);
      final body = find.byType(ScrollBody);
      final preview = find.byKey(const ValueKey('reader_scrub_preview'));
      final undo = find.byIcon(Icons.undo_rounded).hitTestable();

      Future<Rect> openProgress(WidgetTester t, String aid) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(400, 750);
        addTearDown(t.view.reset);
        await openChapters(t, aid, _ChapterClient(), count: 0, mode: 0);
        await t.tapAt(t.getCenter(body));
        await t.pumpAndSettle();
        expect(undo, findsNothing);
        return t.getRect(find.byType(Slider));
      }

      Future<TestGesture> dragFromStart(WidgetTester t, Rect bounds) async {
        final drag = await t.startGesture(bounds.centerLeft + const Offset(16, 0), pointer: 1);
        await drag.moveTo(bounds.center);
        await t.pump();
        expect(preview, findsOneWidget);
        return drag;
      }

      testWidgets('没有跳转历史时，首次拖到章首跨帧预览后松手才跳转', (t) async {
        const aid = 'phone-scrub';
        await t.runAsync(() => Hive.box('session').put('progress:$aid', ['1', 5100, 123]));
        final bounds = await openProgress(t, aid);
        final nav = t.widget<ScrollBody>(body).nav!;
        final before = nav.scrollFraction!()!;
        expect(before, greaterThan(0.5));
        final drag = await t.startGesture(bounds.centerLeft + Offset(bounds.width * before, 0));
        await drag.moveTo(bounds.centerLeft);
        await t.pump();
        expect(preview, findsOneWidget);
        expect(nav.scrollFraction!(), before);
        await drag.up();
        await t.pumpAndSettle();
        expect(nav.scrollFraction!(), 0);
        expect(preview, findsNothing);
        expect(undo, findsOneWidget);
      }, variant: android);

      for (final sameFrame in [false, true]) {
        testWidgets('拖动时第二指切到已缓存的下一章，${sameFrame ? '同帧' : '跨帧'}松手不误跳或多记历史', (t) async {
          final aid = 'scrub-switch-$sameFrame';
          await t.runAsync(() => ChapterCache.put(aid, '2', Content(text: '第二章正文。' * 800, images: const [])));
          final bounds = await openProgress(t, aid);
          final container = ProviderScope.containerOf(t.element(body));
          await pumpIoUntil(t, () => container.read(chapterProvider((aid, '2'))).hasValue);
          final drag = await dragFromStart(t, bounds);
          await t.tap(find.descendant(of: find.byKey(const ValueKey('reader_mac_progress')), matching: find.text('下一章')), pointer: 2);
          await drag.moveBy(const Offset(20, 0));
          if (!sameFrame) {
            await t.pump();
            await t.pump(const Duration(milliseconds: 32));
          }
          await drag.up();
          await t.pumpAndSettle();
          expect(t.widget<ScrollBody>(body).title, '第2章');
          expect(t.widget<ScrollBody>(body).nav!.scrollFraction!(), 0);
          await t.tapAt(t.getCenter(body));
          await t.pumpAndSettle();
          expect(preview, findsNothing);
          await t.tap(undo);
          await t.pumpAndSettle();
          expect(t.widget<ScrollBody>(body).title, '第1章');
        }, variant: android);
      }

      testWidgets('拖动中改为分页，不沿用滚动预览', (t) async {
        final bounds = await openProgress(t, 'scrub-mode');
        final drag = await dragFromStart(t, bounds);
        final container = ProviderScope.containerOf(t.element(body));
        container.read(readerPrefsProvider.notifier).preview(container.read(readerPrefsProvider).copyWith(mode: 1));
        await drag.moveBy(const Offset(20, 0));
        await t.pumpAndSettle();
        await drag.up();
        await t.pumpAndSettle();
        expect(t.widget<PagedBody>(find.byType(PagedBody)).nav!.page.value.$1, 0);
        expect(preview, findsNothing);
        expect(undo, findsNothing);
      }, variant: android);
    });

    for (final (mode, dual) in [(0, false), (1, false), (1, true)]) {
      testWidgets('拖动进度先预览正文、松手才跳转（mode=$mode, dual=$dual）', (t) async {
        t.view.physicalSize = Size(dual ? 1200 : 600, 800);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        await t.runAsync(() => Hive.box('session').putAll({'r.mode': mode, 'r.dual': dual, 'r.font': 0, 'r.footerLeft': 7}));
        final text = List.generate(160, (i) => '第$i段的旅行见闻。').join('\n');
        final chapter = Chapter(text: text, images: const [], marks: const []);
        await t.pumpWidget(ProviderScope(
          overrides: [
            chapterProvider(('1', '301')).overrideWith((_) async => chapter),
            novelProvider('1').overrideWith((_) => const Stream.empty()),
            imageStoreProvider.overrideWithValue(_StubImageStore()),
            sessionProvider.overrideWith(_StubSession.new),
            nodeProvider.overrideWith(_StubNode.new),
          ],
          child: const MaterialApp(home: ReaderPage(aid: '1', cid: '301')),
        ));
        await t.pumpAndSettle();
        await t.tapAt(Offset(dual ? 600 : 300, 400));
        await t.pumpAndSettle();
        expect(find.text('本章 0%'), findsWidgets);
        if (mode != 0) {
          final footer = t.widgetList<material.Text>(find.byType(material.Text)).map((w) => w.data ?? '')
              .firstWhere((line) => RegExp(r'^\d+ / \d+$').hasMatch(line));
          expect(footer, startsWith(dual ? '2 / ' : '1 / '), reason: '页脚右边默认只显示页码');
        }
        final slider = t.widget<Slider>(find.byType(Slider));
        final target = mode == 0 ? 51.0 : (slider.max / 2).roundToDouble();
        final preview = find.byKey(const ValueKey('reader_scrub_preview'));
        expect(preview, findsNothing);
        final scrollNav = mode == 0 ? t.widget<ScrollBody>(find.byType(ScrollBody)).nav! : null;
        final initialFraction = scrollNav?.scrollFraction?.call();
        final bounds = t.getRect(find.byType(Slider));
        final drag = await t.startGesture(bounds.center);
        await drag.moveBy(Offset(bounds.width / 8, 0));
        await t.pump();
        expect(preview, findsOneWidget);
        await drag.cancel();
        await t.pumpAndSettle();
        expect(preview, findsNothing);
        if (scrollNav != null) expect(scrollNav.scrollFraction!(), initialFraction);
        if (mode != 0) expect(t.widget<PagedBody>(find.byType(PagedBody)).nav!.page.value.$1, 0);
        slider.onChanged!(target);
        await t.pump();
        expect(preview, findsOneWidget);
        final sample = t.widget<material.Text>(find.descendant(of: preview, matching: find.byType(material.Text))).data!;
        expect(sample, contains('旅行见闻'));
        expect(sample, isNot(contains('第0段')));
        if (scrollNav != null) expect(scrollNav.scrollFraction!(), initialFraction);
        if (mode != 0) expect(t.widget<PagedBody>(find.byType(PagedBody)).nav!.page.value.$1, 0);
        slider.onChangeEnd!(target);
        await t.pumpAndSettle();
        expect(preview, findsNothing);
        if (scrollNav != null) expect(scrollNav.scrollFraction!(), greaterThan(initialFraction!));
        if (mode != 0) {
          expect(t.widget<PagedBody>(find.byType(PagedBody)).nav!.page.value.$1, target.round());
          expect(find.text(dual ? '返回第 1–2 页' : '返回第 1 页'), findsOneWidget);
        }
      });
    }

    testWidgets('Mac 人物侧栏浮在正文上，显示当前记录，删除后返回目录，正文位置不变', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1080, 760);
      addTearDown(t.view.reset);
      await t.runAsync(() async {
        await Hive.box('session').putAll({'r.wideSidebar': false, 'r.mode': 1, 'r.font': 0});
        await BookCharacters.upsert(const BookCharacter(id: 'hero', aid: '1', name: '测试人物', ruleId: 'hero-rule'), note: '旧笔记');
      });
      final record = BookCharacters.byId('1', 'hero')!;
      final rule = ReplaceRules.all().firstWhere((r) => r.id == record.ruleId);
      final chapter = Chapter(text: '测试人物出场。' * 300, images: const [], marks: [Mark(0, 4, rule)]);
      await t.pumpWidget(ProviderScope(
        overrides: [
          chapterProvider(('1', '302')).overrideWith((_) async => chapter),
          novelProvider('1').overrideWith((_) => const Stream.empty()),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
          sessionProvider.overrideWith(_StubSession.new),
          nodeProvider.overrideWith(_StubNode.new),
        ],
        child: const MaterialApp(home: ReaderPage(aid: '1', cid: '302')),
      ));
      await t.pumpAndSettle();
      final page = t.widget<PagedBody>(find.byType(PagedBody));
      final nav = page.nav!;
      nav.next?.call();
      await t.pumpAndSettle();
      final position = nav.page.value;
      final body = t.getRect(find.byType(PagedBody));
      page.onMark(Mark(0, 4, rule));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('reader_floating_sidebar')), findsOneWidget);
      expect(t.getRect(find.byType(PagedBody)), body, reason: '悬浮侧栏不挤压正文');
      expect(find.text('测试人物'), findsOneWidget);
      expect(find.text('旧笔记'), findsOneWidget);
      await t.runAsync(() => BookCharacters.setNote(record, '新笔记'));
      await t.pumpAndSettle();
      expect(find.text('新笔记'), findsOneWidget);
      await t.runAsync(() => BookCharacters.delete('1', 'hero'));
      await t.pumpAndSettle();
      expect(find.byType(ReaderCataloguePanel), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(nav.page.value, position);
      await t.tap(find.byTooltip('收起侧栏'));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('reader_floating_sidebar')), findsNothing);
      expect(t.getRect(find.byType(PagedBody)), body);
      expect(nav.page.value, position);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('宽屏侧栏可关闭并重新开启，缩窄窗口继续沿用目录弹窗', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1080, 760);
      addTearDown(t.view.reset);
      await t.runAsync(() => Hive.box('session').putAll({'r.wideSidebar': true, 'r.mode': 1}));
      final pending = Completer<Chapter>();
      await t.pumpWidget(ProviderScope(
        overrides: [
          chapterProvider(('1', '100')).overrideWith((_) => pending.future),
          novelProvider('1').overrideWith((_) => const Stream.empty()),
          imageStoreProvider.overrideWithValue(_StubImageStore()),
        ],
        child: const MaterialApp(home: ReaderPage(aid: '1', cid: '100')),
      ));
      await t.pump();
      final panel = find.byType(ReaderCataloguePanel);
      expect(panel, findsNothing);
      await t.tap(find.text('正在加载章节…'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      // 平板宽屏：侧栏开关在右上角「更多」里
      final arrow = find.byKey(const ValueKey('reader_sidebar_toggle'));
      expect(arrow, findsNothing);
      await t.tap(find.byKey(const ValueKey('reader_mac_more')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      expect(find.descendant(of: arrow, matching: find.byIcon(Icons.chevron_left)), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('reader_mac_more')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      await t.tap(find.text('设置'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      final settingsArrow = find.descendant(of: find.byType(BottomSheet), matching: find.byTooltip('展开侧栏'));
      expect(t.getCenter(settingsArrow).dx, lessThan(t.getCenter(find.text('显示')).dx));
      expect(find.descendant(of: settingsArrow, matching: find.byIcon(Icons.chevron_left)), findsOneWidget);
      await t.tap(settingsArrow);
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      expect(t.getTopLeft(panel).dx, 0);
      expect(t.widget<ReaderCataloguePanel>(panel).docked, isTrue);
      await t.tap(find.byKey(const ValueKey('reader_mac_more')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      expect(find.descendant(of: arrow, matching: find.byIcon(Icons.chevron_right)), findsOneWidget);
      await t.tap(arrow);
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      expect(panel, findsNothing);
      t.view.physicalSize = const Size(650, 760);
      await t.pump();
      expect(panel, findsNothing);
      await t.tap(find.text('目录'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      expect(t.widget<ReaderCataloguePanel>(panel).docked, isFalse);
    });

    testWidgets('夜间阅读主题下 AnnotatedRegion 状态栏与错误态 StatePanel 同步为深色', (t) async {
      // 设为夜间主题 (r.theme: 2)
      await t.runAsync(() => Hive.box('session').putAll({'r.theme': 2, 'r.mode': 1, 'r.fullscreen': false}));

      await t.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            chapterProvider(('1', '200')).overrideWith((ref) => Future<Chapter>.error(Exception('network timeout'))),
            novelProvider('1').overrideWith((ref) => const Stream.empty()),
            imageStoreProvider.overrideWithValue(_StubImageStore()),
            sessionProvider.overrideWith(_StubSession.new),
            nodeProvider.overrideWith(_StubNode.new),
          ],
          child: MaterialApp(
            theme: ThemeData.light(useMaterial3: true),
            home: const ReaderPage(aid: '1', cid: '200'),
          ),
        ),
      );
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));

      final region = t.widget<AnnotatedRegion<SystemUiOverlayStyle>>(find.byType(AnnotatedRegion<SystemUiOverlayStyle>).first);
      expect(region.value.statusBarIconBrightness, Brightness.light);

      // 错误态 StatePanel 使用阅读器派生的深色主题
      final errCtx = t.element(find.text('章节加载失败'));
      expect(Theme.of(errCtx).brightness, Brightness.dark);
    });
  });

  group('TTS 控制条与目录/书签弹窗、插图查看器', () {
    testWidgets('ReaderTtsBar 同步暂停/继续图标与定时徽标', (t) async {
      final tts = ReaderTtsController(engine: _NoopTtsEngine(), notice: _NoopNotice(), requestNotificationPermission: () {});
      addTearDown(tts.dispose);
      await tts.start('第一句测试。第二句测试。');

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: ReaderTtsBar(
                tts: tts,
                palette: const ReaderPalette(Color(0xFF1C1C1A), Color(0xFFBDBBB2)),
                accent: Colors.amber,
                onOpenSettings: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
      await t.tap(find.byIcon(Icons.pause_rounded));
      await t.pump();
      expect(tts.isPaused, isTrue);
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);

      tts.setSleepOption(30);
      await t.pump();
      expect(find.text('30m'), findsOneWidget);
    });

    testWidgets('目录弹窗按展开态懒构建，书签 Tab 支持直接删除', (t) async {
      await t.runAsync(() => Bookmarks.toggle('1', '测试书', 'c1', '第一章', 10, '这是一段书签摘录'));
      final volumes = [
        CatVolume(title: '第一卷', chapters: [CatChapter(title: '第一章', cid: 'c1'), CatChapter(title: '第二章', cid: 'c2')]),
        CatVolume(title: '第二卷', chapters: [CatChapter(title: '第三章', cid: 'c3')]),
      ];
      var bookmarkChanged = 0;

      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showReaderCatalogueSheet(
                    context, const ReaderPalette(Color(0xFF1C1C1A), Color(0xFFBDBBB2)), Colors.amber, (scroll) => ReaderCataloguePanel(
                    scrollController: scroll,
                    bookTitle: '',
                    aid: '1',
                    volumes: volumes,
                    currentCid: 'c1',
                    resolveBookmarkPage: (_, _) async => (1, 5),
                    onSelectChapter: (_) {},
                    onSelectBookmark: (_) {},
                    onEditNote: (_) {},
                    onBookmarksChanged: () => bookmarkChanged++,
                  )),
                  child: const material.Text('打开目录'),
                ),
              ),
            ),
          ),
        ),
      );

      await t.tap(find.text('打开目录'));
      await t.pumpAndSettle();

      // 当前卷展开可见，未展开卷的章节未懒构建
      expect(find.text('第一章'), findsOneWidget);
      expect(find.text('第三章'), findsNothing);

      // 展开第二卷后可见
      await t.tap(find.text('第二卷'));
      await t.pumpAndSettle();
      expect(find.text('第三章'), findsOneWidget);

      // 切到书签 Tab 并删除书签
      await t.tap(find.text('书签'));
      await t.pumpAndSettle();
      expect(find.text('这是一段书签摘录'), findsOneWidget);
      await t.runAsync(() async {
        await t.tap(find.byIcon(Icons.delete_outline));
        for (var i = 0; i < 40 && bookmarkChanged == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      });
      await t.pumpAndSettle();
      expect(find.text('还没有书签'), findsOneWidget);
      expect(bookmarkChanged, 1);
      expect(Bookmarks.all('1'), isEmpty);
    });

    testWidgets('内嵌插图放大按钮热区 ≥40dp 且带 tooltip，全屏查看器支持多图切图与单击显隐工具栏', (t) async {
      final store = _StubImageStore();
      const chapter = Chapter(text: '', images: ['https://pic.wenku8.com/1.jpg', 'https://pic.wenku8.com/2.jpg'], marks: []);

      await t.pumpWidget(
        ProviderScope(
          overrides: [imageStoreProvider.overrideWithValue(store)],
          child: MaterialApp(
            home: Scaffold(
              body: ScrollBody(
                chapter: chapter,
                spanOf: (_, _) => const TextSpan(text: ''),
                style: const TextStyle(fontSize: 18, height: 1.8, color: Colors.black),
                margin: 16,
                startOffset: 0,
                onOffset: (_) {},
                onEnd: () {},
                onNext: null,
                wrap: (w) => w,
                onTapZone: () {},
                onMark: (_) {},
                hasSelection: () => false,
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();

      final tooltipFinder = find.byTooltip('全屏查看插图');
      expect(tooltipFinder, findsNWidgets(2));
      final btnSize = t.getSize(tooltipFinder.first);
      expect(btnSize.width, greaterThanOrEqualTo(40));
      expect(btnSize.height, greaterThanOrEqualTo(40));

      // 点击放大按钮打开多图查看器
      await t.tap(tooltipFinder.first);
      await t.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);

      expect(find.text('去原文'), findsNothing);

      // 左滑切到第 2 张
      await t.fling(find.byType(PageView), const Offset(-400, 0), 1000);
      await t.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);

      // 单击隐藏工具栏（同时挂了 onDoubleTap，需等待双击判定超时 300ms 才派发单击）
      await t.tapAt(const Offset(200, 300));
      await t.pump(const Duration(milliseconds: 350));
      await t.pumpAndSettle();
      final barOpacity = t.widget<AnimatedOpacity>(find.byType(AnimatedOpacity));
      expect(barOpacity.opacity, 0);
    });
  });

  group('阅读器引擎核心优化回归验证', () {
    testWidgets('ScrollBody 长章按段落惰性虚拟化构建，TTS 高亮只重建受影响的 1~2 个块', (t) async {
      t.view.physicalSize = const Size(400, 700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);

      final text = List.generate(300, (i) => '　　这是第$i段测试正文内容，用于验证滚屏虚拟化与局部高亮刷新。').join('\n');
      final chapter = Chapter(text: text, images: const [], marks: const []);
      const style = TextStyle(fontSize: 18, height: 1.8, color: Colors.black);
      final highlight = ValueNotifier<(int, int)?>(null);
      addTearDown(highlight.dispose);
      final builtRanges = <(int, int)>[];

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ScrollBody(
              chapter: chapter,
              spanOf: (a, b) => TextSpan(text: text.substring(a, b), style: style),
              spanOfHighlight: (a, b, hl) {
                builtRanges.add((a, b));
                return TextSpan(text: text.substring(a, b), style: style);
              },
              highlight: highlight,
              style: style,
              margin: 16,
              paragraphSpacing: 12,
              title: '长章',
              startOffset: 0,
              onOffset: (_) {},
              onEnd: () {},
              onNext: null,
              wrap: (w) => w,
              onTapZone: () {},
              onMark: (_) {},
              hasSelection: () => false,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();

      // 300 段正文仅挂载可见区域与缓存区段落块，绝不一次性构建全部 300 段
      expect(builtRanges.length, lessThan(45));
      builtRanges.clear();

      // 高亮切入第 0 段：只重建该 1 个段落块
      final p0End = text.indexOf('\n');
      highlight.value = (2, p0End);
      await t.pump();
      expect(builtRanges.length, 1);

      // 高亮从第 0 段移动到第 1 段：只重建切出与切入的 2 个段落块
      builtRanges.clear();
      final p1Start = p0End + 1;
      final p1End = text.indexOf('\n', p1Start);
      highlight.value = (p1Start + 2, p1End);
      await t.pump();
      expect(builtRanges.length, 2);
    });

    testWidgets('PagedBody 双页模式按页过滤 TTS 高亮，不重建未命中高亮的另一页', (t) async {
      t.view.physicalSize = const Size(1200, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);

      final text = List.generate(200, (i) => '　　这是第$i段双页正文，用于测试双页局部高亮过滤机制。').join('\n');
      final chapter = Chapter(text: text, images: const [], marks: const []);
      const style = TextStyle(fontSize: 18, height: 1.8, color: Colors.black);
      final highlight = ValueNotifier<(int, int)?>(null);
      addTearDown(highlight.dispose);
      final builtRanges = <(int, int)>[];

      await t.pumpWidget(
        MaterialApp(
          home: PagedBody(
            chapter: chapter,
            spanOf: (a, b) => TextSpan(text: text.substring(a, b), style: style),
            spanOfHighlight: (a, b, hl) {
              builtRanges.add((a, b));
              return TextSpan(text: text.substring(a, b), style: style);
            },
            highlight: highlight,
            style: style,
            margin: 20,
            title: '双页高亮',
            curl: false,
            dual: true,
            background: Colors.white,
            color: Colors.black,
            startOffset: 0,
            onOffset: (_) {},
            onEnd: () {},
            onPrev: null,
            onNext: null,
            wrap: (w) => w,
            onTapZone: () {},
            onMark: (_) {},
            hasSelection: () => false,
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(builtRanges.length, 2); // 首屏左、右两页各建 1 次
      builtRanges.clear();

      // 高亮落在左页开头区间：仅左页重建 1 次，右页零重建
      highlight.value = (0, 12);
      await t.pump();
      expect(builtRanges.length, 1);
      expect(builtRanges.single.$1, 0);
    });

    testWidgets('PageCurl 覆盖翻页与仿真翻页动画正常渲染，dispose 正确解绑 controller', (t) async {
      for (final cover in const [true, false]) {
        final controller = PageCurlController();
        var index = 0;
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PageCurl(
                controller: controller,
                cover: cover,
                pageCount: 3,
                initialIndex: 0,
                background: const Color(0xFFF6F1E7),
                pageBuilder: (_, i, _) => Center(child: material.Text('页$i')),
                onIndexChanged: (i) => index = i,
              ),
            ),
          ),
        );
        await t.pump();
        controller.next();
        await t.pump();
        await t.pump(const Duration(milliseconds: 60));
        await t.pumpAndSettle();
        expect(index, 1, reason: 'cover=$cover');
        expect(t.takeException(), isNull);

        // 卸载后调用 controller 不抛异常且不触发已销毁 State 回调
        await t.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await t.pump();
        controller.next();
        controller.prev();
        controller.goTo(0);
        expect(index, 1);
      }
    });

    testWidgets('暖色护眼带插图章不退化为全屏 ColorFiltered，仅对插图施加局部滤镜', (t) async {
      await t.runAsync(() => Hive.box('session').putAll({'r.warm': 0.35, 'r.theme': 4, 'r.mode': 0, 'r.fullscreen': false, 'incognito': true}));
      const illustrated = Chapter(text: '　　带插图正文段落。', images: ['https://pic.wenku8.com/w1.jpg'], marks: []);

      await t.pumpWidget(
        ProviderScope(
          overrides: [
            chapterProvider(('1', '300')).overrideWith((ref) async => illustrated),
            novelProvider('1').overrideWith((ref) => const Stream.empty()),
            imageStoreProvider.overrideWithValue(_StubImageStore()),
          ],
          child: const MaterialApp(home: ReaderPage(aid: '1', cid: '300')),
        ),
      );
      await t.pumpAndSettle();

      // 仅对插图节点施加局部 ColorFiltered（不包含整个 Scaffold.body 的全屏 ColorFiltered）
      final filters = find.byType(ColorFiltered);
      expect(filters, findsOneWidget);
      expect(find.descendant(of: filters, matching: find.byType(ScrollBody)), findsNothing);
      final image = t.widget<Image>(find.descendant(of: filters, matching: find.byType(Image)));
      expect(image.color, Colors.black.withValues(alpha: 0.2));
    });

    test('Bookmarks 索引缓存：has 零分配精确匹配且 toggle / remove / 外部写入自动失效', () async {
      expect(Bookmarks.has('5', 'c1', 100), isFalse);
      expect(Bookmarks.bookmarkedAids(), isEmpty);
      expect(Bookmarks.bookmarkedCids('5'), isEmpty);

      expect(await Bookmarks.toggle('5', '测试书', 'c1', '第一章', 100, '摘录'), isTrue);
      expect(Bookmarks.has('5', 'c1', 100), isTrue);
      expect(Bookmarks.has('5', 'c1', 140), isTrue);
      expect(Bookmarks.has('5', 'c1', 141), isFalse);
      expect(Bookmarks.bookmarkedAids(), {'5'});
      expect(Bookmarks.bookmarkedCids('5'), {'c1'});

      expect(await Bookmarks.toggle('5', '测试书', 'c1', '第一章', 110, '摘录'), isFalse);
      expect(Bookmarks.has('5', 'c1', 100), isFalse);
      expect(Bookmarks.bookmarkedAids(), isEmpty);
    });
  });
}

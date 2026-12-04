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
import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/bookmarks.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/characters.dart';
import 'package:ark_novel/next/rules.dart' show Mark, ReplaceRules;
import 'package:ark_novel/next/hant.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/pages/novel_page.dart';
import 'package:ark_novel/next/reader/page_curl.dart';
import 'package:ark_novel/next/reader/reader_body.dart';
import 'package:ark_novel/next/reader/reader_page.dart';
import 'package:ark_novel/next/reader/reader_sheets.dart';
import 'package:ark_novel/next/reader/reader_tts.dart';
import 'package:ark_novel/next/reader/tts_notice.dart';
import 'package:ark_novel/next/reader/reader_chrome.dart';
import 'package:ark_novel/next/routes.dart';
import 'package:ark_novel/next/session.dart';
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
    await t.pump();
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
    await Hive.openBox('session');
    await ChapterCache.open();
  });

  setUp(() async {
    await Hive.box('session').clear();
    await AppPrefs.write('r.tapHintShown', true);
  });

  tearDownAll(() async {
    await Hive.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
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

      // 菜单收起时：顶栏与底栏彻底卸载，不保留屏幕外 SlideTransition / Slider
      expect(find.descendant(of: find.byKey(const ValueKey('reader_top_bar')), matching: find.byType(SlideTransition)), findsNothing);
      expect(find.descendant(of: find.byKey(const ValueKey('reader_bottom_bar')), matching: find.byType(SlideTransition)), findsNothing);
      expect(find.byType(Slider), findsNothing);

      // 轻触中央唤出菜单栏（加载中含无限旋转指示器，不能用 pumpAndSettle；需先起帧再推进 300ms 完成滑入）
      await t.tap(find.text('正在加载章节…'));
      await t.pump();
      // 滑入动画中途：顶栏应从上方滑下（dy < 0），底栏应从下方滑上（dy > 0），不可错位复用状态
      await t.pump(const Duration(milliseconds: 60));
      final topSlideBox = t.widget<SlideTransition>(find.descendant(of: find.byKey(const ValueKey('reader_top_bar')), matching: find.byType(SlideTransition)));
      final bottomSlideBox = t.widget<SlideTransition>(find.descendant(of: find.byKey(const ValueKey('reader_bottom_bar')), matching: find.byType(SlideTransition)));
      expect(topSlideBox.position.value.dy, lessThan(0));
      expect(bottomSlideBox.position.value.dy, greaterThan(0));

      await t.pump(const Duration(milliseconds: 300));
      expect(find.text('目录'), findsOneWidget);
      expect(find.text('朗读设置'), findsNothing); // 非朗读时已精简底栏槽位

      // 再次轻触中央收起菜单：退场动画结束后彻底卸载顶栏与底栏
      await t.tap(find.text('正在加载章节…'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(find.descendant(of: find.byKey(const ValueKey('reader_top_bar')), matching: find.byType(SlideTransition)), findsNothing);
      expect(find.descendant(of: find.byKey(const ValueKey('reader_bottom_bar')), matching: find.byType(SlideTransition)), findsNothing);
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

    for (final (mode, dual) in [(0, false), (1, false), (1, true)]) {
      testWidgets('拖动进度先预览正文、松手才跳转（mode=$mode, dual=$dual）', (t) async {
        t.view.physicalSize = Size(dual ? 1200 : 600, 800);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        await t.runAsync(() => Hive.box('session').putAll({'r.mode': mode, 'r.dual': dual, 'r.font': 0}));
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
        if (mode != 0) expect(t.widget<PagedBody>(find.byType(PagedBody)).nav!.page.value.$1, target.round());
      });
    }

    testWidgets('宽屏人物侧栏显示当前记录，删除后返回目录，正文持续挂载', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1080, 760);
      addTearDown(t.view.reset);
      await t.runAsync(() async {
        await Hive.box('session').putAll({'r.wideSidebar': true, 'r.mode': 1, 'r.font': 0});
        await BookCharacters.upsert(const BookCharacter(id: 'hero', aid: '1', name: '测试人物', ruleId: 'hero-rule'), note: '旧笔记');
      });
      const channel = MethodChannel('ark/reader_sidebar');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.arguments['open'] == true ? 240.0 : 0.0;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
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
      final initialBody = t.getRect(find.byType(PagedBody));
      page.onMark(Mark(0, 4, rule));
      await t.pump();
      expect(t.getRect(find.byType(PagedBody)), initialBody, reason: '原生回调先到时，正文不能提前右移');
      t.view.physicalSize = const Size(1320, 760);
      await t.pump();
      await t.pump(const Duration(milliseconds: 70));
      final midBody = t.getRect(find.byType(PagedBody));
      expect(midBody.shift(const Offset(-240, 0)), initialBody, reason: '动画中正文的屏幕坐标和宽度都保持不变');
      await t.pumpAndSettle();
      final expandedBody = t.getRect(find.byType(PagedBody));
      expect(expandedBody.width, initialBody.width);
      expect(expandedBody.left - initialBody.left, 240);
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
      expect(t.getRect(find.byType(PagedBody)), expandedBody, reason: '收起时也要等待原生窗口实际变窄');
      t.view.physicalSize = const Size(1080, 760);
      await t.pumpAndSettle();
      expect(t.getRect(find.byType(PagedBody)), initialBody);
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
      final arrow = find.byKey(const ValueKey('reader_sidebar_toggle'));
      expect(t.getCenter(arrow).dx, lessThan(t.getCenter(find.text('目录')).dx));
      expect(find.descendant(of: arrow, matching: find.byIcon(Icons.chevron_left)), findsOneWidget);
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
      await t.runAsync(() => Hive.box('session').putAll({'r.warm': 0.35, 'r.mode': 0, 'r.fullscreen': false, 'incognito': true}));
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
      expect(find.descendant(of: filters, matching: find.byType(Image)), findsOneWidget);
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

import 'dart:async';
import 'dart:io';

import 'package:ark_novel/data/wenku8/wenku8_client.dart';
import 'package:ark_novel/data/wenku8/wenku8_parser.dart' show Wenku8NovelDetail;
import 'package:ark_novel/data/wenku8/wenku8_urls.dart';
import 'package:ark_novel/models/cat_chapter.dart';
import 'package:ark_novel/models/cat_volume.dart';
import 'package:ark_novel/models/common/charset_type.dart';
import 'package:ark_novel/models/common/wenku8_node.dart';
import 'package:ark_novel/models/content.dart';
import 'package:ark_novel/next/bookmarks.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/characters.dart';
import 'package:ark_novel/next/data.dart' show NovelPage;
import 'package:ark_novel/next/hant.dart';
import 'package:ark_novel/next/highlights.dart';
import 'package:ark_novel/next/history.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/novel_providers.dart';
import 'package:ark_novel/next/progress.dart';
import 'package:ark_novel/next/read_state.dart';
import 'package:ark_novel/next/reader/auto_scroll.dart';
import 'package:ark_novel/next/reader/reader_body.dart';
import 'package:ark_novel/next/reader/reader_page.dart';
import 'package:ark_novel/next/reader/reader_sheets.dart';
import 'package:ark_novel/next/reader/reader_stats_dialog.dart';
import 'package:ark_novel/next/reader/reader_tts.dart';
import 'package:ark_novel/next/rules.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/settings.dart';
import 'package:ark_novel/next/sync_merge.dart';
import 'package:ark_novel/next/unlock.dart';
import 'package:dio/dio.dart';
import 'package:enough_convert/enough_convert.dart' show GbkCodec;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart' show FlutterTts;
import 'package:hive_ce/hive.dart';

class _Engine implements TtsEngine {
  late VoidCallback complete;
  late void Function(dynamic) fail;
  final spoken = <String>[];
  Future<void> Function(String)? onSpeak;
  Completer<void>? languageGate;
  final settings = <String>[];
  String? failure;
  int stops = 0;

  @override
  void setCompletionHandler(VoidCallback handler) => complete = handler;
  @override
  void setErrorHandler(void Function(dynamic message) handler) => fail = handler;
  @override
  Future<void> setLanguage(String language) async {
    settings.add('language');
    if (failure == 'language') throw StateError('language');
    if (languageGate != null) await languageGate!.future;
  }
  @override
  Future<void> setPitch(double pitch) async {
    settings.add('pitch');
    if (failure == 'pitch') throw StateError('pitch');
  }
  @override
  Future<void> setSpeechRate(double rate) async => settings.add('rate');
  @override
  Future<void> setVoice(Map<String, String> voice) async {
    settings.add('voice');
    if (failure == 'voice') throw StateError('voice');
  }
  @override
  Future<List<TtsVoice>> zhVoices() async => const [];
  @override
  Future<void> speak(String text) async {
    spoken.add(text);
    if (failure == 'speak') throw StateError('speak');
    await onSpeak?.call(text);
  }
  @override
  Future<void> stop() async {
    stops++;
    if (failure == 'stop') throw StateError('stop');
  }
}

class _Notice extends Fake implements TtsNoticePort {
  int hides = 0;
  bool? playing;
  @override
  Future<void> show({
    required String book, required String chapter, String? cover, required bool playing, required VoidCallback onPlay,
    required VoidCallback onPause, required VoidCallback onStop, required VoidCallback onNext, required VoidCallback onPrev,
  }) async => this.playing = playing;
  @override
  void clearCallbacks() {}
  @override
  Future<void> hide() async {
    hides++;
    playing = null;
  }
}

class _Session extends SessionController {
  @override
  SessionState build() => const SessionLoggedOut();
}

class _Node extends NodeController {
  @override
  Wenku8Node build() => Wenku8Node.wwwWenku8Net;
}

class _Images extends Fake implements ImageStore {
  @override
  void enterReaderMode() {}
  @override
  void exitReaderMode() {}
  @override
  void prefetch(Iterable<String> urls) {}
  @override
  void cancelPrefetch([Iterable<String>? urls]) {}
}

class _PendingPage implements HttpClientAdapter {
  final reply = Completer<ResponseBody>();
  final sent = <String>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream, Future<void>? cancelFuture) {
    sent.add(options.uri.queryParameters['cid']!);
    return reply.future;
  }

  @override
  void close({bool force = false}) {}
}

Future<void> _reader(WidgetTester t, {
  bool incognito = true,
  int mode = 1,
  int? offset,
  Wenku8Client? client,
  Size size = const Size(1100, 760),
  FutureOr<Chapter> Function(String cid)? load,
}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  addTearDown(t.view.reset);
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMessageHandler(
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
    (_) async => const StandardMessageCodec().encodeMessage([null]),
  );
  await t.runAsync(() => Hive.box('session').putAll({
    'incognito': incognito, 'r.mode': mode, 'r.font': 0, 'r.prefetch': client == null ? 0 : 1, 'r.dual': false, 'r.pageAnim': false,
    'r.wideSidebar': true, 'p.r.tapHintShown': true, 'r.prefetchBook': false,
  }));
  const detail = Wenku8NovelDetail(
    title: '旅行', author: '作者', status: '连载', lastUpdate: '', imgUrl: '', introduce: '', tags: [], heat: '', trending: '', isAnimated: false,
  );
  final ids = ['1', '2', if (client == null) '3'];
  final novel = NovelPage(detail, [CatVolume(title: '卷一', chapters: [for (final cid in ids) CatChapter(cid: cid, title: '第$cid章')])]);
  await t.pumpWidget(ProviderScope(
    retry: (_, _) => null,
    overrides: [
      imageStoreProvider.overrideWithValue(_Images()),
      sessionProvider.overrideWith(_Session.new),
      nodeProvider.overrideWith(_Node.new),
      readerNovelProvider('a').overrideWith((_) async => novel),
      if (client != null) ...[
        wenku8ClientProvider.overrideWithValue(client),
        wenku8UrlsProvider.overrideWithValue(const Wenku8Urls('https://example.test', CharsetType.gbk)),
      ],
      for (final cid in ids.where((c) => c != '2' || client == null))
        chapterProvider(('a', cid)).overrideWith((ref) async {
          ref.watch(replaceRulesChangesProvider);
          if (load != null) return load(cid);
          return Chapter.marked('这是第$cid章的正文。' * 200, const [], 'a');
        }),
    ],
    child: MaterialApp(home: ReaderPage(aid: 'a', cid: '1', offset: offset, ttsNotice: _Notice())),
  ));
  await t.pumpAndSettle();
}

PagedBody _body(WidgetTester t) => t.widget<PagedBody>(find.byType(PagedBody));

Future<void> _menu(WidgetTester t) async {
  _body(t).onTapZone();
  await t.pumpAndSettle();
}

Future<void> _drainIo(WidgetTester t) async {
  var flushed = false;
  await t.runAsync(() async {
    unawaited(Hive.flush().then((_) => flushed = true));
  });
  for (var i = 0; i < 200 && !flushed; i++) {
    await t.pump();
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  }
  expect(flushed, isTrue);
  await t.pumpAndSettle();
}

Future<void> _close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await _drainIo(t);
}

void main() {
  late Directory dir;
  late Box box;
  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('ark_reader_state');
    Hive.init(dir.path);
    box = await Hive.openBox('session');
    await ChapterCache.open();
  });
  setUp(() async {
    await box.clear();
  });
  tearDownAll(() async {
    await Hive.close();
    dir.deleteSync(recursive: true);
  });

  const note = ReplaceRule(id: 'h', aid: 'a', kind: RuleKind.highlight, pattern: '猫', replacement: '');
  test('取消高亮仅停用显示，不删除备注、不改版本、不写同步墓碑，重新启用仍关联同一条', () async {
    await ReplaceRules.save([note]);
    await RuleNotes.set('a', 'h', '第一章的线索');
    final version = box.get('noteMeta:a');
    await ReplaceRules.cancelHighlight(note);
    final disabled = ReplaceRules.allView().single;
    expect(disabled.enabled, isFalse);
    expect(RuleNotes.get('a', 'h'), '第一章的线索');
    expect(box.get('noteMeta:a'), version);
    expect(SyncMerge.tombs(), isEmpty);
    expect(ReplaceRules.selectionRule('a', RuleKind.highlight, '猫'), same(disabled));
    await ReplaceRules.save([disabled.copyWith(enabled: true)]);
    expect(RuleNotes.get('a', 'h'), '第一章的线索');
    await ReplaceRules.remove(note);
    expect(RuleNotes.of('a'), isEmpty);
    expect(SyncMerge.tombs(), contains('r:h'));
  });

  test('未写备注的人物词条取消高亮后保留规则链接', () async {
    final character = await BookCharacters.upsert(const BookCharacter(id: 'cat', aid: 'a', name: '猫'), enableHighlight: true);
    await ReplaceRules.cancelHighlight(ReplaceRules.allView().single);
    expect(ReplaceRules.allView().single.id, character.ruleId);
    expect(BookCharacters.byRuleId('a', character.ruleId)?.id, character.id);
    expect(BookCharacters.isHighlightActive(character), isFalse);
    expect(SyncMerge.tombs(), isEmpty);
  });

  Future<bool> toggle(int offset, {int? length}) => Bookmarks.toggle('a', '书', 'c', '章', offset, '', textLength: length);

  for (final (at, removed) in [(135, 100), (136, 170), (100, 100), (170, 170)]) {
    test('在 $at 取消两枚相近书签时只删除 $removed 及其同步键', () async {
      await toggle(100);
      await toggle(170);
      expect(Bookmarks.has('a', 'c', at), isTrue);
      expect(await toggle(at), isFalse);
      expect(Bookmarks.all('a').single.offset, 270 - removed);
      expect(SyncMerge.tombs().keys, ['b:a:c:$removed']);
    });
  }

  test('旧快照内已有多个近距离书签时优先精确匹配', () async {
    await box.put('bookmarks', [for (final at in [110, 109, 100]) {'aid': 'a', 'cid': 'c', 'offset': at, 'time': 1}]);
    await toggle(100);
    expect(Bookmarks.all().map((b) => b.offset), [110, 109]);
  });

  test('相邻插图书签精确匹配，与正文最后一页互不影响', () async {
    for (final at in [99, 101, 102]) {
      expect(Bookmarks.has('a', 'c', at, textLength: 100), isFalse);
      expect(await toggle(at, length: 100), isTrue);
    }
    expect(await toggle(101, length: 100), isFalse);
    expect(Bookmarks.has('a', 'c', 101, textLength: 100), isFalse);
    expect(Bookmarks.all().map((b) => b.offset), [102, 99]);
  });

  test('章首滑动不命中插图，删除、撤销只恢复目标原位且不重复写入', () async {
    await toggle(1, length: 0);
    await toggle(2, length: 0);
    expect(Bookmarks.has('a', 'c', 0), isFalse);
    expect(await toggle(0), isTrue);
    final before = Bookmarks.all();
    final undo = await Bookmarks.removeWithUndo(before[1]);
    expect(Bookmarks.all().map((e) => e.offset), [0, 1]);
    final deleted = SyncMerge.tombs()['b:a:c:2']!;
    expect(await undo!(), isTrue);
    expect(await undo(), isFalse);
    expect(Bookmarks.all().map((e) => e.offset), [2, 0, 1]);
    expect(Bookmarks.all().first.time.millisecondsSinceEpoch, greaterThan(deleted));
  });

  test('列表删除拒绝过期书签，撤销拒绝更新的同位置墓碑、附近墓碑及同步书签', () async {
    Map<String, Object> record(int offset, int time) => {'aid': 'a', 'cid': 'c', 'offset': offset, 'time': time};
    await box.put('bookmarks', [record(90, 10)]);
    final stale = Bookmarks.all().single;
    await box.put('bookmarks', [record(90, 20)]);
    await Bookmarks.remove(stale);
    expect(Bookmarks.all().single.time.millisecondsSinceEpoch, 20);
    expect(SyncMerge.tombs(), isEmpty);
    for (final (offset, tomb) in [(90, true), (130, true), (90, false), (130, false)]) {
      await box.putAll({'bookmarks': [record(90, 20)], 'sync:tomb': <String, int>{}});
      final undo = await Bookmarks.removeWithUndo(Bookmarks.all().single);
      final newer = SyncMerge.tombs()['b:a:c:90']! + 100;
      if (tomb) {
        await box.put('sync:tomb', SyncMerge.tombs()..['b:a:c:$offset'] = newer);
      } else {
        await box.put('bookmarks', [record(offset, newer)]);
      }
      expect(await undo!(), isFalse);
      expect(Bookmarks.all().map((b) => b.offset), tomb ? isEmpty : [offset]);
    }
  });

  test('书签和摘录优先核对实际选区，忽略两侧缩进，选区失效后就近回退', () {
    const body = '甲乙　　甲乙　甲\n　　乙';
    expect(readerSelectionRange(body, '甲乙', (2, 7), nearOffset: 0), (4, 6));
    expect(readerSelectionRange(body, '甲乙', (7, body.length)), (7, body.length));
    expect(readerSelectionRange(body, '甲乙', (4, 99), nearOffset: 5), (4, 6));
    expect(readerSelectionRange(body, '甲乙', (6, 4)), isNull);
    expect(readerSelectionRange(body, '不存在', null, nearOffset: 0), isNull);
  });

  final hant = Hant.parse('猫\t貓\n书\t書', '');
  test('摘录重定位与绘制使用相同的繁体原文，保留原始摘录', () {
    const h = HighlightEntry(id: 'h', aid: 'a', cid: 'c', chapter: '', start: 7, end: 9, quote: '猫书', at: 0);
    const text = '貓書。一二三四五貓書';
    final target = resolveHighlight(text, h, hant: hant)!;
    expect(target.start, text.lastIndexOf('貓書'));
    expect(placeHighlights(text, [h], hant: hant).single.start, target.start);
    expect(target.quote, h.quote);
    expect(resolveHighlight('没有原文', h, hant: hant), isNull);
  });

  test('上下文敏感的简繁转换保留皇后中的后，切回简体也能重定位繁体摘录', () {
    final dict = Hant.parse('后\t後\n来\t來', '皇后\t皇后');
    const queen = HighlightEntry(id: 'q', aid: 'a', cid: 'c', chapter: '', start: 1, end: 2, quote: '后', at: 0);
    expect(resolveHighlight('皇后後來', queen, hant: dict), same(queen));
    expect(resolveHighlight('这是皇后後來', queen, hant: dict)?.start, 3);
    final later = queen.copyWith(start: 2, end: 4, quote: '後來');
    expect(resolveHighlight('引子皇后后来', later, hant: dict)?.start, 4);
    expect(placeHighlights('皇后后来', [queen, later], hant: dict).map((h) => h.start), [1, 2]);
  });

  const ink = ReplaceRule(id: 'ink', aid: 'a', kind: RuleKind.color, pattern: '猫', replacement: '');
  const global = ReplaceRule(id: 'global', kind: RuleKind.color, pattern: '猫(?=书)', replacement: '');
  test('清除单词字色后继续屏蔽本书多词规则，其他词仍照常着色', () async {
    await ReplaceRules.save([ink, ink.copyWith(id: 'group', pattern: '猫|狗')]);
    await ReplaceRules.clearBookColor(ink, '猫', text: '猫和狗', range: (0, 1));
    expect(ReplaceRules.allView().first.enabled, isFalse);
    expect(ReplaceRules.marks('猫和狗', null, 'a', RuleKind.color).single.start, 2);
  });
  test('繁体选词命中原始规则，依赖上下文的全局着色在取消后保持屏蔽', () async {
    await ReplaceRules.save([ink, global, note]);
    final local = ReplaceRules.selectionRule('a', RuleKind.color, '貓', hant: hant)!;
    expect((local.id, local.pattern), ('ink', '猫'));
    expect(ReplaceRules.selectionRule('a', RuleKind.highlight, '貓', hant: hant)?.id, 'h');
    await ReplaceRules.clearBookColor(local, '貓', text: '小貓書', range: (1, 2), hant: hant);
    final rules = ReplaceRules.traditionalView(hant);
    expect(ReplaceRules.allView().first.pattern, '猫');
    expect(ReplaceRules.allView().first.enabled, isFalse);
    expect(ReplaceRules.marks('小貓書', rules, 'a', RuleKind.color), isEmpty);
    expect(ReplaceRules.marks('小貓書', rules, 'other', RuleKind.color).single.rule.id, 'global');
  });

  test('全局字色只复用同一正文和同一版本的规则结果，切换正文、编辑规则、释放缓存后失效', () async {
    await ReplaceRules.save([global]);
    Mark? at(String text) => ReplaceRules.globalColorAt(text, 0, 1, ReplaceRules.allView());
    final first = at('猫书');
    expect(first, isNotNull);
    expect(at('猫书'), same(first));
    expect(at('猫咪'), isNull);
    final second = at('猫书');
    ReplaceRules.clearColorCache();
    expect(at('猫书'), isNot(same(second)));
    await ReplaceRules.save([global.copyWith(pattern: '猫(?=咪)')]);
    expect(at('猫书'), isNull);
    expect(at('猫咪')?.rule.id, 'global');
  });

  group('朗读会话', () {
    const one = '第一句话在这一页。';
    const two = '第二句话在下一页。';
    const three = '第三句话在最后一页。';
    const body = '$one$two$three';
    late _Engine engine;
    late _Notice notice;
    late ReaderTtsController tts;
    late List<Object?> errors;
    late DateTime now;
    late Completer<String?> next;
    late int advances;

    setUp(() {
      now = DateTime(2026, 1, 1);
      engine = _Engine();
      notice = _Notice();
      errors = [];
      next = Completer<String?>();
      advances = 0;
      tts = ReaderTtsController(
        engine: engine,
        notice: notice,
        readPrefs: () => const ReaderPrefs(ttsAutoNext: true, ttsVoice: 'test'),
        now: () => now,
        onError: errors.add,
        requestNotificationPermission: () {},
        resolveNoticeMeta: () async => (book: '书', chapter: '第$advances章', cover: null),
        onAdvanceChapter: () async {
          advances++;
          return advances == 1 ? next.future : three;
        },
      );
    });
    tearDown(() => tts.dispose());

    test('语言设置期间暂停并立即恢复，等语速、音调和音色全部应用后只发声一次', () async {
      final gate = engine.languageGate = Completer<void>();
      final opening = tts.start(body);
      await Future<void>.delayed(Duration.zero);
      expect(engine.settings, ['language']);
      tts.pause();
      tts.resume();
      await Future<void>.delayed(Duration.zero);
      expect(engine.spoken, isEmpty);
      gate.complete();
      await opening;
      await Future<void>.delayed(Duration.zero);
      expect(engine.settings, ['language', 'rate', 'pitch', 'voice']);
      expect(engine.spoken, [one]);
    });

    for (final method in ['setLanguage', 'setSpeechRate', 'setPitch', 'setVoice']) {
      testWidgets('系统 $method 返回失败码时只报告一次并停止朗读', (t) async {
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final calls = <String>[];
        messenger.setMockMethodCallHandler(const MethodChannel('flutter_tts'), (call) async {
          calls.add(call.method);
          if (call.method == 'getVoices') return [];
          return call.method == method ? 0 : 1;
        });
        final controller = ReaderTtsController(
          notice: notice, onError: errors.add, readPrefs: () => const ReaderPrefs(ttsVoice: 'test'), requestNotificationPermission: () {},
        );
        addTearDown(controller.dispose);
        expect(await controller.start(body), isFalse);
        expect(errors.single, isStateError);
        expect(calls, isNot(contains('speak')));
        expect(controller.isSpeaking, isFalse);
      });
    }

    testWidgets('系统停止回执到达前不发新句，新句开始前的旧完成事件无效', (t) async {
      const channel = MethodChannel('flutter_tts');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final stopped = Completer<int>();
      final ack = Completer<int>();
      final spoken = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'stop') return stopped.future;
        if (call.method == 'speak') {
          spoken.add(call.arguments as String);
          if (spoken.length == 2) return ack.future;
        }
        return 1;
      });
      Future<void> event(String name) async {
        await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(MethodCall('speak.$name')), null);
        await t.idle();
      }
      final controller = ReaderTtsController(notice: notice, onError: errors.add, requestNotificationPermission: () {});
      addTearDown(controller.dispose);
      await controller.start(body);
      await event('onStart');
      controller.pause();
      controller.resume();
      await event('onComplete');
      expect(spoken, [one]);
      stopped.complete(1);
      await t.idle();
      expect(spoken, [one, one]);
      await event('onComplete');
      ack.complete(1);
      await event('onComplete');
      expect(controller.sentenceIndex, 0);
      await event('onStart');
      await event('onComplete');
      expect(spoken, [one, one, two]);
      expect(errors, isEmpty);
    });

    for (final dispose in [false, true]) {
      testWidgets('${dispose ? '销毁阅读器' : '停止朗读'}时同步释放插件回调，不等待系统停止回执', (t) async {
        final ack = Completer<int>();
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(const MethodChannel('flutter_tts'), (call) async => call.method == 'stop' ? ack.future : 1);
        final plugin = FlutterTts();
        final controller = ReaderTtsController(engine: FlutterTtsEngine(plugin), notice: notice, requestNotificationPermission: () {});
        addTearDown(controller.dispose);
        await controller.start(body);
        expect(plugin.startHandler, isNotNull);
        expect(plugin.completionHandler, isNotNull);
        if (dispose) {
          controller.dispose();
        } else {
          unawaited(controller.stop());
        }
        expect(plugin.startHandler, isNull);
        expect(plugin.completionHandler, isNull);
        expect(plugin.errorHandler, isNull);
        ack.complete(1);
        await t.idle();
      });
    }

    for (final stopAtEnd in [false, true]) {
      testWidgets('末句结束优先执行手动翻回，随后才按设置${stopAtEnd ? '章末停止' : '自动续章'}', (t) async {
        next = Completer<String?>();
        await tts.start(body, fromOffset: body.indexOf(three));
        if (stopAtEnd) tts.setSleepOption(-1);
        tts.beginUserNavigation();
        tts.onUserOffsetChanged(one.length, currentText: () => body);
        await t.pump(const Duration(milliseconds: 200));
        engine.complete();
        await t.idle();
        expect(advances, 0);
        expect(engine.spoken, [three, two]);
        expect(tts.isFollowing, isTrue);
        engine.complete();
        await t.pump(const Duration(milliseconds: 600));
        expect(engine.spoken, [three, two, three]);
        engine.complete();
        expect(advances, stopAtEnd ? 0 : 1);
        if (!stopAtEnd) next.complete(null);
        await t.idle();
        expect(tts.isSpeaking, isFalse);
      });
    }

    testWidgets('末句结束时待跳转正文已变化，忽略过期位置并正常续章', (t) async {
      next = Completer<String?>();
      await tts.start(body, fromOffset: body.indexOf(three));
      tts.onUserOffsetChanged(0, currentText: () => '新正文');
      engine.complete();
      expect(advances, 1);
      next.complete(two);
      await t.pump(const Duration(milliseconds: 600));
      expect(engine.spoken, [three, two]);
    });

    testWidgets('手动翻页后 200ms 自然换句，等待期间不拉回，600ms 后仍从目标句续读', (t) async {
      await tts.start(body);
      tts.beginUserNavigation();
      tts.onUserOffsetChanged(body.indexOf(three), currentText: () => body);
      await t.pump(const Duration(milliseconds: 200));
      engine.complete();
      await t.pump(const Duration(milliseconds: 399));
      expect(tts.isFollowing, isFalse);
      expect(engine.spoken, [one, two]);
      await t.pump(const Duration(milliseconds: 1));
      expect(engine.spoken, [one, two, three]);
      expect(tts.isFollowing, isTrue);
    });

    for (final early in [true, false]) {
      test('自动切章暂停，加载${early ? '前' : '后'}恢复，从下一章首句开始且只请求一次', () async {
        await tts.start(one);
        engine.complete();
        tts.pause();
        if (early) tts.resume();
        expect(advances, 1);
        next.complete('$two$three');
        await Future<void>.delayed(Duration.zero);
        if (!early) {
          expect(tts.isPaused, isTrue);
          expect(engine.spoken, [one]);
          expect(tts.text, '$two$three');
          expect(notice.playing, isFalse);
          tts.resume();
        }
        await Future<void>.delayed(Duration.zero);
        expect(tts.sentenceIndex, 0);
        expect(engine.spoken, [one, two]);
        expect(advances, 1);
        expect(notice.playing, isTrue);
      });
    }

    test('切章后手动启动新会话，旧章节返回时既不播报也不覆盖', () async {
      await tts.start(one);
      engine.complete();
      await tts.stop();
      await tts.start(three);
      next.complete(two);
      await Future<void>.delayed(Duration.zero);
      expect(tts.text, three);
      expect(engine.spoken, [one, three]);
      expect(errors, isEmpty);
    });

    test('暂停中续章失败也收起通知，停止会话并上报一次', () async {
      await tts.start(one);
      engine.complete();
      tts.pause();
      next.completeError(StateError('chapter'));
      await Future<void>.delayed(Duration.zero);
      expect(tts.isSpeaking, isFalse);
      expect(errors.single, isStateError);
      expect(notice.hides, 1);
    });

    for (final failure in ['language', 'voice', 'speak', 'next', 'pause', 'skip', 'prefs', 'resume', 'stop']) {
      test('$failure 异常清空播放状态、定时、高亮和通知', () async {
        tts.setSleepOption(1);
        if (['language', 'voice', 'speak'].contains(failure)) {
          engine.failure = failure;
          expect(await tts.start(body), isFalse);
        } else {
          await tts.start(body);
          switch (failure) {
            case 'next':
              engine.failure = 'speak';
              engine.complete();
            case 'pause':
              engine.failure = 'stop';
              tts.pause();
            case 'skip':
              engine.failure = 'stop';
              tts.skip(1);
            case 'prefs':
              engine.failure = 'pitch';
              tts.syncPrefs();
            case 'resume':
              tts.pause();
              engine.failure = 'speak';
              tts.resume();
            case 'stop':
              engine.failure = 'stop';
              await tts.stop();
          }
        }
        await Future<void>.delayed(Duration.zero);
        expect(errors.single, isStateError);
        expect(tts.isSpeaking, isFalse);
        expect(tts.isPaused, isFalse);
        expect(tts.highlight.value, isNull);
        expect(tts.sleepState.value.enabled, isFalse);
        expect(tts.text, isEmpty);
        expect(notice.hides, 1);
        expect(notice.playing, isNull);
      });
    }

    test('过期的发声 Future、完成和错误回调均不影响新会话', () async {
      final delayed = Completer<void>();
      engine.onSpeak = (text) => text == one ? delayed.future : Future.value();
      final old = tts.start(one);
      await Future<void>.delayed(Duration.zero);
      final oldError = engine.fail, oldComplete = engine.complete;
      await tts.start(two);
      delayed.completeError(StateError('old'));
      oldComplete();
      oldError('old event');
      await old;
      expect(errors, isEmpty);
      expect(tts.isListening, isTrue);
      expect(tts.text, two);
      expect(advances, 0);
    });

    testWidgets('开始 1200ms 内区分跟读和手动翻页，手动停稳 600ms 后续读', (t) async {
      await tts.start(body);
      tts.onUserOffsetChanged(one.length, currentText: () => body, autoFollow: true);
      await t.pump(const Duration(milliseconds: 600));
      expect(engine.spoken, [one]);
      tts.beginUserNavigation();
      expect(tts.isFollowing, isFalse);
      tts.onUserOffsetChanged(one.length, currentText: () => body);
      await t.pump(const Duration(milliseconds: 599));
      expect(engine.spoken, [one]);
      await t.pump(const Duration(milliseconds: 1));
      expect(engine.spoken, [one, two]);
    });

    for (final action in ['切句', '暂停', '重启', '自动切章', '正文改变']) {
      testWidgets('手动翻页等待期间$action，不执行旧位置跳转', (t) async {
        await tts.start(body, fromOffset: action == '自动切章' ? body.indexOf(three) : 0);
        var calls = 0;
        tts.onUserOffsetChanged(body.indexOf(three), currentText: () { calls++; return body; });
        switch (action) {
          case '切句':
            tts.skip(1);
          case '暂停':
            tts.pause();
          case '重启':
            await tts.start(body);
          case '自动切章':
            engine.complete();
            next.complete(body);
          case '正文改变':
            tts.syncText(two);
        }
        await t.pump(const Duration(seconds: 1));
        expect(calls, 0);
      });
    }

    test('正文相同不中断，替换和繁体转换重分句，暂停时仅重定位', () async {
      await tts.start(body, fromOffset: one.length);
      tts.syncText(String.fromCharCodes(body.codeUnits));
      expect(engine.stops, 0);
      expect(engine.spoken, [two]);
      tts.syncText('新增了完整的一句话。$body');
      await Future<void>.delayed(Duration.zero);
      expect(tts.sentenceIndex, 2);
      expect(engine.spoken.last, two);
      tts.pause();
      tts.syncText('新增了完整的一句話。$one第二句話在下一頁。$three');
      expect(engine.spoken, [two, two]);
      tts.resume();
      await Future<void>.delayed(Duration.zero);
      expect(engine.spoken.last, '第二句話在下一頁。');
      tts.syncText('   ');
      expect(tts.isSpeaking, isFalse);
    });

    test('定时到点即过期，未开始时清除旧定时，播放和暂停状态均按时停止', () async {
      tts.setSleepOption(1);
      now = now.add(const Duration(minutes: 1));
      expect(await tts.start(body), isTrue);
      expect(tts.sleepState.value.enabled, isFalse);
      tts.setSleepOption(1);
      now = now.add(const Duration(minutes: 1));
      engine.complete();
      expect(tts.isSpeaking, isFalse);
      expect(engine.spoken, [one]);
      await tts.start(body);
      tts.setSleepOption(1);
      tts.pause();
      now = now.add(const Duration(minutes: 1));
      tts.checkSleepTimer();
      expect(tts.isSpeaking, isFalse);
      expect(tts.sleepState.value.enabled, isFalse);
    });
  });

  for (final mode in [0, 1]) {
    test('自动阅读模式 $mode 等待章节时冻结，加载失败暂停，重试后手动恢复', () {
      var actions = 0;
      final auto = ReaderAutoScrollController(
        initialMode: mode,
        initialTurnSeconds: 4,
        onScrollStep: (_) { actions++; return AutoScrollStep.scrolled; },
        onTurnNext: () { actions++; return true; },
      );
      addTearDown(auto.dispose);
      auto.start();
      auto.stepDelta(const Duration(seconds: 2));
      final before = actions;
      final progress = auto.progress.value;
      auto.setChapter(AutoScrollChapter.loading);
      auto.stepDelta(const Duration(seconds: 20));
      expect(actions, before);
      expect(auto.progress.value, progress);
      auto.setChapter(AutoScrollChapter.failed);
      expect(auto.isPaused, isTrue);
      auto.resume();
      expect(auto.isRunning, isFalse);
      auto.setChapter(AutoScrollChapter.ready);
      expect(auto.isPaused, isTrue);
      auto.resume();
      auto.stepDelta(const Duration(seconds: 2));
      expect(actions, before + 1);
    });
  }

  for (final mode in [0, 1]) {
    testWidgets('从书签预览不改原进度，移动后才提交预览章节（模式 $mode）', (t) async {
      await t.runAsync(() => box.put('progress:a', ['3', 528, 123]));
      await t.runAsync(() => ReadingHistory.record('a', '旅行', '', '3', '第3章'));
      await _reader(t, mode: mode, incognito: false, offset: 422, size: const Size(450, 420));
      await _drainIo(t);
      expect(ReadingProgress.of('a')?.cid, '3');
      expect(box.get('progress:a'), ['3', 528, 123]);
      expect(ReadingHistory.latest().single.cid, '3');
      expect(box.get('stats:chapters'), isNull);
      await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await t.pumpAndSettle();
      expect(ReadingProgress.of('a')?.cid, '1');
      expect(ReadingProgress.of('a')?.offset, greaterThan(422));
      expect(ReadingHistory.latest().single.cid, '1');
      expect(box.get('stats:chapters'), 1);
      await _close(t);
    });
  }

  testWidgets('书签预览未移动就退出，继续阅读仍指向原章节，历史时间不变', (t) async {
    await t.runAsync(() => ReadingHistory.record('a', '旅行', '', '3', '第3章'));
    final previous = box.get('history2');
    await _reader(t, incognito: false, offset: 422);
    await _menu(t);
    await _close(t);
    expect(box.get('history2'), previous);
  });

  testWidgets('书签预览直接切章，仅把新章写入进度和历史', (t) async {
    await _reader(t, incognito: false, offset: 422);
    await t.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    await _drainIo(t);
    expect(ReadingHistory.latest().single.cid, '2');
    expect(ReadingProgress.of('a')?.cid, '2');
    expect(box.get('stats:chapters'), 1);
    await _close(t);
  });

  const copyright = '因版权问题，文库不再提供本章。';
  Wenku8Client chapterClient(_PendingPage network) {
    final client = Wenku8Client(
      baseUrl: () => 'https://example.test', charset: () => CharsetType.gbk, headers: const {},
      dio: Dio()..httpClientAdapter = network,
    );
    addTearDown(() => client.dio.close(force: true));
    return client;
  }

  ResponseBody chapterResponse(String text) => ResponseBody.fromBytes(const GbkCodec(allowInvalid: true).encode('<div id="content">$text</div>'), 200);

  Future<Chapter> loadChapter(String aid, String cid, String response) {
    final network = _PendingPage()..reply.complete(chapterResponse(response));
    final container = ProviderContainer(retry: (_, _) => null, overrides: [
      wenku8ClientProvider.overrideWithValue(chapterClient(network)),
      wenku8UrlsProvider.overrideWithValue(const Wenku8Urls('https://example.test', CharsetType.gbk)),
    ]);
    addTearDown(container.dispose);
    return container.listen(chapterProvider((aid, cid)).future, (_, _) {}).read();
  }

  test('单书替换仅改写指定书的正文，全局规则保持原有顺序', () async {
    await ReplaceRules.save(const [
      ReplaceRule(id: 'before', pattern: '初名', replacement: '原名'),
      ReplaceRule(id: 'local', aid: '41', pattern: '原名', replacement: '别名'),
      ReplaceRule(id: 'after', pattern: '别名', replacement: '新名'),
    ]);
    expect((await loadChapter('41', '1', '初名登场。')).text.trim(), '新名登场。');
    expect((await loadChapter('42', '1', '初名登场。')).text.trim(), '原名登场。');
    expect(ReplaceRules.apply('初名'), '原名');
  });

  testWidgets('未装扩展时接管预取返回的版权提示，既不缓存也不更新进度和历史', (t) async {
    await t.runAsync(ChapterCache.ensureTextReady);
    final network = _PendingPage();
    await _reader(t, client: chapterClient(network), incognito: false);
    expect(network.sent, ['2']);
    _body(t).onNext!();
    await t.pump();
    network.reply.complete(chapterResponse(copyright));
    await t.pumpAndSettle();
    await _drainIo(t);
    expect(network.sent, ['2']);
    expect(_body(t).chapter.locked, isTrue);
    expect(ChapterCache.has('a', '2'), isFalse);
    expect(ReadingProgress.of('a')?.cid, '1');
    expect(ReadingHistory.latest().single.cid, '1');
    expect(ReadState.isRead('a', '2'), isFalse);
    await _close(t);
  });

  test('未装扩展时旧缓存中的版权提示也受限，带插图的正文仍可阅读', () async {
    await ChapterCache.put('old', '1', Content(text: copyright, images: []));
    await ChapterCache.put('old', '2', Content(text: copyright, images: ['https://example.test/cover.jpg']));
    expect((await loadChapter('old', '1', copyright)).locked, isTrue);
    expect((await loadChapter('old', '2', copyright)).locked, isFalse);
  });

  test('关闭扩展时新请求命中扩展的受限提示也不写入缓存', () async {
    await UnlockAddonStore.save(UnlockAddonConfig.fromJson({
      'schema': 1, 'name': '测试', 'match': {'equalsIgnoreCase': ['placeholder']},
      'fullText': {'urlTemplates': ['https://example.test/{{aid}}'], 'charset': 'utf-8'},
    }));
    await box.put('p.unlock.enabled', false);
    expect((await loadChapter('addon', '1', 'placeholder')).locked, isTrue);
    expect(ChapterCache.has('addon', '1'), isFalse);
  });

  testWidgets('翻入静默预取的章节，共用在途请求并启用前台验证', (t) async {
    await t.runAsync(ChapterCache.ensureTextReady);
    final network = _PendingPage();
    final client = Wenku8Client(
      baseUrl: () => 'https://example.test', charset: () => CharsetType.gbk, headers: const {},
      dio: Dio()..httpClientAdapter = network,
      challengeFallback: (_, {referer}) async => '<div id="content">${'验证完成后的正文。' * 50}</div>',
    );
    addTearDown(() => client.dio.close(force: true));
    await _reader(t, client: client);
    expect(network.sent, ['2']);
    _body(t).onNext!();
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    // 让上一次真实 Hive 写入的完成回调先返回，再把 403 交给已接管请求的前台。
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await t.idle();
    network.reply.complete(ResponseBody.fromString('Just a moment', 403));
    await t.pump(const Duration(milliseconds: 300));
    expect(client.fallbackCount, 1);
    await t.pumpAndSettle();
    expect(network.sent, ['2']);
    expect(_body(t).chapter.text, contains('验证完成后的正文'));
    await _close(t);
  });

  testWidgets('滚动定位尚未完成就切章，旧章末尾回调不会标记新章已读', (t) async {
    await _reader(t, mode: 0, incognito: false);
    final old = t.widget<ScrollBody>(find.byType(ScrollBody));
    old.nav!.toFraction!(1);
    await t.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    await t.pump();
    old.onEnd();
    await _drainIo(t);
    expect(ReadState.isRead('a', '2'), isFalse);
    expect(ReadingProgress.of('a')?.cid, '2');
    await _close(t);
  });

  testWidgets('受限章的加载、翻页与章末均不写进度、历史和统计', (t) async {
    await t.runAsync(() => box.put('progress:a', ['3', 528, 123]));
    await _reader(t, incognito: false, load: (_) => const Chapter(text: '受限', images: [], marks: [], locked: true));
    _body(t).onOffset(10);
    _body(t).onEnd();
    await _drainIo(t);
    expect(ReadingProgress.of('a')?.cid, '3');
    expect(ReadingHistory.latest(), isEmpty);
    expect(box.get('stats:chapters'), isNull);
    expect(ReadState.read('a'), isEmpty);
    await _close(t);
  });

  testWidgets('切章失败不覆盖原进度和历史，重试成功才提交；旧正文的迟到回调不改新章', (t) async {
    final loading = Completer<Chapter>();
    var retries = 0;
    await t.runAsync(() => box.put('progress:a', ['1', 120, 123]));
    await _reader(t, incognito: false, load: (cid) {
      if (cid == '2' && retries++ == 0) return loading.future;
      return Chapter.marked('这一章有很多段文字。' * 200, const [], 'a');
    });
    await _drainIo(t);
    final old = _body(t);
    expect(ReadingHistory.latest().single.cid, '1');
    await t.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    await t.pump();
    expect(ReadingProgress.of('a')?.offset, 120);
    final auto = t.widget<ReaderAutoTurnProgressBar>(find.byType(ReaderAutoTurnProgressBar)).controller;
    auto.start();
    auto.stepDelta(const Duration(seconds: 3));
    expect(auto.progress.value, 0);
    loading.completeError(StateError('离线'));
    await t.pumpAndSettle();
    expect(find.text('章节加载失败'), findsOneWidget);
    expect(auto.isPaused, isTrue);
    expect(ReadingProgress.of('a')?.cid, '1');
    expect(ReadingHistory.latest().single.cid, '1');
    expect(box.get('stats:chapters'), 1);
    await t.tap(find.text('重试'));
    await _drainIo(t);
    expect(ReadingHistory.latest().single.cid, '2');
    old.onOffset(888);
    old.onEnd();
    expect(ReadState.isRead('a', '2'), isFalse);
    expect(ReadingProgress.of('a')?.cid, '2');
    expect(ReadingProgress.of('a')?.offset, 0);
    expect(box.get('stats:chapters'), 2);
    await _close(t);
  });

  testWidgets('无痕模式编辑普通备注不重新拉取章节，取消高亮不丢备注', (t) async {
    final loads = <String>[];
    await t.runAsync(() => ReplaceRules.save([note]));
    await _reader(t, load: (cid) {
      loads.add(cid);
      return Chapter.marked('猫在窗边看书。', const [], 'a');
    });
    final container = ProviderScope.containerOf(t.element(find.byType(ReaderPage)));
    final held = container.listen(chapterProvider(('a', '2')), (_, _) {});
    await t.pumpAndSettle();
    final before = List.of(loads);
    expect(before, containsAll(['1', '2']));
    Future<void> open() async {
      final body = _body(t);
      body.onMark(body.chapter.marks.single);
      await t.pumpAndSettle();
    }
    await open();
    await t.enterText(find.byType(TextField), '猫的秘密');
    await t.tap(find.text('保存'));
    await _drainIo(t);
    expect(RuleNotes.get('a', 'h'), '猫的秘密');
    expect(loads, before);
    await open();
    await t.tap(find.text('取消高亮'));
    await _drainIo(t);
    expect(ReplaceRules.allView().single.enabled, isFalse);
    expect(RuleNotes.get('a', 'h'), '猫的秘密');
    expect(SyncMerge.tombs(), isEmpty);
    held.close();
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('侧栏从书签切回深层目录，淡入期间也能定位当前章', (t) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final volumes = [CatVolume(title: '卷', chapters: [for (int i = 0; i < 300; i++) CatChapter(cid: '$i', title: '第$i章')])];
    Widget panel(int tab) => MaterialApp(home: Scaffold(body: ReaderCataloguePanel(
      docked: true, aid: 'a', bookTitle: '书', volumes: volumes, currentCid: '250', scrollController: scroll, initialTab: tab,
      resolveBookmarkPage: (_, _) async => null, onSelectChapter: (_) {}, onSelectBookmark: (_) {}, onEditNote: (_) {},
    )));
    await t.pumpWidget(panel(1));
    await t.pumpAndSettle();
    await t.pumpWidget(panel(0));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('第250章'), findsOneWidget);
  });

  testWidgets('安卓窗口重挂、发送失败后重试、上层阅读页退出均恢复亮度和音量键处理', (t) async {
    const screen = MethodChannel('ark/screen');
    const keys = MethodChannel('ark/reader_volume_keys');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final brightness = <double>[], enabled = <bool>[];
    var fail = false;
    messenger.setMockMethodCallHandler(screen, (call) async {
      brightness.add(call.arguments['value'] as double);
      if (fail) throw PlatformException(code: 'detached');
      return null;
    });
    messenger.setMockMethodCallHandler(keys, (call) async {
      enabled.add(call.arguments['enabled'] as bool);
      if (fail) throw PlatformException(code: 'detached');
      return null;
    });
    Future<void> send(MethodChannel channel, String method) async {
      await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(MethodCall(method)), null);
      await t.pumpAndSettle();
    }
    await t.runAsync(() => box.putAll({'r.customBrightness': true, 'r.brightness': 0.72, 'r.volumeKeys': true}));
    await _reader(t);
    expect(brightness.last, 0.72);
    expect(enabled.last, isTrue);
    brightness.clear();
    enabled.clear();
    fail = true;
    await send(screen, 'onWindowAttached');
    expect(brightness, [0.72]);
    expect(enabled, [true]);
    fail = false;
    await _menu(t);
    expect(brightness, [0.72, 0.72]);
    expect(enabled, [true, true]);
    await _menu(t);
    final navigator = Navigator.of(t.element(find.byType(ReaderPage)));
    unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => ReaderPage(aid: 'a', cid: '2', ttsNotice: _Notice()))));
    await t.pumpAndSettle();
    brightness.clear();
    enabled.clear();
    navigator.pop();
    await t.pumpAndSettle();
    expect(brightness.last, 0.72);
    expect(enabled.last, isTrue);
    final before = _body(t).nav!.page.value.$1;
    await send(keys, 'volumeDown');
    expect(_body(t).nav!.page.value.$1, before + 1);
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('安卓平板书签打开正确侧栏，切换和再次选择也同步，菜单切章恢复沉浸', (t) async {
    final modes = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setEnabledSystemUIMode') modes.add(call.arguments);
      return null;
    });
    await _reader(t);
    await _menu(t);
    Future<void> action(String label) async {
      await t.tap(find.descendant(of: find.byKey(const ValueKey('reader_mac_progress')), matching: find.text(label)));
      await t.pumpAndSettle();
    }
    int tab() => t.widget<TabBar>(find.byType(TabBar)).controller!.index;
    await action('书签');
    expect(tab(), 1);
    expect(find.text('还没有书签'), findsOneWidget);
    await action('目录');
    expect(tab(), 0);
    await t.tap(find.descendant(of: find.byType(TabBar), matching: find.text('备注')));
    await t.pumpAndSettle();
    expect(tab(), 3);
    await action('书签');
    expect(tab(), 1);
    expect(modes.last, 'SystemUiMode.edgeToEdge');
    await action('下一章');
    expect(modes.last, 'SystemUiMode.immersiveSticky');
    expect(_body(t).title, '第2章');
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Windows Ctrl 方括号和 Alt 方向键导航历史，其他修饰组合不触发裸键，帮助与统计可用', (t) async {
    await _reader(t);
    Future<void> combo(LogicalKeyboardKey modifier, LogicalKeyboardKey key) async {
      await t.sendKeyDownEvent(modifier);
      await t.sendKeyEvent(key);
      await t.sendKeyUpEvent(modifier);
      await t.pumpAndSettle();
    }
    await combo(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.bracketRight);
    await combo(LogicalKeyboardKey.altLeft, LogicalKeyboardKey.bracketRight);
    await combo(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.arrowRight);
    expect(_body(t).title, '第1章');
    expect(_body(t).nav!.page.value.$1, 0);
    await t.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    await t.pumpAndSettle();
    expect(_body(t).title, '第2章');
    await combo(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.bracketLeft);
    expect(_body(t).title, '第1章');
    await combo(LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowRight);
    expect(_body(t).title, '第2章');
    await combo(LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.slash);
    expect(find.textContaining('Ctrl+]'), findsOneWidget);
    expect(find.textContaining('⌘'), findsNothing);
    await t.tap(find.text('关闭'));
    await t.pumpAndSettle();
    await _menu(t);
    await t.tap(find.byKey(const ValueKey('reader_windows_stats')));
    await t.pumpAndSettle();
    expect(find.byType(ReaderStatsDialog), findsOneWidget);
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Mac 侧栏动画各帧复用目录和曲线，悬停在自动阅读条不收起菜单', (t) async {
    await _reader(t);
    await _menu(t);
    await t.tap(find.byKey(const ValueKey('reader_sidebar_toggle')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    final panel = t.widget<ReaderCataloguePanel>(find.byType(ReaderCataloguePanel));
    final side = find.byKey(const ValueKey('reader_floating_sidebar'));
    Animation<double> curve() => t.widget<FadeTransition>(find.descendant(of: side, matching: find.byType(FadeTransition)).first).opacity;
    final first = curve();
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 24));
      expect(t.widget<ReaderCataloguePanel>(find.byType(ReaderCataloguePanel)), same(panel));
      expect(curve(), same(first));
    }
    await t.pumpAndSettle();
    await t.tapAt(const Offset(900, 400));
    await t.pumpAndSettle();
    expect(side, findsNothing);
    final auto = t.widget<ReaderAutoTurnProgressBar>(find.byType(ReaderAutoTurnProgressBar)).controller;
    auto.start();
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(500, 400));
    await mouse.moveTo(const Offset(500, 1));
    await t.pumpAndSettle();
    final bar = find.descendant(of: find.byKey(const ValueKey('reader_mac_bottom')), matching: find.byType(ReaderAutoScrollBar));
    await mouse.moveTo(t.getCenter(bar));
    await t.pump(const Duration(milliseconds: 1100));
    await t.pumpAndSettle();
    expect(bar, findsOneWidget);
    await mouse.moveTo(const Offset(500, 400));
    await t.pump(const Duration(milliseconds: 1100));
    await t.pumpAndSettle();
    expect(bar, findsNothing);
    await mouse.removePointer();
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('统计计入本书规则备注和摘录，排除无对应规则、其他书和变色规则，800×360 不溢出', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(800, 360);
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      await ReplaceRules.save([note.copyWith(enabled: false), note.copyWith(id: 'g', aid: ''), note.copyWith(id: 'b', aid: 'b'), ink]);
      for (final id in ['h', 'g', 'b', 'ink', 'orphan']) {
        await RuleNotes.set('a', id, '备注');
      }
      await HighlightStore.add(aid: 'a', cid: '1', chapter: '', start: 0, end: 1, quote: '猫');
    });
    final stats = BookStats.load('a', totalChapters: 3);
    expect(stats.notes, 3);
    await t.pumpWidget(ProviderScope(child: MaterialApp(home: ReaderStatsDialog(
      stats: stats, aid: 'a', title: '很长的书名' * 10, author: '作者', cover: '', progress: 0.3,
      palette: const ReaderPalette(Colors.white, Colors.black), accent: Colors.blue,
    ))));
    await t.pumpAndSettle();
    expect(find.text('阅读统计'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    testWidgets('$platform 选中同页重复词的第二处，摘录使用真实选区', (t) async {
      const text = 'Anna 见到了 Anna。';
      await _reader(t, load: (_) => Chapter.marked(text, const [], 'a'));
      final paragraph = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(text));
      final render = t.renderObject<RenderParagraph>(paragraph.first);
      final at = text.lastIndexOf('Anna');
      final bounds = render.getBoxesForSelection(TextSelection(baseOffset: at, extentOffset: at + 4)).first.toRect();
      final point = render.localToGlobal(bounds.center);
      if (platform == TargetPlatform.android) {
        await t.longPressAt(point);
      } else {
        final drag = await t.startGesture(render.localToGlobal(bounds.centerLeft + const Offset(1, 0)), kind: PointerDeviceKind.mouse);
        await drag.moveTo(render.localToGlobal(bounds.centerRight - const Offset(1, 0)));
        await drag.up();
        await t.tapAt(point, kind: PointerDeviceKind.mouse, buttons: 2);
      }
      await t.pumpAndSettle();
      await t.tap(find.text('划线摘录'));
      await _drainIo(t);
      expect(HighlightStore.all().single.start, at);
      await _close(t);
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets('Mac 右键在重复词的第二处加书签，清除选区后仍保存选中位置', (t) async {
    const text = 'Anna 见到了 Anna。';
    await _reader(t, load: (_) => Chapter.marked(text, const [], 'a'));
    final paragraph = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(text));
    final render = t.renderObject<RenderParagraph>(paragraph.first);
    final at = text.lastIndexOf('Anna');
    final bounds = render.getBoxesForSelection(TextSelection(baseOffset: at, extentOffset: at + 4)).first.toRect();
    await t.tapAt(render.localToGlobal(bounds.center), kind: PointerDeviceKind.mouse, buttons: 2);
    await t.pumpAndSettle();
    await t.tap(find.text('加书签'));
    await _drainIo(t);
    expect(Bookmarks.all().single.offset, at);
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('阅读器下拉加书签保留插图页号，不截到正文末尾', (t) async {
    final text = '章内有两张插图。' * 1600;
    await _reader(t, load: (_) => Chapter.marked(text, const ['https://example.test/1', 'https://example.test/2'], 'a'));
    for (final page in [1, 2]) {
      _body(t).onOffset(text.length + page);
      expect(_body(t).marked!(), isFalse);
      _body(t).onPullDown!();
      await _drainIo(t);
      expect(_body(t).marked!(), isTrue);
    }
    expect(Bookmarks.all().map((b) => b.offset), [text.length + 2, text.length + 1]);
    await _close(t);
  });

  testWidgets('菜单开合复用同距取前的划线位置，内存清理、编辑、替换快照和删除后重新定位', (t) async {
    const entry = HighlightEntry(id: 'h', aid: 'a', cid: '1', chapter: '', start: 2, end: 3, quote: '猫', at: 1);
    await t.runAsync(() => HighlightStore.upsert(entry));
    await _reader(t, size: const Size(400, 750), load: (_) => const Chapter(text: '猫甲乙丙猫。', images: [], marks: []));
    final first = _body(t).userHighlights;
    expect(first.single.start, 0);
    await _menu(t);
    expect(_body(t).userHighlights, same(first));
    expect(first.clear, throwsUnsupportedError);

    clearReaderBookmarkCaches();
    await _menu(t);
    expect(_body(t).userHighlights, isNot(same(first)));
    expect(_body(t).userHighlights.single.start, 0);
    await t.runAsync(() => HighlightStore.upsert(entry.copyWith(note: '新笔记', color: 3)));
    await t.pumpAndSettle();
    final edited = _body(t).userHighlights.single;
    expect((edited.start, edited.color, edited.note), (0, 3, '新笔记'));
    expect(HighlightStore.byId('h')!.start, 2);
    final paragraph = t.renderObject<RenderParagraph>(find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText() == '猫甲乙丙猫。').first);
    expect(paragraph.text.getSpanForPosition(const TextPosition(offset: 0))?.style?.decoration, TextDecoration.underline);
    final glyph = paragraph.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 1)).first;
    await t.tapAt(paragraph.localToGlobal(glyph.toRect().center));
    await t.pumpAndSettle();
    expect(find.text('新笔记'), findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();

    // 整体换入快照，即使没有收到 changes 通知，也要按新列表定位。
    await t.runAsync(() => box.put('highlights', [entry.copyWith(start: 3, end: 4).toMap()]));
    await _menu(t);
    expect(_body(t).userHighlights.single.start, 4);
    await t.runAsync(() => HighlightStore.remove('h'));
    await t.pumpAndSettle();
    expect(_body(t).userHighlights, isEmpty);
    await _close(t);
  });

  testWidgets('同一正文的相邻章按书章和当前词典定位，词典替换或卸载时不沿用旧划线', (t) async {
    addTearDown(Hant.unload);
    await t.runAsync(() async {
      await HighlightStore.add(aid: 'b', cid: '1', chapter: '', start: 1, end: 2, quote: '猫');
      await HighlightStore.add(aid: 'a', cid: '2', chapter: '', start: 0, end: 1, quote: '貓');
    });
    const chapter = Chapter(text: '小猫和小狗。', images: [], marks: []);
    await _reader(t, load: (_) => chapter);
    final container = ProviderScope.containerOf(t.element(find.byType(ReaderPage)));
    final held = container.listen(chapterProvider(('a', '2')), (_, _) {});
    await t.pumpAndSettle();
    bool marked(int offset) {
      final span = _body(t).nextChapter!.spanOf(offset, offset + 1);
      return span.getSpanForPosition(const TextPosition(offset: 0))?.style?.decoration == TextDecoration.underline;
    }

    await _menu(t);
    expect(_body(t).userHighlights, isEmpty);
    expect(marked(1), isFalse);
    Hant.loaded = hant;
    await _menu(t);
    expect((marked(1), marked(4)), (true, false));
    Hant.loaded = Hant.parse('狗\t貓', '');
    await _menu(t);
    expect((marked(1), marked(4)), (false, true));
    Hant.unload();
    await _menu(t);
    expect(marked(4), isFalse);
    await t.runAsync(() => HighlightStore.add(aid: 'a', cid: '1', chapter: '', start: 0, end: 1, quote: '狗'));
    await t.pumpAndSettle();
    expect(_body(t).userHighlights.single.start, 4);
    expect(marked(4), isFalse);
    held.close();
    await _close(t);
  });

  testWidgets('切回简体并卸载全局词表后，原有繁体摘录仍与简体正文对齐', (t) async {
    Hant.loaded = hant;
    addTearDown(Hant.unload);
    await t.runAsync(() => HighlightStore.add(aid: 'a', cid: '1', chapter: '第一章', start: 1, end: 3, quote: '貓書'));
    var text = '小貓書。';
    await _reader(t, load: (_) => Chapter.marked(text, const [], 'a'));
    expect(_body(t).userHighlights.single.start, 1);
    text = '导语小猫书。';
    Hant.unload();
    await t.runAsync(() => ReplaceRules.save([ink]));
    await _drainIo(t);
    final placed = _body(t).userHighlights;
    expect(placed.single.start, 3);
    await _menu(t);
    expect(_body(t).userHighlights, same(placed));
    expect(HighlightStore.all().single.quote, '貓書');
    await _close(t);
  });

  testWidgets('跨章点摘录时等待目标正文并按绘制位置跳转，旧位置不写回摘录', (t) async {
    const quote = '原文所在位置';
    final text = '${'前面多了很多文字。' * 240}$quote';
    final target = Completer<Chapter>();
    await t.runAsync(() => HighlightStore.add(aid: 'a', cid: '2', chapter: '第2章', start: 2, end: 8, quote: quote));
    await _reader(t, load: (cid) => cid == '2' ? target.future : Chapter.marked('第一章正文', const [], 'a'));
    await _menu(t);
    await t.tap(find.text('目录'));
    await t.pumpAndSettle();
    await t.tap(find.descendant(of: find.byType(TabBar), matching: find.text('摘录')));
    await t.pumpAndSettle();
    await t.tap(find.text(quote));
    await t.pump();
    target.complete(Chapter.marked(text, const [], 'a'));
    await t.pumpAndSettle();
    expect(_body(t).startOffset, text.indexOf(quote));
    expect(_body(t).userHighlights.single.start, _body(t).startOffset);
    expect(HighlightStore.all().single.start, 2);
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  Future<ReaderTtsController> listen(WidgetTester t, FutureOr<Chapter> Function(String cid) load, {int mode = 1}) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('flutter_tts'), (_) async => 1);
    await _reader(t, incognito: false, load: load, mode: mode);
    await _drainIo(t);
    await _menu(t);
    await t.tap(find.byKey(const ValueKey('reader_mac_tts')));
    await t.pumpAndSettle();
    return t.widget<ReaderTtsBar>(find.byType(ReaderTtsBar).first).tts;
  }

  Future<void> completeSentence(WidgetTester t) async {
    const channel = MethodChannel('flutter_tts');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final method in ['speak.onStart', 'speak.onComplete']) {
      await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(MethodCall(method)), null);
    }
    await t.idle();
  }

  testWidgets('熄屏续章遇到受限说明，停止发声并保留上一章进度和统计', (t) async {
    final tts = await listen(t, (cid) => Chapter.marked(cid == '1' ? '第一章唯一一句。' : '章受限。', const [], 'a', locked: cid == '2'));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    try {
      await completeSentence(t);
      expect(tts.isSpeaking, isFalse);
      expect(ReadingProgress.of('a')?.cid, '1');
      expect(ReadingHistory.latest().single.cid, '1');
      expect(box.get('stats:chapters'), 1);
    } finally {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _close(t);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('熄屏续章后移至末句并定时停止，唤醒时按最新朗读进度打开', (t) async {
    const last = '最后一句读完就停止。';
    final text = '${'长篇正文的句子。' * 300}$last';
    final tts = await listen(t, (cid) => Chapter.marked(cid == '1' ? '第一章唯一一句。' : text, const [], 'a'));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    try {
      await completeSentence(t);
      tts.pause();
      tts.skip(tts.sentenceCount);
      tts.setSleepOption(-1);
      tts.resume();
      await t.idle();
      await completeSentence(t);
      expect(tts.isSpeaking, isFalse);
      expect(ReadingProgress.of('a')?.offset, text.indexOf(last));
    } finally {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _drainIo(t);
    }
    expect(_body(t).startOffset, text.indexOf(last));
    expect(_body(t).nav!.page.value.$1, greaterThan(0));
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final mode in [1, 2, 3]) {
    for (final action in ['首页 PageUp', '同页定位', '拖动回弹', '取消手势', if (mode > 1) '首帧前反向翻页']) {
      testWidgets('朗读时执行「$action」后恢复跨页跟随，原页不触发延迟跳句（模式 $mode）', (t) async {
        final tts = await listen(t, (_) => Chapter.marked('第一段测试正文。' * 400, const [], 'a'), mode: mode);
        try {
          final body = _body(t);
          expect(tts.isFollowing, isTrue);
          expect(body.nav!.page.value.$1, 0);
          switch (action) {
            case '首页 PageUp':
              await t.sendKeyEvent(LogicalKeyboardKey.pageUp);
            case '同页定位':
              body.onUserInteract!();
              body.nav!.toPage!(0);
            case '首帧前反向翻页':
              await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
              await t.sendKeyEvent(LogicalKeyboardKey.pageUp);
            default:
              final drag = await t.startGesture(t.getCenter(find.byType(PagedBody)));
              await drag.moveBy(const Offset(-30, 0));
              await t.pump(const Duration(milliseconds: 100));
              await drag.moveBy(Offset(action == '拖动回弹' ? -8 : -400, 0));
              await t.pump(const Duration(milliseconds: 150));
              expect(tts.isFollowing, isFalse);
              action == '拖动回弹' ? await drag.up() : await drag.cancel();
          }
          await t.pumpAndSettle();
          expect(body.nav!.page.value.$1, 0);
          expect(tts.isFollowing, isTrue);
          tts.skip(tts.sentenceCount);
          await t.pumpAndSettle();
          expect(body.nav!.page.value.$1, greaterThan(0));
        } finally {
          await _close(t);
        }
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
    }

    testWidgets('手动翻到下一页后，等候续读不受翻页动画结束影响（模式 $mode）', (t) async {
      final tts = await listen(t, (_) => Chapter.marked('第一段测试正文。' * 400, const [], 'a'), mode: mode);
      try {
        await t.sendKeyEvent(LogicalKeyboardKey.pageDown);
        await t.pumpAndSettle();
        expect(_body(t).nav!.page.value.$1, 1);
        expect(tts.isFollowing, isFalse);
        await t.pump(const Duration(milliseconds: 600));
        expect(tts.sentenceIndex, greaterThan(0));
        expect(tts.isFollowing, isTrue);
      } finally {
        await _close(t);
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets('手动翻页后原句自然结束，等待续读期间停留在用户选择的页面', (t) async {
    final tts = await listen(t, (_) => Chapter.marked('第一段测试正文。' * 800, const [], 'a'));
    final body = _body(t);
    body.onUserInteract!();
    body.nav!.toPage!(2);
    await t.pump();
    await t.pump(const Duration(milliseconds: 200));
    await completeSentence(t);
    await t.pump();
    expect(tts.sentenceIndex, 1);
    expect(body.nav!.page.value.$1, 2);
    await t.pump(const Duration(milliseconds: 400));
    expect(tts.sentenceIndex, greaterThan(1));
    expect(body.nav!.page.value.$1, 2);
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('暂停后替换规则在前文插入多页，恢复时高亮与正在显示的页面一致', (t) async {
    const sentence = '此处是正在朗读的句子。';
    final tts = await listen(t, (_) => Chapter.marked(ReplaceRules.apply('这是第一句话的开头。$sentence'), const [], 'a'));
    tts.pause();
    tts.skip(1);
    expect(tts.sentenceIndex, 1);
    await t.runAsync(() => ReplaceRules.save([ReplaceRule(pattern: '开头', replacement: '新增正文' * 1250)]));
    await _drainIo(t);
    tts.resume();
    await t.pumpAndSettle();
    final body = _body(t);
    final page = body.nav!.page.value;
    expect(page.$2, greaterThan(2));
    expect(page.$1, page.$2 - 1);
    expect(tts.highlight.value?.$1, body.chapter.text.indexOf(sentence));
    await _close(t);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('朗读时正文变更重新分句，纯换色不重播，熄屏后成功续章才提交进度', (t) async {
    const channel = MethodChannel('flutter_tts');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final spoken = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'speak') spoken.add(call.arguments as String);
      return 1;
    });
    final target = Completer<Chapter>();
    await _reader(t, incognito: false, load: (cid) {
      if (cid == '2') return target.future;
      return Chapter.marked(ReplaceRules.apply('猫在书架上散步。'), const [], 'a');
    });
    await _drainIo(t);
    await _menu(t);
    await t.tap(find.byKey(const ValueKey('reader_mac_tts')));
    await t.pumpAndSettle();
    expect(spoken, ['猫在书架上散步。']);
    await t.runAsync(() => ReplaceRules.save([ink]));
    await _drainIo(t);
    expect(spoken, hasLength(1));
    await t.runAsync(() => ReplaceRules.save([const ReplaceRule(pattern: '猫', replacement: '小猫')]));
    await _drainIo(t);
    expect(spoken.last, '小猫在书架上散步。');
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    try {
      await completeSentence(t);
      expect(ReadingProgress.of('a')?.cid, '1');
      expect(ReadingHistory.latest().single.cid, '1');
      target.complete(Chapter.marked('这里是第二章的首句。', const [], 'a'));
      await t.idle();
      expect(spoken.last, '这里是第二章的首句。');
      expect(ReadingProgress.of('a')?.cid, '2');
      expect(ReadingHistory.latest().single.cid, '2');
    } finally {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _close(t);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}

import 'dart:async';
import 'dart:io';

import 'package:ark_novel/data/wenku8/wenku8_parser.dart';
import 'package:ark_novel/models/cat_chapter.dart';
import 'package:ark_novel/models/cat_volume.dart';
import 'package:ark_novel/models/comment_item.dart';
import 'package:ark_novel/models/content.dart';
import 'package:ark_novel/models/user_info.dart';
import 'package:ark_novel/next/book_search.dart';
import 'package:ark_novel/next/bookmarks.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/chapter_list.dart';
import 'package:ark_novel/next/characters.dart';
import 'package:ark_novel/next/data.dart';
import 'package:ark_novel/next/history.dart';
import 'package:ark_novel/next/pages/book_search_sheet.dart';
import 'package:ark_novel/next/pages/bookmarks_page.dart';
import 'package:ark_novel/next/pages/cache_book_page.dart';
import 'package:ark_novel/next/pages/characters_page.dart';
import 'package:ark_novel/next/pages/comments_page.dart';
import 'package:ark_novel/next/pages/library_pages.dart';
import 'package:ark_novel/next/pages/novel_page.dart';
import 'package:ark_novel/next/pages/report_page.dart';
import 'package:ark_novel/next/pages/rules_page.dart';
import 'package:ark_novel/next/pages/stats_page.dart';
import 'package:ark_novel/next/pages/volumes_page.dart';
import 'package:ark_novel/next/pages/wall_page.dart';
import 'package:ark_novel/next/pages/yearly_report_page.dart';
import 'package:ark_novel/next/rules.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/stats.dart';
import 'package:ark_novel/next/volumes.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive.dart';

class _Session extends SessionController {
  @override
  SessionState build() => SessionLoggedIn(UserInfo(
    avatar: '', uid: '1', username: 'test', userLevel: '', email: '', registerDate: '', contribution: '', experience: '', point: '',
    maxBookshelfNum: '', maxRecommendNum: '',
  ));
}

class _Comments extends Fake implements Api {
  final sent = Completer<void>();
  String? submitted;

  @override
  Future<List<CommentItem>> comments(String aid, int page, {CancelToken? cancelToken}) async => [];

  @override
  Future<void> sendComment(String aid, String title, String content) {
    submitted = content;
    return sent.future;
  }
}

class _Downloads extends DownloadController {
  @override
  Map<String, DownloadState> build() => {'1': const DownloadState(done: 2, total: 2)};
}

class _BrokenVolume extends Fake implements CatVolume {
  @override
  String get title => throw StateError('目录损坏');

  @override
  List<CatChapter> get chapters => [CatChapter(title: '正文', cid: 'a')];
}

CatVolume _volume(String title, List<String> cids) =>
    CatVolume(title: title, chapters: [for (final cid in cids) CatChapter(title: '章节$cid', cid: cid)]);

NovelPage _novel([List<CatVolume>? catalogue]) => NovelPage(
  Wenku8NovelDetail(
    title: '测试书', author: '作者', status: '连载中', lastUpdate: '', imgUrl: '', introduce: '', tags: const [], heat: '', trending: '', isAnimated: false,
  ),
  catalogue ?? [_volume('卷一', ['a', 'b'])],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late SessionStore store;
  late Box box;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('ark_pages_integrity');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    store = await SessionStore.open();
    await ChapterCache.open();
    await BookCharacters.ensureAvatarDirLoaded();
    box = Hive.box('session');
  });

  setUp(() async {
    await box.clear();
    await ChapterCache.remove('1', compact: false);
  });

  tearDownAll(() async {
    await Hive.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Widget app(Widget page, {Api? api, Stream<NovelPage> Function()? novel}) => ProviderScope(
    retry: (_, _) => null,
    overrides: [
      sessionStoreProvider.overrideWithValue(store),
      sessionProvider.overrideWith(_Session.new),
      if (api != null) apiProvider.overrideWithValue(api),
      novelProvider('1').overrideWith((_) => novel?.call() ?? Stream.value(_novel())),
      novelProvider('2').overrideWith((_) => Stream.value(_novel())),
      downloadProvider.overrideWith(_Downloads.new),
    ],
    child: MaterialApp(home: page),
  );

  Future<void> tapAndSave(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(target);
      await box.flush();
    });
    await tester.pumpAndSettle();
    await tester.runAsync(() => box.flush().timeout(const Duration(seconds: 3)));
    await tester.pumpAndSettle();
  }

  const original = ReplaceRule(id: 'r1', pattern: '初稿', replacement: '旧');
  const synced = ReplaceRule(id: 'r2', pattern: '同步新增', replacement: '新');

  testWidgets('规则编辑期间同步新增并重排，按原 ID 保存且保留同步内容', (tester) async {
    await tester.runAsync(() => ReplaceRules.save([original]));
    await tester.pumpWidget(app(const RulesPage()));
    await tester.runAsync(() => tester.tap(find.text('初稿')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '修订');
    await tester.runAsync(() => ReplaceRules.save([synced, original]));
    await tester.pump();
    expect(find.text('同步新增'), findsOneWidget);
    await tapAndSave(tester, find.text('保存'));
    expect(ReplaceRules.all().map((r) => (r.id, r.pattern)), [('r2', '同步新增'), ('r1', '修订')]);
    expect((box.get('sync:tomb') as Map?)?['r:r2'], isNull);
  });

  for (final deleted in [false, true]) {
    testWidgets('规则编辑期间目标被${deleted ? '删除' : '修改'}，提示冲突并保留同步结果', (tester) async {
      await tester.runAsync(() => ReplaceRules.save([original]));
      await tester.pumpWidget(app(const RulesPage()));
      await tester.runAsync(() => tester.tap(find.text('初稿')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '本地');
      await tester.runAsync(() => ReplaceRules.save([if (!deleted) original.copyWith(enabled: false)]));
      await tapAndSave(tester, find.text('保存'));
      expect(find.byType(SnackBar), findsOneWidget);
      expect(ReplaceRules.all().map((r) => (r.pattern, r.enabled)), [if (!deleted) ('初稿', false)]);
    });
  }

  testWidgets('旧行回调按 ID 切换，但拒绝删除已被修改的规则及备注', (tester) async {
    await tester.runAsync(() => ReplaceRules.save([original]));
    await tester.runAsync(() => RuleNotes.set('1', original.id, '规则备注'));
    await tester.pumpWidget(app(const RulesPage()));
    final toggle = tester.widget<Switch>(find.byType(Switch)).onChanged!;
    final remove = tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.delete_outline)).onPressed!;
    await tester.runAsync(() async {
      await ReplaceRules.save([synced, original.copyWith(replacement: '同步修改')]);
      toggle(false);
      await box.flush();
    });
    await tester.pumpAndSettle();
    expect(ReplaceRules.all().map((r) => (r.id, r.replacement, r.enabled)), [('r2', '新', true), ('r1', '同步修改', false)]);
    await tester.runAsync(() async {
      remove();
      await box.flush();
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('已被修改'), findsOneWidget);
    expect(ReplaceRules.all().map((r) => (r.id, r.replacement, r.enabled)), [('r2', '新', true), ('r1', '同步修改', false)]);
    expect(RuleNotes.get('1', original.id), '规则备注');
    expect((box.get('sync:tomb') as Map?)?['r:r1'], isNull);
  });

  testWidgets('删除回调遇到已同步删除的规则时仅提示，不再写入墓碑', (tester) async {
    await tester.runAsync(() => ReplaceRules.save([original, synced]));
    await tester.pumpWidget(app(const RulesPage()));
    final remove = tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.delete_outline).first).onPressed!;
    await tester.runAsync(() => ReplaceRules.save([synced]));
    final tomb = (box.get('sync:tomb') as Map)['r:r1'];
    remove();
    await tester.pumpAndSettle();
    expect(find.textContaining('已被删除'), findsOneWidget);
    expect(ReplaceRules.all().single.id, 'r2');
    expect((box.get('sync:tomb') as Map)['r:r1'], tomb);
  });

  Future<TestGesture> startRuleSwipe(WidgetTester tester) async {
    await tester.runAsync(() => ReplaceRules.save([original, synced]));
    await tester.pumpWidget(app(const RulesPage()));
    final drag = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('r1'))));
    await drag.moveBy(const Offset(-40, 0));
    await drag.moveBy(const Offset(-320, 0));
    await tester.pump();
    return drag;
  }

  testWidgets('左滑规则时同步删除目标，提示已删除且保留其他规则', (tester) async {
    final drag = await startRuleSwipe(tester);
    await tester.runAsync(() => ReplaceRules.save([synced]));
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();
    expect(find.textContaining('已被删除'), findsOneWidget);
    expect(ReplaceRules.all().single.id, 'r2');
  });

  testWidgets('左滑规则期间同步修改，回弹后可重新左滑删除和撤销', (tester) async {
    final drag = await startRuleSwipe(tester);
    await tester.runAsync(() => ReplaceRules.save([original.copyWith(pattern: '同步修改'), synced]));
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();
    await tester.runAsync(box.flush);
    await tester.pumpAndSettle();
    expect(find.textContaining('已被修改'), findsOneWidget);
    expect(find.text('同步修改'), findsOneWidget);
    expect((box.get('sync:tomb') as Map?)?['r:r1'], isNull);
    await tester.runAsync(() async {
      await tester.drag(find.byKey(const ValueKey('r1')), const Offset(-1000, 0));
      await box.flush();
    });
    await tester.pumpAndSettle();
    expect(ReplaceRules.all().single.id, 'r2');
    await tapAndSave(tester, find.text('撤销'));
    expect(ReplaceRules.all().first.pattern, '同步修改');
  });

  const person = BookCharacter(id: 'p', aid: '1', name: '人物甲', summary: '原简介', aliases: ['小甲']);

  Future<void> editPerson(WidgetTester tester, {BookCharacter initial = person, bool disabled = false}) async {
    await tester.binding.setSurfaceSize(const Size(800, 1500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() => BookCharacters.upsert(initial, note: '打开时笔记'));
    if (disabled) {
      final custom = ReplaceRules.all().single.copyWith(enabled: false, pattern: '甲[乙丙]', name: '自定义高亮');
      await tester.runAsync(() => ReplaceRules.save([custom]));
    }
    await tester.pumpWidget(app(const CharactersPage(aid: '1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('编辑'));
    await tester.pumpAndSettle();
  }

  for (final rename in [true, false]) {
    testWidgets('只改人物${rename ? '名称' : '别名'}时保留停用的自定义规则、绑定和笔记', (tester) async {
      await editPerson(tester, initial: person.copyWith(ruleId: '自定键'), disabled: true);
      final rules = box.get('rules');
      await tester.enterText(find.widgetWithText(TextField, rename ? '显示名称（中文名）' : '添加别名 / 昵称'), '新称呼');
      await tapAndSave(tester, find.text('保存'));
      final saved = BookCharacters.byId('1', 'p')!;
      expect(rename ? saved.name : saved.aliases.last, '新称呼');
      expect(saved.ruleId, '自定键');
      expect(BookCharacters.isHighlightActive(saved), isFalse);
      expect(BookCharacters.noteOf(saved), '打开时笔记');
      expect(box.get('rules'), rules);
      expect((box.get('sync:tomb') as Map?)?['r:自定键'], isNull);
    });
  }

  testWidgets('用户主动关闭正文高亮时仍解绑并保留人物笔记', (tester) async {
    await editPerson(tester, initial: person.copyWith(ruleId: '自定键'));
    await tester.tap(find.text('开启正文高亮'));
    await tester.pumpAndSettle();
    await tapAndSave(tester, find.text('保存'));
    final saved = BookCharacters.byId('1', 'p')!;
    expect(saved.ruleId, isEmpty);
    expect(BookCharacters.noteOf(saved), '打开时笔记');
    expect(ReplaceRules.all(), isEmpty);
    expect(box.get('sync:tomb'), contains('r:自定键'));
  });

  for (final enabled in [false, true]) {
    testWidgets('只改人物简介时保留同步${enabled ? '自定义' : '停用'}的绑定规则和原笔记键', (tester) async {
      await editPerson(tester, initial: person.copyWith(ruleId: '自定键'));
      await tester.enterText(find.widgetWithText(TextField, '原简介（Bangumi，可选）'), '本地简介');
      final custom = ReplaceRules.all().single.copyWith(enabled: enabled, pattern: '甲[乙丙]', name: '自定义高亮', color: 0xff123456);
      await tester.runAsync(() => ReplaceRules.save([custom]));
      final rules = box.get('rules');
      await tapAndSave(tester, find.text('保存'));
      final saved = BookCharacters.byId('1', 'p')!;
      expect((saved.summary, saved.ruleId), ('本地简介', '自定键'));
      expect(BookCharacters.noteOf(saved), '打开时笔记');
      expect(box.get('rules'), rules);
      expect((box.get('sync:tomb') as Map?)?['r:自定键'], isNull);
    });
  }

  test('批量删除人物按跨平台文件名保留本书和其他书仍引用的头像，最后一处删除才清理', () async {
    final name = await BookCharacters.saveLocalAvatar('p', Uint8List.fromList([1, 2, 3]));
    final file = BookCharacters.localAvatarFileSync(name)!;
    await BookCharacters.upsert(person.copyWith(localAvatar: 'old/$name'));
    await BookCharacters.upsert(person.copyWith(id: 'q', localAvatar: name));
    await BookCharacters.upsert(person.copyWith(aid: '2', localAvatar: 'C:\\backup\\$name'));
    await BookCharacters.deleteMany('1', {'p'});
    expect(file.existsSync(), isTrue);
    await BookCharacters.delete('1', 'q');
    expect(file.existsSync(), isTrue);
    await BookCharacters.deleteLocalAvatar(name);
    expect(BookCharacters.localAvatarFileSync(name)?.path, file.path);
    await BookCharacters.delete('2', 'p');
    expect(file.existsSync(), isFalse);
    expect(BookCharacters.localAvatarFileSync(name), isNull);
  });

  for (final deleted in [false, true]) {
    testWidgets('人物详情开启高亮时${deleted ? '不复活同步删除的词条并退出' : '保留新同步的姓名、简介与别名'}', (tester) async {
      await tester.runAsync(() => BookCharacters.upsert(person));
      await tester.pumpWidget(app(const CharactersPage(aid: '1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('人物甲'));
      await tester.pumpAndSettle();
      if (deleted) {
        await tester.runAsync(() => BookCharacters.delete('1', 'p'));
      } else {
        await tester.runAsync(() => BookCharacters.upsert(person.copyWith(name: '乙', summary: '同步简介', aliases: ['小乙'])));
      }
      await tapAndSave(tester, find.text('开启高亮'));
      final saved = BookCharacters.byId('1', 'p');
      if (deleted) {
        expect(saved, isNull);
        expect(ReplaceRules.all(), isEmpty);
        expect(find.textContaining('已被删除'), findsOneWidget);
        expect(find.text('搜索全书出场'), findsNothing);
      } else {
        expect((saved!.name, saved.summary), ('乙', '同步简介'));
        expect(ReplaceRules.all().single.pattern, '小乙|乙');
        expect(find.text('关闭高亮'), findsOneWidget);
      }
    });
  }

  testWidgets('人物仅修改名称时保留同步简介、别名、角色、高亮和笔记', (tester) async {
    await editPerson(tester);
    await tester.enterText(find.widgetWithText(TextField, '显示名称（中文名）'), '本地改名');
    await tester.runAsync(() => BookCharacters.upsert(
      person.copyWith(summary: '新简介', cnSummary: '新中文简介', aliases: ['新别名'], role: CharacterRole.main, spoilerVol: 3, color: 0xff123456),
      enableHighlight: true,
      note: '同步笔记',
    ));
    await tapAndSave(tester, find.text('保存'));
    final saved = BookCharacters.byId('1', 'p')!;
    expect(saved.name, '本地改名');
    expect(saved.aliases, ['新别名']);
    expect((saved.summary, saved.cnSummary, saved.role, saved.spoilerVol, saved.color), ('新简介', '新中文简介', CharacterRole.main, 3, 0xff123456));
    expect(BookCharacters.isHighlightActive(saved), isTrue);
    expect(ReplaceRules.all().single.pattern, '本地改名|新别名');
    expect(BookCharacters.noteOf(saved), '同步笔记');
  });

  testWidgets('用户主动清空人物笔记仍然生效', (tester) async {
    await editPerson(tester);
    final note = find.widgetWithText(TextField, '个人笔记（与高亮备注互通）');
    await tester.ensureVisible(note);
    await tester.enterText(note, '');
    await tapAndSave(tester, find.text('保存'));
    expect(BookCharacters.noteOf(BookCharacters.byId('1', 'p')!), isEmpty);
  });

  testWidgets('编辑时人物被同步删除，保存不会恢复该人物', (tester) async {
    await editPerson(tester);
    await tester.runAsync(() => BookCharacters.delete('1', 'p'));
    await tapAndSave(tester, find.text('保存'));
    expect(BookCharacters.byId('1', 'p'), isNull);
    expect(find.textContaining('已被删除'), findsOneWidget);
  });

  testWidgets('撤销删除书签保留同步到附近的同章书签', (tester) async {
    await tester.runAsync(() => Bookmarks.toggle('1', '书', 'a', '第一章', 10, '原文'));
    await tester.pumpWidget(app(const BookmarksPage()));
    await tester.pumpAndSettle();
    await tapAndSave(tester, find.byTooltip('删除书签'));
    expect(Bookmarks.all(), isEmpty);
    await tester.runAsync(() => Bookmarks.toggle('1', '书', 'a', '第一章', 50, '同步摘录'));
    await tapAndSave(tester, find.text('撤销'));
    expect(Bookmarks.all().single.excerpt, '同步摘录');
    expect(find.text('同步摘录'), findsOneWidget);
  });

  testWidgets('撤销删除书签仍会恢复缺失的书签并保留其他位置', (tester) async {
    await tester.runAsync(() => Bookmarks.toggle('1', '书', 'a', '第一章', 10, '原文'));
    await tester.pumpWidget(app(const BookmarksPage()));
    await tapAndSave(tester, find.byTooltip('删除书签'));
    await tester.runAsync(() => Bookmarks.toggle('1', '书', 'a', '第一章', 51, '第二条'));
    await tapAndSave(tester, find.text('撤销'));
    expect(Bookmarks.all().map((b) => b.offset), unorderedEquals([10, 51]));
  });

  testWidgets('撤销删除历史不能覆盖刚读的新章节或回滚删除标记', (tester) async {
    await tester.runAsync(() => ReadingHistory.record('1', '书', '', 'a', '第一章'));
    await tester.pumpWidget(app(const HistoryPage()));
    await tapAndSave(tester, find.byTooltip('删除记录'));
    final tomb = (box.get('sync:tomb') as Map)['h:1'];
    await tester.runAsync(() => ReadingHistory.record('1', '书', '', 'b', '第二章'));
    await tapAndSave(tester, find.text('撤销'));
    expect(ReadingHistory.all().single.cid, 'b');
    expect((box.get('sync:tomb') as Map)['h:1'], tomb);
  });

  testWidgets('删除历史后另一端清空全部历史，旧撤销不恢复已清空记录', (tester) async {
    await tester.runAsync(() => ReadingHistory.record('1', '书', '', 'a', '第一章'));
    await tester.pumpWidget(app(const HistoryPage()));
    await tapAndSave(tester, find.byTooltip('删除记录'));
    await tester.runAsync(ReadingHistory.clear);
    await tapAndSave(tester, find.text('撤销'));
    expect(ReadingHistory.all(), isEmpty);
    expect((box.get('sync:tomb') as Map)['h:*'], isNotNull);
  });

  testWidgets('书评发送时继续编辑保留新草稿，离页后发送完成不再刷新', (tester) async {
    for (final leave in [false, true]) {
      final api = _Comments();
      await tester.pumpWidget(app(const CommentsPage(aid: '1'), api: api));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '  第一条  ');
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      expect(api.submitted, '第一条');
      await tester.enterText(find.byType(TextField), '第二条');
      if (leave) await tester.pumpWidget(const SizedBox());
      api.sent.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      if (!leave) expect(find.text('第二条'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
  });

  test('空卷没有起读章节，纯插图卷仍可阅读', () {
    expect(startCid('1', const Vol('空卷', [], null)), isNull);
    expect(startCid('1', const Vol('画集', ['pic'], 'pic')), 'pic');
    expect(startCid('1', const Vol('正文卷', ['pic', 'a'], 'pic')), 'a');
  });

  testWidgets('分卷页空卷禁用键盘、封面和详情内阅读入口', (tester) async {
    final catalogue = [_volume('空卷', [])];
    await tester.runAsync(() => Volumes.saveCatalogue('1', catalogue));
    await tester.pumpWidget(app(const VolumesPage(aid: '1'), novel: () => Stream.value(_novel(catalogue))));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无章节'), findsWidgets);
    await tester.tap(find.byType(PageView));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.tap(find.text('详情和目录'));
    await tester.pumpAndSettle();
    final read = find.ancestor(of: find.text('暂无章节'), matching: find.bySubtype<FilledButton>());
    expect(tester.widget<FilledButton>(read).onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  for (final read in [false, true]) {
    testWidgets('纯插图卷按插图章节显示${read ? '已读进度与重读入口' : '未读进度与起读入口'}', (tester) async {
      final catalogue = [CatVolume(title: '画集', chapters: [CatChapter(title: '插图', cid: 'pic')])];
      await tester.runAsync(() async {
        if (read) await box.put('read:1', ['pic']);
        await Volumes.saveCatalogue('1', catalogue);
      });
      await tester.pumpWidget(app(const VolumesPage(aid: '1'), novel: () => Stream.value(_novel(catalogue))));
      await tester.pumpAndSettle();
      expect(find.textContaining('已读 ${read ? 1 : 0} / 1 章'), findsWidgets);
      await tester.tap(find.text('详情和目录'));
      await tester.pumpAndSettle();
      expect(find.text(read ? '重读这一卷' : '开始读'), findsOneWidget);
      expect(find.textContaining('已读 0 / 0 章'), findsNothing);
    });
  }

  Future<void> cache(String cid) async {
    await ChapterCache.put('1', cid, Content(text: '正文', images: []));
  }

  // 用一次能控制完成时机的写入阻塞缓存队列，精确模拟删除排队时改变选择和离页。
  Future<Future<void> Function()> holdCache(WidgetTester tester) async {
    late Future<void> Function() release;
    await tester.runAsync(() async {
      final started = Completer<void>();
      final resume = Completer<void>();
      ChapterCache.indexWriter = (index, entries) async {
        started.complete();
        await resume.future;
        await index.putAll(entries);
      };
      final writing = cache('hold');
      await started.future;
      ChapterCache.indexWriter = null;
      release = () async {
        resume.complete();
        await writing;
        await ChapterCache.get('1', 'hold');
      };
    });
    return release;
  }

  for (final leave in [false, true]) {
    testWidgets('缓存删除排队时${leave ? '离页不访问已销毁组件' : '保留新增选择且不重复提交'}', (tester) async {
      await tester.runAsync(() async {
        await cache('a');
        await cache('b');
      });
      await tester.pumpWidget(app(const CacheBookPage(aid: '1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox).first);
      await tester.pumpAndSettle();
      final release = await holdCache(tester);
      try {
        await tester.runAsync(() => tester.tap(find.text('删除选中')));
        await tester.pump();
        await tester.tap(find.byType(Checkbox).last);
        await tester.pump();
        if (leave) {
          await tester.pumpWidget(const SizedBox());
        } else {
          expect(tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '删除选中')).onPressed, isNull);
        }
      } finally {
        await tester.runAsync(release);
      }
      await tester.pumpAndSettle();
      expect(ChapterCache.has('1', 'a'), isFalse);
      expect(ChapterCache.has('1', 'b'), isTrue);
      if (!leave) expect(tester.widgetList<Checkbox>(find.byType(Checkbox)).map((c) => c.value), [false, true]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('管理页切书后，原书删除完成不清空新书同章节号的选择', (tester) async {
    await tester.runAsync(() => cache('a'));
    await tester.pumpWidget(app(const CacheBookPage(aid: '1')));
    await tester.pumpAndSettle();
    final state = tester.state(find.byType(CacheBookPage));
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    final release = await holdCache(tester);
    try {
      await tester.runAsync(() => tester.tap(find.text('删除选中')));
      await tester.pumpWidget(app(const CacheBookPage(aid: '2')));
      await tester.pumpAndSettle();
      expect(tester.state(find.byType(CacheBookPage)), same(state));
      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
    } finally {
      await tester.runAsync(release);
    }
    await tester.pumpAndSettle();
    expect(ChapterCache.has('1', 'a'), isFalse);
    expect(tester.widget<Checkbox>(find.byType(Checkbox).first).value, isTrue);
  });

  testWidgets('离线列表忽略已结束的任务进度，按实际章节数量刷新', (tester) async {
    await tester.runAsync(() async {
      await cache('a');
      await ChapterCache.setMeta('1', '测试书', 2, '', 'a');
    });
    await tester.pumpWidget(app(const CachePage()));
    await tester.pumpAndSettle();
    expect(find.textContaining('正文 1/2 章'), findsOneWidget);
    await tester.runAsync(() => ChapterCache.removeChapters('1', ['a'], compact: false));
    await tester.pumpAndSettle();
    expect(find.textContaining('正文 0/2 章'), findsOneWidget);
  });

  testWidgets('详情页缓存筛选、徽标、导出入口随自动缓存和删除刷新', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() => ChapterListOptions.save('1', const ChapterListOptions(cached: 1)));
    await tester.pumpWidget(app(const NovelPageView(aid: '1')));
    await tester.pumpAndSettle();
    expect(find.text('已缓存正文 0/2 章'), findsOneWidget);
    expect(find.text('卷一'), findsNothing);
    await tester.runAsync(() => cache('a'));
    await tester.pumpAndSettle();
    expect(find.text('已缓存正文 1/2 章'), findsOneWidget);
    expect(find.text('导出'), findsOneWidget);
    expect(find.text('卷一'), findsOneWidget);
    expect(find.byIcon(Icons.download_for_offline_outlined), findsOneWidget);
    await tester.runAsync(() => ChapterCache.removeChapters('1', ['a'], compact: false));
    await tester.pumpAndSettle();
    expect(find.text('已缓存正文 0/2 章'), findsOneWidget);
    expect(find.text('卷一'), findsNothing);
    expect(find.text('导出'), findsNothing);
    expect(find.byIcon(Icons.download_for_offline_outlined), findsNothing);
  });

  Future<void> openSearch(
    WidgetTester tester,
    List<CatVolume> catalogue, {
    bool regex = false,
    String? currentText,
    ValueChanged<BookSearchHit>? onSelect,
  }) async {
    await tester.pumpWidget(app(const Scaffold()));
    unawaited(showBookSearchSheet(
      tester.element(find.byType(Scaffold)),
      aid: '1',
      catalogue: catalogue,
      initialQuery: '正文',
      initialRegex: regex,
      currentCid: currentText == null ? null : 'a',
      currentChapterText: currentText,
      initialScope: BookSearchScope.allCached,
      onSelectHit: onSelect ?? (_) {},
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> waitForSearchText(WidgetTester tester, String text) async {
    final target = find.text(text);
    for (var i = 0; i < 100 && target.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(target, findsOneWidget);
  }

  for (final changed in [true, false]) {
    testWidgets('停止检索时${changed ? '清除防抖前关键词的命中和进度' : '保留当前关键词的部分结果'}', (tester) async {
      await tester.runAsync(() => cache('b'));
      final release = await holdCache(tester);
      try {
        // 当前章足够大可单独返回首批命中，下一章仍在等待缓存队列。
        await openSearch(tester, _novel().catalogue, currentText: '正文${'甲' * (256 << 10)}');
        await waitForSearchText(tester, '卷一 · 章节a');
        if (changed) {
          await tester.showKeyboard(find.byType(TextField));
          tester.testTextInput.updateEditingValue(
            const TextEditingValue(text: 'xin', selection: TextSelection.collapsed(offset: 3), composing: TextRange(start: 0, end: 3)),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(find.text('卷一 · 章节a'), findsNothing);
          expect(find.textContaining('已找到 1 处'), findsNothing);
        }
        await tester.tap(find.text('停止'));
        await tester.pump(const Duration(milliseconds: 300));
      } finally {
        await tester.runAsync(release);
      }
      await tester.pumpAndSettle();
      expect(find.text('卷一 · 章节a'), changed ? findsNothing : findsOneWidget);
      expect(find.textContaining('已搜索 1/2 章已缓存章节，共找到 1 处'), changed ? findsNothing : findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });
  }

  testWidgets('改词后立即改回也要重新防抖，旧命中不能跳转，同词提交只在完成后重搜', (tester) async {
    await tester.runAsync(() => cache('b'));
    final release = await holdCache(tester);
    final field = find.byType(TextField);
    BookSearchHit? picked;
    try {
      await openSearch(tester, _novel().catalogue, currentText: '正文${'甲' * (256 << 10)}', onSelect: (hit) => picked = hit);
      const progress = '正在搜索 1/2 章已缓存章节，已找到 1 处…';
      await waitForSearchText(tester, progress);
      final snippet = find.textContaining('正文甲', findRichText: true);
      final oldTap = tester.widget<InkWell>(find.ancestor(of: snippet, matching: find.byType(InkWell)).first).onTap!;
      await tester.enterText(field, '新词');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.enterText(field, '正文');
      oldTap();
      expect(picked, isNull);
      await tester.pump(const Duration(milliseconds: 259));
      expect(find.text('等待输入完成…'), findsOneWidget);
      expect(find.text(progress), findsNothing);
      expect(snippet, findsNothing);
      await tester.pump(const Duration(milliseconds: 1));
      expect(find.text('等待输入完成…'), findsNothing);
      await waitForSearchText(tester, progress);

      await tester.enterText(field, ' 正文 ');
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(progress), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
      expect(find.text(progress), findsOneWidget);
    } finally {
      await tester.runAsync(release);
    }
    await waitForSearchText(tester, '已搜索 2/2 章已缓存章节，共找到 2 处');
    await tester.runAsync(() => ChapterCache.removeChapters('1', ['b'], compact: false));
    await tester.showKeyboard(field);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await waitForSearchText(tester, '已搜索 1/2 章已缓存章节，共找到 1 处');
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('正文甲', findRichText: true));
    await tester.pumpAndSettle();
    expect(picked?.cid, 'a');
    expect(picked?.offset, 0);
  });

  testWidgets('停止搜索同时取消输入防抖和旧任务，等待中的非法正则不会自动执行', (tester) async {
    await tester.runAsync(() => cache('a'));
    final release = await holdCache(tester);
    try {
      await openSearch(tester, _novel().catalogue, regex: true);
      await tester.enterText(find.byType(TextField), '[');
      await tester.pump();
      await tester.tap(find.text('停止'));
      await tester.pump(const Duration(milliseconds: 300));
    } finally {
      await tester.runAsync(release);
    }
    await tester.pumpAndSettle();
    expect(find.textContaining('正则表达式无效'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.textContaining('正则表达式无效'), findsOneWidget);
  });

  testWidgets('普通检索抛错时退出搜索态并显示非正则错误', (tester) async {
    await openSearch(tester, [_BrokenVolume()]);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    expect(find.textContaining('搜索失败'), findsWidgets);
    expect(find.textContaining('请检查正则表达式'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('人物出场搜索等待目录，加载后再启动搜索', (tester) async {
    final loading = Completer<NovelPage>();
    await tester.runAsync(() => BookCharacters.upsert(person));
    await tester.pumpWidget(app(const CharactersPage(aid: '1'), novel: () => loading.future.asStream()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('人物甲'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('搜索全书出场'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('正则'), findsNothing);
    loading.complete(_novel());
    await tester.pumpAndSettle();
    expect(find.textContaining('已搜索 0/2 章'), findsOneWidget);
  });

  testWidgets('人物出场搜索复用已订阅的阅读器目录', (tester) async {
    await tester.runAsync(() => BookCharacters.upsert(person));
    var detailCalls = 0;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        sessionStoreProvider.overrideWithValue(store),
        readerNovelProvider('1').overrideWith((_) async => _novel()),
        novelProvider('1').overrideWith((_) {
          detailCalls++;
          return Stream.value(_novel([]));
        }),
      ],
      child: MaterialApp(home: Consumer(builder: (context, ref, _) {
        ref.watch(readerNovelProvider('1'));
        return const CharactersPage(aid: '1');
      })),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('人物甲'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('搜索全书出场'));
    await tester.pumpAndSettle();
    expect(detailCalls, 0);
    expect(find.textContaining('已搜索 0/2 章'), findsOneWidget);
  });

  for (final failed in [false, true]) {
    testWidgets('出场搜索区分目录${failed ? '加载失败' : '确实为空'}', (tester) async {
      await tester.runAsync(() => BookCharacters.upsert(person));
      await tester.pumpWidget(app(const CharactersPage(aid: '1'), novel: () => failed ? Stream.error(StateError('离线')) : Stream.value(_novel([]))));
      await tester.pumpAndSettle();
      await tester.tap(find.text('人物甲'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('搜索全书出场'));
      await tester.pumpAndSettle();
      expect(find.text(failed ? '目录加载失败，请重试' : '本书暂无章节'), findsOneWidget);
      expect(find.text('正则'), findsNothing);
    });
  }

  testWidgets('插图选择器加载目录失败可重试，正文无法解压仍能使用插图索引', (tester) async {
    var calls = 0;
    await tester.runAsync(() => ChapterCache.putBatch('1', {
      'a': (length: 10, images: ['https://example.invalid/p.png'], gzipped: Uint8List.fromList([0]), text: null),
    }));
    await tester.pumpWidget(app(const CharactersPage(aid: '1'), novel: () {
      calls++;
      return calls == 1 ? Stream.error(StateError('离线')) : Stream.value(_novel());
    }));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('手动添加人物或设定'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('书内插图裁剪'));
    await tester.pumpAndSettle();
    expect(find.text('加载插图失败'), findsOneWidget);
    await tester.runAsync(() => tester.tap(find.text('重试')));
    for (var i = 0; i < 30 && find.byType(GridView).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(calls, 2);
    expect(find.byType(GridView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('统计图按日期和月份显示各自的书单，切换后仍取正确时间段', (tester) async {
    final now = DateTime.now();
    final today = ReadingStats.dayKey(now);
    final prev = ReadingStats.dayKey(DateTime(now.year, now.month - 1, 1));
    await tester.runAsync(() => box.putAll({
      'stats:day': {today: 60, prev: 180},
      'stats:meta': {'1': {'t': '今天读的书'}, '2': {'t': '上月读的书'}},
      'stats:ch:1': {'a': {today: 60}},
      'stats:ch:2': {'b': {prev: 180}},
    }));
    await tester.pumpWidget(app(const StatsPage()));
    await tester.pumpAndSettle();
    final chart = find.byWidgetPredicate((w) => w is GestureDetector && w.onHorizontalDragStart != null && w.onHorizontalDragUpdate != null);
    await tester.ensureVisible(find.text('阅读时长'));
    await tester.pumpAndSettle();
    Future<void> pick(int index, int bars) async {
      final rect = tester.getRect(chart);
      await tester.tapAt(rect.topLeft + Offset(rect.width * (index + 0.5) / bars, 30));
      await tester.pumpAndSettle();
    }
    await pick(6, 7);
    expect(find.text('今天读的书'), findsOneWidget);
    expect(find.text('上月读的书'), findsNothing);
    await tester.tap(find.text('年'));
    await tester.pumpAndSettle();
    await pick(10, 12);
    expect(find.text('上月读的书'), findsOneWidget);
    expect(find.text('今天读的书'), findsNothing);
    await pick(11, 12);
    expect(find.text('今天读的书'), findsOneWidget);
    await pick(10, 12);
    expect(find.text('上月读的书'), findsOneWidget);
  });

  Future<GoRouter> openWall(WidgetTester tester) async {
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => const WallPage()),
      GoRoute(path: '/report/:aid', builder: (_, state) => ReportPage(aid: '1', vol: int.parse(state.uri.queryParameters['v']!))),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [sessionStoreProvider.overrideWithValue(store)],
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pumpAndSettle();
    return router;
  }

  testWidgets('书籍墙按最新目录打开同一卷，仅读取目录结构变化也能刷新', (tester) async {
    final target = {'t': '目标卷', 'c': ['c']};
    final inserted = {'t': '新增卷', 'c': ['a']};
    await tester.runAsync(() => box.putAll({
      'vols:1': [target],
      'vdone:1': {'目标卷': DateTime(2026).millisecondsSinceEpoch},
    }));
    final router = await openWall(tester);
    final tile = find.ancestor(of: find.text('目标卷'), matching: find.byType(InkWell));
    final tap = tester.widget<InkWell>(tile.first).onTap!;
    await tester.runAsync(() => box.put('vols:1', [inserted, target]));
    tap(); // 新一帧尚未构建，旧回调也必须定位到新序号。
    await tester.pumpAndSettle();
    expect(tester.widget<ReportPage>(find.byType(ReportPage)).vol, 1);
    router.pop();
    await tester.pumpAndSettle();
    await tester.runAsync(() => box.put('vols:1', [inserted]));
    await tester.pumpAndSettle();
    expect(find.text('还没有读完的卷'), findsOneWidget);
  });

  testWidgets('书籍墙用已读章节区分同名卷，完读日期不变时也能增减同名条目', (tester) async {
    await tester.runAsync(() => box.putAll({
      'vols:1': [
        {'t': '番外', 'c': ['a', 'b']},
        {'t': '番外', 'c': ['pic', 'c'], 'i': 'pic'},
        {'t': '番外', 'c': ['画集'], 'i': '画集'},
      ],
      'vdone:1': {'番外': DateTime(2026).millisecondsSinceEpoch},
      'read:1': ['a', 'c'],
    }));
    final router = await openWall(tester);
    expect(find.text('番外'), findsOneWidget);
    await tester.tap(find.text('番外'));
    await tester.pumpAndSettle();
    expect(tester.widget<ReportPage>(find.byType(ReportPage)).vol, 1);
    router.pop();
    await tester.pumpAndSettle();
    await tester.runAsync(() => box.put('read:1', ['a', 'b', 'c']));
    await tester.pumpAndSettle();
    expect(find.text('番外'), findsNWidgets(2));
    await tester.runAsync(() => box.put('read:1', ['a', 'b', 'c', '画集']));
    await tester.pumpAndSettle();
    expect(find.text('番外'), findsNWidgets(3));
    await tester.runAsync(() => box.put('read:1', ['a']));
    await tester.pumpAndSettle();
    expect(find.text('还没有读完的卷'), findsOneWidget);
  });

  test('卷报告能区分同名卷、改名卷，无法确认身份时不误选其他卷', () async {
    await box.put('vols:1', [
      {'t': '同名', 'c': ['a']},
      {'t': '同名', 'c': ['b', 'c']},
      {'t': '改名', 'c': ['d']},
    ]);
    expect(ReportPage.volumeIndex('1', const Vol('同名', ['b'], null)), 1);
    expect(ReportPage.volumeIndex('1', const Vol('原名', ['d'], null)), 2);
    expect(ReportPage.volumeIndex('1', const Vol('同名', ['未知'], null)), isNull);
    expect(ReportPage.volumeIndex('1', const Vol('已删', ['未知'], null)), isNull);
    expect(ReportPage.volumeIndex('2', const Vol('同名', ['a'], null)), isNull);
    await box.put('vols:1', [
      {'t': '番外', 'c': ['a']},
      {'t': '后记', 'c': ['b', 'c']},
    ]);
    expect(ReportPage.volumeIndex('1', const Vol('番外', ['b'], null)), 1);
    expect(ReportPage.volumeIndex('1', const Vol('番外', ['失效'], null)), isNull);
    expect(ReportPage.volumeIndex('1', const Vol('番外', [], null)), 0);
    expect(ReportPage.volumeIndex('1', const Vol('旧卷', ['a', 'b'], null)), isNull);
  });

  test('同一本书混合按日和按章计时，旧时长只分给没有章节计时的日期', () async {
    await box.putAll({
      'stats:book': {'1': 4200},
      'stats:days:1': ['2025-12-31', '2026-01-01'],
      'stats:ch:1': {
        'a': {'2026-01-01': 240},
        'b': {'2026-01-01': 360},
      },
      'stats:meta': {'1': {'t': '测试书', 'a': '作者'}},
    });
    final old = YearlySummary.fromStore(2025);
    expect(old.topBooks.single.seconds, 3600);
    expect(old.topAuthor?.seconds, 3600);
    expect(YearlySummary.fromStore(2026).topBooks.single.seconds, 600);
    await box.put('stats:days:1', ['2025-12-31', '2026-01-01', '2026-02-01', '2026-02-01']);
    expect(YearlySummary.fromStore(2025).topBooks.single.seconds, 1800);
    final mixed = YearlySummary.fromStore(2026).topBooks.single;
    expect((mixed.seconds, mixed.days), (2400, 2));
    await box.put('stats:book', {'1': 601});
    final acrossYears = [for (final year in [2025, 2026]) ...YearlySummary.fromStore(year).topBooks];
    expect(acrossYears.fold<int>(0, (sum, b) => sum + b.seconds), 601);
    await box.put('stats:book', {'1': 500});
    expect(YearlySummary.fromStore(2025).topBooks, isEmpty);
    expect(YearlySummary.fromStore(2026).topBooks.single.seconds, 600);
  });

  test('年报只对完全无日期的旧书回退，其他年份的记录不会进入本年榜单', () {
    final report = buildYearlySummary(
      year: 2026,
      perDay: const {},
      chapterSecondsByBook: const {
        '章节': {'a': {'2025-12-31': 3000}},
        '零秒': {'a': {'2025-12-31': 0}},
      },
      doneVolumes: [for (final aid in ['章节', '日期', '零秒', '旧书']) (aid, 0, '卷一', DateTime(2026).millisecondsSinceEpoch)],
      fallbackBookDays: const {'日期': ['2025-08-01']},
      fallbackPerBook: const {'章节': 3000, '日期': 2000, '零秒': 500, '旧书': 100},
      bookInfoOf: (aid) => (title: aid, author: aid, img: ''),
      bookRatingOf: (_) => 0,
      volumeRatingOf: (_, _) => 0,
    );
    expect(report.volumesDone, 4);
    expect(report.topBooks.map((b) => (b.aid, b.seconds)), [('旧书', 100)]);
    expect(report.topAuthor?.author, '旧书');
  });
}

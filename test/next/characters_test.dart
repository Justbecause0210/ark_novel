import 'dart:collection';
import 'dart:io';

import 'package:ark_novel/models/cat_chapter.dart';
import 'package:ark_novel/models/cat_volume.dart';
import 'package:ark_novel/next/app.dart';
import 'package:ark_novel/next/characters.dart';
import 'package:ark_novel/next/router.dart';
import 'package:go_router/go_router.dart';
import 'package:ark_novel/next/pages/characters_page.dart';
import 'package:ark_novel/next/progress.dart';
import 'package:ark_novel/next/reader/reader_sheets.dart';
import 'package:ark_novel/next/rules.dart';
import 'package:ark_novel/next/sync_merge.dart';
import 'package:ark_novel/next/volumes.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('ark_characters_test');
    Hive.init(tmp.path);
    await Hive.openBox('session');
  });

  tearDown(() async {
    await Hive.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  testWidgets('系统内存压力通知释放角色缓存并保留磁盘词条', (tester) async {
    final router = GoRouter(routes: [GoRoute(path: '/', builder: (_, _) => const SizedBox())]);
    addTearDown(router.dispose);
    await tester.runAsync(() => Hive.box('session').put('chars:pressure', [const BookCharacter(id: 'x', aid: 'pressure', name: '角色').toMap()]));
    final before = BookCharacters.of('pressure');
    await tester.pumpWidget(ProviderScope(overrides: [routerProvider.overrideWithValue(router)], child: const NextApp()));
    tester.binding.handleMemoryPressure();
    final after = BookCharacters.of('pressure');
    expect(after, isNot(same(before)));
    expect(after.single.name, '角色');
    await tester.pumpWidget(const SizedBox());
  });

  test('角色缓存按访问顺序保留 32 本，写入与删除仅失效对应书', () async {
    BookCharacters.clearMemoryCache();
    final box = Hive.box('session');
    for (var i = 0; i <= 32; i++) {
      await box.put('chars:$i', [BookCharacter(id: 'x', aid: '$i', name: '原名').toMap()]);
    }
    final first = [for (var i = 0; i < 32; i++) BookCharacters.of('$i')];
    expect(BookCharacters.of('0'), same(first[0]));
    BookCharacters.of('32');
    expect(BookCharacters.of('0'), same(first[0]));
    expect(BookCharacters.of('1'), isNot(same(first[1])));
    await BookCharacters.batchUpdateCnSummaries('1', {'x': '简介'});
    expect(BookCharacters.of('1').single.cnSummary, '简介');
    await BookCharacters.deleteMany('1', {'x'});
    expect(BookCharacters.of('1'), isEmpty);
    expect(BookCharacters.of('0'), same(first[0]));
    BookCharacters.clearMemoryCache();
    expect(BookCharacters.of('0'), isNot(same(first[0])));
  });

  group('萌娘百科纯文本首段解析与日文检测', () {
    test('MoegirlApi.parseExtract：正常提取纯文本首段，缺页或空白返回 null', () {
      final ok = {
        'batchcomplete': '',
        'query': {
          'pages': {
            '12345': {
              'pageid': 12345,
              'title': '八奈见杏菜',
              'extract': '八奈见杏菜是轻小说《败犬女主太多了！》及其衍生作品的登场角色。\n\n\n青梅竹马系败犬女主。  ',
            },
          },
        },
      };
      expect(MoegirlApi.parseExtract(ok), '八奈见杏菜是轻小说《败犬女主太多了！》及其衍生作品的登场角色。\n\n青梅竹马系败犬女主。');

      final missing = {
        'query': {
          'pages': {
            '-1': {'title': '不存在角色', 'missing': ''},
          },
        },
      };
      expect(MoegirlApi.parseExtract(missing), isNull);
      expect(MoegirlApi.parseExtract(const {'query': {'pages': {'9': {'extract': '   '}}}}), isNull);
      expect(MoegirlApi.parseExtract(null), isNull);
    });

    test('MoegirlApi.isMostlyJapanese / needsCnSummary：识别空简介和日文简介', () {
      expect(MoegirlApi.isMostlyJapanese('高校一年生。明るい性格のヒロイン。'), isTrue);
      expect(MoegirlApi.isMostlyJapanese('高一女生，性格开朗的青梅竹马。'), isFalse);
      expect(MoegirlApi.needsCnSummary('', ''), isTrue);
      expect(MoegirlApi.needsCnSummary('高校一年生。明るい性格のヒロイン。', ''), isTrue);
      expect(MoegirlApi.needsCnSummary('高一女生，性格开朗。', ''), isFalse);
      expect(MoegirlApi.needsCnSummary('高校一年生。明るい性格のヒロイン。', '已有中文简介'), isFalse);
    });
  });

  group('BookCharacters CRUD、自动高亮正则生成与防剧透判断', () {
    test('buildHighlightPattern：按名称与别名长度倒序去重并转义正则特殊字符', () {
      final pat = BookCharacter.buildHighlightPattern('杏菜', ['八奈见杏菜', '老八', '杏菜', 'A.B(真名)']);
      expect(pat, r'A\.B\(真名\)|八奈见杏菜|杏菜|老八');
      expect(ReplaceRule.validate(pat), isNull);
    });

    test('两本书交错导入及同书并发编辑，规则和人物一起保留', () async {
      await Future.wait([
        for (final (aid, id) in [('A', '1'), ('B', '2'), ('A', '3')])
          BookCharacters.importMany(aid, [BookCharacter(id: id, aid: aid, name: '人物$id')]),
      ]);
      expect(BookCharacters.of('A').map((c) => c.id), ['1', '3']);
      expect(BookCharacters.of('B').single.id, '2');
      expect(ReplaceRules.allView().map((r) => (r.aid, r.id)).toSet(), {('A', 'chr_1'), ('B', 'chr_2'), ('A', 'chr_3')});
    });

    test('CRUD：新增/更新自动同步 ReplaceRule 与 RuleNotes，关闭高亮保留笔记，删除记墓碑', () async {
      const aid = '2501';
      final created = await BookCharacters.upsert(
        const BookCharacter(
          id: '',
          aid: aid,
          name: '八奈见杏菜',
          originalName: '八奈見杏菜',
          aliases: ['杏菜', '老八'],
          role: CharacterRole.main,
          color: 0xFF1E88E5,
          spoilerVol: 3,
        ),
        enableHighlight: true,
        note: '第一卷出场，爱吃零食',
      );

      expect(created.id, isNotEmpty);
      expect(created.ruleId, isNotEmpty);
      expect(BookCharacters.of(aid).length, 1);
      expect(BookCharacters.byRuleId(aid, created.ruleId)?.id, created.id);
      expect(BookCharacters.isHighlightActive(created), isTrue);

      // ReplaceRule 已创建并绑定到本书
      final rule = ReplaceRules.all().singleWhere((r) => r.id == created.ruleId);
      expect(rule.aid, aid);
      expect(rule.kind, RuleKind.highlight);
      expect(rule.pattern, '八奈见杏菜|杏菜|老八');
      expect(rule.color, 0xFF1E88E5);

      // 笔记直接互通 RuleNotes
      expect(RuleNotes.get(aid, created.ruleId), '第一卷出场，爱吃零食');
      expect(BookCharacters.noteOf(created), '第一卷出场，爱吃零食');

      // 更新别名与颜色同步更新高亮规则
      final updated = await BookCharacters.upsert(
        created.copyWith(aliases: ['杏菜', '老八', '八奈见同学'], color: 0xFFE53935),
        enableHighlight: true,
      );
      final updatedRule = ReplaceRules.all().singleWhere((r) => r.id == updated.ruleId);
      expect(updatedRule.pattern, '八奈见同学|八奈见杏菜|杏菜|老八');
      expect(updatedRule.color, 0xFFE53935);

      // 关闭正文高亮时删除高亮规则但保留个人笔记
      final disabled = await BookCharacters.upsert(updated, enableHighlight: false);
      expect(disabled.ruleId, isEmpty);
      expect(ReplaceRules.all().where((r) => r.id == updated.ruleId), isEmpty);
      expect(BookCharacters.noteOf(disabled), '第一卷出场，爱吃零食');

      // 删除词条时清空笔记并写入 ch:$aid:$id 墓碑
      await BookCharacters.delete(aid, disabled.id);
      expect(BookCharacters.of(aid), isEmpty);
      expect(BookCharacters.noteOf(disabled), isEmpty);
      expect(SyncMerge.tombs().containsKey('ch:$aid:${disabled.id}'), isTrue);
    });

    test('没写备注的人物保存时不留删除记录，清空已有备注才记删除', () async {
      const aid = 'empty-note';
      final box = Hive.box('session');
      final c = await BookCharacters.upsert(const BookCharacter(id: 'x', aid: aid, name: '路人'), enableHighlight: false, note: '');
      await BookCharacters.upsert(c, enableHighlight: false, note: '  ');
      expect(box.get('noteMeta:$aid'), isNull);
      await BookCharacters.upsert(c, enableHighlight: false, note: '有备注');
      await BookCharacters.upsert(c, enableHighlight: false, note: '');
      expect((box.get('noteMeta:$aid')[c.effectiveNoteKey] as Map)['deleted'], isTrue);
      expect(RuleNotes.of(aid), isEmpty);
    });

    test('单个换绑、导入覆盖、批量关闭高亮都迁移备注并为旧键记录删除', () async {
      const aid = 'rebind';
      final box = Hive.box('session');
      Map version(String key) => box.get('noteMeta:$aid')[key] as Map;
      final character = await BookCharacters.upsert(const BookCharacter(id: 'hero', aid: aid, name: '主角'), enableHighlight: false, note: '备注');
      var prior = version('chr_hero')['counter'] as int;
      final rebound = await BookCharacters.upsert(character.copyWith(ruleId: 'custom'), enableHighlight: true);
      expect(BookCharacters.noteOf(rebound), '备注');
      expect(version('chr_hero')['deleted'], isTrue);
      expect(version('custom')['counter'], greaterThan(prior));
      prior = version('custom')['counter'] as int;
      final imported = (await BookCharacters.importMany(aid, [rebound.copyWith(ruleId: 'other')])).single;
      expect(BookCharacters.noteOf(imported), '备注');
      expect(version('custom')['deleted'], isTrue);
      expect(version('other')['counter'], greaterThan(prior));
      expect(ReplaceRules.all().map((r) => r.id), ['other']);
      await BookCharacters.setHighlightForAll(aid, predicate: (_) => false);
      expect(version('other')['deleted'], isTrue);
      expect(version('chr_hero')['deleted'], isFalse);
      expect(RuleNotes.of(aid), {'chr_hero': '备注'});
      await BookCharacters.deleteMany(aid, {'hero'});
      expect(version('chr_hero')['deleted'], isTrue);
      expect(RuleNotes.of(aid), isEmpty);
    });

    group('批量切换人物高亮', () {
      const aid = 'toggle';
      final future = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
      Map<String, Object?> character(String id, String ruleId, {String? name}) =>
          BookCharacter(id: id, aid: aid, name: name ?? id, ruleId: ruleId, ts: 10).toMap();
      Map<String, Object> rule(String id, {bool enabled = true, RuleKind kind = RuleKind.highlight, int ts = 20}) =>
          {'id': id, 'a': aid, 'p': '原文$id', 'r': '', 'k': kind.index, 'e': enabled, 'c': 1, 'n': '', 'ts': ts};

      test('默认绑定只移除关闭的规则，保留同 ID 中已启用的变色规则和备注版本', () async {
        final box = Hive.box('session');
        await box.putAll({
          'chars:$aid': [
            character('a', 'chr_a'),
            character('b', 'chr_b'),
            character('c', 'chr_c'),
            character('d', ''),
            character('empty', 'chr_empty', name: ' '),
          ],
          'rules': [
            rule('chr_a', enabled: false),
            rule('chr_b', kind: RuleKind.replace),
            rule('chr_c', enabled: false),
            rule('other')..['a'] = 'other',
            rule('chr_a', ts: future),
            rule('chr_b', kind: RuleKind.color),
            rule('chr_c', kind: RuleKind.replace),
            rule('chr_empty'),
          ],
          'sync:tomb': {'r:chr_c': future},
        });
        await RuleNotes.set(aid, 'chr_a', '保留备注');
        final meta = box.get('noteMeta:$aid');
        final seen = <String>[];
        bool want(BookCharacter c) {
          seen.add(c.id);
          return c.id != 'a';
        }

        await BookCharacters.setHighlightForAll(aid, predicate: want);
        expect(seen, ['a', 'b', 'c', 'd']);
        expect(BookCharacters.of(aid).map((c) => c.ruleId), ['', 'chr_b', 'chr_c', 'chr_d']);
        expect(BookCharacters.of(aid)[1].ts, 10);
        final rules = ReplaceRules.allView();
        expect(rules.map((r) => r.id), ['chr_b', 'chr_c', 'other', 'chr_b', 'chr_c', 'chr_empty', 'chr_d']);
        expect(rules.map((r) => r.pattern), ['原文chr_b', 'c', '原文other', '原文chr_b', '原文chr_c', '原文chr_empty', 'd']);
        expect(rules[3].kind, RuleKind.color);
        expect(SyncMerge.tombs(), {'r:chr_c': future, 'r:chr_a': future});
        expect(box.get('rules')[1]['ts'], future + 1);
        expect(RuleNotes.of(aid), {'chr_a': '保留备注'});
        expect(box.get('noteMeta:$aid'), same(meta));

        final versions = (BookCharacters.changes.value, ReplaceRules.changes.value);
        seen.clear();
        await BookCharacters.setHighlightForAll(aid, predicate: want);
        expect(seen, ['a', 'b', 'c', 'd']);
        expect((BookCharacters.changes.value, ReplaceRules.changes.value), versions);
      });

      test('重复人物 ID 先解绑再开启时，旧规则全部删除，新规则排到末尾', () async {
        final box = Hive.box('session');
        await box.putAll({
          'chars:$aid': [character('a', 'chr_a'), character('a', '', name: '新名')],
          'rules': [rule('chr_a'), rule('other'), rule('chr_a')],
        });
        await BookCharacters.setHighlightForAll(aid, predicate: (c) => c.name == '新名');
        expect(BookCharacters.of(aid).map((c) => c.ruleId), ['', 'chr_a']);
        expect(ReplaceRules.allView().map((r) => (r.id, r.pattern)), [('other', '原文other'), ('chr_a', '新名')]);
        expect(SyncMerge.tombs(), isEmpty);
      });

      test('自定义共用绑定仍逐条合并冲突备注，最后一个人物解绑时才删除规则', () async {
        final box = Hive.box('session');
        await box.putAll({
          'chars:$aid': [character('a', 'chr_b'), character('b', 'chr_b')],
          'rules': [rule('chr_b')],
          'notes:$aid': {'chr_a': '原有', 'chr_b': '共用'},
        });
        await BookCharacters.setHighlightForAll(aid, predicate: (c) => c.id == 'b');
        expect(ReplaceRules.allView().single.id, 'chr_b');
        expect(RuleNotes.of(aid), {'chr_a': '原有\n\n共用', 'chr_b': '共用'});
        await BookCharacters.setHighlightForAll(aid, predicate: (_) => false);
        expect(ReplaceRules.allView(), isEmpty);
        expect(RuleNotes.of(aid), {'chr_a': '原有\n\n共用', 'chr_b': '共用'});
      });

      test('回调中途抛错不写入已处理的变更，解除缺失绑定不重写规则', () async {
        final box = Hive.box('session');
        await box.putAll({
          'chars:$aid': [character('b', 'chr_b'), character('a', 'chr_a'), character('c', '')],
          'rules': [rule('chr_b')],
        });
        final before = box.toMap();
        final versions = (BookCharacters.changes.value, ReplaceRules.changes.value);
        final seen = <String>[];
        await expectLater(
          BookCharacters.setHighlightForAll(aid, predicate: (c) {
            seen.add(c.id);
            if (c.id == 'a') throw StateError('中断');
            return false;
          }),
          throwsStateError,
        );
        expect(seen, ['b', 'a']);
        expect(box.toMap(), before);
        expect((BookCharacters.changes.value, ReplaceRules.changes.value), versions);
        await BookCharacters.setHighlightForAll(aid, predicate: (c) => c.id == 'b');
        expect(BookCharacters.byId(aid, 'a')!.ruleId, isEmpty);
        expect(ReplaceRules.changes.value, versions.$2);
        expect(SyncMerge.tombs(), isEmpty);
      });
    });

    test('共用规则的人物分别换绑和删除时保留共用笔记，迁移遇到同键两份正文时均可找回', () async {
      const aid = 'shared';
      final first = await BookCharacters.upsert(const BookCharacter(id: '1', aid: aid, name: '甲', ruleId: 'shared'), note: '共用备注');
      await BookCharacters.upsert(const BookCharacter(id: '2', aid: aid, name: '乙', ruleId: 'shared'));
      await BookCharacters.upsert(const BookCharacter(id: '3', aid: aid, name: '丙', ruleId: 'shared'));
      await RuleNotes.set(aid, 'chr_1', '原有人物备注');
      final disabled = await BookCharacters.upsert(first, enableHighlight: false, note: '共用备注');
      expect(BookCharacters.noteOf(disabled), '原有人物备注\n\n共用备注');
      expect(RuleNotes.get(aid, 'shared'), '共用备注');
      expect(ReplaceRules.all().single.id, 'shared');
      await BookCharacters.delete(aid, '2');
      final third = BookCharacters.byId(aid, '3')!;
      expect(BookCharacters.noteOf(third), '共用备注');
      expect(BookCharacters.isHighlightActive(third), isTrue);
    });

    test('删除全局规则并撤销，独立备注同步删除与重建，人物仍可查看自己的笔记', () async {
      const rule = ReplaceRule(id: 'custom', pattern: '主角', replacement: '', kind: RuleKind.highlight);
      final bound = await BookCharacters.upsert(const BookCharacter(id: 'hero', aid: 'a', name: '主角', ruleId: 'custom'), note: '人物笔记');
      await ReplaceRules.save([rule]);
      await RuleNotes.set('b', rule.id, '乙书笔记');
      await RuleNotes.set('c', rule.id, '丙书笔记');
      final box = Hive.box('session');
      Map version(String aid) => box.get('noteMeta:$aid')[rule.id] as Map;
      final before = version('a');
      final removed = await ReplaceRules.remove(rule);
      expect(removed, {'b': '乙书笔记', 'c': '丙书笔记'});
      expect(BookCharacters.noteOf(bound), '人物笔记');
      expect(version('a'), before);
      expect(version('b')['deleted'], isTrue);
      expect(version('c')['deleted'], isTrue);
      expect(ReplaceRules.all(), isEmpty);
      final futureTomb = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
      await box.put('sync:tomb', {'r:custom': futureTomb});
      await RuleNotes.set('b', rule.id, '删除后从别处写入');
      await ReplaceRules.undoRemove(rule, 0, removed);
      final restoredTs = (box.get('rules') as List).single['ts'] as int;
      expect(restoredTs, greaterThan(futureTomb));
      expect(RuleNotes.get('b', rule.id), '删除后从别处写入');
      expect(ReplaceRules.all().single.id, rule.id);
      expect(RuleNotes.get('c', rule.id), '丙书笔记');
      expect(version('b')['deleted'], isFalse);
      expect(version('c')['deleted'], isFalse);
      await ReplaceRules.remove(rule);
      expect(SyncMerge.tombs()['r:custom'], greaterThanOrEqualTo(restoredTs));
    });

    test('防剧透判断：spoilerVol == 0 不折叠，>0 时当前阅读卷 < spoilerVol 折叠', () async {
      const aid = '2502';
      await Volumes.saveCatalogue(aid, [
        CatVolume(title: '第一卷', chapters: [CatChapter(title: '序章', cid: 'c1')]),
        CatVolume(title: '第二卷', chapters: [CatChapter(title: '一章', cid: 'c2')]),
        CatVolume(title: '第三卷', chapters: [CatChapter(title: '二章', cid: 'c3')]),
      ]);

      const noSpoiler = BookCharacter(id: '1', aid: aid, name: 'A', spoilerVol: 0);
      const vol3Spoiler = BookCharacter(id: '2', aid: aid, name: 'B', spoilerVol: 3);

      expect(BookCharacters.currentReadingVolume(aid), 0);
      expect(noSpoiler.shouldHideSpoiler(0), isFalse);
      expect(vol3Spoiler.shouldHideSpoiler(0), isTrue);

      await ReadingProgress.save(aid, 'c2', 100);
      final v2 = BookCharacters.currentReadingVolume(aid);
      expect(v2, 2);
      expect(vol3Spoiler.shouldHideSpoiler(v2), isTrue);

      expect(BookCharacters.currentReadingVolume(aid, currentCid: 'c3'), 3);
      expect(vol3Spoiler.shouldHideSpoiler(3), isFalse);
      expect(vol3Spoiler.shouldHideSpoiler(4), isFalse);
    });

    test('智能拆姓/名、过滤冗余带空格日文别名与同姓冲突保护', () {
      final batch = [
        (name: '小鸠常悟朗', originalName: '小鳩常悟朗', spacedName: '小鳩 常悟朗', role: CharacterRole.main, aliases: const ['小鳩 常悟朗']),
        (name: '小佐内由纪', originalName: '小佐内ゆき', spacedName: '小佐内 ゆき', role: CharacterRole.main, aliases: const ['小佐内 ゆき']),
        (name: '小佐内母', originalName: '小佐内母', spacedName: '', role: CharacterRole.support, aliases: const <String>[]),
        (name: '堂岛健吾', originalName: '堂島健吾', spacedName: '堂島 健吾', role: CharacterRole.support, aliases: const ['堂島 健吾']),
        (name: '堂岛知里', originalName: '堂島知里', spacedName: '堂島 知里', role: CharacterRole.support, aliases: const <String>[]),
        (name: '艾莉丝·格雷拉特', originalName: 'エリス', spacedName: '', role: CharacterRole.main, aliases: const <String>[]),
      ];
      final out = BookCharacter.deriveCallNamesForBatch(batch);

      // 主角小鸠：拆出 小鸠 / 常悟朗，清除冗余日文带空格别名
      expect(out[0], containsAll(['小鸠', '常悟朗']));
      expect(out[0], isNot(contains('小鳩 常悟朗')));

      // 主角小佐内：优先独占 小佐内，拆出 由纪，清除 小佐内 ゆき
      expect(out[1], containsAll(['小佐内', '由纪']));
      expect(out[1], isNot(contains('小佐内 ゆき')));

      // 配角小佐内母：不抢占主角姓氏 小佐内
      expect(out[2], isNot(contains('小佐内')));

      // 同为配角的堂岛兄妹：跳过歧义姓氏 堂岛，各自保留唯一名字 健吾 / 知里
      expect(out[3], contains('健吾'));
      expect(out[3], isNot(contains('堂岛')));
      expect(out[3], isNot(contains('堂島 健吾')));
      expect(out[4], contains('知里'));
      expect(out[4], isNot(contains('堂岛')));

      // 西式音译名中点拆分
      expect(out[5], containsAll(['艾莉丝', '格雷拉特']));
    });

    group('批量推导人物称呼', () {
      ({String name, String originalName, String spacedName, String role, List<String> aliases}) entry(
        String name, {
        String role = CharacterRole.support,
        List<String> aliases = const [],
      }) => (name: name, originalName: '', spacedName: '', role: role, aliases: aliases);

      test('亲属称谓参与各长度姓氏的冲突判断，与词条顺序无关', () {
        final batch = [
          entry('　小佐内（母） '),
          entry('小佐直树'),
          entry('小佐内由纪'),
          entry(' 堂岛母 ', role: CharacterRole.main),
          entry('堂岛健吾', role: CharacterRole.main),
          entry('阿尔·赛斯'),
          entry('阿尔 和真'),
          entry('格雷拉特夫人'),
          entry('艾莉丝·格雷拉特'),
        ];
        final expected = [
          <String>[],
          ['直树'],
          ['由纪'],
          <String>[],
          ['健吾'],
          ['赛斯', '阿尔'],
          ['和真'],
          <String>[],
          ['艾莉丝'],
        ];
        expect(BookCharacter.deriveCallNamesForBatch(batch), expected);
        expect(BookCharacter.deriveCallNamesForBatch(batch.reversed.toList()), expected.reversed.toList());
      });

      test('共享名字只归唯一主角，保留原别名顺序且不派生他人全名', () {
        final batch = [
          entry('温水和彦', role: CharacterRole.main, aliases: [' 小温 ', '温水 和彦', '温水', '小温']),
          entry('堂岛和彦'),
          entry('雪之下雪乃', role: CharacterRole.main, aliases: ['阿雪']),
          entry('　雪之下 '),
          entry(' 雪乃 ', role: CharacterRole.setting),
        ];
        expect(BookCharacter.deriveCallNamesForBatch(batch), [
          ['小温', '温水', '和彦'],
          ['堂岛'],
          ['阿雪'],
          <String>[],
          <String>[],
        ]);
      });

      test('同名词条分别计数，同一词条的姓氏只计一次', () {
        final batch = [
          entry('堂岛健吾'),
          entry('堂岛健吾', role: CharacterRole.main),
          entry('小佐内由纪', role: CharacterRole.main),
          entry(' 小佐内由纪 ', role: CharacterRole.main),
        ];
        expect(BookCharacter.deriveCallNamesForBatch(batch), [
          <String>[],
          ['堂岛', '健吾'],
          <String>[],
          <String>[],
        ]);
      });
    });

    test('批量分层高亮、整理已有别名与批量删除', () async {
      const aid = '2505';
      final imported = await BookCharacters.importMany(
        aid,
        const [
          BookCharacter(id: '', aid: aid, name: '小佐内由纪', originalName: '小佐内ゆき', aliases: ['小佐内 ゆき'], role: CharacterRole.main),
          BookCharacter(id: '', aid: aid, name: '堂岛健吾', originalName: '堂島健吾', aliases: ['堂島 健吾'], role: CharacterRole.support),
          BookCharacter(id: '', aid: aid, name: '坂上', originalName: 'サカガミ', aliases: [], role: CharacterRole.support),
        ],
        shouldHighlight: (c) => c.role == CharacterRole.main,
      );
      expect(imported.length, 3);
      expect(BookCharacters.isHighlightActive(imported[0]), isTrue);
      expect(BookCharacters.isHighlightActive(imported[1]), isFalse);
      expect(BookCharacters.isHighlightActive(imported[2]), isFalse);

      // 一键整理已有词条：清除日文空格别名、补上常用中文称呼并同步刷新高亮正则
      final fixed = await BookCharacters.normalizeExisting(aid);
      expect(fixed, 2);
      final after = BookCharacters.of(aid);
      expect(after[0].aliases, containsAll(['小佐内', '由纪']));
      expect(after[0].aliases, isNot(contains('小佐内 ゆき')));
      final mainRule = ReplaceRules.all().singleWhere((r) => r.id == after[0].ruleId);
      expect(mainRule.pattern, contains('小佐内'));

      // 一键关闭全部高亮
      await BookCharacters.setHighlightForAll(aid, predicate: (_) => false);
      expect(BookCharacters.of(aid).every((c) => !BookCharacters.isHighlightActive(c)), isTrue);

      // 批量删除配角
      final delCount = await BookCharacters.deleteMany(aid, {after[1].id, after[2].id});
      expect(delCount, 2);
      expect(BookCharacters.of(aid).map((c) => c.name).toList(), ['小佐内由纪']);
    });

    test('batchUpdateCnSummaries：批量写入多条中文简介无写丢失，且不重复改写高亮规则', () async {
      const aid = '2099';
      final imported = await BookCharacters.importMany(
        aid,
        const [
          BookCharacter(id: 'b1', aid: aid, name: '角色甲', role: CharacterRole.main),
          BookCharacter(id: 'b2', aid: aid, name: '角色乙', role: CharacterRole.main),
          BookCharacter(id: 'b3', aid: aid, name: '角色丙', role: CharacterRole.support),
        ],
        enableHighlight: true,
      );
      expect(imported.length, 3);
      final rulesVerBefore = ReplaceRules.changes.value;
      final updated = await BookCharacters.batchUpdateCnSummaries(aid, const {
        'b1': '甲的萌娘百科中文简介',
        'b2': '乙的萌娘百科中文简介',
        'b3': '丙的萌娘百科中文简介',
      });
      expect(updated, 3);
      // 不重写高亮规则
      expect(ReplaceRules.changes.value, rulesVerBefore);
      final after = {for (final c in BookCharacters.of(aid)) c.id: c};
      expect(after['b1']!.cnSummary, '甲的萌娘百科中文简介');
      expect(after['b2']!.cnSummary, '乙的萌娘百科中文简介');
      expect(after['b3']!.cnSummary, '丙的萌娘百科中文简介');
      // activeHighlightRuleIds 批量查询准确
      final activeIds = BookCharacters.activeHighlightRuleIds();
      expect(after.values.every((c) => activeIds.contains(c.ruleId)), isTrue);

      // onlyIfEmpty=true 时不覆盖已有中文简介
      final skipped = await BookCharacters.batchUpdateCnSummaries(aid, const {'b1': '新简介不应覆盖'}, onlyIfEmpty: true);
      expect(skipped, 0);
      expect(BookCharacters.byId(aid, 'b1')!.cnSummary, '甲的萌娘百科中文简介');
    });
  });

  group('SyncMerge 增量合并 chars 与墓碑删除', () {
    test('按 id + ts 合并两端人物词典，遵循 ch:aid:id 墓碑删除并兼容 v3 快照', () async {
      const aid = '3001';
      final now = DateTime.now().millisecondsSinceEpoch;
      final localOld = BookCharacter(id: 'c1', aid: aid, name: '旧名', ts: now - 5000);
      final localNew = BookCharacter(id: 'c2', aid: aid, name: '本地更新版', ts: now - 1000);
      final localToBeDeleted = BookCharacter(id: 'c3', aid: aid, name: '将被远端删除', ts: now - 4000);
      await Hive.box('session').put('chars:$aid', [localOld.toMap(), localNew.toMap(), localToBeDeleted.toMap()]);

      // 本机 snapshot 携带 v:3 与 chars 字段
      final snap = SyncMerge.snapshot('devA');
      expect(snap['v'], 3);
      expect((snap['chars'] as Map)[aid], hasLength(3));

      final remote = <String, dynamic>{
        'v': 3,
        'device': 'devB',
        'at': now,
        'tomb': {'ch:$aid:c3': now - 2000},
        'chars': {
          aid: [
            BookCharacter(id: 'c1', aid: aid, name: '远端新名', aliases: const ['新别名'], ts: now - 2000).toMap(),
            BookCharacter(id: 'c2', aid: aid, name: '远端旧版', ts: now - 3000).toMap(),
            BookCharacter(id: 'c4', aid: aid, name: '远端新增角色', ts: now - 1500).toMap(),
          ],
        },
      };

      final merged = await SyncMerge.merge(remote, deviceId: 'devA');
      expect(merged, isTrue);

      final result = {for (final c in BookCharacters.of(aid)) c.id: c};
      expect(result.keys.toSet(), {'c1', 'c2', 'c4'}); // c3 被墓碑删除
      expect(result['c1']!.name, '远端新名'); // 远端 ts 更新，赢
      expect(result['c1']!.aliases, ['新别名']);
      expect(result['c2']!.name, '本地更新版'); // 本地 ts 更新，赢
      expect(result['c4']!.name, '远端新增角色'); // 新增合并进来
    });
  });

  testWidgets('showCharacterReaderSheet：防剧透折叠点击展开后可编辑保存笔记并触发搜索全书出场', (tester) async {
    const aid = '3009';
    late BookCharacter ch;
    await tester.runAsync(() async {
      await Volumes.saveCatalogue(aid, [
        CatVolume(title: '第一卷', chapters: [CatChapter(title: '第一章', cid: 'c1')]),
        CatVolume(title: '第三卷', chapters: [CatChapter(title: '第三章', cid: 'c3')]),
      ]);
      ch = await BookCharacters.upsert(
        const BookCharacter(
          id: '',
          aid: aid,
          name: '八奈见杏菜',
          originalName: '八奈見杏菜',
          aliases: ['老八'],
          role: CharacterRole.main,
          summary: '败犬女主一号。',
          spoilerVol: 3,
        ),
        enableHighlight: true,
        note: '第三卷重要伏笔',
      );
    });

    List<String>? searchedTerms;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () => showCharacterReaderSheet(
                  context, const ReaderPalette(Color(0xFFF6F1E7), Color(0xFF2B2A27)), Colors.blue, ReaderCharacterPanel(
                  aid: aid,
                  initial: ch,
                  currentCid: 'c1',
                  onSearchAppearances: (terms) => searchedTerms = terms,
                  onOpenDictionary: () {},
                  onChanged: () {},
                )),
                child: const Text('打开角色浮窗'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开角色浮窗'));
    await tester.pumpAndSettle();

    expect(find.text('八奈见杏菜'), findsOneWidget);
    expect(find.text('别名：老八'), findsOneWidget);
    expect(find.textContaining('防剧透保护'), findsOneWidget);
    expect(find.text('第三卷重要伏笔'), findsNothing);

    // 点击展开防剧透笔记
    await tester.tap(find.textContaining('防剧透保护'));
    await tester.pumpAndSettle();
    expect(find.text('第三卷重要伏笔'), findsOneWidget);

    // 点击搜索全书出场
    await tester.tap(find.text('搜索全书出场'));
    await tester.pumpAndSettle();
    expect(searchedTerms, ['八奈见杏菜', '老八']);
  });

  group('BookCharacters 内存缓存与本地头像索引', () {
    test('BookCharacters.of(aid)：未改动时复用同一不可变列表实例，变更后立即刷新', () async {
      const aid = '4100';
      await BookCharacters.upsert(const BookCharacter(id: 'k1', aid: aid, name: '角色A'));
      final first = BookCharacters.of(aid);
      final second = BookCharacters.of(aid);
      expect(identical(first, second), isTrue);
      expect(() => first.add(const BookCharacter(id: 'x', aid: aid, name: '非法修改')), throwsUnsupportedError);

      await BookCharacters.upsert(const BookCharacter(id: 'k2', aid: aid, name: '角色B'));
      final third = BookCharacters.of(aid);
      expect(identical(first, third), isFalse);
      expect(third.length, 2);
    });

    void mockAvatarDir(Future<String> Function(MethodCall) handler) {
      TestWidgetsFlutterBinding.ensureInitialized();
      BookCharacters.resetAvatarCacheForTest();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, handler);
      addTearDown(() {
        BookCharacters.resetAvatarCacheForTest();
        messenger.setMockMethodCallHandler(channel, null);
      });
    }

    test('同步清理缺失的头像不重复遍历其他书的人物，存在的头像仍在删除前复查', () async {
      mockAvatarDir((_) async => tmp.path);
      final file = File('${tmp.path}/char_avatar/hero.png')..createSync(recursive: true);
      final box = Hive.box('session');
      const avatars = {'a': 'old/missing.png', 'b': r'C:\old\hero.png', 'c': 'missing2.png'};
      var reads = 0;
      final retained = UnmodifiableListView(Iterable.generate(1, (_) {
        reads++;
        return const BookCharacter(id: 'kept', aid: '2', name: '保留').toMap();
      }));
      await box.putAll({
        'chars:1': [for (final e in avatars.entries) BookCharacter(id: e.key, aid: '1', name: '待清理', localAvatar: e.value).toMap()],
        'chars:2': retained,
      });
      reads = 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      await SyncMerge.merge({
        'v': 3,
        'device': 'peer',
        'at': now,
        'tomb': {for (final id in avatars.keys) 'ch:1:$id': now},
      }, deviceId: 'local');
      expect(reads, 2, reason: '合并时统一检查一次，只有 hero.png 需要在删除前再检查一次');
      expect(BookCharacters.of('1'), isEmpty);
      expect(file.existsSync(), isFalse);
      expect(BookCharacters.localAvatarFileSync('hero.png'), isNull);
    });

    test('等待头像目录加载期间其他书新增了引用，清理时保留文件', () async {
      final file = File('${tmp.path}/char_avatar/hero.png')..createSync(recursive: true);
      mockAvatarDir((_) async {
        await Hive.box('session').put('chars:2', [const BookCharacter(id: 'kept', aid: '2', name: '保留', localAvatar: r'C:\old\hero.png').toMap()]);
        return tmp.path;
      });
      await BookCharacters.deleteLocalAvatar('old/hero.png');
      expect(BookCharacters.localAvatarFileSync('hero.png'), isNotNull);
      expect(file.existsSync(), isTrue);
    });

    test('连续清理时跳过缺失头像，下一张仍能看到等待期间写入的引用', () async {
      mockAvatarDir((_) async => tmp.path);
      final file = File('${tmp.path}/char_avatar/hero.png')..createSync(recursive: true);
      await BookCharacters.ensureAvatarDirLoaded();
      Future<void> cleanup() async {
        await BookCharacters.deleteLocalAvatar('missing.png');
        await BookCharacters.deleteLocalAvatar('hero.png');
      }

      final pending = cleanup();
      // 目录已缓存，原先的目录查询和空删除各让出一次微任务。
      await Future<void>.value();
      await Future<void>.value();
      await Hive.box('session').put('chars:2', [const BookCharacter(id: 'kept', aid: '2', name: '保留', localAvatar: 'hero.png').toMap()]);
      await pending;
      expect(file.existsSync(), isTrue);
    });

    test('首次获取头像目录失败时保留文件，再次清理时重试加载', () async {
      final file = File('${tmp.path}/char_avatar/hero.png')..createSync(recursive: true);
      var attempts = 0;
      mockAvatarDir((_) async {
        if (++attempts == 1) throw PlatformException(code: 'unavailable');
        return tmp.path;
      });
      await BookCharacters.deleteLocalAvatar('hero.png');
      expect(file.existsSync(), isTrue);
      await BookCharacters.deleteLocalAvatar('hero.png');
      expect(file.existsSync(), isFalse);
    });

    test('本地头像目录索引：ensureAvatarDirLoaded 扫描建索引，增删同步维护且不回退 existsSync', () async {
      mockAvatarDir((_) async => tmp.path);

      final fileName = await BookCharacters.saveLocalAvatar('hero1', Uint8List.fromList([1, 2, 3, 4]));
      final resolved = BookCharacters.localAvatarFileSync(fileName);
      expect(resolved, isNotNull);
      expect(resolved!.existsSync(), isTrue);

      // 重置内存缓存后，在重新扫描前 localAvatarFileSync 必须返回 null（不走同步 existsSync）
      BookCharacters.resetAvatarCacheForTest();
      expect(BookCharacters.localAvatarFileSync(fileName), isNull);

      // 重新异步扫描后恢复命中
      await BookCharacters.ensureAvatarDirLoaded();
      expect(BookCharacters.localAvatarFileSync(fileName), isNotNull);

      // 删除后同步从索引与磁盘移除
      await BookCharacters.deleteLocalAvatar(fileName);
      expect(BookCharacters.localAvatarFileSync(fileName), isNull);
      expect(resolved.existsSync(), isFalse);
    });
  });
}

import 'dart:io';

import 'package:ark_novel/next/highlights.dart';
import 'package:ark_novel/next/sync_merge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('ark_highlights_test_');
    Hive.init(dir.path);
    await Hive.openBox('session');
  });

  tearDown(() async {
    await Hive.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('划线删除开始后立即可见墓碑，并发合并旧设备的副本不会复活', () async {
    final entry = await HighlightStore.add(aid: '1', cid: '2', chapter: '章', start: 0, end: 1, quote: '字');
    final removing = HighlightStore.remove(entry.id);
    expect(SyncMerge.tombs(), contains('hl:${entry.id}'));
    await Future.wait([
      removing,
      SyncMerge.merge({'v': 1, 'device': 'other', 'highlights': [entry.toMap()]}, deviceId: 'mine'),
    ]);
    expect(HighlightStore.byId(entry.id), isNull);
  });

  test('删除来自快时钟的划线后，重放旧快照不会恢复它', () async {
    final future = DateTime.now().millisecondsSinceEpoch + 60000;
    final h = HighlightEntry(id: 'h', aid: 'a', cid: 'c', chapter: '章', start: 2, end: 3, quote: '字', at: future);
    final peer = {'v': 1, 'device': 'other', 'highlights': [h.toMap()]};
    await SyncMerge.merge(peer, deviceId: 'mine');
    expect(HighlightStore.byId('h'), isNotNull);
    await HighlightStore.remove('h');
    await SyncMerge.merge(peer, deviceId: 'mine');
    expect(HighlightStore.byId('h'), isNull);
  });

  test('时钟落后时编辑同步来的划线，编辑版本能被另一端接收', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final h = HighlightEntry(id: 'h', aid: 'a', cid: 'c', chapter: '章', start: 2, end: 3, quote: '字', at: now + 60000);
    await HighlightStore.upsert(h);
    final edited = await HighlightStore.upsert(h.copyWith(note: '新笔记', at: now));
    await Hive.box('session').put('highlights', [h.toMap()]);
    await SyncMerge.merge({'v': 1, 'device': 'other', 'highlights': [edited.toMap()]}, deviceId: 'mine');
    expect(HighlightStore.byId('h')?.note, '新笔记');
  });

  test('HighlightStore CRUD, ordering, tombstone, and Markdown export', () async {
    final h1 = await HighlightStore.add(
      aid: '100',
      cid: 'c1',
      chapter: '第一章 序幕',
      start: 20,
      end: 32,
      quote: '夕阳沉入地平线。',
      note: '氛围很棒',
      color: 1,
    );
    final h2 = await HighlightStore.add(
      aid: '100',
      cid: 'c1',
      chapter: '第一章 序幕',
      start: 4,
      end: 12,
      quote: '清晨的风吹过。',
      color: 2,
    );

    final byChapter = HighlightStore.forChapter('100', 'c1');
    expect(byChapter.map((e) => e.id).toList(), [h2.id, h1.id]); // 按 start 升序

    final md = HighlightStore.exportMarkdown('100', '测试轻小说');
    expect(md, contains('# 测试轻小说'));
    expect(md, contains('## 第一章 序幕'));
    expect(md, contains('> 清晨的风吹过。'));
    expect(md, contains('> 夕阳沉入地平线。'));
    expect(md, contains('- 笔记：氛围很棒'));

    await HighlightStore.remove(h2.id);
    expect(HighlightStore.all('100').map((e) => e.id).toList(), [h1.id]);
    expect(SyncMerge.tombs().containsKey('hl:${h2.id}'), isTrue);
  });

  test('SyncMerge merges highlights by id/timestamp and respects hl: tombstones', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await HighlightStore.upsert(
      HighlightEntry(
        id: 'hl_keep',
        aid: '100',
        cid: 'c1',
        chapter: '第一章',
        start: 0,
        end: 5,
        quote: '旧句子',
        note: '旧笔记',
        color: 0,
        at: now - 5000,
      ),
    );
    await HighlightStore.upsert(
      HighlightEntry(
        id: 'hl_deleted',
        aid: '100',
        cid: 'c1',
        chapter: '第一章',
        start: 10,
        end: 15,
        quote: '将被删除',
        at: now - 5000,
      ),
    );

    final remote = <String, dynamic>{
      'v': 3,
      'device': 'remote-dev',
      'at': now,
      'tomb': {'hl:hl_deleted': now - 1000},
      'highlights': [
        {
          'id': 'hl_keep',
          'aid': '100',
          'cid': 'c1',
          'chapter': '第一章',
          'start': 0,
          'end': 5,
          'quote': '旧句子',
          'note': '新笔记',
          'color': 3,
          'at': now - 1000,
        },
        {
          'id': 'hl_new',
          'aid': '100',
          'cid': 'c2',
          'chapter': '第二章',
          'start': 2,
          'end:': 8,
          'end': 8,
          'quote': '远端新增',
          'note': '',
          'color': 2,
          'at': now - 500,
        },
      ],
    };

    final merged = await SyncMerge.merge(remote, deviceId: 'local-dev');
    expect(merged, isTrue);

    final all = HighlightStore.all('100');
    expect(all.map((e) => e.id).toSet(), {'hl_keep', 'hl_new'});
    final kept = HighlightStore.byId('hl_keep')!;
    expect(kept.note, '新笔记');
    expect(kept.color, 3);

    // 快照中包含 highlights
    final snap = SyncMerge.snapshot('local-dev');
    expect((snap['highlights'] as List).length, 2);
  });

  test('HighlightStore.forChapter 返回缓存不可变列表并在变更时失效刷新', () async {
    await HighlightStore.add(aid: '200', cid: 'c1', chapter: '第一章', start: 10, end: 20, quote: '第二句');
    await HighlightStore.add(aid: '200', cid: 'c1', chapter: '第一章', start: 2, end: 8, quote: '第一句');

    final l1 = HighlightStore.forChapter('200', 'c1');
    final l2 = HighlightStore.forChapter('200', 'c1');
    expect(identical(l1, l2), isTrue);
    expect(l1.map((e) => e.start).toList(), [2, 10]);
    expect(() => l1.add(l1.first), throwsUnsupportedError);

    final added = await HighlightStore.add(aid: '200', cid: 'c1', chapter: '第一章', start: 5, end: 9, quote: '中间句');
    final l3 = HighlightStore.forChapter('200', 'c1');
    expect(identical(l1, l3), isFalse);
    expect(l3.map((e) => e.start).toList(), [2, 5, 10]);
    expect(HighlightStore.byId(added.id)?.quote, '中间句');
  });

  test('正文变了（替换规则、繁简切换）时划线按原文重新定位，找不到就不画', () {
    HighlightEntry h(int start, int end, String quote) =>
        HighlightEntry(id: '$start', aid: 'a', cid: 'c', chapter: '', start: start, end: end, quote: quote, at: 0);
    const text = '他说：猫在屋顶上。她说：猫在屋顶上。';
    final ok = [h(3, 9, '猫在屋顶上。')];
    expect(identical(placeHighlights(text, ok), ok), isTrue);

    // 替换规则在前面多插了三个字：原位置附近的同一句被找回
    const shifted = '主角他说：猫在屋顶上。她说：猫在屋顶上。';
    final moved = placeHighlights(shifted, ok).single;
    expect((moved.start, moved.end), (5, 11));
    expect(shifted.substring(moved.start, moved.end), '猫在屋顶上。');

    // 两处相同时取离原位置近的那处
    final second = placeHighlights(shifted, [h(12, 18, '猫在屋顶上。')]).single;
    expect(second.start, 14);

    // 原文不在了、位置越界：不画
    expect(placeHighlights('全换掉了', ok), isEmpty);
    expect(placeHighlights('短', [h(0, 5, '')]), isEmpty);

    // 保存时去掉了首尾空白：位置上的文字去掉空白后一致就不动
    final spaced = [h(2, 9, '猫在屋顶上。')];
    expect(identical(placeHighlights('说：　猫在屋顶上。', spaced), spaced), isTrue);
  });
}

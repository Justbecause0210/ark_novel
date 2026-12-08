import 'dart:io';

import 'package:ark_novel/next/characters.dart';
import 'package:ark_novel/next/sync_merge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory tmp;
  late Box box;

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('ark_note_sync');
    Hive.init(tmp.path);
    box = await Hive.openBox('session');
  });
  setUp(() => box.clear());
  tearDownAll(() async {
    await Hive.close();
    tmp.deleteSync(recursive: true);
  });

  Map<String, Object> stamp(int counter, String writer, {bool deleted = false}) => {'counter': counter, 'writer': writer, 'deleted': deleted};
  Map<String, dynamic> snapshot(String device, {Map? text, Map? meta}) => {
    'v': 3, 'device': device, 'at': DateTime.now().millisecondsSinceEpoch,
    if (text != null) 'notes': {'book': text},
    if (meta != null) 'noteMeta': {'book': meta},
  };
  Future<bool> merge(Map<String, dynamic> data) => SyncMerge.merge(data, deviceId: 'here');

  test('按条合并编辑与删除，旧快照仅补缺项，重新导入已合并快照不会再通知', () async {
    final edits = snapshot('A', text: {'x': '旧编辑', 'extra': '独立备注'}, meta: {'x': stamp(1, 'A'), 'extra': stamp(1, 'A')});
    final deletion = snapshot('B', meta: {'x': stamp(2, 'B', deleted: true)});
    final legacy = snapshot('C', text: {'x': '旧正文', 'extra': '旧备注', 'missing': '补入'});
    await merge(edits);
    final before = BookCharacters.changes.value;
    await merge(deletion);
    expect(BookCharacters.changes.value, before + 1);
    await merge(legacy);
    expect(box.get('notes:book'), {'extra': '独立备注', 'missing': '补入'});
    final changes = BookCharacters.changes.value;
    expect(await merge(edits), isFalse);
    expect(await merge(deletion), isFalse);
    expect(BookCharacters.changes.value, changes);
    expect(SyncMerge.isSnapshotKey('noteMeta:book'), isTrue);
    final exported = await SyncMerge.snapshotAsync('here');
    expect(exported['notes'], {'book': {'extra': '独立备注', 'missing': '补入'}});
    expect(exported['noteMeta'], {'book': {'x': stamp(2, 'B', deleted: true), 'extra': stamp(1, 'A')}});
    await merge(snapshot('A', text: {'x': '重建'}, meta: {'x': stamp(3, 'A')}));
    expect(box.get('notes:book')['x'], '重建');
  });

  test('相同计数的并发编辑按写入者收敛，并发删除优先，不受拉取顺序影响', () async {
    final a = snapshot('A', text: {'edit': '甲', 'remove': '甲'}, meta: {'edit': stamp(7, 'A'), 'remove': stamp(7, 'Z')});
    final b = snapshot('B', text: {'edit': '乙'}, meta: {'edit': stamp(7, 'B'), 'remove': stamp(7, 'A', deleted: true)});
    for (final order in [[a, b], [b, a]]) {
      await box.clear();
      for (final data in order) {
        await merge(data);
      }
      expect(box.get('notes:book'), {'edit': '乙'});
      expect(box.get('noteMeta:book'), {'edit': stamp(7, 'B'), 'remove': stamp(7, 'A', deleted: true)});
    }
  });

  test('同一设备从备份分叉后，相同版本的不同正文合并顺序不影响结果', () async {
    final first = snapshot('A', text: {'edit': 'apple'}, meta: {'edit': stamp(1, 'A')});
    final second = snapshot('B', text: {'edit': 'pear'}, meta: {'edit': stamp(1, 'A')});
    for (final order in [[first, second], [second, first]]) {
      await box.clear();
      for (final data in order) {
        await merge(data);
      }
      expect(box.get('notes:book'), {'edit': 'pear'});
    }
  });

  test('本机版本与正文对不上时丢掉对不上的版本、保留正文，导出和合并都不再中止', () async {
    await box.putAll({
      'notes:book': {'kept': '删除标记残留，正文还在', 'ok': '正常'},
      'noteMeta:book': {'lost': stamp(1, 'A'), 'kept': stamp(2, 'A', deleted: true), 'ok': stamp(3, 'A'), 'bad': {'counter': 0}},
    });
    final exported = await SyncMerge.snapshotAsync('here');
    expect(exported['notes'], {'book': {'kept': '删除标记残留，正文还在', 'ok': '正常'}});
    expect(exported['noteMeta'], {'book': {'ok': stamp(3, 'A')}});
    expect(box.get('noteMeta:book'), {'ok': stamp(3, 'A')});

    // 合并时同样先修好本机：其他设备的版本把丢失的正文补回来
    await box.put('noteMeta:book', {'lost': stamp(1, 'A'), 'ok': stamp(3, 'A')});
    await merge(snapshot('B', text: {'lost': '从别的设备补回'}, meta: {'lost': stamp(1, 'A')}));
    expect(box.get('notes:book'), {'kept': '删除标记残留，正文还在', 'ok': '正常', 'lost': '从别的设备补回'});
    expect(box.get('noteMeta:book'), {'lost': stamp(1, 'A'), 'ok': stamp(3, 'A')});
  });

  test('快照中的无效版本或正文关系先报告错误，本机一项也不修改', () async {
    await box.put('notes:book', {'keep': '原值'});
    for (final invalid in [
      snapshot('A', text: {'edit': '文本'}, meta: {'edit': stamp(0, 'A')}),
      snapshot('A', meta: {'edit': stamp(1, '')}),
      snapshot('A', meta: {'edit': stamp(1, 'A')}),
      snapshot('A', text: {'edit': '未删除'}, meta: {'edit': stamp(1, 'A', deleted: true)}),
      snapshot('A')..['noteMeta'] = {'book': 0},
    ]) {
      invalid['rating'] = {'book': 5};
      await expectLater(merge(invalid), throwsFormatException);
      expect(box.get('notes:book'), {'keep': '原值'});
      expect(box.containsKey('rating:book'), isFalse);
    }
  });
}

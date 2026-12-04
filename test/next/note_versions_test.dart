import 'dart:io';

import 'package:ark_novel/next/note_versions.dart';
import 'package:ark_novel/next/rules.dart';
import 'package:ark_novel/next/sync.dart';
import 'package:path/path.dart' as p;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory tmp;
  late Box box;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('ark_note_versions');
    Hive.init(tmp.path);
    box = await Hive.openBox('session');
    await box.put('sync:device', 'mine');
  });

  tearDown(() async {
    await Hive.close();
    tmp.deleteSync(recursive: true);
  });

  test('两个独立设备写入、删除和重建同一备注，多轮交换真实快照后收敛', () async {
    Future<void> openDevice(String id) async {
      if (Hive.isBoxOpen('session')) await Hive.box('session').close();
      final box = await Hive.openBox('session', path: p.join(tmp.path, id));
      if (!box.containsKey('sync:device')) await box.put('sync:device', id);
    }

    await openDevice('phone');
    await RuleNotes.set('book', 'note', '初稿');
    final initial = Sync.snapshot();
    await openDevice('mac');
    await Sync.merge(initial);
    await RuleNotes.set('book', 'note', '电脑改稿');
    final edit = Sync.snapshot();
    await openDevice('phone');
    await RuleNotes.set('book', 'note', '');
    await Sync.merge(edit);
    expect(RuleNotes.get('book', 'note'), '');
    final deletion = Sync.snapshot();
    await openDevice('mac');
    await Sync.merge(deletion);
    await Sync.merge(initial);
    expect(RuleNotes.get('book', 'note'), '');
    await RuleNotes.set('book', 'note', '重新摘录');
    final newNote = Sync.snapshot();
    await openDevice('phone');
    await Sync.merge(newNote);
    await Sync.merge(edit);
    expect(RuleNotes.get('book', 'note'), '重新摘录');
    expect(Sync.snapshot()['noteMeta'], newNote['noteMeta']);
  });

  test('备注新增、修改、删除、重建都有版本，重复操作不推进计数', () async {
    Map stamp(int counter, {bool deleted = false}) => {'counter': counter, 'writer': 'mine', 'deleted': deleted};
    await box.put('notes:book', {'legacy': '旧备注'});
    await RuleNotes.set('book', 'a', '第一版');
    expect(box.get('noteMeta:book'), {'a': stamp(1)});
    await RuleNotes.set('book', 'a', '第二版');
    await RuleNotes.set('book', 'a', '第二版');
    expect(box.get('noteMeta:book'), {'a': stamp(2)});
    await RuleNotes.set('book', 'a', ' ');
    await RuleNotes.set('book', 'a', '');
    expect(box.get('notes:book'), {'legacy': '旧备注'});
    expect(box.get('noteMeta:book'), {'a': stamp(3, deleted: true)});
    await RuleNotes.set('book', 'a', '重建');
    expect(box.get('noteMeta:book'), {'a': stamp(4)});
    await RuleNotes.set('book', 'legacy', '');
    expect(box.get('noteMeta:book'), {'a': stamp(4), 'legacy': stamp(5, deleted: true)});
  });

  test('回滚恢复后的首次编辑沿用本机时钟，并且超过已观察到的远端版本', () async {
    await box.putAll({
      'sync:noteClock': 18,
      'notes:b': {'x': '旧副本', 'y': '已合并'},
      'noteMeta:b': {
        'x': {'counter': 4, 'writer': 'mine', 'deleted': false},
        'y': {'counter': 55, 'writer': 'remote', 'deleted': false},
      },
    });
    await RuleNotes.set('b', 'x', '恢复后编辑');
    expect(box.get('noteMeta:b')['x']['counter'], 19);
    await RuleNotes.set('b', 'y', '编辑远端备注');
    expect(box.get('sync:noteClock'), 56);
    expect(box.get('noteMeta:b')['y'], {'counter': 56, 'writer': 'mine', 'deleted': false});
  });

  test('版本先按计数排序，同时编辑时删除优先，同类编辑再按设备编号裁决', () {
    const a = NoteVersion(counter: 7, writer: 'a', deleted: false);
    const b = NoteVersion(counter: 7, writer: 'b', deleted: false);
    const removed = NoteVersion(counter: 7, writer: 'a', deleted: true);
    const recreated = NoteVersion(counter: 8, writer: 'a', deleted: false);
    expect([recreated, removed, b, a]..sort(), [a, b, removed, recreated]);
    expect(NoteVersion.fromMap(a.toMap())!.compareTo(a), 0);
    expect(NoteVersion.fromMap({...a.toMap(), 'counter': NoteVersion.maxCounter + 1}), isNull);
  });

  test('首次写入生成设备编号，之后保持一致；同一事务内多书沿用待写时钟', () async {
    await box.delete('sync:device');
    final writes = NoteVersions.localWrites('b', {'one': '一'});
    writes.addAll(NoteVersions.localWrites('c', {'two': '二'}, counterFloor: writes['sync:noteClock'] as int?));
    await box.putAll(writes);
    final id = box.get('sync:device');
    expect(id, isA<String>().having((s) => s.isNotEmpty, 'nonempty', true));
    expect(box.get('noteMeta:b')['one'], {'counter': 1, 'writer': id, 'deleted': false});
    expect(box.get('noteMeta:c')['two'], {'counter': 2, 'writer': id, 'deleted': false});
    expect(box.get('sync:noteClock'), 2);
    expect(persistentSyncDeviceId(), id);
  });

  test('显式清空本地未记录的备注会生成墓碑，多次清空只生成一次', () async {
    await RuleNotes.set('b', 'remote-only', '');
    await RuleNotes.set('b', 'remote-only', '');
    expect(box.get('noteMeta:b'), {
      'remote-only': {'counter': 1, 'writer': 'mine', 'deleted': true},
    });
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/backup.dart';
import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/rules.dart';
import 'package:ark_novel/next/sync.dart';
import 'package:ark_novel/next/updates.dart';
import 'package:ark_novel/next/volumes.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  late String support;
  late String zip;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('ark_backup_test');
    Hive.init(tmp.path);
    support = p.join(tmp.path, 'support');
    zip = p.join(tmp.path, 'b.zip');
    await Directory(p.join(support, 'imgcache')).create(recursive: true);
  });

  tearDown(() async {
    await Hive.close();
    tmp.deleteSync(recursive: true);
  });

  test('导出、改乱、导入后除登录信息外完全恢复，多出来的数据被清掉', () async {
    final box = await Hive.openBox('session');
    final data = {
      'lib:books': {'1': {'aid': '1', 'title': '书名', 'added': 5, 'cats': ['c']}},
      'lib:cats': [{'id': 'c', 'name': '在追'}],
      'stats:day': {'2026-10-21': 2728},
      'stats:ch:1': {'a': {'2026-10-21': 7}},
      'vols:1': [{'t': '第一卷', 'c': ['c1']}],
      'vdone:1': {'第一卷': 9},
      'vrate:1': {'第一卷': 5},
      'updates': [{'aid': '1', 'cid': 'c1', 'time': 3, 'img': '', 'title': '书名', 'chapter': '序'}],
      'rules': [{'p': 'x', 'r': '', 'e': true}],
      'updates:at:1': 3,
      'sync:device': 'dA',
      'sync:stats:dB': '{}',
      'r.fontSize': 18.0,
      'p.shelf.perCat': true,
      'palette': 7,
      'searchHistory': ['冰菓'],
    };
    await box.putAll(data);
    await box.putAll({
      'lib:imported': 'source',
      'lib:books': {'1': {...(data['lib:books'] as Map)['1'] as Map, 'bid': 'source-bid'}},
    });
    await box.putAll({'cookie': 'old-cookie', 'cf:a.com': 'old-cf', 'sync:user': 'old-user', 'avatar': '/data/old/files/avatar/x.png'});
    await File(p.join(support, 'imgcache', 'cover')).writeAsString('封面');
    await Directory(p.join(support, 'avatar')).create();
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==');
    await File(p.join(support, 'avatar', 'x.png')).writeAsBytes(png);

    await Backup.pack(zip, Backup.make(), support);

    // 备份里没有登录信息
    final input = InputFileStream(zip);
    final files = ZipDecoder().decodeStream(input).files;
    expect(files.map((f) => f.name).toSet(), {'data.json', 'files/avatar/x.png'}); // 封面能重新下载，不进备份
    final json = utf8.decode(files.firstWhere((f) => f.name == 'data.json').content as List<int>);
    await input.close();
    expect(json, isNot(contains('old-cookie')));
    expect(json, isNot(contains('old-cf')));
    expect(json, isNot(contains('old-user')));

    // 恢复之前本机变了：多了书和新键，换了登录，头像没了
    await box.putAll({
      'lib:books': {'2': {'aid': '2', 'bid': 'target-bid'}},
      'lib:imported': 'target', 'lib:opsFor': 'target', 'lib:ops': {'2': {'op': 'remove', 'bid': 'target-bid'}},
    });
    await box.put('stats:ch:9', {});
    await box.put('cookie', 'new-cookie');
    await File(p.join(support, 'avatar', 'x.png')).delete();
    await box.close();

    await Backup.unpack(zip, support);
    await Backup.apply(support);

    final restored = await Hive.openBox('session');
    for (final e in data.entries) {
      expect(restored.get(e.key), e.value, reason: e.key);
    }
    expect(restored.get('lib:imported'), isNull);
    expect(restored.get('lib:ops'), isNull);
    expect(restored.get('lib:opsFor'), isNull);
    expect(Volumes.of('1').single.cids, ['c1']);
    expect(UpdateStore.feed().single.chapter, '序');
    expect(ReplaceRules.allView().single.id, 'r0');
    expect(restored.containsKey('stats:ch:9'), false);
    expect(restored.get('cookie'), 'new-cookie');
    expect(restored.get('avatar'), p.join(support, 'avatar', 'x.png'));
    expect(File(p.join(support, 'avatar', 'x.png')).readAsBytesSync(), png);
    expect(File(p.join(support, 'imgcache', 'cover')).existsSync(), true); // 缓存不动
    expect(Directory(p.join(support, 'restore_pending')).existsSync(), false);

    // 没有待恢复的备份时什么也不做
    await restored.close();
    await Backup.apply(support);
    expect((await Hive.openBox('session')).get('palette'), 7);
  });

  Future<void> writeZip(Map<String, String> files) async {
    final z = ZipFileEncoder()..create(zip);
    files.forEach((k, v) => z.addArchiveFile(ArchiveFile.string(k, v)));
    await z.close();
  }

  const autoKey = 'p.${P.appUpdateAuto}';
  for (final incoming in [null, true, 'invalid']) {
    test('应用更新开关不进备份，旧 ZIP 中的值为 $incoming 时保留本机关闭状态', () async {
      final box = await Hive.openBox('session');
      await AppPrefs.write(P.appUpdateAuto, false);
      expect(Backup.makeData()['box'], isNot(contains(autoKey)));
      await box.close();
      final saved = {'palette': 2, autoKey: ?incoming};
      await writeZip({'data.json': jsonEncode({'backup': 3, 'box': saved})});
      await Backup.unpack(zip, support);
      await Backup.apply(support);
      final restored = await Hive.openBox('session');
      expect(restored.get('palette'), 2);
      expect(AppPrefs.read(P.appUpdateAuto, true), isFalse);
    });
  }

  test('旧版本已发布 ready 后重试恢复，也要重新读取本机应用更新开关', () async {
    final box = await Hive.openBox('session');
    await AppPrefs.write(P.appUpdateAuto, true);
    await box.close();
    final obstruction = await File(p.join(support, 'avatar')).writeAsString('模拟切换失败');
    await writeZip({'data.json': '{"backup":3,"box":{"palette":2}}'});
    await Backup.unpack(zip, support);
    await expectLater(Backup.apply(support), throwsA(isA<FileSystemException>()));
    expect(await File(p.join(support, 'restore_pending', 'ready')).exists(), isTrue);
    await obstruction.delete();
    final live = await Hive.openBox('session');
    await AppPrefs.write(P.appUpdateAuto, false);
    await live.close();
    await Backup.apply(support);
    final restored = await Hive.openBox('session');
    expect(restored.get('palette'), 2);
    expect(AppPrefs.read(P.appUpdateAuto, true), isFalse);
  });

  test('快照引用的头像被清理或替换时导出失败，不得用其他文件顶替，也不留残缺 ZIP', () async {
    final box = await Hive.openBox('session');
    final file = File(p.join(support, 'avatar', 'selected.png'));
    await box.put('avatar', file.path);
    final snapshot = Backup.make();
    Future<void> expectMissing() async {
      await expectLater(Backup.pack(zip, snapshot, support), throwsA(isA<FormatException>().having((e) => e.message, '附件', contains('头像'))));
      expect(await File(zip).exists(), isFalse);
    }
    await expectMissing();
    await file.parent.create();
    final other = await File(p.join(file.parent.path, 'other.png')).writeAsString('new');
    await box.put('avatar', other.path);
    await expectMissing();
    await file.create();
    await expectMissing();
  });

  test('旧 ZIP 缺少头像附件时拒绝恢复，本机同名头像和数据库保留', () async {
    final box = await Hive.openBox('session');
    final file = File(p.join(support, 'avatar', 'same.png'));
    await file.parent.create();
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==');
    await file.writeAsBytes(png);
    await box.putAll({'themeMode': 2, 'avatar': file.path});
    await box.close();
    await writeZip({'data.json': jsonEncode({'backup': 3, 'box': {'avatar': r'C:\old\avatar\same.png'}})});
    await Backup.unpack(zip, support);
    await expectLater(Backup.apply(support), throwsFormatException);
    expect(await File(p.join(support, 'restore_pending', 'ready')).exists(), isFalse);
    await Backup.discardPending(support);
    expect((await Hive.openBox('session')).get('themeMode'), 2);
    expect(await file.readAsBytes(), png);
  });

  test('完整备份还原备注版本和删除记录，保留目标设备身份及本机版本高水位', () async {
    final box = await Hive.openBox('session');
    await box.put('sync:device', 'source');
    await RuleNotes.set('book', 'kept', '原文');
    await RuleNotes.set('book', 'removed', '资料');
    await RuleNotes.set('book', 'removed', '');
    final versions = box.get('noteMeta:book');
    final backup = Backup.make();
    expect((jsonDecode(backup)['box'] as Map).containsKey('sync:noteClock'), isFalse);
    await Backup.pack(zip, backup, support);
    await box.putAll({'sync:device': 'target', 'sync:noteClock': 80});
    await box.close();
    await Backup.unpack(zip, support);
    await Backup.apply(support);
    final target = await Hive.openBox('session');
    expect(Sync.deviceId, 'target');
    expect(RuleNotes.of('book'), {'kept': '原文'});
    expect(target.get('noteMeta:book'), versions);
    await Sync.merge({
      'v': 1, 'device': 'oldDevice',
      'notes': {'book': {'kept': '已过期', 'removed': '旧设备保留的内容', 'missing': '补录'}},
    });
    expect(RuleNotes.of('book'), {'kept': '原文', 'missing': '补录'});
    await RuleNotes.set('book', 'removed', '重新写');
    final rewritten = target.get('noteMeta:book')['removed'];
    expect(rewritten['writer'], 'target');
    expect(rewritten['counter'], greaterThan(80));
    expect(rewritten['deleted'], false);
  });

  test('旧 JSON 合并备份只补缺项，保留已编辑和已删除的备注', () async {
    await Hive.openBox('session');
    await RuleNotes.set('book', 'kept', '新内容');
    await RuleNotes.set('book', 'removed', '');
    await Backup.restore(jsonEncode({
      'v': 1, 'device': 'legacy', 'backup': 2,
      'notes': {'book': {'kept': '过期内容', 'removed': '不应还原', 'other': '旧摘录'}},
    }));
    expect(RuleNotes.of('book'), {'kept': '新内容', 'other': '旧摘录'});
  });

  test('无版本的旧 ZIP 恢复后可编辑并首次生成备注版本', () async {
    await writeZip({'data.json': jsonEncode({
      'backup': 3, 'at': DateTime.now().millisecondsSinceEpoch,
      'box': {'notes:book': {'legacy': '旧文字'}},
    })});
    await Backup.unpack(zip, support);
    await Backup.apply(support);
    final box = await Hive.openBox('session');
    expect(RuleNotes.get('book', 'legacy'), '旧文字');
    expect(box.get('noteMeta:book'), isNull);
    await RuleNotes.set('book', 'legacy', '新文字');
    expect(Sync.snapshot()['notes']['book']['legacy'], '新文字');
    expect(Sync.snapshot()['noteMeta']['book']['legacy']['writer'], Sync.deviceId);
  });

  test('新库无法写入或读回时，旧进度和附件仍完整，放弃恢复后正常启动', () async {
    final box = await Hive.openBox('session');
    await box.put('progress:1', ['old', 12, 123]);
    await box.close();
    final avatar = File(p.join(support, 'avatar', 'mine'));
    await avatar.parent.create();
    await avatar.writeAsString('original');
    for (final invalid in [
      {'x' * 256: true},
      {'progress:1': ['broken']},
      {'noteMeta:1': {'r': {'counter': 1, 'deleted': false, 'writer': 'dA'}}},
      {'lib:books': {'1': false}},
      {'vols:1': [{'t': '第一卷'}]},
      {'updates': [{'aid': '1', 'cid': 'c1', 'time': 3}]},
      {'rules': [{'id': 'bad', 'ts': 4}]},
    ]) {
      await writeZip({'data.json': jsonEncode({'backup': 3, 'box': invalid})});
      await Backup.unpack(zip, support);
      await expectLater(Backup.apply(support), throwsA(anything));
      await Backup.discardPending(support);
      final original = await Hive.openBox('session');
      expect(original.get('progress:1'), ['old', 12, 123]);
      expect(await avatar.readAsString(), 'original');
      expect(await Backup.hasPending(support), false);
      await original.close();
    }
  });

  for (final discard in [true, false]) {
    test('附件切换失败及进程中断后${discard ? '放弃恢复' : '重试'}，数据库与附件属于同一份数据', () async {
      final box = await Hive.openBox('session');
      await box.put('palette', 1);
      await box.close();
      final avatar = Directory(p.join(support, 'avatar'));
      await avatar.create();
      await File(p.join(avatar.path, 'old')).writeAsString('old');
      final obstruction = await File(p.join(support, 'font')).writeAsString('占用目录名');
      await writeZip({'data.json': '{"backup":3,"box":{"palette":2}}', 'files/avatar/new': 'new'});
      await Backup.unpack(zip, support);
      await expectLater(Backup.apply(support), throwsA(isA<FileSystemException>()));
      expect(await File(p.join(avatar.path, 'old')).exists(), true);
      final original = await Hive.openBox('session');
      expect(original.get('palette'), 1);
      await original.close();

      // 模拟在下次启动切换完 avatar、但还没发布新数据库时进程退出。
      final pending = p.join(support, 'restore_pending');
      await obstruction.delete();
      await avatar.rename(p.join(pending, 'previous', 'avatar'));
      await Directory(p.join(pending, 'files', 'avatar')).rename(avatar.path);
      if (discard) {
        await Backup.discardPending(support);
      } else {
        await Backup.apply(support);
      }
      expect((await Hive.openBox('session')).get('palette'), discard ? 1 : 2);
      expect(await File(p.join(avatar.path, discard ? 'old' : 'new')).exists(), true);
      expect(await Backup.hasPending(support), false);
    });
  }

  test('新数据库已发布但还没清理日志，再启动保留已提交的数据且不重复递增恢复代数', () async {
    final box = await Hive.openBox('session');
    final livePath = box.path!;
    await box.put('sync:restoreGeneration', 7);
    await box.close();
    final obstruction = await File(p.join(support, 'avatar')).writeAsString('模拟切换失败');
    await writeZip({'data.json': '{"backup":3,"box":{"palette":2}}'});
    await Backup.unpack(zip, support);
    await expectLater(Backup.apply(support), throwsA(isA<FileSystemException>()));
    await obstruction.delete();

    // 重建提交点紧随其后的磁盘状态，再执行真正的启动恢复。
    for (final d in ['avatar', 'font', 'reader_bg', 'char_avatar']) {
      await Directory(p.join(support, 'restore_pending', 'files', d)).rename(p.join(support, d));
    }
    await File(p.join(p.dirname(livePath), 'ark_restore_staging', 'session.hive')).rename(livePath);
    await Backup.apply(support);
    final committed = await Hive.openBox('session');
    expect(committed.get('sync:restoreGeneration'), 8);
    expect(committed.get('palette'), 2);
    expect(await Backup.hasPending(support), false);
  });

  test('附件内容损坏但大小未变时在导入阶段拒绝', () async {
    final bytes = utf8.encode('original-avatar-contents');
    final archive = Archive()
      ..addFile(ArchiveFile.string('data.json', '{"backup":3,"box":{}}'))
      ..addFile(ArchiveFile.noCompress('files/avatar/photo', bytes.length, bytes));
    final packed = ZipEncoder().encodeBytes(archive);
    final index = latin1.decode(packed).indexOf('original-avatar-contents');
    expect(index, greaterThan(0));
    packed[index] ^= 1;
    await File(zip).writeAsBytes(packed);
    await expectLater(Backup.unpack(zip, support), throwsA(isA<FormatException>()));
    expect(await Backup.hasPending(support), false);
  });

  test('不认识的文件不解压、不生效', () async {
    for (final files in [
      {'../evil': 'x', 'data.json': '{"backup":3,"box":{}}'},
      {'files/avatar/../../evil': 'x', 'data.json': '{"backup":3,"box":{}}'},
      {'files/imgcache/a': 'x', 'data.json': '{"backup":3,"box":{}}'},
      {'files/avatar/a': 'x'},
      {'data.json': '{"backup":2}'},
    ]) {
      await writeZip(files);
      await expectLater(Backup.unpack(zip, support), throwsA(isA<FormatException>()), reason: '$files');
      expect(Directory(p.join(support, 'restore_pending')).existsSync(), false);
    }
  });

  test('恢复到另一台设备：同步身份不跟着走，恢复来的统计记到原设备名下', () async {
    final box = await Hive.openBox('session');
    await box.putAll({
      'sync:device': 'dA',
      'sync:avatarUp': 5,
      'sync:last': 9,
      'stats:day': {'2026-10-21': 60},
      'stats:book': {'1': 60},
      'stats:chapters': 3,
      'stats:ch:1': {'a': {'2026-10-21': 60}},
      'stats:days:1': ['2026-10-21'],
      'palette': 4,
    });
    await Backup.pack(zip, Backup.make(), support);
    final input = InputFileStream(zip);
    final json = utf8.decode(ZipDecoder().decodeStream(input).files.firstWhere((f) => f.name == 'data.json').content as List<int>);
    await input.close();
    final box3 = (jsonDecode(json) as Map)['box'] as Map;
    expect(box3.containsKey('sync:device'), false);
    expect(box3.containsKey('sync:avatarUp'), false);
    expect(box3.containsKey('sync:last'), false);

    // 另一台设备 dB
    await box.clear();
    await box.put('sync:device', 'dB');
    await box.close();
    await Backup.unpack(zip, support);
    await Backup.apply(support);

    final b = await Hive.openBox('session');
    expect(b.get('sync:device'), 'dB');
    expect(b.get('sync:avatarUp'), isNull);
    expect(b.get('palette'), 4);
    for (final k in ['stats:day', 'stats:book', 'stats:chapters', 'stats:ch:1', 'stats:days:1']) {
      expect(b.containsKey(k), false, reason: k);
    }
    final moved = jsonDecode(b.get('sync:stats:dA') as String) as Map;
    expect(moved['day'], {'2026-10-21': 60});
    expect(moved['chapters'], 3);
    expect(moved['ch'], {'1': {'a': {'2026-10-21': 60}}});
    expect(moved['days'], {'1': ['2026-10-21']});
  });

  test('旧版备份把 sync:device 放在 box 里：恢复时也认得是哪台设备的', () async {
    final box = await Hive.openBox('session');
    await box.close();
    await writeZip({'data.json': '{"backup":3,"box":{"sync:device":"dOld","stats:chapters":2,"palette":3}}'});
    await Backup.unpack(zip, support);
    await Backup.apply(support);
    final b = await Hive.openBox('session');
    expect(b.get('sync:device'), isNull); // 本机还没有，之后第一次用时新生成
    expect(b.get('stats:chapters'), isNull);
    expect((jsonDecode(b.get('sync:stats:dOld') as String) as Map)['chapters'], 2);
    expect(b.get('palette'), 3);
  });

  test('备份里的登录信息即使被手动加进去也不会写入', () async {
    final box = await Hive.openBox('session');
    await box.put('cookie', 'mine');
    await box.close();
    await writeZip({'data.json': '{"backup":3,"box":{"cookie":"evil","palette":3}}'});
    await Backup.unpack(zip, support);
    await Backup.apply(support);
    final b = await Hive.openBox('session');
    expect(b.get('cookie'), 'mine');
    expect(b.get('palette'), 3);
  });

  test('恢复到曾与原设备同步过的目标设备：目标设备原本的云端统计还原为本机统计', () async {
    final box = await Hive.openBox('session');
    await box.putAll({
      'sync:device': 'dA',
      'stats:day': {'2026-10-21': 120},
      'stats:book': {'1': 120},
      'stats:chapters': 2,
      'sync:stats:dB': jsonEncode({
        'day': {'2026-10-20': 300},
        'book': {'2': 300},
        'chapters': 5,
        'days': {'2': ['2026-10-20']},
      }),
    });
    await Backup.pack(zip, Backup.make(), support);
    await box.clear();
    await box.put('sync:device', 'dB');
    await box.close();

    await Backup.unpack(zip, support);
    await Backup.apply(support);

    final b = await Hive.openBox('session');
    expect(b.get('sync:device'), 'dB');
    expect(b.containsKey('sync:stats:dB'), isFalse);
    expect(b.get('stats:day'), {'2026-10-20': 300});
    expect(b.get('stats:book'), {'2': 300});
    expect(b.get('stats:chapters'), 5);
    expect((jsonDecode(b.get('sync:stats:dA') as String) as Map)['chapters'], 2);
  });

  test('恢复到原设备时，原设备的云端统计格式不对只跳过还原，备份其余内容照常恢复', () async {
    final box = await Hive.openBox('session');
    await box.putAll({
      'sync:device': 'dA',
      'progress:1': ['c1', 3, 10],
      'sync:stats:dB': jsonEncode({'day': {'2026-10-20': 'x'}, 'chapters': 5}),
    });
    await Backup.pack(zip, Backup.make(), support);
    await box.clear();
    await box.put('sync:device', 'dB');
    await box.close();

    await Backup.unpack(zip, support);
    await Backup.apply(support);

    final b = await Hive.openBox('session');
    expect(b.get('progress:1'), ['c1', 3, 10]);
    expect(b.containsKey('stats:day'), isFalse);
    expect(b.containsKey('sync:stats:dB'), isTrue);
  });

  test('新导出排除设备私有键（sync:avatarFile、unlock:txt:*）及可再生缓存（bgm:*、ccolor）；旧备份导入向后兼容', () async {
    final box = await Hive.openBox('session');
    await box.putAll({
      'palette': 2,
      'sync:avatarFile': 'dA.avatar',
      'unlock:txt:123': {'cid': '1'},
      'bgm:123': {'id': 1},
      'ccolor': {'https://img.example/1.jpg': 0xFF123456},
    });
    final exported = jsonDecode(Backup.make()) as Map<String, dynamic>;
    final exportedBox = exported['box'] as Map<String, dynamic>;
    expect(exportedBox['palette'], 2);
    expect(exportedBox.containsKey('sync:avatarFile'), isFalse);
    expect(exportedBox.containsKey('unlock:txt:123'), isFalse);
    expect(exportedBox.containsKey('bgm:123'), isFalse);
    expect(exportedBox.containsKey('ccolor'), isFalse);

    // 恢复旧备份：包含旧版导出的 bgm:*、ccolor、sync:avatarFile、unlock:txt:*
    await box.put('sync:avatarFile', 'local.avatar');
    await box.put('unlock:txt:999', {'cid': 'local'});
    await box.close();

    await writeZip({
      'data.json': jsonEncode({
        'backup': 3,
        'box': {
          'palette': 5,
          'sync:avatarFile': 'evil.avatar',
          'unlock:txt:999': {'cid': 'evil'},
          'unlock:txt:123': {'cid': 'old'},
          'unlock:txt:456': {'cid': 'from-backup'},
          'bgm:123': {'id': 42},
          'ccolor': {'https://img.example/legacy.jpg': 0xFF654321},
        },
      }),
    });
    await Backup.unpack(zip, support);
    await Backup.apply(support);

    final restored = await Hive.openBox('session');
    expect(restored.get('palette'), 5);
    // 设备私有键保持本机原值，不被旧备份覆盖或注入
    expect(restored.get('sync:avatarFile'), 'local.avatar');
    expect(restored.get('unlock:txt:999'), {'cid': 'local'});
    expect(restored.get('unlock:txt:123'), {'cid': '1'});
    expect(restored.containsKey('unlock:txt:456'), isFalse);
    // 旧备份里的可再生缓存仍向后兼容恢复，不报错
    expect(restored.get('bgm:123'), {'id': 42});
    expect(restored.get('ccolor'), {'https://img.example/legacy.jpg': 0xFF654321});
  });

  test('备份包含 reader_bg 目录时完整打包并修正恢复路径；旧版无 reader_bg 目录备份向后兼容', () async {
    final box = await Hive.openBox('session');
    await box.putAll({
      'reader_bg:path': '/data/old_device/files/reader_bg/bg_001.jpg',
      'r.bgTexture': 1,
      'r.bgImageOpacity': 0.45,
    });
    await Directory(p.join(support, 'reader_bg')).create(recursive: true);
    await File(p.join(support, 'reader_bg', 'bg_001.jpg')).writeAsString('bg-bytes');

    await Backup.pack(zip, Backup.make(), support);

    // zip 中包含 files/reader_bg/bg_001.jpg
    final input = InputFileStream(zip);
    final names = ZipDecoder().decodeStream(input).files.map((f) => f.name).toSet();
    await input.close();
    expect(names, {'data.json', 'files/reader_bg/bg_001.jpg'});

    // 清空本机后恢复到新 supportDir
    await box.clear();
    await Directory(p.join(support, 'reader_bg')).delete(recursive: true);
    await box.close();

    await Backup.unpack(zip, support);
    await Backup.apply(support);

    final restored = await Hive.openBox('session');
    expect(restored.get('reader_bg:path'), p.join(support, 'reader_bg', 'bg_001.jpg'));
    expect(File(p.join(support, 'reader_bg', 'bg_001.jpg')).readAsStringSync(), 'bg-bytes');
    expect(restored.get('r.bgTexture'), 1);
    expect(restored.get('r.bgImageOpacity'), 0.45);
    await restored.close();

    // 旧版备份（zip 中没有 files/reader_bg/ 目录且无 reader_bg:path 键）可正常恢复并清掉旧本机残留背景图
    await writeZip({
      'data.json': jsonEncode({
        'backup': 3,
        'box': {'palette': 6},
      }),
    });
    await Backup.unpack(zip, support);
    await Backup.apply(support);

    final legacyRestored = await Hive.openBox('session');
    expect(legacyRestored.get('palette'), 6);
    expect(legacyRestored.containsKey('reader_bg:path'), isFalse);
    expect(Directory(p.join(support, 'reader_bg')).listSync(), isEmpty);
  });

  test('旧版 JSON 恢复隔离原账号编号，保留本机绑定且完整对账不误移新书', () async {
    final box = await Hive.openBox('session');
    await box.put('lib:books', {'1': const LibBook(aid: '1', title: '本机', img: '', bid: '222').toMap()});
    final restored = await Backup.restore(jsonEncode({
      'v': 2, 'device': 'legacy',
      'extra': {
        'lib:books': {
          '1': {'aid': '1', 'title': '旧名', 'bid': '333'},
          '9': {'aid': '9', 'title': '旧书', 'bid': '111', 'added': 100},
        },
      },
    }));
    expect(restored, 1);
    final books = {for (final aid in LibraryStore.aids()) aid: LibBook.fromMap(LibraryStore.get(aid)!)};
    expect(books['1']!.bid, '222');
    expect(books['9']!.bid, isNull);
    final remote = {'1': (bid: '222', title: '本机', img: '', shelf: 0)};
    expect(reconcile(books, remote, {}, now: 200, firstImport: false, complete: true).keys, contains('9'));
  });

  test('旧版 JSON 恢复逐条过滤损坏的书和分类，正常行仍可读', () async {
    final box = await Hive.openBox('session');
    final restored = await Backup.restore(jsonEncode({
      'v': 2, 'device': 'legacy',
      'extra': {
        'lib:books': {
          '1': {'aid': '1', 'title': 42},
          '2': {'aid': '2', 'title': '正常书', 'cats': ['c']},
          '3': {'aid': '3', 'title': '损坏分类', 'cats': [0]},
          '4': {'aid': '5', 'title': '串号'},
          '6': {'aid': '6', 'title': '时间错误', 'added': 'bad'},
        },
        'lib:cats': [{'id': 'b', 'name': 1}, {'id': 'c', 'name': '正常分类'}],
      },
    }));
    expect(restored, 1);
    expect(LibraryStore.aids(), ['2']);
    expect(LibBook.fromMap(LibraryStore.get('2')!).cats, ['c']);
    expect(box.get('lib:cats'), [{'id': 'c', 'name': '正常分类'}]);
  });

  test('lib:shelves 属于本机私有键不进入备份，且 Backup.restore 正常合并旧版 JSON 备份', () async {
    final box = await Hive.openBox('session');
    await box.putAll({
      'lib:shelves': {'uid': '1', 'ids': [0]},
      'palette': 2,
    });
    expect(Backup.isLocalKey('lib:shelves'), isTrue);
    final exported = jsonDecode(Backup.make()) as Map<String, dynamic>;
    expect((exported['box'] as Map).containsKey('lib:shelves'), isFalse);

    final legacyJson = jsonEncode({
      'v': 2,
      'device': 'legacyDevice',
      'at': DateTime.now().millisecondsSinceEpoch,
      'progress': {'9': ['c1', 5, 1000]},
      'extra': {
        'lib:books': {'9': {'aid': '9', 'title': '旧书', 'img': '', 'added': 100}},
      },
    });
    expect(await Backup.restore(legacyJson), 1);
    expect(box.get('progress:9'), ['c1', 5, 1000]);
    expect((box.get('lib:books') as Map).containsKey('9'), isTrue);
  });
}

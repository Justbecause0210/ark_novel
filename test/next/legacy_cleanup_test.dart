import 'dart:io';

import 'package:ark_novel/next/legacy_cleanup.dart';
import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory tmp;
  late Box box;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('ark_legacy_cleanup');
    Hive.init(tmp.path);
    box = await Hive.openBox('session');
  });
  tearDown(() async {
    await Hive.close();
    tmp.deleteSync(recursive: true);
  });

  test('清理 1.6.0 导入的本地书：移出书架、删记录和书文件，网站书不受影响；之后启动不再扫描', () async {
    await box.putAll({
      'lib:books': {
        'local:abc': const LibBook(aid: 'local:abc', title: '本地书', img: '', added: 1).toMap(),
        '123': const LibBook(aid: '123', title: '网站书', img: '', added: 2).toMap(),
      },
      'progress:local:abc': ['c1', 1, 5],
      'read:local:abc': ['c1'],
      'progress:123': ['c2', 3, 6],
      'history2': [
        {'aid': 'local:abc', 'title': '本地书'},
        {'aid': '123', 'title': '网站书'},
      ],
      'bookmarks': [
        {'aid': 'local:abc', 'cid': 'c1'},
      ],
      'lib:ops': {'local:abc': 'add', '123': 'add'},
    });
    final books = Directory('${tmp.path}/local_books/abc')..createSync(recursive: true);
    File('${books.path}/meta.json').writeAsStringSync('{}');

    expect(await purgeRemovedLocalImports(supportDir: tmp), 1);
    expect(LibraryStore.aids(), ['123']);
    expect(box.containsKey('progress:local:abc'), isFalse);
    expect(box.containsKey('read:local:abc'), isFalse);
    expect(box.get('progress:123'), ['c2', 3, 6]);
    expect((box.get('history2') as List).map((e) => e['aid']), ['123']);
    expect(box.get('bookmarks'), isEmpty);
    expect(box.get('lib:ops'), {'123': 'add'});
    expect(Directory('${tmp.path}/local_books').existsSync(), isFalse);
    expect(box.get(localImportsPurgedKey), isTrue);

    expect(await purgeRemovedLocalImports(supportDir: tmp), 0);
  });

  test('旧版本设备同步过来的本地书不再加进书架', () async {
    await Sync.merge({
      'v': 3,
      'device': 'old',
      'at': DateTime.now().millisecondsSinceEpoch,
      'books': {
        'local:abc': {'aid': 'local:abc', 'title': '本地书', 'img': '', 'added': 1, 'ts': 1},
        '9': {'aid': '9', 'title': '网站书', 'img': '', 'added': 1, 'ts': 1},
      },
    });
    expect(LibraryStore.aids(), ['9']);
  });
}

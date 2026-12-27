import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/backup.dart';
import 'package:ark_novel/next/updates.dart';
import 'package:ark_novel/next/bookmarks.dart';
import 'package:ark_novel/next/history.dart';
import 'package:ark_novel/next/progress.dart';
import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/rules.dart';
import 'package:ark_novel/next/stats.dart';
import 'package:ark_novel/next/settings.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:ark_novel/next/pages/bookshelf_page.dart' show ShelfOptions, ShelfSort, shelfOptionsProvider;
import 'package:ark_novel/next/sync.dart';
import 'package:ark_novel/next/sync_merge.dart' show SyncMerge;
import 'package:ark_novel/next/sync_refresh.dart';
import 'package:ark_novel/next/volumes.dart';

void main() {
  late Directory tmp;
  late Box box;

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('ark_sync_test');
    Hive.init(tmp.path);
    box = await Hive.openBox('session');
  });

  tearDownAll(() async {
    await Hive.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  setUp(() async {
    await box.clear();
    if (!Platform.isMacOS) {
      String? stored;
      Sync.testCredentialStore = (read: () async => stored, write: (value) async => stored = value);
    }
  });

  tearDown(() => Sync.testCredentialStore = null);

  statsDeleteTests(() => box);

  Map<String, dynamic> remote({Map<String, dynamic> extra = const {}}) => {
    'v': 1,
    'device': 'other',
    'progress': {},
    'history': [],
    'bookmarks': [],
    'read': {},
    'readchars': {},
    'rating': {},
    'rules': [],
    'notes': {},
    'stats': {'day': {}, 'book': {}, 'chapters': 0, 'meta': {}, 'days': {}},
    ...extra,
  };

  test('备份导入独占同步锁，本机编辑头像后晚到的远端文件不能覆盖或清理新头像', () async {
    final mine = File('${tmp.path}/new.png')..writeAsStringSync('本机新头像');
    final snapshot = remote(extra: {
      'avatar': {'ts': 9, 'ext': '.png', 'data': base64Encode([1, 2, 3])},
    });
    final importing = Sync.importDecodedBackup(snapshot);
    final busy = throwsA(isA<SyncException>().having((e) => e.toString(), '提示', contains('正在同步')));
    final pull = expectLater(Sync.pullOnly(), busy);
    final other = expectLater(Sync.importDecodedBackup(snapshot), busy);
    await box.putAll({'avatar:ts': 10, 'avatar': mine.path});
    await Future.wait([pull, other]);
    expect(await importing, isTrue);
    expect(box.get('avatar:ts'), 10);
    expect(box.get('avatar'), mine.path);
    expect(mine.readAsStringSync(), '本机新头像');
    expect(Sync.changedDomains, isNot(contains('avatar')));
    expect(await Sync.importDecodedBackup(snapshot), isTrue);
  });

  test('WebDAV B 删除统计时也清理 ETag 未变的 C，只保留其他书的时长', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    final day = ReadingStats.dayKey(DateTime.now().subtract(const Duration(days: 1)));
    final at = DateTime.now().millisecondsSinceEpoch;
    final gets = <String>[];
    var deleted = false;
    server.listen((req) async {
      await req.drain<void>();
      if (req.method == 'PROPFIND') {
        req.response.statusCode = 207;
        req.response.write('<d:multistatus xmlns:d="DAV:">');
        for (final device in ['B', 'C']) {
          req.response.write('<d:response><d:href>/dav/A/$device.json</d:href><d:propstat><d:prop><d:getetag>${device == 'B' && deleted ? 2 : 1}</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>');
        }
        req.response.write('</d:multistatus>');
      } else {
        final device = req.uri.pathSegments.last.split('.').first;
        gets.add(device);
        req.response.write(jsonEncode(remote(extra: {
          'device': device,
          if (device == 'B' && deleted) 'tomb': {'stats:1': at},
          'stats': {
            'day': {day: 14}, 'book': {'1': 10, '2': 4}, 'days': {'1': [day], '2': [day]},
            'ch': {'1': {'c': {day: 10}}},
          },
        })));
      }
      await req.response.close();
    });
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'me', pass: 'x', folder: 'A');
    await box.putAll({'sync:device': 'A', 'stats:book': {'1': 3}, 'stats:day': {day: 3}, 'stats:ch:1': {'c': {day: 3}}});
    await Sync.pullOnly();
    expect(ReadingStats.perDay(), {day: 31});
    gets.clear();
    deleted = true;
    await Sync.pullOnly();
    expect(gets, ['B']);
    expect(ReadingStats.perDay(), {day: 8});
    expect(ReadingStats.perBook(), {'2': 8});
    expect(ReadingStats.chapterSeconds('1'), isEmpty);
    expect((box.get('stats:purged') as Map)['1'], at);
  });

  test('缺必填字段的远端规则、卷和更新逐条过滤，保留有效记录', () async {
    await Sync.merge(remote(extra: {
      'rules': [false, {'id': 'bad', 'ts': 9}, {'id': 'good', 'p': 'x', 'r': '', 'e': true}],
      'updates': {'feed': [false, {'aid': 'bad'}, {'aid': '1', 'img': '', 'title': '书', 'chapter': '章', 'cid': '2', 'time': 3}]},
      'vols': {'bad': [{'t': '卷'}], 'good': [{'t': '卷', 'c': ['2']}]},
    }));
    expect((box.get('rules') as List).length, 1);
    expect(ReplaceRules.allView().single.id, 'good');
    expect(UpdateStore.feed().single.aid, '1');
    expect(Volumes.of('bad'), isEmpty);
    expect(Volumes.of('good').single.cids, ['2']);
  });

  test('删除一个书签的同时新增另一书签，两项改动均落盘', () async {
    Future<bool> toggle(String aid) => Bookmarks.toggle(aid, '书', 'c', '章', 0, '');
    await toggle('A');
    expect(await Future.wait([toggle('A'), toggle('B')]), [false, true]);
    expect(Bookmarks.all().map((b) => b.aid), ['B']);
    expect((box.get('sync:tomb') as Map).keys, contains('b:A:c:0'));
  });

  test('进度：新的赢；书签、已读章节、备注取并集，本机的备注优先', () async {
    await box.put('progress:1', ['a', 10, 1000]);
    await box.put('progress:2', ['x', 5, 9000]);
    await box.put('read:1', ['a']);
    await box.put('notes:1', {'r1': '本机备注'});
    await Sync.merge(remote(extra: {
      'progress': {'1': ['b', 99, 2000], '2': ['y', 1, 100]},
      'read': {'1': ['b']},
      'bookmarks': [
        {'aid': '1', 'book': 'B', 'cid': 'b', 'chapter': 'c', 'offset': 5, 'excerpt': 'e', 'time': 1},
      ],
      'notes': {'1': {'r1': '对方备注', 'r2': '新备注'}},
    }));
    expect(box.get('progress:1'), ['b', 99, 2000]);
    expect(box.get('progress:2'), ['x', 5, 9000]);
    expect((box.get('read:1') as List).toSet(), {'a', 'b'});
    expect((box.get('bookmarks') as List).length, 1);
    expect(box.get('notes:1'), {'r1': '本机备注', 'r2': '新备注'});
  });

  test('收到时钟超前的进度后继续阅读，内存和落盘都保留本机最近一次翻页', () async {
    final future = DateTime.now().millisecondsSinceEpoch + 60000;
    final older = remote(extra: {'progress': {'a': ['old', 0, future]}});
    await Sync.merge(older);
    addTearDown(ReadingProgress.flush);
    await ReadingProgress.save('a', 'new', 42);
    expect(ReadingProgress.of('a')?.cid, 'new');
    final first = ReadingProgress.lastRead('a');
    expect(first, greaterThan(future));
    await ReadingProgress.save('a', 'new', 72);
    await ReadingProgress.flush();
    await Sync.merge(older);
    expect(box.get('progress:a'), ['new', 72, greaterThan(first)]);
  });

  test('进度防抖到期前收到较新的远端进度，未读取也不会覆盖远端', () async {
    await ReadingProgress.save('1', 'old', 1);
    final t = DateTime.now().millisecondsSinceEpoch + 1000;
    await Sync.merge(remote(extra: {'progress': {'1': ['new', 2, t]}}));
    await ReadingProgress.flush();
    expect(box.get('progress:1'), ['new', 2, t]);
    await ReadingProgress.save('2', 'local', 3);
    await Sync.merge(remote(extra: {'progress': {'2': ['old', 1, 1]}}));
    await ReadingProgress.flush();
    expect(ReadingProgress.of('2')?.cid, 'local');
  });

  test('已有和导入的坏书签逐条恢复，下一次快照可正常读取', () async {
    const partial = {'aid': '1', 'cid': 'c1', 'time': 10, 'offset': 11};
    await box.put('bookmarks', [null, partial, {...partial, 'time': 'x'}]);
    expect(Bookmarks.all().single.excerpt, '');
    await Sync.importDecodedBackup(remote(extra: {
      'bookmarks': [42, {...partial, 'cid': 'c2', 'chapter': 42}, {...partial, 'offset': -1}],
    }));
    expect(Bookmarks.bookmarkedCids('1'), {'c1', 'c2'});
    final saved = Sync.snapshot()['bookmarks'] as List;
    expect(saved, hasLength(2));
    expect(saved.map((m) => m['chapter']), everyElement(''));
    expect(box.get('bookmarks'), saved);
  });

  test('不同代际的手动备份不会回退较新统计；升级前时间未知时保留原值', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    Map<String, dynamic> snap(int time, int chapters) => remote(extra: {'at': time, 'stats': {'chapters': chapters}});
    await Sync.merge(snap(now, 10));
    await Sync.importDecodedBackup(snap(now - 1000, 2));
    await Sync.importDecodedBackup(remote()..remove('stats'));
    expect(ReadingStats.chapters, 10);
    await Sync.importDecodedBackup(snap(now + 1000, 11));
    expect(ReadingStats.chapters, 11);
    await box.delete('sync:statsAt:other');
    await Sync.importDecodedBackup(snap(now - 1000, 2));
    expect(ReadingStats.chapters, 11);
  });

  test('重复合并同一份数据结果不变', () async {
    final r = remote(extra: {
      'history': [
        {'aid': '1', 'title': 'T', 'img': '', 'cid': 'a', 'chapter': 'c', 'time': 5},
      ],
      'rules': [
        {'p': 'x', 'r': '', 'e': true, 'k': 1, 'c': 1, 'n': '', 'a': '', 'id': 'h1'},
      ],
    });
    await Sync.merge(r);
    await Sync.merge(r);
    expect((box.get('history2') as List).length, 1);
    expect((box.get('rules') as List).length, 1);
  });

  test('其他设备的统计单独存放，显示时相加，本机继续累加不会带上对方的数', () async {
    await box.put('stats:day', {'2026-10-20': 60});
    await Sync.merge(remote(extra: {
      'stats': {'day': {'2026-10-20': 100}, 'book': {'1': 100}, 'chapters': 3, 'meta': {}, 'days': {'1': ['2026-10-20']}},
    }));
    expect(ReadingStats.perDay()['2026-10-20'], 160);
    expect(ReadingStats.chapters, 3);
    await ReadingStats.addSeconds('1', 30);
    expect(box.get('stats:day'), {ReadingStats.dayKey(DateTime.now()): 30, '2026-10-20': 60}.map((k, v) => MapEntry(k, v)));
    expect(Sync.snapshot()['stats']['day'], isNot(contains('160')));
  });

  test('删除靠墓碑同步：对方删了本机也删，本机删了不会被对方带回来，删除后重新添加的保留', () async {
    Map<String, Object> mark(int offset, int time) => {'aid': '1', 'book': 'B', 'cid': 'c', 'chapter': 'c', 'offset': offset, 'excerpt': 'e', 'time': time};
    Map<String, Object> rule(String id, int ts, {String p = 'x'}) => {'p': p, 'r': '', 'e': true, 'k': 1, 'c': 1, 'n': '', 'a': '', 'id': id, 'ts': ts};
    final now = DateTime.now().millisecondsSinceEpoch;

    // 对方删了：本机的旧书签、旧规则被删
    await box.put('bookmarks', [mark(100, 10), mark(500, now + 10000)]);
    await box.put('rules', [rule('a', 5), rule('b', 5)]);
    await Sync.merge(remote(extra: {
      'tomb': {'b:1:c:100': now, 'b:1:c:500': now, 'r:a': now},
    }));
    expect((box.get('bookmarks') as List).map((e) => e['offset']), [500]); // 删除之后又加的书签留下
    expect((box.get('rules') as List).map((e) => e['id']), ['b']);

    // 本机删了：对方的旧数据带不回来
    await Bookmarks.remove(Bookmarks.all().single);
    await ReplaceRules.save([]);
    await Sync.merge(remote(extra: {
      'bookmarks': [mark(500, 20)],
      'rules': [rule('b', 5)],
    }));
    expect(box.get('bookmarks'), isEmpty);
    expect(box.get('rules'), isEmpty);
  });

  test('旧版已落盘的错误书名不阻止读取书架，合并正常快照时可以补回书名', () async {
    await box.put('lib:books', {
      '1': {'aid': '1', 'title': 42, 'bid': '222', 'name': '自定', 'ts': 100},
      '2': {'aid': '2', 'title': '正常书', 'name': 42},
    });
    final first = LibBook.fromMap(LibraryStore.get('1')!);
    expect(first.shown, '自定');
    expect(LibBook.fromMap(LibraryStore.get('2')!).shown, '正常书');
    expect(box.get('lib:books')['1']['title'], 42);
    await Sync.merge(remote(extra: {'books': {'1': {'title': '原名'}}}));
    final fixed = LibBook.fromMap(LibraryStore.get('1')!);
    expect(fixed.title, '原名');
    expect(fixed.name, '自定');
    expect(fixed.bid, '222');
  });

  test('同步书架逐行隔离损坏字段，不污染本机书名和其他书的分类', () async {
    await box.put('lib:books', {'1': const LibBook(aid: '1', title: '本机', img: '', name: '自定').toMap()});
    await Sync.merge(remote(extra: {
      'v': 3, 'at': DateTime.now().millisecondsSinceEpoch,
      'books': {
        '1': {'name': 123, 'ts': 200},
        '2': {'title': 42},
        '3': {'title': '正常书', 'cats': ['c'], 'bid': '333'},
        '4': {'title': '错误时间', 'ts': 'bad'},
        '5': {'title': '错误分类', 'cats': [5]},
      },
      'cats': [{'id': 'x', 'name': 1}, {'id': 'c', 'name': '正常分类'}],
    }));
    expect(LibraryStore.aids(), unorderedEquals(['1', '3']));
    expect(LibBook.fromMap(LibraryStore.get('1')!).shown, '自定');
    final book = LibBook.fromMap(LibraryStore.get('3')!);
    expect(book.cats, ['c']);
    expect(book.bid, isNull);
    expect((box.get('lib:cats') as List).single['id'], 'c');
  });

  test('对方删了的书：只看加入时间，删除之后改名、阅读都照样移出；删除之后读过的记下来提示，推到过网站的排队从网站移出', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    Map<String, Object?> book(String aid, {String? bid, int ts = 0}) => {'aid': aid, 'title': 't$aid', 'img': '', 'added': 100, 'cats': <String>[], 'bid': bid, 'done': false, 'name': null, 'ts': ts};
    LibraryStore.removedElsewhere.value = const [];
    await box.put('lib:books', {'1': book('1', bid: 'b1'), '2': book('2'), '3': book('3', ts: now + 5000), '9': book('9')});
    await box.put('progress:1', ['c', 0, now + 1000]); // 删除之后读过
    await box.put('progress:2', ['c', 0, 50]); // 删除之前读的
    final tomb = {'lib:1': now, 'lib:2': now, 'lib:3': now, 'lib:4': now};
    await Sync.merge(remote(extra: {'cats': [], 'books': {'4': book('4', bid: 'x')..['ts'] = now + 5000}, 'tomb': tomb}));

    expect((box.get('lib:books') as Map).keys, ['9']); // 对方删除之后改名的（3、4）也不回来
    expect(box.get('lib:ops'), {'1': {'op': 'remove', 'bid': 'b1'}}); // 2 没推到过网站，不用管
    expect(LibraryStore.removedElsewhere.value.map((b) => b.aid), ['1']);

    // 加回书架：加入时间比墓碑新，再合并同一份墓碑也不删
    final back = restoredBook(LibraryStore.removedElsewhere.value.single, {}, now + 2000);
    await box.put('lib:books', {'1': back.toMap()});
    await Sync.merge(remote(extra: {'cats': [], 'books': {}, 'tomb': tomb}));
    expect((box.get('lib:books') as Map).keys, ['1']);
    LibraryStore.removedElsewhere.value = const [];
  });

  test('对方的快照没有统计也能合并', () async {
    await Sync.merge(remote()..remove('stats'));
    expect(box.get('sync:stats:other'), '{}');
  });

  test('规则改动按修改时间：对方改得新就用对方的', () async {
    await ReplaceRules.save([const ReplaceRule(pattern: 'old', replacement: '', id: 'r1', kind: RuleKind.highlight)]);
    final at = (box.get('rules') as List).single['ts'] as int;
    expect(at, greaterThan(0));
    await Sync.merge(remote(extra: {
      'rules': [
        {'p': 'new', 'r': '', 'e': true, 'k': 1, 'c': 1, 'n': '', 'a': '', 'id': 'r1', 'ts': at + 5},
      ],
    }));
    expect((box.get('rules') as List).single['p'], 'new');
    // 没改动的规则再保存一次，修改时间不变
    await ReplaceRules.save(ReplaceRules.all());
    expect((box.get('rules') as List).single['ts'], at + 5);
  });

  test('其他设备的统计更新后不会读到旧的解码结果', () async {
    Map<String, dynamic> stats(int n) => {'stats': {'day': {}, 'book': {}, 'chapters': n, 'meta': {}, 'days': {}}};
    await Sync.merge(remote(extra: stats(1)));
    expect(ReadingStats.chapters, 1);
    await Sync.merge(remote(extra: stats(2)));
    expect(ReadingStats.chapters, 2);
  });

  test('解析 PROPFIND 返回的文件名', () {
    const xml = '<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/ArkNovel/</d:href></d:response><d:response><d:href>/dav/ArkNovel/sub.json/</d:href></d:response><d:response><d:href>/dav/ArkNovel/d1%20a.json</d:href></d:response><d:response><d:href>/dav/ArkNovel/bad%ZZ.json</d:href></d:response></d:multistatus>';
    expect(Sync.parseListing(xml), ['d1 a.json', 'bad%ZZ.json']);
  });

  test('分卷评分、按章统计与读完状态跟随同步更新', () async {
    await box.put('vols:1', [
      {'t': '第一卷', 'c': ['c1', 'c2'], 'i': null},
    ]);
    await box.put('read:1', ['c1']);
    await box.put('vrate:1', {'第一卷': 3});
    await box.put('stats:ch:1', {
      'c1': {'2026-10-20': 40},
    });
    await Sync.merge(remote(extra: {
      'read': {'1': ['c2']},
      'vrate': {
        '1': {'第一卷': 5, '第二卷': 4},
      },
      'stats': {
        'day': {},
        'book': {},
        'chapters': 0,
        'meta': {},
        'days': {},
        'ch': {
          '1': {
            'c1': {'2026-10-20': 25},
            'c2': {'2026-10-21': 50},
          },
        },
      },
    }));
    expect(Volumes.done('1').containsKey('第一卷'), isTrue);
    expect(Volumes.rating('1', '第一卷'), 3); // 本机已评的不被覆盖
    expect(Volumes.rating('1', '第二卷'), 4);
    expect(ReadingStats.chapterSeconds('1')['c1']?['2026-10-20'], 65);
    expect(ReadingStats.chapterSeconds('1')['c2']?['2026-10-21'], 50);
  });

  test('WebDAV 全流程：自动建文件夹、上传本机快照、读取并合并别的设备', () async {
    final files = <String, String>{};
    var folderMade = false;
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      final path = Uri.decodeFull(req.uri.path);
      final body = await utf8.decoder.bind(req).join();
      final res = req.response;
      if (req.headers.value('authorization') != 'Basic ${base64Encode(utf8.encode('me:secret'))}') {
        res.statusCode = 401;
      } else if (req.method == 'PROPFIND' && path == '/dav/ArkNovel/') {
        if (!folderMade) {
          res.statusCode = 404;
        } else {
          res.statusCode = 207;
          res.write('<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/ArkNovel/</d:href></d:response>${[for (final k in files.keys) '<d:response><d:href>/dav/ArkNovel/$k</d:href></d:response>'].join()}</d:multistatus>');
        }
      } else if (req.method == 'MKCOL') {
        folderMade = true;
        res.statusCode = 201;
      } else if (req.method == 'PUT') {
        files[path.split('/').last] = body;
        res.statusCode = 201;
      } else if (req.method == 'GET' && files.containsKey(path.split('/').last)) {
        res.write(files[path.split('/').last]);
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
    folderMade = false;
    files['other.json'] = jsonEncode(remote(extra: {
      'progress': {'7': ['c', 3, 5000]},
    }));
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'me', pass: 'secret', folder: 'ArkNovel');
    await box.put('progress:1', ['a', 1, 100]);

    expect(await Sync.run(), 1);
    expect(box.get('progress:7'), ['c', 3, 5000]);
    expect(files.keys.where((k) => k != 'other.json').length, 1);
    expect(jsonDecode(files['${Sync.deviceId}.json']!)['progress']['1'], ['a', 1, 100]);

    // 有一个文件坏了：跳过它并报出来，别的设备照样合并
    files['broken.json'] = 'not json';
    files['other.json'] = jsonEncode(remote(extra: {
      'progress': {'8': ['d', 4, 6000]},
    }));
    await expectLater(Sync.run(), throwsA(isA<SyncException>().having((e) => e.message, 'message', allOf(contains('已合并 1 台'), contains('broken.json')))));
    expect(box.get('progress:8'), ['d', 4, 6000]);
    files.remove('broken.json');

    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'me', pass: 'wrong', folder: 'ArkNovel');
    await expectLater(Sync.run(), throwsA(isA<SyncException>().having((e) => e.statusCode, 'statusCode', 401).having((e) => e.message, 'message', contains('应用密码'))));
    await server.close(force: true);
  });

  test('书架分类（含同名分类合并）、书籍改名、裁剪封面、更新列表与可选设置同步', () async {
    await box.put('lib:cats', [
      {'id': 'c_local', 'name': '在追', 'ts': 100},
    ]);
    await box.put('lib:books', {
      '1': {'aid': '1', 'title': '原名', 'img': 'i1', 'added': 100, 'cats': <String>[], 'bid': 'b1', 'done': false, 'name': null, 'ts': 100},
    });
    await box.put('vcover2:1', {'第一卷': 'https://example.com/auto.jpg'});

    await Sync.merge(remote(extra: {
      'cats': [
        {'id': 'c_remote', 'name': '在追', 'ts': 200},
        {'id': 'c_new', 'name': '養肥', 'ts': 200},
      ],
      'books': {
        '1': {'aid': '1', 'title': '原名', 'img': 'i1', 'added': 100, 'cats': ['c_remote'], 'bid': 'b2', 'done': true, 'name': '自定义译名', 'ts': 300},
      },
      'vcover': {
        '1': {'第一卷': 'https://example.com/manual.jpg#crop=0.5,0,0.5,1'},
      },
      'vpick': {
        '1': ['第一卷'],
      },
      'updates': {
        'feed': [
          {'aid': '1', 'title': '原名', 'img': 'i1', 'chapter': '新章节', 'cid': 'c9', 'time': 500},
        ],
        'known': {'1': 15},
        'seen': 400,
        'at': {'1': 500},
      },
      'appearance': {
        'ts': 999,
        'themeMode': 2,
        'palette': 3,
      },
    }));

    final cats = (box.get('lib:cats') as List).cast<Map>();
    expect(cats.map((c) => c['name']), ['在追', '養肥']); // 同名"在追"不重复建
    final b1 = (box.get('lib:books') as Map)['1'] as Map;
    expect(b1['name'], '自定义译名');
    expect(b1['cats'], ['c_local']); // 远端 c_remote 自动映射到本机同名的 c_local
    expect(b1['bid'], 'b1'); // 本机 bid 保留
    expect(Volumes.cover('1', '第一卷'), 'https://example.com/manual.jpg#crop=0.5,0,0.5,1'); // 手动裁剪封面覆盖自动封面
    expect((box.get('updates') as List).length, 1);
    expect((box.get('updates:known') as Map)['1'], 15);
    expect(box.get('themeMode'), isNull); // 默认不同步外观与主题
  });

  test('同名分类统一 id 后，删除和改名能跨设备对上', () async {
    await box.put('lib:cats', [
      {'id': 'c_z', 'name': '在追', 'ts': 100},
    ]);
    await box.put('lib:books', {
      '1': {'aid': '1', 'title': 't', 'img': '', 'added': 1, 'cats': ['c_z'], 'bid': null, 'done': false, 'name': null, 'ts': 1},
    });
    await box.put('shelfOrder:lib:c_z', ['1']);
    await box.put('shelfTabOrder', ['c_z']);
    await box.put('p.${P.hiddenTabs}', ['c_z']);
    final other = {'cats': [{'id': 'c_a', 'name': '在追', 'ts': 100}], 'books': {}};
    await Sync.merge(remote(extra: other));
    expect((box.get('lib:cats') as List).map((c) => c['id']), ['c_a']);
    expect((box.get('lib:books') as Map)['1']['cats'], ['c_a']);
    expect(box.get('shelfOrder:lib:c_a'), ['1']);
    expect(box.get('shelfOrder:lib:c_z'), isNull);
    expect(box.get('shelfTabOrder'), ['c_a']);
    expect(box.get('p.${P.hiddenTabs}'), ['c_a']);

    // 另一台改名：id 相同，按时间取新的，不会变成两个
    await Sync.merge(remote(extra: {'cats': [{'id': 'c_a', 'name': '追番', 'ts': 200}], 'books': {}}));
    expect((box.get('lib:cats') as List).map((c) => c['name']), ['追番']);

    // 另一台删除：不复活
    await Sync.merge(remote(extra: {'cats': [], 'books': {}, 'tomb': {'cat:c_a': DateTime.now().millisecondsSinceEpoch}}));
    expect(box.get('lib:cats'), isEmpty);
    await Sync.merge(remote(extra: other));
    expect(box.get('lib:cats'), isEmpty);
  });

  test('可选设置：只有这组改过才更新时间，时间相同不互相覆盖', () async {
    await AppPrefs.write(P.lock, true);
    await AppPrefs.write(P.lastTab, 'x');
    await AppPrefs.write(P.colsPortrait, 3);
    await AppPrefs.write(P.syncShelfPrefs, true);
    expect(box.get('sync:prefsTs'), isNull);
    await box.put('p.${P.resumeBar}', true);
    await Sync.merge(remote(extra: {'shelfPrefs': {'ts': 0, 'p': {'p.${P.resumeBar}': false}}}));
    expect(box.get('p.${P.resumeBar}'), isTrue);

    await Sync.merge(remote(extra: {'shelfPrefs': {'ts': 5, 'p': {'p.${P.resumeBar}': false, 'p.${P.lastTab}': 'y'}}}));
    expect(box.get('p.${P.resumeBar}'), isFalse);
    expect(box.get('p.${P.lastTab}'), 'x');
    await AppPrefs.write(P.resumeBar, true);
    expect(box.get('sync:prefsTs') as int, greaterThan(5));
  });

  test('恢复自动封面能跨设备生效，之后重新挑的不受影响', () async {
    await box.put('vcover2:1', {'一': 'mine'});
    await box.put('vpick:1', ['一']);
    await box.put('vpickTs:1', {'一': 100});
    final picked = {'vcover': {'1': {'一': 'theirs'}}, 'vpick': {'1': ['一']}, 'vpickTs': {'1': {'一': 50}}};

    // 手动对手动：时间新的赢
    await Sync.merge(remote(extra: picked));
    expect(Volumes.cover('1', '一'), 'mine');

    // 另一台恢复了自动封面：本机的手动封面也去掉
    final at = DateTime.now().millisecondsSinceEpoch;
    await Sync.merge(remote(extra: {'vcover': {'1': <String, String>{}}, 'vpick': {'1': <String>[]}, 'tomb': {'vcover:1:一': at}}));
    expect(Volumes.cover('1', '一'), isNull);

    // 还没收到恢复的设备传来旧封面：不写回
    await Sync.merge(remote(extra: picked));
    expect(Volumes.cover('1', '一'), isNull);

    // 恢复之后又挑了新的：生效
    await Sync.merge(remote(extra: {'vcover': {'1': {'一': 'new'}}, 'vpick': {'1': ['一']}, 'vpickTs': {'1': {'一': at + 1000}}}));
    expect(Volumes.cover('1', '一'), 'new');
  });

  test('头像单独传文件：快照不带图片，没变不重传，对方新的才下载', () async {
    final files = <String, List<int>>{};
    final theirs = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==');
    final localBytes = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==');
    final puts = <String>[];
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      final name = Uri.decodeFull(req.uri.path).split('/').last;
      final body = await req.fold(<int>[], (data, chunk) => data..addAll(chunk));
      final res = req.response;
      if (req.method == 'PROPFIND') {
        res.statusCode = 207;
        res.write('<d:multistatus xmlns:d="DAV:">${[for (final k in files.keys) '<d:response><d:href>/dav/A/$k</d:href></d:response>'].join()}</d:multistatus>');
      } else if (req.method == 'PUT') {
        files[name] = body;
        puts.add(name);
        res.statusCode = 201;
      } else if (name == 'o.avatar') {
        res.add(theirs);
      } else if (files.containsKey(name)) {
        res.add(files[name]!);
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
    final tmp = Directory.systemTemp.createTempSync('ark_avatar_test');
    await box.put('avatar', (File('${tmp.path}/a.png')..writeAsBytesSync(localBytes)).path);
    await box.put('avatar:ts', 5);
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'me', pass: 'x', folder: 'A');

    await Sync.run();
    final snap = jsonDecode(utf8.decode(files['${Sync.deviceId}.json']!)) as Map;
    final mine = (snap['avatar'] as Map)['file'] as String;
    expect(mine, '${Sync.deviceId}.5.avatar');
    expect(files[mine], localBytes);
    expect((snap['avatar'] as Map).containsKey('data'), isFalse);

    puts.clear();
    files['o.json'] = utf8.encode(jsonEncode(remote(extra: {'avatar': {'ts': 9, 'ext': '/../../evil.png', 'file': 'o.avatar'}})));
    await Sync.run();
    expect(puts, isNot(contains(mine)));
    expect(box.get('avatar:ts'), 9);
    expect(File(box.get('avatar') as String).readAsBytesSync(), theirs);
    expect(box.get('avatar') as String, endsWith('.png'));
    expect(box.get('avatar') as String, isNot(contains('evil')));
    await server.close(force: true);
  });

  test('可选设置只收自己这组的键，值的类型要和本机一致', () async {
    await AppPrefs.write(P.syncReaderPrefs, true);
    await AppPrefs.write(P.syncAppearance, true);
    await box.putAll({'sync:url': 'https://mine.example/dav/', 'cookie': 'mine', 'r.fontSize': 18.0, 'r.theme': 5});
    await Sync.merge(remote(extra: {
      'readerPrefs': {
        'ts': 10,
        'r': {'r.fontSize': 20, 'r.theme': 'x', 'r.dual': false, 'sync:url': 'https://evil.example/', 'cookie': 'evil'},
        'volumeDone': {'bad': 1},
      },
      'appearance': {
        'ts': 10,
        'themeMode': 9,
        'palette': 2,
        'p': {'p.ui.pureBlack': false, 'proxy': '1.2.3.4:80', 'lib:books': {}},
      },
    }));
    expect(box.get('sync:url'), 'https://mine.example/dav/');
    expect(box.get('cookie'), 'mine');
    expect(box.get('proxy'), isNull);
    expect(box.get('lib:books'), isNull);
    expect(box.get('r.fontSize'), 20.0); // 整数也收，存成小数
    expect(box.get('r.theme'), 5); // 类型不对的不收
    expect(box.get('r.dual'), false);
    expect(box.get('p.${P.volumeDone}'), isNull);
    expect(box.get('themeMode'), isNull); // 超出范围
    expect(box.get('palette'), 2);
    expect(box.get('p.ui.pureBlack'), false);
  });

  test('删除、清空阅读历史会同步，之后又读的留下', () async {
    Map<String, Object> h(String aid, int time) => {'aid': aid, 'title': 'T', 'img': '', 'cid': 'c', 'chapter': 'c', 'time': time};
    final now = DateTime.now().millisecondsSinceEpoch;
    await box.put('history2', [h('1', now - 1000), h('2', now - 1000)]);
    await ReadingHistory.remove('1');
    await Sync.merge(remote(extra: {'history': [h('1', now - 2000), h('2', now - 2000)]}));
    expect((box.get('history2') as List).map((e) => e['aid']), ['2']);

    await ReadingHistory.clear();
    await Sync.merge(remote(extra: {'history': [h('2', now - 2000), h('3', now + 60000)]}));
    expect((box.get('history2') as List).map((e) => e['aid']), ['3']);

    // 对方删的，本机也删
    await box.delete('sync:tomb');
    await box.put('history2', [h('4', now - 1000)]);
    await Sync.merge(remote(extra: {'tomb': {'h:4': now}}));
    expect(box.get('history2'), isEmpty);
  });

  test('新设备也按固定类型和范围校验阅读、书架设置，不接收未知键', () async {
    await AppPrefs.write(P.syncReaderPrefs, true);
    await AppPrefs.write(P.syncShelfPrefs, true);
    await Sync.merge(remote(extra: {
      'readerPrefs': {'ts': 10, 'r': {'r.fontSize': 20, 'r.theme': 'bad', 'r.mode': 100, 'r.prefetch': -1, 'r.dim': 2, 'r.dual': false, 'r.unknown': 'x'}},
      'shelfPrefs': {'ts': 10, 'p': {'p.${P.hiddenTabs}': 'bad'}, 'shelfOpts': {'sort': 'bad', 'reverse': 'bad', 'display': 99, 'unread': 1}},
    }));
    expect(box.get('r.fontSize'), 20.0);
    for (final key in ['r.theme', 'r.mode', 'r.prefetch', 'r.dim', 'r.unknown', 'p.${P.hiddenTabs}']) {
      expect(box.get(key), isNull, reason: key);
    }
    expect(box.get('r.dual'), false);
    expect(box.get('shelfOpts'), {'unread': 1});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(readerPrefsProvider).theme, 5);
  });

  test('统计格式不对或快照身份无效：整份拒绝，不持久化错误或改动其他数据', () async {
    await box.put('progress:1', ['local', 0, 1]);
    for (final stats in [
      {'chapters': 'bad'}, {'chapters': -1}, {'day': {'2026-01-01': 'bad'}}, {'meta': {'1': {'t': 7}}},
      {'days': {'1': [7]}}, {'ch': {'1': {'c': {'2026-01-01': 'bad'}}}},
    ]) {
      await expectLater(Sync.merge(remote(extra: {'progress': {'1': ['remote', 0, 2]}, 'stats': stats})), throwsFormatException);
      expect(box.get('progress:1'), ['local', 0, 1]);
      expect(box.get('sync:stats:other'), isNull);
    }
    for (final extra in [
      {'v': 4}, {'device': '../bad'}, {'device': ''}, {'at': 'bad'}, {'v': 3},
    ]) {
      await expectLater(Sync.merge(remote(extra: extra)), throwsFormatException);
    }
  });

  test('刚同步的目标恢复过期 ZIP 后，同步照常拉取但在 PUT 前停止', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    final requests = <String>[];
    server.listen((req) async {
      requests.add(req.method);
      await req.drain<void>();
      if (req.method == 'PROPFIND') {
        req.response.statusCode = 207;
        req.response.write('<d:multistatus xmlns:d="DAV:"></d:multistatus>');
      }
      await req.response.close();
    });
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'me', pass: 'x', folder: 'A');
    final now = DateTime.now();
    final at = now.subtract(const Duration(days: 91)).millisecondsSinceEpoch;
    final support = await Directory('${tmp.path}/restore').create();
    final zip = '${tmp.path}/old.zip';
    final backup = Backup.makeData()..['at'] = at;
    await Backup.pack(zip, jsonEncode(backup), support.path);
    await box.put('sync:last', now.millisecondsSinceEpoch);
    await box.close();
    await Backup.unpack(zip, support.path);
    await Backup.apply(support.path);
    box = await Hive.openBox('session');
    expect(Sync.lastSync, at);
    await expectLater(Sync.run(skipUnchangedUpload: true), throwsA(isA<LocalSyncExpiredException>()));
    expect(requests, contains('PROPFIND'));
    expect(requests, isNot(contains('PUT')));
    expect(Sync.lastSync, at);
  });

  test('本机超过 90 天没同步：照常拉取合并其他设备，不上传、不改上次同步时间；确认后才上传', () async {
    final files = <String, String>{'peer.json': jsonEncode(remote(extra: {'device': 'peer', 'progress': {'6': ['b', 1, 5]}}))};
    final requests = <String>[];
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      requests.add(req.method);
      final name = Uri.decodeFull(req.uri.path).split('/').last;
      final body = await utf8.decoder.bind(req).join();
      final res = req.response;
      if (req.method == 'PROPFIND') {
        res.statusCode = 207;
        res.write('<d:multistatus xmlns:d="DAV:">${[for (final k in files.keys) '<d:response><d:href>/dav/ArkNovel/$k</d:href></d:response>'].join()}</d:multistatus>');
      } else if (req.method == 'PUT') {
        files[name] = body;
        res.statusCode = 201;
      } else if (req.method == 'GET' && files.containsKey(name)) {
        res.write(files[name]);
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'test', pass: 'test', folder: 'ArkNovel');
    final old = DateTime.now().subtract(const Duration(days: 100)).millisecondsSinceEpoch;
    await box.putAll({'sync:last': old, 'lib:books': {'1': const LibBook(aid: '1', title: 'old', img: '', added: 1).toMap()}});
    await expectLater(Sync.run(), throwsA(isA<LocalSyncExpiredException>()));
    expect(requests, isNot(contains('PUT')));
    expect(box.get('progress:6'), ['b', 1, 5]);
    expect(Sync.lastSync, old);
    expect((box.get('lib:books') as Map).keys, ['1']);
    await expectLater(Sync.pushOnly(), throwsA(isA<LocalSyncExpiredException>()));
    expect(requests, isNot(contains('PUT')));

    expect(await Sync.run(allowExpired: true), 1);
    expect(requests, contains('PUT'));
    expect(files.keys, contains('${Sync.deviceId}.json'));
    expect(Sync.lastSync, greaterThan(old));
  });

  test('其他设备的评分时间戳格式不对时不让整份合并失败，只当作没有时间', () async {
    await Sync.merge(remote(extra: {
      'rating': {'1': 4},
      'ratingTs': {'1': 'bad'},
      'vrate': {'2': {'v1': 3}},
      'vrateTs': {'2': 'bad'},
      'progress': {'3': ['c', 1, 5]},
    }));
    expect(box.get('rating:1'), 4);
    expect(box.containsKey('ratingTs:1'), isFalse);
    expect(box.get('vrate:2'), {'v1': 3});
    expect(box.get('progress:3'), ['c', 1, 5]);
  });

  test('生成同步快照前先写入还在内存里的阅读进度', () async {
    await ReadingProgress.save('77', 'c9', 42);
    expect(box.get('progress:77'), isNull);
    final snap = await SyncMerge.snapshotAsync(Sync.deviceId);
    expect((snap['progress'] as Map)['77']?.take(2), ['c9', 42]);
    expect((box.get('progress:77') as List).take(2), ['c9', 42]);
  });

  test('仅上传不更新「上次同步」：长期只上传的设备仍会触发过期保护', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      await req.drain<void>();
      req.response.statusCode = req.method == 'GET' ? 404 : (req.method == 'MKCOL' ? 405 : (req.method == 'PROPFIND' ? 207 : 201));
      if (req.method == 'PROPFIND') req.response.write('<d:multistatus xmlns:d="DAV:"></d:multistatus>');
      await req.response.close();
    });
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'test', pass: 'test', folder: 'ArkNovel');
    final recent = DateTime.now().subtract(const Duration(days: 3)).millisecondsSinceEpoch;
    await box.put('sync:last', recent);
    await Sync.pushOnly();
    expect(Sync.lastSync, recent);
    await Sync.pullOnly();
    expect(Sync.lastSync, recent);
    await Sync.run();
    expect(Sync.lastSync, greaterThan(recent));
  });

  test('本机同步时间缺失或换回旧目录：检查云端本机文件，过期时不覆盖；新目录仍可同步', () async {
    final old = DateTime.now().subtract(const Duration(days: 100)).millisecondsSinceEpoch;
    final requests = <String>[];
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      requests.add(req.method);
      await req.drain<void>();
      if (req.method == 'PROPFIND') {
        req.response.statusCode = 207;
        req.response.write('<d:multistatus xmlns:d="DAV:"></d:multistatus>');
      } else if (req.method == 'GET' && req.uri.path.contains('/Old/')) {
        req.response.write(jsonEncode(remote(extra: {'device': Sync.deviceId, 'at': old})));
      } else if (req.method == 'GET') {
        req.response.statusCode = 404;
      } else {
        req.response.statusCode = 201;
      }
      await req.response.close();
    });
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'test', pass: 'test', folder: 'Old');
    await expectLater(Sync.run(), throwsA(isA<LocalSyncExpiredException>()));
    expect(requests, isNot(contains('PUT')));
    expect(Sync.lastSync, 0);
    await box.putAll({'sync:last': old, 'sync:avatarUp': 7});
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'test', pass: 'changed', folder: 'Old');
    expect(Sync.lastSync, old); // 仅改密码不能绕过过期检查
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'test', pass: 'test', folder: 'New');
    expect(Sync.lastSync, 0);
    expect(box.get('sync:avatarUp'), isNull);
    expect(await Sync.run(), 0);
    expect(requests, contains('PUT'));
  });

  test('超过 90 天没更新的快照不合并，免得删掉的东西复活', () async {
    final old = DateTime.now().subtract(const Duration(days: 91)).millisecondsSinceEpoch;
    await expectLater(Sync.merge(remote(extra: {'at': old, 'progress': {'1': ['a', 1, 5]}})), throwsA(isA<StaleSnapshotException>()));
    expect(box.get('progress:1'), isNull);
    await expectLater(Sync.importBackup(jsonEncode(remote(extra: {'at': old}))), throwsA(isA<StaleSnapshotException>()));
    await Sync.merge(remote(extra: {'at': DateTime.now().millisecondsSinceEpoch, 'progress': {'1': ['a', 1, 5]}}));
    expect(box.get('progress:1'), ['a', 1, 5]);
  });

  test('对方数据格式不对的条目只跳过那一条；本机旧格式的进度也能比较', () async {
    await box.put('progress:1', ['a', 10]); // 旧版本没有时间
    await Sync.merge(remote(extra: {
      'progress': {'1': ['b', 5, 100], '2': ['x', 1], '3': 'bad', '4': ['y', 2.5, 100]},
      'vols': {
        '1': [{'t': '第一卷', 'c': ['c1'], 'i': null}],
        '2': [{'t': 1, 'c': 'x'}],
      },
    }));
    expect(box.get('progress:1'), ['b', 5, 100]);
    expect(box.get('progress:2'), isNull);
    expect(box.get('progress:3'), isNull);
    expect(box.get('progress:4'), isNull);
    expect(Volumes.of('1').single.title, '第一卷');
    expect(box.get('vols:2'), isNull);
    expect(Volumes.of('2'), isEmpty);
  });

  test('WebDAV：超过 90 天没同步的设备跳过并说明，其他照常', () async {
    final files = <String, String>{
      'old.json': jsonEncode(remote(extra: {'device': 'old', 'at': DateTime.now().subtract(const Duration(days: 100)).millisecondsSinceEpoch, 'progress': {'5': ['a', 1, 5]}})),
      'new.json': jsonEncode(remote(extra: {'device': 'new', 'progress': {'6': ['b', 1, 5]}})),
    };
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      final name = Uri.decodeFull(req.uri.path).split('/').last;
      final body = await utf8.decoder.bind(req).join();
      final res = req.response;
      if (req.method == 'PROPFIND') {
        res.statusCode = 207;
        res.write('<d:multistatus xmlns:d="DAV:">${[for (final k in files.keys) '<d:response><d:href>/dav/ArkNovel/$k</d:href></d:response>'].join()}</d:multistatus>');
      } else if (req.method == 'PUT') {
        files[name] = body;
        res.statusCode = 201;
      } else if (req.method == 'GET' && files.containsKey(name)) {
        res.write(files[name]);
      } else {
        res.statusCode = 404;
      }
      await res.close();
    });
    await Sync.save(url: 'http://127.0.0.1:${server.port}/dav/', user: 'me', pass: 'p', folder: 'ArkNovel');
    expect(await Sync.run(), 1);
    expect(Sync.lastSkipped, ['old.json']);
    expect(Sync.skippedNote, contains('old.json'));
    expect(box.get('progress:5'), isNull);
    expect(box.get('progress:6'), ['b', 1, 5]);
    await server.close(force: true);
  });

  test('Sync.merge 写入统计后统一递增 ReadingStats.changes，且 refreshAllSyncedProviders 刷新 shelfOptionsProvider 等全部同步项', () async {
    final before = ReadingStats.changes.value;
    await AppPrefs.write(P.syncShelfPrefs, true);
    await Sync.merge(remote(extra: {
      'shelfPrefs': {
        'ts': 1000,
        'shelfOpts': const ShelfOptions(sort: ShelfSort.name, display: 2).toMap(),
        'p': <String, Object?>{},
      },
      'stats': {'day': {'2026-11-22': 120}, 'book': {'1': 120}, 'chapters': 1, 'meta': {}, 'days': {}},
    }));
    expect(ReadingStats.changes.value, greaterThan(before));

    final c = ProviderContainer();
    addTearDown(c.dispose);
    // 先读取旧缓存值（写新 Hive 值模拟另一轮合并），再调统一刷新入口验证 shelfOptionsProvider 同步更新
    expect(c.read(shelfOptionsProvider).sort, ShelfSort.name);
    await box.put('shelfOpts', const ShelfOptions(sort: ShelfSort.lastRead, display: 0).toMap());
    expect(c.read(shelfOptionsProvider).sort, ShelfSort.name); // invalidate 前仍为旧状态
    refreshAllSyncedProviders(c);
    expect(c.read(shelfOptionsProvider).sort, ShelfSort.lastRead);
    expect(c.read(shelfOptionsProvider).display, 0);
  });

  test('SyncMerge 无实质变更返回 false 且不触发 Sync.changes；localDiagnostics 正确统计 Map 型 lib:ops', () async {
    await box.put('lib:ops', {
      '1': {'op': 'add'},
      '2': {'op': 'remove', 'bid': 'b2'},
    });
    expect(Sync.localDiagnostics().pendingOps, 2);

    final snap = remote(extra: {
      'progress': {'1': ['c1', 10, 1000]},
      'history': [
        {'aid': '1', 'title': 'T', 'img': '', 'cid': 'c1', 'chapter': '第一章', 'time': 1000},
      ],
      'bookmarks': [
        {'aid': '1', 'book': 'T', 'cid': 'c1', 'chapter': '第一章', 'offset': 10, 'excerpt': 'e', 'time': 1000},
      ],
      'read': {'1': ['c1']},
      'readchars': {'1': 500},
      'stats': {'day': {'2026-11-26': 60}, 'book': {'1': 60}, 'chapters': 1, 'meta': {}, 'days': {'1': ['2026-11-26']}},
    });
    final beforeFirst = Sync.changes.value;
    expect(await Sync.merge(snap), isTrue);
    expect(Sync.changes.value, beforeFirst + 1);

    // 再次合并完全一致的快照：应返回 false 且不触发 Sync.changes（避免 11 个核心 Provider 重建）
    final beforeSecond = Sync.changes.value;
    expect(await Sync.merge(snap), isFalse);
    expect(Sync.changes.value, beforeSecond);
  });
}

void statsDeleteTests(Box Function() box) {
  test('统计删除只写完汇总后重启，重放同一墓碑仍保留其他书的当日时长', () async {
    final b = box();
    final today = ReadingStats.dayKey(DateTime.now());
    final now = DateTime.now().millisecondsSinceEpoch;
    final targets = {
      'stats:day': {today: 40}, 'stats:book': {'B': 40}, 'stats:meta': {}, 'stats:last': {},
      'stats:days:A': [], 'stats:ch:A': {},
    };
    await b.putAll({
      'stats:pendingPurge': {'seq': 1, 'aid': 'A', 'writes': targets},
      'stats:day': {today: 40}, 'stats:book': {'B': 40},
      'stats:days:A': [today], 'stats:ch:A': {'c': {today: 60}},
    });
    await ReadingStats.recoverPendingPurge();
    await Sync.merge({'v': 3, 'device': 'other', 'at': now, 'tomb': {'stats:A': now}});
    expect(ReadingStats.perDay(), {today: 40});
    expect(ReadingStats.perBook(), {'B': 40});
    expect(ReadingStats.chapterSeconds('A'), isEmpty);
    expect(b.containsKey('stats:pendingPurge'), isFalse);
  });

  test('远端统计墓碑已落盘但尚未清理 C，冷启动无需再拉取即可完成', () async {
    final b = box();
    final cutoff = DateTime.now().subtract(const Duration(days: 2));
    final at = cutoff.millisecondsSinceEpoch;
    final old = ReadingStats.dayKey(cutoff.subtract(const Duration(days: 1)));
    final fresh = ReadingStats.dayKey(DateTime.now());
    await b.putAll({
      'sync:tomb': {'stats:1': at},
      'sync:stats:B': '{}',
      'sync:stats:C': jsonEncode({
        'day': {old: 6, fresh: 4}, 'book': {'1': 10}, 'days': {'1': [old, fresh]},
        'ch': {'1': {'c': {old: 6, fresh: 4}}}, 'last': {'1': at + 86400000},
      }),
    });
    await ReadingStats.recoverPendingPurge();
    await ReadingStats.recoverPendingPurge();
    expect(ReadingStats.perDay(), {fresh: 4});
    expect(ReadingStats.perBook(), {'1': 4});
    expect((b.get('stats:purged') as Map)['1'], at);
  });

  for (final firstPeerDone in [false, true]) {
    test('主动删除在${firstPeerDone ? '部分设备清理后' : '写入墓碑前'}中断，按原时间完成且保留新增阅读', () async {
      final b = box();
      final cut = DateTime.now().subtract(const Duration(days: 2));
      final at = cut.millisecondsSinceEpoch;
      final oldDay = ReadingStats.dayKey(cut.subtract(const Duration(days: 1))), newDay = ReadingStats.dayKey(DateTime.now());
      final old = {
        'day': {oldDay: 50}, 'book': {'A': 30, 'B': 20}, 'days': {'A': [oldDay]},
        'ch': {'A': {'c': {oldDay: 30}}}, 'last': {'A': at - 1},
      };
      await b.putAll({
        'stats:day': {oldDay: 30}, 'stats:book': {'A': 30}, 'stats:days:A': [oldDay], 'stats:ch:A': {'c': {oldDay: 30}},
        'sync:stats:one': jsonEncode(old), 'sync:stats:two': jsonEncode(old),
      });
      // 与 deleteBook 共用的第一步已经落盘，之后用户重新阅读 A。
      await ReadingStats.purgeLocal('A', localDeleteAt: at);
      await ReadingStats.addSeconds('A', 7, cid: 'new');
      if (firstPeerDone) {
        final first = Map<String, dynamic>.from(old);
        ReadingStats.stripBook(first, 'A', before: at);
        await b.putAll({'sync:tomb': {'stats:A': at}, 'stats:purged': {'A': at}, 'sync:stats:one': jsonEncode(first)});
      }
      // 另一设备在原删除时间之后新增了 5 秒。这一段即使在重试之前就同步到本机也必须保留。
      await b.put('sync:stats:two', jsonEncode({
        'day': {oldDay: 50, newDay: 5}, 'book': {'A': 35, 'B': 20}, 'days': {'A': [oldDay, newDay]},
        'ch': {'A': {'c': {oldDay: 30, newDay: 5}}}, 'last': {'A': at + const Duration(days: 2).inMilliseconds},
      }));
      if (firstPeerDone) {
        await ReadingStats.deleteBook('A'); // 用户重试
      } else {
        await ReadingStats.recoverPendingPurge(); // 冷启动
      }
      await ReadingStats.recoverPendingPurge();
      expect(ReadingStats.perBook(), {'A': 12, 'B': 40});
      expect(ReadingStats.perDay(), {oldDay: 40, newDay: 12});
      expect((b.get('sync:tomb') as Map)['stats:A'], at);
      expect((b.get('stats:purged') as Map)['A'], at);
      expect(b.containsKey('stats:deleteIntents'), isFalse);
    });
  }

  test('删一本书的统计：本机、已同步的都去掉，其他书不动；再合并不会回来，删之后又读的留下', () async {
    final b = box();
    await b.put('stats:day', {'2026-01-01': 100, '2026-01-02': 50});
    await b.put('stats:book', {'1': 90, '2': 60});
    await b.put('stats:days:1', ['2026-01-01']);
    await b.put('stats:ch:1', {'c': {'2026-01-01': 90}});
    await b.put('stats:meta', {'1': {'t': 'a'}, '2': {'t': 'b'}});
    final other = {'day': {'2026-01-01': 30}, 'book': {'1': 30}, 'chapters': 1, 'meta': {'1': {'t': 'a'}}, 'days': {'1': ['2026-01-01']}, 'ch': {'1': {'c': {'2026-01-01': 30}}}};
    await b.put('sync:stats:other', jsonEncode(other));

    await ReadingStats.deleteBook('1');
    expect(ReadingStats.perBook(), {'2': 60});
    expect(ReadingStats.perDay(), {'2026-01-01': 10, '2026-01-02': 50});
    expect(ReadingStats.bookDays('1'), isEmpty);
    expect(ReadingStats.chapterSeconds('1'), isEmpty);

    Map<String, dynamic> snapshot(Map stats) => {'v': 1, 'device': 'other', 'progress': {}, 'history': [], 'bookmarks': [], 'read': {}, 'readchars': {}, 'rating': {}, 'rules': [], 'notes': {}, 'stats': stats};
    await Sync.merge(snapshot(other));
    expect(ReadingStats.perBook(), {'2': 60});

    final later = ReadingStats.dayKey(DateTime.now().add(const Duration(days: 1)));
    await Sync.merge(snapshot({'day': {later: 5}, 'book': {'1': 5}, 'chapters': 1, 'meta': {}, 'days': {'1': [later]}, 'ch': {}}));
    expect(ReadingStats.perBook()['1'], 5);
  });

  test('别的设备删的书：本机只删删除那天及之前的，之后几天读的留下', () async {
    final b = box();
    // 用最近的日期：墓碑超过 90 天会被清掉
    final now = DateTime.now();
    final d1 = ReadingStats.dayKey(now.subtract(const Duration(days: 3)));
    final d3 = ReadingStats.dayKey(now.subtract(const Duration(days: 1)));
    final noon = now.subtract(const Duration(days: 2));
    final tomb = DateTime(noon.year, noon.month, noon.day, 12).millisecondsSinceEpoch;
    await b.put('stats:day', {d1: 40, d3: 70});
    await b.put('stats:book', {'1': 90, '2': 20});
    await b.put('stats:days:1', [d1, d3]);
    await b.put('stats:ch:1', {'c': {d1: 30, d3: 60}});
    final snap = {'v': 1, 'device': 'other', 'progress': {}, 'history': [], 'bookmarks': [], 'read': {}, 'readchars': {}, 'rating': {}, 'rules': [], 'notes': {}, 'tomb': {'stats:1': tomb}, 'stats': {'day': {}, 'book': {}, 'chapters': 0, 'meta': {}, 'days': {}, 'ch': {}}};
    await Sync.merge(snap);
    expect(ReadingStats.bookDays('1'), [d3]);
    expect(ReadingStats.chapterSeconds('1'), {'c': {d3: 60}});
    expect(ReadingStats.perBook(), {'1': 60, '2': 20});
    expect(ReadingStats.perDay(), {d1: 10, d3: 70});
    expect((b.get('stats:purged') as Map)['1'], tomb);
  });

  test('删除那天：最后一次读在删除之后就整天留下，否则去掉', () {
    final tomb = DateTime(2026, 1, 2, 12).millisecondsSinceEpoch;
    Map<String, dynamic> stats(int last) => {
      'day': {'2026-01-02': 50},
      'book': {'1': 50},
      'meta': {'1': {'t': 'a'}},
      'days': {'1': ['2026-01-02']},
      'ch': {'1': {'c': {'2026-01-02': 50}}},
      'last': {'1': last},
    };
    final after = stats(tomb + 1000);
    ReadingStats.stripBook(after, '1', before: tomb);
    expect(after['book'], {'1': 50});
    expect(after['days'], {'1': ['2026-01-02']});

    final before = stats(tomb - 1000);
    ReadingStats.stripBook(before, '1', before: tomb);
    expect(before['book'], isEmpty);
    expect(before['day'], isEmpty);
    expect(before['meta'], isEmpty);
    expect(before['ch'], isEmpty);
  });

  test('别的设备删的书：本机只删一次，之后又读的不再被删', () async {
    final b = box();
    await b.put('stats:book', {'1': 90});
    await b.put('stats:days:1', ['2026-01-01']);
    final tomb = DateTime.now().millisecondsSinceEpoch;
    Map<String, dynamic> snapshot() => {'v': 1, 'device': 'other', 'progress': {}, 'history': [], 'bookmarks': [], 'read': {}, 'readchars': {}, 'rating': {}, 'rules': [], 'notes': {}, 'tomb': {'stats:1': tomb}, 'stats': {'day': {}, 'book': {}, 'chapters': 0, 'meta': {}, 'days': {}, 'ch': {}}};
    await Sync.merge(snapshot());
    expect(ReadingStats.perBook(), isEmpty);
    await ReadingStats.addSeconds('1', 10);
    await Sync.merge(snapshot());
    expect(ReadingStats.perBook()['1'], 10);
  });
}

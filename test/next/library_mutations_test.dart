import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:ark_novel/data/wenku8/wenku8_client.dart';
import 'package:ark_novel/data/wenku8/wenku8_exceptions.dart';
import 'package:ark_novel/data/wenku8/wenku8_parser.dart';
import 'package:ark_novel/data/wenku8/wenku8_urls.dart';
import 'package:ark_novel/models/bookshelf.dart';
import 'package:ark_novel/models/common/charset_type.dart';
import 'package:ark_novel/next/data.dart';
import 'package:ark_novel/next/backup.dart';
import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/sync.dart';

class _Session extends SessionController {
  @override
  SessionState build() => const SessionLoggedOut();

  void set(SessionState value) => state = value;
}

class _Api extends Api {
  _Api(this.client) : super(client, Wenku8Urls('https://example.test', CharsetType.gbk), 'https://example.test', 'test');

  final Wenku8Client client;
  final adds = <String>[];
  final removes = <String>[];
  final shelves = <int>[];
  List<BookshelfNovelInfo> books = [];
  final otherShelves = <int, List<BookshelfNovelInfo>>{};
  Future<void> Function(String)? onAdd;
  Exception? addError;
  Exception? removeError;
  Future<void> Function()? onShelf;

  final detailReads = <String>[];

  @override
  bool hasDetail(String aid) => false;

  @override
  Future<Wenku8NovelDetail> detail(String aid, {CancelToken? cancelToken}) async {
    detailReads.add(aid);
    return Wenku8Parser.novelDetail(File('test/data/wenku8/fixtures/novel_detail.html').readAsStringSync());
  }

  @override
  Future<Bookshelf> bookshelf(int classId, {bool fresh = false}) async {
    shelves.add(classId);
    await onShelf?.call();
    return Bookshelf(classId: '$classId', list: classId == 0 ? books : otherShelves[classId] ?? []);
  }

  @override
  Future<void> addToBookshelf(String aid) async {
    adds.add(aid);
    await onAdd?.call(aid);
    if (addError != null) throw addError!;
  }

  @override
  Future<void> removeFromBookshelf(String bid) async {
    removes.add(bid);
    if (removeError != null) throw removeError!;
  }
}

void main() {
  late Directory tmp;
  late Box box;
  late ProviderContainer container;
  late _Api api;
  late SessionLoggedIn loggedIn;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('ark_library_mutations');
    Hive.init(tmp.path);
    box = await Hive.openBox('session');
    api = _Api(Wenku8Client(baseUrl: () => 'https://example.test', charset: () => CharsetType.gbk, headers: const {}));
    container = ProviderContainer(overrides: [sessionProvider.overrideWith(_Session.new), apiProvider.overrideWithValue(api)]);
    loggedIn = SessionLoggedIn(Wenku8Parser.userInfo(File('test/data/wenku8/fixtures/user_info.html').readAsStringSync()));
  });

  tearDown(() async {
    container.dispose();
    api.client.dio.close(force: true);
    await Hive.close();
    await tmp.delete(recursive: true);
    LibraryStore.removedElsewhere.value = const [];
  });

  LibraryController library() => container.read(libraryProvider.notifier);
  void login() => (container.read(sessionProvider.notifier) as _Session).set(loggedIn);
  BookshelfNovelInfo remote(String aid, String bid) => BookshelfNovelInfo(aid: aid, bid: bid, url: '', title: aid, img: '');

  test('跨书架的不同书共用操作编号时，停止对账且不发送排队操作', () async {
    await library().add('3', '保留', '');
    login();
    api.books = [remote('1', '9001')];
    api.otherShelves[2] = [remote('2', '9001')];
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), contains('书架'));
    expect(api.adds, isEmpty);
    expect(api.removes, isEmpty);
    expect(LibraryStore.aids(), ['3']);
    expect((box.get('lib:ops') as Map).keys, ['3']);
  });

  Future<void> deleteOnPeer() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await Sync.merge({'v': 3, 'device': 'peer', 'at': now, 'books': {}, 'tomb': {'lib:1': now + 1000}});
    expect(LibraryStore.contains('1'), isFalse);
  }

  test('同步移出本机待加的书后，登录再对账不会把它加入网站', () async {
    await library().add('1', '离线添加', '');
    await deleteOnPeer();
    expect(box.get('lib:ops'), isEmpty);
    login();
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(api.adds, isEmpty);
    expect(api.removes, isEmpty);
    expect(LibraryStore.contains('1'), isFalse);
  });

  test('同步移出已发出加入请求的书后，核对网站返回的编号再移出', () async {
    await library().add('1', '离线添加', '');
    await box.put('lib:ops', {'1': {'op': 'add', 'phase': 'sent'}});
    await deleteOnPeer();
    login();
    api.books = [remote('1', '9001')];
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(api.adds, isEmpty);
    expect(api.removes, ['9001']);
    expect(LibraryStore.contains('1'), isFalse);
  });

  test('恢复 A 书架到 B：清掉两边旧操作，首次对账前移除只使用 B 返回的 bid', () async {
    await box.putAll({
      'lib:imported': 'A', 'lib:opsFor': 'A',
      'lib:books': {for (final id in ['1', '2']) id: LibBook(aid: id, title: id, img: '', bid: 'A-$id').toMap()},
      'lib:ops': {'1': {'op': 'remove', 'bid': 'A-1'}},
    });
    final support = await Directory('${tmp.path}/support').create();
    final zip = '${tmp.path}/source.zip';
    await Backup.pack(zip, Backup.make(), support.path);
    await box.putAll({
      'lib:imported': loggedIn.user.uid, 'lib:opsFor': loggedIn.user.uid,
      'lib:sync': DateTime.now().millisecondsSinceEpoch,
      'lib:ops': {'2': {'op': 'remove', 'bid': 'B-2'}},
    });
    await box.close();
    await Backup.unpack(zip, support.path);
    await Backup.apply(support.path);
    box = await Hive.openBox('session');
    expect(box.get('lib:ops'), isNull);
    expect(box.get('lib:opsFor'), isNull);
    expect(box.get('lib:imported'), isNull);
    login();
    api.books = [remote('1', 'B-1'), remote('2', 'B-2')];
    expect(library().state.books['1']!.bid, isNull);
    await library().remove(['1']);
    expect(api.removes, isEmpty);
    expect(await library().sync(details: false, shelfDelay: Duration.zero), isNull);
    expect(api.removes, ['B-1']);
    expect(library().state.books['2']!.bid, 'B-2');
    expect(box.get('lib:imported'), loggedIn.user.uid);
  });

  test('同时移出和加入：新书、队列和墓碑都保留', () async {
    await box.put('lib:books', {'1': const LibBook(aid: '1', title: 'one', img: '').toMap()});
    final controller = library();
    await Future.wait([
      controller.remove(['1']),
      controller.add('2', 'two', ''),
    ]);
    expect(controller.state.books.keys, ['2']);
    expect((box.get('lib:books') as Map).keys, ['2']);
    expect((box.get('lib:ops') as Map)['2'], {'op': 'add', 'phase': 'queued'});
    expect((box.get('sync:tomb') as Map).containsKey('lib:1'), isTrue);
  });

  test('加入尚未落盘就移出：本地操作抵消，不重新排加入', () async {
    final controller = library();
    await Future.wait([
      controller.add('1', 'one', ''),
      controller.remove(['1']),
    ]);
    expect(controller.state.books, isEmpty);
    expect(box.get('lib:ops'), isEmpty);
  });

  test('加回尚未落盘就移出：旧的加回操作不覆盖新删除', () async {
    final controller = library();
    await Future.wait([
      controller.restore([const LibBook(aid: '1', title: 'one', img: '')]),
      controller.remove(['1']),
    ]);
    expect(controller.state.books, isEmpty);
    expect(box.get('lib:ops'), isEmpty);
  });

  test('加回再撤销保留原来结果未知的移出意图', () async {
    await box.put('lib:ops', {'1': {'op': 'remove', 'bid': 'old'}});
    await library().restore([const LibBook(aid: '1', title: 'one', img: '')]);
    await library().remove(['1']);
    final op = (box.get('lib:ops') as Map)['1'];
    expect(op['op'], 'remove');
    expect(op['phase'], 'verify');
  });

  test('删除分类期间新增分类和改名：都保留，不写回旧书籍状态', () async {
    await box.putAll({
      'lib:books': {
        '1': const LibBook(aid: '1', title: 'one', img: '', cats: ['old']).toMap(),
      },
      'lib:cats': [
        {'id': 'old', 'name': 'old'},
      ],
    });
    final controller = library();
    await Future.wait([controller.deleteCategory('old'), controller.addCategory('new'), controller.rename('1', 'renamed')]);
    expect(controller.state.books['1']!.cats, isEmpty);
    expect(controller.state.books['1']!.name, 'renamed');
    expect(controller.state.cats.single.name, 'new');
    expect(LibraryStore.get('1')!['name'], 'renamed');
  });

  test('换账号：忽略旧对账时间，保留本地书，旧 bid 和旧队列不发给新账号', () async {
    await box.putAll({
      'lib:imported': 'previous-user',
      'lib:sync': DateTime.now().millisecondsSinceEpoch,
      'lib:books': {'1': const LibBook(aid: '1', title: 'one', img: '', bid: 'previous-bid', name: 'local name').toMap()},
      'lib:ops': {
        'gone': {'op': 'remove', 'bid': 'previous-bid'},
        'pending': {'op': 'add'},
      },
    });
    api.books = [remote('2', 'current-bid')];
    login();
    expect(await library().sync(details: false, shelfDelay: Duration.zero), isNull);
    final books = library().state.books;
    expect(books.keys.toSet(), {'1', '2'});
    expect(books['1']!.bid, isNull);
    expect(books['1']!.name, 'local name');
    expect(books['2']!.bid, 'current-bid');
    expect(box.get('sync:tomb'), isNull);
    expect(api.adds, isEmpty);
    expect(api.removes, isEmpty);
    expect(box.get('lib:ops'), isEmpty);
    expect(box.get('lib:imported'), loggedIn.user.uid);
  });

  test('WebDAV 写入后尚未重建 provider：本地改名和分类排序不覆盖已合并数据', () async {
    await box.put('lib:books', {'1': const LibBook(aid: '1', title: 'one', img: '').toMap()});
    final controller = library();
    // 模拟同步已提交 Hive，但界面的 Sync.changes 监听还没通知这个实例。
    await box.putAll({
      'lib:books': {
        '1': const LibBook(aid: '1', title: 'one', img: '', cats: ['remote-cat']).toMap(),
        '2': const LibBook(aid: '2', title: 'remote', img: '').toMap(),
      },
      'lib:cats': [
        {'id': 'remote-cat', 'name': 'remote'},
      ],
    });
    await controller.rename('1', 'renamed');
    await controller.reorderCategories([]);
    expect(controller.state.books.keys.toSet(), {'1', '2'});
    expect(controller.state.books['1']!.cats, ['remote-cat']);
    expect(controller.state.books['1']!.name, 'renamed');
    expect(controller.state.cats.single.id, 'remote-cat');
  });

  test('未完成新账号对账时立即移出：不推送旧账号的 bid', () async {
    await box.putAll({
      'lib:imported': 'previous-user',
      'lib:books': {'1': const LibBook(aid: '1', title: 'one', img: '', bid: 'previous-bid').toMap()},
    });
    login();
    await library().remove(['1']);
    expect(api.removes, isEmpty);
  });

  test('切换账号后首项移出失败，后续推送不能把第二本的旧账号编号发出去', () async {
    await box.putAll({
      'lib:imported': 'previous',
      'lib:books': {for (final id in ['1', '2']) id: LibBook(aid: id, title: id, img: '', bid: 'A-$id').toMap()},
    });
    login();
    await library().remove(['1', '2']);
    api.books = [remote('1', 'B-1'), remote('2', 'B-2')];
    api.removeError = const Wenku8ActionRejectedException('稍后再试');
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), contains('稍后再试'));
    api.removeError = null;
    final pushed = box.watch(key: 'lib:ops').firstWhere((e) => !(e.value as Map).containsKey('3'));
    await library().add('3', '触发普通推送', '');
    await pushed;
    await box.flush();
    expect(api.adds, ['3']);
    expect(api.removes, ['B-1']);
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(api.removes, ['B-1', 'B-1', 'B-2']);
  });

  test('时钟落后时移出远端书、重新加入或撤销移出后，重放旧快照保留本机操作', () async {
    final future = DateTime.now().millisecondsSinceEpoch + 60000;
    final book = LibBook(aid: '1', title: '一', img: '', added: future);
    final old = {'v': 1, 'device': 'peer', 'books': {'1': book.toMap()}};
    await Sync.merge(old);
    await library().remove(['1']);
    await Sync.merge(old);
    expect(LibraryStore.contains('1'), isFalse);
    final gone = {'v': 1, 'device': 'peer', 'books': {}, 'tomb': {'lib:1': future, 'lib:2': future}};
    await Sync.merge(gone);
    await library().restore([book]);
    await library().add('2', '二', '');
    await Sync.merge(gone);
    expect(LibraryStore.aids(), unorderedEquals(['1', '2']));
  });

  test('时钟落后时网站对账移出的书不复活，新导入的书不被旧删除记录移走', () async {
    final future = DateTime.now().millisecondsSinceEpoch + 60000;
    final book = LibBook(aid: '1', title: '一', img: '', added: future, bid: 'B-1');
    await box.putAll({
      'lib:imported': loggedIn.user.uid,
      'lib:books': {'1': book.toMap()},
      'sync:tomb': {'lib:2': future},
    });
    login();
    api.books = [remote('2', 'B-2')];
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    await Sync.merge({'v': 1, 'device': 'peer', 'books': {'1': book.toMap()}, 'tomb': {'lib:2': future}});
    expect(LibraryStore.aids(), ['2']);
  });

  test('B 首次同步前加入的书不会在切回 A 后发给 A', () async {
    final a = loggedIn.user.uid;
    final html = File('test/data/wenku8/fixtures/user_info.html').readAsStringSync().replaceFirst('>$a<', '>999999<');
    await box.put('lib:imported', a);
    (container.read(sessionProvider.notifier) as _Session).set(SessionLoggedIn(Wenku8Parser.userInfo(html)));
    await library().add('77', 'B 的书', '');
    expect(box.get('lib:opsFor'), '999999');
    login();
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(api.adds, isEmpty);
    expect(box.get('lib:opsFor'), a);
  });

  test('加入响应丢失，重启后用户反向移出：对账采用网站 bid 完成删除', () async {
    login();
    final uid = loggedIn.user.uid;
    await box.putAll({'lib:imported': uid, 'lib:opsFor': uid,
      'lib:books': {'77': const LibBook(aid: '77', title: 'x', img: '').toMap()},
      'lib:ops': {'77': {'op': 'add', 'phase': 'queued'}}});
    api.onAdd = (aid) async => api.books = [remote(aid, 'server-bid')];
    api.addError = const SocketException('response lost');
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), contains('response lost'));
    expect((box.get('lib:ops') as Map)['77']['phase'], 'sent');
    await box.close();
    box = await Hive.openBox('session');
    container.invalidate(libraryProvider);
    await library().remove(['77']);
    expect((box.get('lib:ops') as Map)['77']['phase'], 'verify');
    await Future<void>.delayed(Duration.zero); // 等移出后触发的后台推送释放互斥锁。
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(api.removes, ['server-bid']);
    expect(box.get('lib:ops'), isEmpty);
    expect(library().state.books, isEmpty);
  });

  test('推送上一操作时用户撤销还未发送的下一操作，旧队列快照不产生网络写入', () async {
    login();
    final uid = loggedIn.user.uid;
    await box.putAll({'lib:imported': uid, 'lib:opsFor': uid,
      'lib:books': {for (final id in ['1', '2']) id: LibBook(aid: id, title: id, img: '').toMap()},
      'lib:ops': {for (final id in ['1', '2']) id: {'op': 'add', 'phase': 'queued'}}});
    final started = Completer<void>(), resume = Completer<void>();
    api.onAdd = (aid) async {
      if (aid != '1') return;
      started.complete();
      await resume.future;
    };
    final syncing = library().sync(force: true, details: false, shelfDelay: Duration.zero);
    await started.future;
    await library().remove(['2']);
    resume.complete();
    expect(await syncing, isNull);
    expect(api.adds, ['1']);
    expect(box.get('lib:ops'), isEmpty);
  });

  test('单书改名只写该书，重启、备份及整库合并均读到最新值', () async {
    final books = {for (final id in ['1', '2']) id: LibBook(aid: id, title: id, img: '').toMap()};
    await box.put('lib:books', books);
    final base = box.get('lib:books');
    await library().rename('1', 'renamed');
    expect(identical(base, box.get('lib:books')), isTrue);
    final backup = Backup.makeData()['box'] as Map;
    expect(backup['lib:books']['1']['name'], 'renamed');
    expect(backup.keys.whereType<String>().any(LibraryStore.isBookPatch), isFalse);
    await box.close();
    box = await Hive.openBox('session');
    container.invalidate(libraryProvider);
    expect(library().state.books['1']!.name, 'renamed');
    final patchKey = box.keys.whereType<String>().singleWhere(LibraryStore.isBookPatch);
    final oldPatch = box.get(patchKey);
    await LibraryStore.putMerged({'lib:books': books});
    expect(box.keys.whereType<String>().any(LibraryStore.isBookPatch), isFalse);
    // 模拟进程在新基线写入磁盘后、删除旧补丁前被强杀。
    await box.put(patchKey, oldPatch);
    await box.close();
    box = await Hive.openBox('session');
    expect(LibraryStore.get('1')!['name'], isNull);
    expect(LibraryStore.snapshot()['1'], books['1']);
  });

  test('预取超过两批详情只落盘改动的书，各批更新不覆盖用户改名', () async {
    login();
    await box.put('lib:books', {for (var i = 0; i < 17; i++) '$i': LibBook(aid: '$i', title: '旧标题', img: '').toMap()});
    final base = box.get('lib:books');
    final pending = library().prefetchDetails();
    await library().rename('3', '自定名');
    await pending;
    expect(identical(base, box.get('lib:books')), isTrue);
    expect(api.detailReads.length, 17);
    expect(box.keys.whereType<String>().where(LibraryStore.isBookPatch).length, 17);
    expect(LibraryStore.get('3')!['name'], '自定名');
    expect(LibraryStore.get('16')!['title'], isNot('旧标题'));
  });

  test('换号后、首次对账前排的操作：属于新账号，对账时照常推送', () async {
    await box.putAll({
      'lib:imported': 'previous-user',
      'lib:books': {'1': const LibBook(aid: '1', title: 'one', img: '', bid: 'previous-bid').toMap()},
      'lib:ops': {
        'old': {'op': 'add'},
      },
    });
    api.books = [remote('1', 'current-bid')];
    login();
    await library().remove(['1']);
    await library().add('2', 'two', '');
    expect(api.removes, isEmpty); // 对账前不推送
    expect(await library().sync(details: false, shelfDelay: Duration.zero), isNull);
    expect(api.removes, ['current-bid']);
    expect(api.adds, ['2']);
    expect(library().state.books.keys, ['2']);
    expect(box.get('lib:ops'), isEmpty);
  });

  test('同账号对账仍会移出网站已删的书并记墓碑', () async {
    await box.putAll({
      'lib:imported': loggedIn.user.uid,
      'lib:books': {'1': const LibBook(aid: '1', title: 'one', img: '', bid: 'bid1').toMap()},
    });
    api.books = [remote('2', 'bid2')];
    login();
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(library().state.books.keys, ['2']);
    expect((box.get('sync:tomb') as Map).containsKey('lib:1'), isTrue);
  });

  test('下拉刷新时正好有一次同步在跑：等它的结果，不报「正在同步」，也不重复拉书架', () async {
    await box.put('lib:imported', loggedIn.user.uid);
    api.books = [remote('2', 'bid2')];
    final gate = Completer<void>();
    api.onShelf = () => gate.future;
    login();
    final background = library().sync(details: false, shelfDelay: Duration.zero);
    await Future<void>.delayed(Duration.zero);
    final pulled = library().sync(force: true, details: false, shelfDelay: Duration.zero);
    gate.complete();
    expect(await pulled, isNull);
    expect(await background, isNull);
    expect(library().state.books.keys, ['2']);
    final scans = api.shelves.length;
    api.onShelf = null;
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(api.shelves.length, greaterThan(scans));
  });

  test('拉书架期间退出登录：停止后续请求，不提交旧账号的对账结果', () async {
    await box.putAll({
      'lib:imported': loggedIn.user.uid,
      'lib:books': {'1': const LibBook(aid: '1', title: 'one', img: '', bid: 'bid1').toMap()},
    });
    api.books = [remote('2', 'bid2')];
    api.onShelf = () async => (container.read(sessionProvider.notifier) as _Session).set(const SessionLoggedOut());
    login();
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(api.shelves, [0]);
    expect((box.get('lib:books') as Map).keys, ['1']);
    expect(box.get('sync:tomb'), isNull);
  });

  test('移出被网站拒绝：保留队列、提示错误、不把网站旧书带回来', () async {
    await box.putAll({
      'lib:imported': loggedIn.user.uid,
      'lib:books': {},
      'lib:ops': {
        '1': {'op': 'remove', 'bid': 'bid1'},
      },
    });
    api.books = [remote('1', 'bid1')];
    api.removeError = const Wenku8ActionRejectedException('请稍后再试');
    login();
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), contains('请稍后再试'));
    expect(library().state.books, isEmpty);
    expect((box.get('lib:ops') as Map)['1'], {'op': 'remove', 'bid': 'bid1'});
  });

  test('加入结果未确认：保留队列；明确书架已满才放弃加入', () async {
    await box.putAll({
      'lib:imported': loggedIn.user.uid,
      'lib:books': {'1': const LibBook(aid: '1', title: 'one', img: '').toMap()},
      'lib:ops': {
        '1': {'op': 'add'},
      },
    });
    api.addError = const Wenku8UnexpectedPageException('登录已失效');
    login();
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), contains('登录已失效'));
    expect((box.get('lib:ops') as Map)['1'], {'op': 'add'});
    api.addError = const Wenku8ActionRejectedException('书架已满');
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(box.get('lib:ops'), isEmpty);
    expect(library().state.books.keys, ['1']);
  });

  test('游客的本地加入操作：首次登录仍推送到自己的书架', () async {
    await library().add('1', 'one', '');
    login();
    expect(await library().sync(details: false, shelfDelay: Duration.zero), isNull);
    expect(api.adds, ['1']);
    expect(box.get('lib:ops'), isEmpty);
    expect(library().state.books.keys, ['1']);
  });

  test('已同步的书移入原本为空的分组：后台补扫保留改名和分类，不写删除墓碑', () async {
    await box.putAll({
      'lib:imported': loggedIn.user.uid,
      'lib:shelves': {'uid': loggedIn.user.uid, 'ids': [0]},
      'lib:books': {'1': const LibBook(aid: '1', title: 'one', img: '', bid: 'bid1', cats: ['fav'], name: '我的书').toMap()},
    });
    api.books = [remote('2', 'bid2')];
    api.otherShelves[4] = [remote('1', 'bid1')];
    login();
    expect(await library().sync(details: false, shelfDelay: Duration.zero), isNull);
    expect(api.shelves, [0, 1, 2, 3, 4, 5]);
    expect(library().state.books['1']?.name, '我的书');
    expect(library().state.books['1']?.cats, ['fav']);
    expect((box.get('lib:shelves') as Map)['ids'], [0, 4]);
    expect((box.get('sync:tomb') as Map?)?['lib:1'], isNull);
  });

  test('后台定时 sync 仅扫描曾有书的远程书架（默认从 6 请求降至 1 请求），手动 force 仍扫全部 6 书架', () async {
    api.books = [remote('1', 'b1')];
    login();
    // 首次导入扫描全部 6 个书架，并记录非空书架 [0]
    expect(await library().sync(details: false, shelfDelay: Duration.zero), isNull);
    expect(api.shelves, [0, 1, 2, 3, 4, 5]);

    // 模拟 31 分钟后后台定时同步（force: false）：仅扫默认书架 [0]
    api.shelves.clear();
    await box.put('lib:sync', DateTime.now().subtract(const Duration(minutes: 31)).millisecondsSinceEpoch);
    expect(await library().sync(force: false, details: false, shelfDelay: Duration.zero), isNull);
    expect(api.shelves, [0]);

    // 手动下拉刷新（force: true）：仍全量扫描 6 个书架
    api.shelves.clear();
    expect(await library().sync(force: true, details: false, shelfDelay: Duration.zero), isNull);
    expect(api.shelves, [0, 1, 2, 3, 4, 5]);
  });
}

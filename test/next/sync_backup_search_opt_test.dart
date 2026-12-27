import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:ark_novel/data/wenku8/wenku8_parser.dart';
import 'package:ark_novel/models/cat_chapter.dart';
import 'package:ark_novel/models/cat_volume.dart';
import 'package:ark_novel/models/content.dart';
import 'package:ark_novel/next/avatar.dart';
import 'package:ark_novel/next/backup.dart';
import 'package:ark_novel/next/book_search.dart';
import 'package:ark_novel/next/bookmarks.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/chapter_list.dart';
import 'package:ark_novel/next/characters.dart';
import 'package:ark_novel/next/data.dart';
import 'package:ark_novel/next/epub_codec.dart';
import 'package:ark_novel/next/export_book.dart';
import 'package:ark_novel/next/hant.dart';
import 'package:ark_novel/next/history.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/meta_cache.dart';
import 'package:ark_novel/next/settings.dart';
import 'package:ark_novel/next/stats.dart';
import 'package:ark_novel/next/sync.dart';
import 'package:ark_novel/next/sync_merge.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as p;

final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==');
final _blackPng = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==');
final _bmp = base64Decode('Qk06AAAAAAAAADYAAAAoAAAAAQAAAAEAAAABABgAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==');

// 未压缩的 RGBA 像素让文件实际超过旧的 8 MiB 限制；超大尺寸测试则只构造合法的图片头。
Uint8List _legacyPng({int width = 2048, int height = 1024, bool headerOnly = false}) {
  final out = BytesBuilder(copy: false)..add(_png.sublist(0, 8));
  void uint32(int n) => out.add((ByteData(4)..setUint32(0, n)).buffer.asUint8List());
  void chunk(String type, List<int> data) {
    final tag = ascii.encode(type);
    uint32(data.length);
    out..add(tag)..add(data);
    uint32(getCrc32(data, getCrc32(tag)));
  }
  final header = ByteData(13)..setUint32(0, width)..setUint32(4, height)..setUint8(8, 8)..setUint8(9, 6);
  chunk('IHDR', header.buffer.asUint8List());
  if (!headerOnly) chunk('IDAT', ZLibEncoder(level: 0).convert(Uint8List((width * 4 + 1) * height)));
  chunk('IEND', []);
  return out.takeBytes();
}

int get _now => DateTime.now().millisecondsSinceEpoch;

Map<String, dynamic> _peer([Map<String, Object?> extra = const {}]) => {'v': 3, 'device': 'peer', 'at': _now, ...extra};
Map<String, Object> _history(String aid, int time) => {'aid': aid, 'title': '书', 'cid': 'c', 'chapter': '章', 'img': '', 'time': time};
Map<String, Object> _mark(int offset, int time, {String aid = 'a', String cid = 'c'}) => {'aid': aid, 'cid': cid, 'offset': offset, 'time': time};

class _Dav implements HttpClientAdapter {
  final files = <String, List<int>>{};
  final tags = <String, String>{};
  final errors = <String, int>{};
  final listingErrors = <String, int>{};
  final collectionStatuses = <String, int>{};
  final putErrors = <String, int>{};
  final requests = <RequestOptions>[];
  final types = <String, String>{};
  final lengths = <String, int>{};
  Future<void> Function(String name)? onGet;
  Future<void> Function(String name)? onPut;
  var returnPutTag = true;
  int _version = 0;

  Dio get dio => Dio()..httpClientAdapter = this;
  List<String> methods(String method) => [for (final r in requests) if (r.method == method) r.uri.pathSegments.last];

  void snapshot(String name, Map<String, dynamic> data, {String? tag}) {
    files[name] = utf8.encode(jsonEncode(data));
    if (tag != null) tags[name] = tag;
  }

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    final name = options.uri.pathSegments.last;
    final body = BytesBuilder();
    if (requestStream != null) await requestStream.forEach(body.add);
    switch (options.method) {
      case 'PROPFIND':
        final xml = StringBuffer('<multistatus xmlns="DAV:">');
        for (final e in collectionStatuses.entries) {
          xml.write('<response><href>${e.key}</href><status>HTTP/1.1 ${e.value} Status</status></response>');
        }
        for (final e in listingErrors.entries) {
          xml.write('<response><href>/dav/A/${e.key}</href><status>HTTP/1.1 ${e.value} Error</status></response>');
        }
        for (final e in files.entries) {
          xml.write('<response><href>/dav/A/${e.key}</href><propstat><prop>');
          if (tags[e.key] case final String tag) xml.write('<getetag>$tag</getetag>');
          xml.write('<getlastmodified>Sat, 26 Dec 2026 10:00:00 GMT</getlastmodified><getcontentlength>${e.value.length}</getcontentlength>');
          xml.write('</prop><status>HTTP/1.1 200 OK</status></propstat></response>');
        }
        return ResponseBody.fromString('$xml</multistatus>', 207);
      case 'GET':
        await onGet?.call(name);
        if (errors[name] case final int code) return ResponseBody.fromString('', code);
        final file = files[name];
        if (file == null) return ResponseBody.fromString('', 404);
        return ResponseBody.fromBytes(file, 200, headers: {
          if (types[name] case final String type) Headers.contentTypeHeader: [type],
          if (lengths[name] case final int size) Headers.contentLengthHeader: ['$size'],
        });
      case 'DELETE':
        files.remove(name);
        return ResponseBody.fromString('', 204);
      case 'PUT':
        if (putErrors[name] case final int code) return ResponseBody.fromString('', code);
        if (options.headers[HttpHeaders.ifNoneMatchHeader] == '*' && files.containsKey(name)) return ResponseBody.fromString('', 412);
        files[name] = body.takeBytes();
        final tag = tags[name] = '"v${++_version}"';
        await onPut?.call(name);
        return ResponseBody.fromString('', 201, headers: {if (returnPutTag) 'etag': [tag]});
      default:
        throw StateError(options.method);
    }
  }

  @override
  void close({bool force = false}) {}
}

class _ShortVolume implements ExportVolumeSource {
  @override
  String get title => '缺章卷';
  @override
  int get chapterCount => 2;
  @override
  Stream<EpubChapterData> readChapters() => Stream.value(const EpubChapterData(title: '第一章', text: '正文'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory tmp, support;
  late Box box;
  late _Dav dav;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ark_sync_opt_');
    support = await Directory(p.join(tmp.path, 'support')).create();
    messenger.setMockMethodCallHandler(channel, (call) async => call.method == 'getTemporaryDirectory' ? tmp.path : support.path);
    Hive.init(p.join(tmp.path, 'db'));
    box = await Hive.openBox('session');
    await box.put('sync:device', 'local');
    dav = _Dav();
    Sync.resetMemoryCache();
    BookCharacters.resetAvatarCacheForTest();
  });

  tearDown(() async {
    Sync.testCredentialStore = null;
    messenger.setMockMethodCallHandler(channel, null);
    await Hive.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  group('WebDAV', () {
    test('安全存储拒绝写入或仍返回旧值时地址和水位不变，后续可以重新保存', () async {
      String? saved;
      var mode = 'ok';
      Sync.testCredentialStore = (
        read: () async => saved,
        write: (v) async {
          if (mode == 'fail') throw StateError('拒绝写入');
          if (mode == 'ok') saved = v;
        },
      );
      Future<void> save(String server) => Sync.save(url: 'https://$server.example/dav', user: server, folder: 'A', pass: 'test-$server');
      await save('one');
      await box.put('sync:last', 123);
      for (final state in ['fail', 'unchanged']) {
        mode = state;
        await expectLater(save('two'), throwsA(isA<SyncException>()));
        expect((Sync.url, Sync.user, Sync.lastSync), ('https://one.example/dav', 'one', 123));
        expect(await Sync.password(), 'test-one');
        expect(box.containsKey('sync:pass'), isFalse);
      }
      mode = 'ok';
      await save('two');
      expect((Sync.user, await Sync.password(), Sync.lastSync), ('two', 'test-two', 0));
      await box.put('sync:url', 'https://three.example/dav'); // 模拟两个存储之间断电
      await expectLater(Sync.test(adapter: dav), throwsA(isA<SyncException>()));
      expect(dav.requests, isEmpty);
    });

    test('界面回填密码不能随地址跨来源迁移，同源换路径和主动清空后重设均可用', () async {
      String? stored;
      Sync.testCredentialStore = (read: () async => stored, write: (value) async => stored = value);
      Future<void> save(String url, String pass) => Sync.save(url: url, user: 'user', folder: 'A', pass: pass);
      await save('https://one.example', 'first');
      final prefilled = await Sync.password();
      await save('https://one.example:443/dav', prefilled);
      for (final url in ['https://two.example', 'https://one.example:8443', 'http://one.example']) {
        await expectLater(save(url, prefilled), throwsA(isA<SyncException>()));
        expect(Sync.url, 'https://one.example:443/dav');
      }
      await save('https://two.example', '');
      await save('https://two.example', 'first');
      expect(await Sync.password(), 'first');
      stored = 'ark-webdav-v1:{';
      await expectLater(Sync.password(), throwsA(isA<SyncException>()));
    });

    test('本地旧密码首次读取后绑定作用域，写入中断留下另一地址时拒绝发送', () async {
      await box.putAll({'sync:url': 'https://a.example', 'sync:user': 'a', 'sync:pass': 'legacy'});
      expect(await Sync.password(), 'legacy');
      await box.put('sync:url', 'https://b.example');
      await expectLater(Sync.password(), throwsA(isA<SyncException>()));
      await box.put('sync:url', 'https://a.example');
      await expectLater(Sync.save(url: 'https://b.example', user: 'a', folder: 'A'), throwsA(isA<SyncException>()));
      await Sync.save(url: 'https://a.example', user: 'a', folder: 'A', pass: 'new');
      await box.put('sync:url', 'https://b.example');
      await expectLater(Sync.test(adapter: dav), throwsA(isA<SyncException>()));
      expect(dav.requests, isEmpty);
    }, skip: !Platform.isMacOS);

    test('并发读取、切换服务器和创建客户端不会交叉使用凭据，旧版本地回退值优先', () async {
      await box.putAll({'sync:url': 'https://one.example', 'sync:user': 'one', 'sync:pass': 'legacy'});
      final reading = Completer<void>(), release = Completer<void>();
      var value = 'old';
      Sync.testCredentialStore = (
        read: () async {
          if (!reading.isCompleted) reading.complete();
          await release.future;
          return value;
        },
        write: (v) async => value = v,
      );
      expect(await Sync.password(), 'legacy');
      await box.delete('sync:pass');
      final first = Sync.test(adapter: dav);
      await reading.future;
      final change = Sync.save(url: 'https://two.example', user: 'two', pass: 'new', folder: 'B');
      final second = Sync.test(adapter: dav);
      release.complete();
      await Future.wait([first, change, second]);
      expect(dav.requests.map((r) => (r.uri.host, utf8.decode(base64Decode((r.headers['Authorization'] as String).substring(6))))), [
        ('one.example', 'one:old'), ('two.example', 'two:new'),
      ]);
    });

    test('保留密码时须成功读取旧作用域，再绑定同源目录、账号和尾斜杠，不得跨源发送', () async {
      String? stored;
      var unavailable = false;
      Sync.testCredentialStore = (
        read: () async => unavailable ? throw StateError('暂时失败') : stored,
        write: (value) async => stored = value,
      );
      const url = 'https://dav.example/';
      await Sync.save(url: url, user: 'a', folder: 'A', pass: 'initial');
      await box.put('sync:last', 123);
      final before = stored;
      unavailable = true;
      await expectLater(Sync.save(url: url, user: 'b', folder: 'B'), throwsA(isA<SyncException>()));
      expect((stored, Sync.user, Sync.folder, Sync.lastSync), (before, 'a', 'A', 123));
      unavailable = false;
      await Sync.save(url: 'https://dav.example', user: 'a', folder: 'A');
      expect((await Sync.password(), Sync.lastSync), ('initial', 123));
      await Sync.save(url: url, user: 'b', folder: 'B');
      expect((await Sync.password(), Sync.lastSync), ('initial', 0));
      await expectLater(Sync.save(url: 'https://dav.example:9443', user: 'b', folder: 'B'), throwsA(isA<SyncException>()));
      expect((Sync.url, await Sync.password()), (url, 'initial'));
    });

    test('保留密码并换目录时，写入后复核失败仍可读取原作用域', () async {
      String? stored;
      var writes = 0;
      Sync.testCredentialStore = (
        read: () async => writes == 2 ? throw StateError('无法复核') : stored,
        write: (value) async {
          stored = value;
          writes++;
        },
      );
      await Sync.save(url: 'https://a.example', user: 'a', folder: 'A', pass: 'initial');
      final original = stored;
      await expectLater(Sync.save(url: Sync.url, user: Sync.user, folder: 'B'), throwsA(isA<SyncException>()));
      expect((Sync.folder, stored, await Sync.password()), ('A', original, 'initial'));
    });

    test('207 的请求目录自身失败时测试连接、上传和同步均停止，保留云端附件和同步时间', () async {
      final last = _now - 10000;
      await box.putAll({'sync:url': 'https://dav.example/dav/', 'sync:folder': 'A B', 'sync:last': last, 'avatar:ts': 3});
      dav.files['local.2.avatar'] = _png;
      dav.snapshot('peer.json', _peer());
      for (final (href, code) in [('/dav/A%20B/', 403), ('https://dav.example/dav/A%20B', 507)]) {
        dav.collectionStatuses..clear()..[href] = code;
        final denied = throwsA(isA<SyncException>().having((e) => e.statusCode, '目录状态', code));
        await expectLater(Sync.test(dio: dav.dio), denied);
        await expectLater(Sync.pushOnly(dio: dav.dio), denied);
        await expectLater(Sync.run(dio: dav.dio), denied);
        expect(dav.requests.map((r) => r.method), everyElement('PROPFIND'));
        expect(Sync.lastSync, last);
        expect(dav.files, contains('local.2.avatar'));
      }
      dav.collectionStatuses..clear()..addAll({'/dav/A%20B/': 200, '/dav/A%20B/skip.txt': 403});
      await Sync.test(dio: dav.dio);
    });

    test('目录 207 中的资源错误保留其他设备的合并结果，阻止上传和同步时间推进', () async {
      final last = _now - 10000;
      await box.put('sync:last', last);
      dav.listingErrors.addAll({'locked.json': 423, 'denied.json': 403, 'broken.json': 500});
      dav.snapshot('peer.json', _peer({'progress': {'a': ['c', 3, 5]}}));
      await expectLater(Sync.run(dio: dav.dio), throwsA(isA<SyncException>()));
      expect(Sync.lastDiag!.failed, unorderedEquals(dav.listingErrors.keys));
      expect(Sync.lastSync, last);
      expect(dav.methods('GET'), ['peer.json']);
      expect(box.get('progress:a'), ['c', 3, 5]);
      expect(dav.methods('PUT'), isEmpty);
    });

    test('没有 PUT 强标签时，补查前被替换的快照不能绑定上传指纹', () async {
      await box.put('sync:last', _now - 1000);
      dav.returnPutTag = false;
      dav.onPut = (name) async {
        dav.files[name] = utf8.encode('{broken');
        dav.tags[name] = '"replacement"';
      };
      await expectLater(Sync.run(dio: dav.dio), throwsA(isA<SyncException>()));
      dav.onPut = null;
      dav.requests.clear();
      await Sync.run(dio: dav.dio, skipUnchangedUpload: true);
      expect(dav.methods('PUT'), ['local.json']);
      expect(jsonDecode(utf8.decode(dav.files['local.json']!))['device'], 'local');
    });

    test('部分设备下载失败时保留健康设备合并结果，未读到的删除信息不能被旧快照覆盖', () async {
      final previous = _now - 12345;
      await box.putAll({'sync:last': previous, 'history2': [_history('a', 1)]});
      dav.snapshot('good.json', _peer({'device': 'good', 'progress': {'b': ['c', 12, 99]}}), tag: '"good"');
      dav.snapshot('peer.json', _peer({'tomb': {'h:a': _now}}), tag: '"delete"');
      dav.errors['peer.json'] = 503;
      await expectLater(Sync.run(dio: dav.dio), throwsA(isA<SyncException>()));
      expect(Sync.lastSync, previous);
      expect(Sync.lastDiag!.failed, ['peer.json']);
      expect(dav.methods('PUT'), isEmpty);
      expect(box.get('progress:b'), ['c', 12, 99]);
      dav.errors.clear();
      dav.requests.clear();
      await Sync.run(dio: dav.dio);
      expect(dav.methods('GET'), ['peer.json']);
      expect(Sync.lastSync, greaterThan(previous));
      expect(jsonDecode(utf8.decode(dav.files['local.json']!))['history'], isEmpty);
    });

    for (final tag in [null, 'W/"weak"']) {
      test('弱元数据 $tag 等长同秒更新：自动短期复用，过期复核，手动同步立即拉取', () async {
        await MetaCache.open();
        final at = _now;
        void update(int n) => dav.snapshot('peer.json', _peer({'at': at, 'progress': {'b': ['c', n, n]}}), tag: tag);
        update(1);
        await Sync.run(dio: dav.dio);
        update(2);
        expect(await Sync.run(dio: dav.dio, skipUnchangedUpload: true), 0);
        expect(await Sync.run(dio: dav.dio), 1);
        expect(box.get('progress:b'), ['c', 2, 2]);
        update(3);
        final cache = (await MetaCache.getMetaOnlyMap('sync_meta:etags'))!;
        await MetaCache.putMetaOnlyMap('sync_meta:etags', {...cache, 'verifiedAt': {'peer.json': 1}});
        Sync.resetMemoryCache();
        expect(await Sync.run(dio: dav.dio, skipUnchangedUpload: true), 1);
        expect(box.get('progress:b'), ['c', 3, 3]);
      });
    }

    test('强 ETag 未变化时只在要求强制刷新时重新拉取', () async {
      dav.snapshot('peer.json', _peer(), tag: '"stable"');
      expect(await Sync.pullOnly(dio: dav.dio), 1);
      expect(await Sync.pullOnly(dio: dav.dio), 0);
      expect(await Sync.pullOnly(dio: dav.dio, forceRefresh: true), 1);
    });

    for (final putTag in [true, false]) {
      test('本机强 ETag 变化时核对内容并修复损坏文件，PUT 返回版本=$putTag', () async {
        await MetaCache.open();
        dav.returnPutTag = putTag;
        await box.put('progress:a', ['c', 12, 99]);
        await Sync.run(dio: dav.dio);
        Sync.resetMemoryCache();
        dav.requests.clear();
        await Sync.run(dio: dav.dio, skipUnchangedUpload: true);
        expect(dav.methods('GET'), isEmpty);
        expect(dav.methods('PUT'), isEmpty);
        dav.tags['local.json'] = '"replacement"';
        dav.files['local.json'] = utf8.encode('{broken');
        await Sync.run(dio: dav.dio, skipUnchangedUpload: true);
        expect(dav.methods('GET'), ['local.json', if (!putTag) 'local.json']);
        expect(dav.methods('PUT'), ['local.json']);
        expect(jsonDecode(utf8.decode(dav.files['local.json']!))['progress']['a'], ['c', 12, 99]);
        dav.requests.clear();
        dav.tags['local.json'] = '"new-label"';
        await Sync.run(dio: dav.dio, skipUnchangedUpload: true);
        expect(dav.methods('GET'), ['local.json']);
        expect(dav.methods('PUT'), isEmpty);
      });
    }

    test('空响应、登录页、截断图片、超限文件均不替换头像或缓存版本，正常图片可重试，删除需明确', () async {
      final mine = File(p.join(tmp.path, 'mine.png'))..writeAsBytesSync(_png);
      await box.putAll({'avatar': mine.path, 'avatar:ts': 2});
      dav.snapshot('peer.json', _peer({'avatar': {'file': r'C:\dav\peer.avatar', 'ext': '.png', 'ts': 3}}), tag: '"avatar"');
      final bad = <List<int>>[[], utf8.encode('<html>login</html>'), _png.sublist(0, 16), Uint8List(SyncMerge.maxAvatarBytes + 1)];
      for (final bytes in bad) {
        dav.files['peer.avatar'] = bytes;
        expect(await Sync.pullOnly(dio: dav.dio), 1);
        expect((box.get('avatar'), box.get('avatar:ts')), (mine.path, 2));
      }
      dav.files['peer.avatar'] = _png;
      dav.types['peer.avatar'] = 'text/html; charset=utf-8';
      expect(await Sync.pullOnly(dio: dav.dio), 1);
      dav.types.clear();
      dav.lengths['peer.avatar'] = avatarSourceMaxBytes + 1;
      expect(await Sync.pullOnly(dio: dav.dio), 1);
      dav.lengths['peer.avatar'] = _png.length + 1;
      expect(await Sync.pullOnly(dio: dav.dio), 1);
      expect((box.get('avatar'), box.get('avatar:ts')), (mine.path, 2));
      dav.lengths.clear();
      expect(await Sync.pullOnly(dio: dav.dio), 1);
      expect(box.get('sync:avatarFile'), 'peer.avatar');
      final path = box.get('avatar') as String;
      expect(await File(path).readAsBytes(), _png);
      expect(await Sync.pullOnly(dio: dav.dio), 0);
      for (final invalid in [{'file': 'peer.avatar', 'data': ''}, {'file': null}, {'data': ''}, {'file': 'x', 'data': '%%'}]) {
        await Sync.merge(_peer({'avatar': {'ts': 4, ...invalid}}));
        expect((box.get('avatar'), box.get('avatar:ts')), (path, 3));
      }
      await Sync.merge(_peer({'avatar': {'ts': 4}}));
      expect((box.get('avatar'), box.get('avatar:ts')), (null, 4));
      expect(File(path).existsSync(), isFalse);
      expect(mine.existsSync(), isTrue);
    });

    test('旧照片和 Windows 小 BMP 转码上传，重发快照沿用 PNG，原文件不变', () async {
      final large = _legacyPng();
      expect(large.length, greaterThan(SyncMerge.maxAvatarBytes));
      for (final (raw, name, ts) in [(_bmp, 'photo.bmp', 7), (large, 'photo.jpg', 8)]) {
        final file = await File(p.join(tmp.path, name)).writeAsBytes(raw);
        await box.putAll({'avatar': file.path, 'avatar:ts': ts});
        for (var i = 0; i < 2; i++) {
          await Sync.run(dio: dav.dio);
          final meta = jsonDecode(utf8.decode(dav.files['local.json']!))['avatar'] as Map;
          expect((meta['ext'], meta['ts']), ('.png', ts));
          final bytes = Uint8List.fromList(dav.files[meta['file']]!);
          expect(bytes.take(8), _png.take(8));
          expect(bytes.length, lessThan(SyncMerge.maxAvatarBytes));
          expect(ByteData.sublistView(bytes).getUint32(16), ts == 7 ? 1 : 512);
          expect(await SyncMerge.validAvatar(bytes), isTrue);
        }
        expect(await file.length(), raw.length);
      }
    });

    test('选择、拉取与旧版内嵌头像共用解码规则，BMP 转 PNG，异常尺寸不能推进版本', () async {
      final resized = await resizeAvatarBytes(_bmp);
      expect(resized?.ext, '.png');
      expect(await resizeAvatarBytes(_bmp.sublist(0, 54)), isNull);
      final bomb = _legacyPng(width: 20000, height: 20000, headerOnly: true);
      expect(await resizeAvatarBytes(bomb), isNull);
      expect(await SyncMerge.validAvatar(bomb), isFalse);
      await Sync.merge(_peer({'avatar': {'ts': 2, 'data': base64Encode(_bmp), 'ext': '.bmp'}}));
      expect(box.get('avatar'), endsWith('.png'));
      dav.snapshot('peer.json', _peer({'avatar': {'ts': 3, 'file': 'peer.avatar', 'ext': '.bmp'}}));
      dav.files['peer.avatar'] = _legacyPng();
      await Sync.run(dio: dav.dio);
      expect(box.get('avatar:ts'), 3);
      final path = box.get('avatar') as String;
      expect(path, endsWith('.png'));
      expect(await File(path).length(), lessThan(SyncMerge.maxAvatarBytes));
      await Sync.merge(_peer({'avatar': {'ts': 4, 'data': bomb}}));
      expect((box.get('avatar'), box.get('avatar:ts')), (path, 3));
    });

    test('本机头像损坏时不允许上传图片或快照', () async {
      final file = File(p.join(tmp.path, 'bad.png'));
      await box.putAll({'avatar': file.path, 'avatar:ts': 7});
      for (final bytes in [utf8.encode('错误页'), _png.sublist(0, 20)]) {
        await file.writeAsBytes(bytes);
        await expectLater(Sync.run(dio: dav.dio), throwsA(isA<SyncException>()));
        expect(dav.methods('PUT'), isEmpty);
        expect(Sync.lastSync, 0);
      }
    });

    test('换图后 JSON 上传失败仍能按原快照读取旧图，成功重试才回收旧图', () async {
      final file = File(p.join(tmp.path, 'a.png'))..writeAsBytesSync(_png);
      await box.putAll({'avatar': file.path, 'avatar:ts': 7});
      String avatarName() => jsonDecode(utf8.decode(dav.files['local.json']!))['avatar']['file'] as String;
      await Sync.run(dio: dav.dio);
      final first = avatarName();
      await file.writeAsBytes(_blackPng);
      await box.put('avatar:ts', 8);
      dav.putErrors['local.json'] = 500;
      await expectLater(Sync.run(dio: dav.dio), throwsA(isA<SyncException>()));
      expect(avatarName(), first);
      expect(dav.files[first], _png);
      dav.putErrors.clear();
      await Sync.run(dio: dav.dio);
      expect(avatarName(), isNot(first));
      expect(dav.files[avatarName()], _blackPng);
      expect(dav.files, isNot(contains(first)));
    });

    test('时间戳碰撞和旧版固定文件名都不能破坏已发布头像，成功发布后清理旧版附件', () async {
      final file = File(p.join(tmp.path, 'a.png'))..writeAsBytesSync(_blackPng);
      await box.putAll({'avatar': file.path, 'avatar:ts': 5, 'sync:last': _now});
      dav.files['local.avatar'] = _png;
      dav.files['local.5.avatar'] = _png;
      dav.snapshot('local.json', {'v': 3, 'device': 'local', 'at': _now, 'avatar': {'file': 'local.5.avatar', 'ts': 5}});
      dav.putErrors['local.json'] = 500;
      await expectLater(Sync.run(dio: dav.dio), throwsA(isA<SyncException>()));
      expect(dav.files['local.5.avatar'], _png);
      expect(dav.files['local.avatar'], _png);
      dav.putErrors.clear();
      await Sync.run(dio: dav.dio);
      final sent = jsonDecode(utf8.decode(dav.files['local.json']!))['avatar']['file'];
      expect(dav.files[sent], _blackPng);
      expect(dav.files.keys.where((file) => file.endsWith('.avatar')), [sent]);
    });

    test('其他设备仍引用本机旧头像或者快照未复核时，清理不删除旧图', () async {
      final file = File(p.join(tmp.path, 'a.png'))..writeAsBytesSync(_png);
      await box.putAll({'avatar': file.path, 'avatar:ts': 2});
      await Sync.run(dio: dav.dio);
      final old = jsonDecode(utf8.decode(dav.files['local.json']!))['avatar'] as Map;
      dav.snapshot('peer.json', _peer({'avatar': old}), tag: '"peer"');
      await box.put('avatar:ts', 3);
      await Sync.run(dio: dav.dio);
      await Sync.run(dio: dav.dio);
      expect(dav.files[old['file']], _png);
      dav.snapshot('peer.json', _peer(), tag: '"new"');
      await Sync.run(dio: dav.dio, forceRefresh: true);
      expect(dav.files, isNot(contains(old['file'])));
    });

    test('手动同步和仅上传能修复丢失的头像，自动同步不额外下载图片', () async {
      final file = File(p.join(tmp.path, 'a.png'))..writeAsBytesSync(_png);
      await box.putAll({'avatar': file.path, 'avatar:ts': 7});
      await Sync.run(dio: dav.dio);
      final name = jsonDecode(utf8.decode(dav.files['local.json']!))['avatar']['file'] as String;
      dav.requests.clear();
      await Sync.run(dio: dav.dio, skipUnchangedUpload: true);
      expect(dav.methods('GET'), isEmpty);
      expect(dav.methods('PUT'), isEmpty);
      for (final push in [true, false]) {
        dav.files.remove(name);
        if (push) {
          await Sync.pushOnly(dio: dav.dio);
        } else {
          await Sync.run(dio: dav.dio, forceRefresh: true);
        }
        final file = jsonDecode(utf8.decode(dav.files['local.json']!))['avatar']['file'] as String;
        expect(dav.files[file], _png);
      }
    });

    test('头像上传过程中用户换图则拒绝发布不匹配的 JSON，重试发送同一个版本', () async {
      final a = File(p.join(tmp.path, 'a.png'))..writeAsBytesSync(_png);
      final b = File(p.join(tmp.path, 'b.png'))..writeAsBytesSync(_blackPng);
      await box.putAll({'avatar': a.path, 'avatar:ts': 7});
      dav.onPut = (name) async {
        if (name.endsWith('.avatar')) await box.putAll({'avatar': b.path, 'avatar:ts': 8});
      };
      await expectLater(Sync.run(dio: dav.dio), throwsA(isA<SyncException>()));
      expect(dav.files.containsKey('local.json'), isFalse);
      expect(Sync.lastSync, 0);
      dav.onPut = null;
      await Sync.run(dio: dav.dio);
      expect(dav.files[jsonDecode(utf8.decode(dav.files['local.json']!))['avatar']['file']], b.readAsBytesSync());
      expect(jsonDecode(utf8.decode(dav.files['local.json']!))['avatar']['ts'], 8);
    });

    test('原头像已上传，复核本机快照时再换图也要中止发布并等待重试', () async {
      final file = File(p.join(tmp.path, 'a.png'))..writeAsBytesSync(_png);
      await box.putAll({'avatar': file.path, 'avatar:ts': 1});
      await Sync.run(dio: dav.dio);
      final last = Sync.lastSync;
      await box.put('progress:a', ['c', 1, 2]);
      dav.requests.clear();
      dav.tags['local.json'] = '"changed"';
      dav.onGet = (name) async {
        if (name == 'local.json') await box.put('avatar:ts', 2);
      };
      await expectLater(Sync.run(dio: dav.dio, skipUnchangedUpload: true), throwsA(isA<SyncException>()));
      expect(dav.methods('PUT'), isEmpty);
      expect(Sync.lastSync, last);
      dav.onGet = null;
      await Sync.run(dio: dav.dio, skipUnchangedUpload: true);
      expect(dav.methods('PUT'), [endsWith('.avatar'), 'local.json']);
      expect(jsonDecode(utf8.decode(dav.files['local.json']!))['avatar']['ts'], 2);
    });

    test('头像已暂存后合并其余字段抛错，回收新文件并保留正在使用的文件', () async {
      final dir = await Directory(p.join(support.path, 'avatar')).create();
      final original = File(p.join(dir.path, 'previous.png'))..writeAsBytesSync(_png);
      await box.putAll({'avatar': original.path, 'avatar:ts': 1});
      await expectLater(Sync.merge(_peer({'avatar': {'ts': 2, 'data': base64Encode(_png)}, 'books': false})), throwsA(isA<TypeError>()));
      expect(dir.listSync().map((e) => e.path), [original.path]);
      expect(box.get('avatar:ts'), 1);
      await original.delete();
      expect(Sync.snapshot().containsKey('avatar'), isFalse);
    });
  });

  group('合并和读取', () {
    test('损坏的历史、人物、别名和时间逐条跳过，已存在的损坏本机数据也能安全读取', () async {
      final valid = _history('a', 4);
      final rows = [false, {'aid': 'x'}, {...valid, 'chapter': 42}, {...valid, 'time': 8640000000000001}, valid];
      const character = BookCharacter(id: 'id', aid: 'a', name: '甲', ts: 2, aliases: ['小甲']);
      final good = character.toMap();
      final chars = [
        3, {...good, 'name': 1}, {...good, 'aliases': '甲'}, {...good, 'aliases': [3]}, {...good, 'ts': 'x'},
        {...good, 'color': false}, {...good, 'aid': 'b'}, {...good, 'summary': 2}, good,
      ];
      await box.putAll({'history2': rows, 'chars:a': chars});
      expect(ReadingHistory.latest().single.aid, 'a');
      expect(ReadingHistory.all().single.title, '书');
      expect(ReadingHistory.chapterFor('a', 'c'), '章');
      expect(BookCharacters.of('a').single.name, '甲');
      final malformed = BookCharacter.fromMap({'name': 42, 'aliases': false, 'color': double.nan, 'ts': 'x'}, fallbackAid: 'a');
      expect((malformed.aid, malformed.name, malformed.ts), ('a', '', 0));
      expect(malformed.aliases, isEmpty);
      await box.putAll({'history2': 42, 'chars:a': false});
      expect(ReadingHistory.all(), isEmpty);
      expect(BookCharacters.of('a'), isEmpty);
      await Sync.merge(_peer({'history': rows, 'chars': {'a': chars}}));
      expect(box.get('history2'), [valid]);
      expect(box.get('chars:a'), [good]);
    });

    test('过期列表的删除无效，撤销生成新版本且不会被已同步的删除再次吞掉', () async {
      await ReadingHistory.record('a', '书', '', '1', '第一章');
      final old = ReadingHistory.latest().single;
      await ReadingHistory.record('a', '书', '', '2', '第二章');
      expect(await ReadingHistory.remove('a', expectedTime: old.time.millisecondsSinceEpoch), isNull);
      expect(SyncMerge.tombs(), isEmpty);
      final current = ReadingHistory.latest().single;
      final deleting = ReadingHistory.remove('a', expectedTime: current.time.millisecondsSinceEpoch);
      final tomb = SyncMerge.tombs();
      expect(ReadingHistory.all(), isEmpty);
      final deleted = (await deleting)!;
      expect(deleted, tomb['h:a']);
      await ReadingHistory.restore(current, deletedAt: deleted, clearAt: null);
      expect(ReadingHistory.latest().single.time.millisecondsSinceEpoch, greaterThan(deleted));
      await Sync.merge(_peer({'tomb': tomb}));
      expect(ReadingHistory.latest().single.cid, '2');
      await ReadingHistory.record('a', '书', '', '3', '第三章');
      await ReadingHistory.restore(current, deletedAt: deleted, clearAt: null);
      expect(ReadingHistory.latest().single.cid, '3');
    });

    test('删除等待写盘时再次发生删除，只返回第一次产生的时间，旧撤销失效', () async {
      final at = _now + 5000;
      await box.put('history2', [_history('a', at)]);
      final current = ReadingHistory.latest().single;
      final first = ReadingHistory.remove('a', expectedTime: at);
      final later = box.put('sync:tomb', {'h:a': at + 100});
      final deleted = (await first)!;
      await later;
      expect(deleted, at);
      await ReadingHistory.restore(current, deletedAt: deleted, clearAt: null);
      expect(ReadingHistory.all(), isEmpty);
    });

    test('已有记录和清空时间均超前时，连续阅读仍有不同版本，另一台设备能接收最新章节', () async {
      final future = _now + 10000;
      await box.putAll({'history2': [_history('a', future + 2)], 'sync:tomb': {'h:*': future, 'h:a': future + 1}});
      await ReadingHistory.record('a', '书', '', '1', '一');
      final first = box.get('history2');
      expect(ReadingHistory.latest().single.time.millisecondsSinceEpoch, future + 3);
      await ReadingHistory.record('a', '书', '', '2', '二');
      final newer = Sync.snapshot()['history'];
      await box.put('history2', first);
      await Sync.merge(_peer({'history': newer}));
      expect(ReadingHistory.latest().single.cid, '2');
    });

    test('时钟超前的历史删除与清空不复活，不覆盖同一轮事件中的新阅读', () async {
      final future = _now + 3600000;
      final old = _history('a', future);
      await box.put('history2', [old]);
      final removing = ReadingHistory.remove('a');
      expect((box.get('sync:tomb') as Map)['h:a'], greaterThanOrEqualTo(future));
      expect(ReadingHistory.all(), isEmpty);
      await ReadingHistory.record('a', '新', '', 'b', '重读');
      await removing;
      await Sync.merge(_peer({'history': [old]}));
      expect(ReadingHistory.all().single.chapter, '重读');
      final clear = ReadingHistory.clear();
      expect(ReadingHistory.all(), isEmpty);
      await ReadingHistory.record('other', '新书', '', 'c', '新章');
      await clear;
      await Sync.merge(_peer({'history': [old, _history('another', future - 1)]}));
      expect(ReadingHistory.all().map((h) => h.aid).toSet(), {'other', 'another'});
    });

    test('章首书签与开头正文互不命中，删除和转发旧墓碑也只影响原位', () async {
      Future<bool> swipe() => Bookmarks.toggle('a', '书', 'c', '章', 0, Bookmarks.chapterStartExcerpt);
      expect(await swipe(), isTrue);
      expect(Bookmarks.has('a', 'c', 20, textLength: 100), isFalse);
      expect(await Bookmarks.toggle('a', '书', 'c', '章', 20, '正文'), isTrue);
      final rows = Sync.snapshot()['bookmarks'];
      expect(await swipe(), isFalse);
      expect(Bookmarks.has('a', 'c', 0, textLength: 100), isFalse);
      expect(Sync.isDeleted('b:a:c:0', 1), isTrue);
      expect(Sync.isDeleted('b:a:c:20', 1), isFalse);
      await Sync.merge(_peer({'bookmarks': rows}));
      expect(Bookmarks.all().single.offset, 20);
      for (final deleted in [0, 20]) {
        await box.putAll({'sync:tomb': {}, 'bookmarks': [_mark(20, 1)]});
        await Sync.merge(_peer({'bookmarks': [_mark(0, 2)]}));
        expect(Bookmarks.all().map((b) => b.offset), [0, 20]);
        await Sync.merge(_peer({'tomb': {'b:a:c:$deleted': _now}}));
        expect(Bookmarks.all().single.offset, 20 - deleted);
        expect(Sync.isDeleted('b:a:c:${20 - deleted}', 1), isFalse);
      }
    });

    test('同份快照的相邻书签跨设备转发与重放均保留，本机每个候选只匹配一次且精确优先', () async {
      final rows = [_mark(132, 3), _mark(170, 2)];
      for (final local in [<Map>[], [_mark(150, 1)], [_mark(170, 5)], [_mark(100, 1), _mark(170, 1)]]) {
        await box.put('bookmarks', local);
        await Sync.merge(_peer({'bookmarks': rows}));
        expect(Bookmarks.all().map((b) => b.offset), unorderedEquals([132, 170]));
        final forwarded = Sync.snapshot()['bookmarks'];
        await Sync.merge(_peer({'bookmarks': rows.reversed.toList()}));
        expect(box.get('bookmarks'), forwarded);
        await box.delete('bookmarks');
        await Sync.merge(_peer({'bookmarks': forwarded}));
        expect(box.get('bookmarks'), forwarded);
      }
    });

    test('删除曾经共存的相邻正文书签只影响原位，重放和转发后仍保留另一枚', () async {
      final rows = [_mark(132, 3), _mark(170, 2)];
      await Sync.merge(_peer({'bookmarks': rows}));
      await Bookmarks.remove(Bookmarks.all().firstWhere((b) => b.offset == 132));
      final tomb = Sync.snapshot()['tomb'];
      await Sync.merge(_peer());
      expect(Bookmarks.all().single.offset, 170);
      await Sync.merge(_peer({'bookmarks': rows}));
      expect(Bookmarks.all().single.offset, 170);

      await box.putAll({'sync:tomb': {}, 'bookmarks': rows});
      await Sync.merge(_peer({'tomb': tomb}));
      expect(Bookmarks.all().single.offset, 170);
      expect(Sync.isDeleted('b:a:c:170', 2), isFalse);
      expect(await Bookmarks.toggle('a', '书', 'c', '章', 170, '正文'), isFalse);
      expect(Bookmarks.all(), isEmpty);
    });

    test('时钟落后时在附近重新添加正文书签，版本超过所有适用的删除记录', () async {
      final future = _now + 60000;
      await Sync.merge(_peer({'tomb': {'b:a:c:100': future, 'b:a:c:150': future + 1, 'b:a:c:151': future + 2}}));
      expect(await Bookmarks.toggle('a', '书', 'c', '章', 110, '正文', textLength: 500), isTrue);
      await Sync.merge(_peer());
      final restored = Bookmarks.all().single;
      expect(restored.offset, 110);
      expect(restored.time.millisecondsSinceEpoch, future + 2);
    });

    test('书签同步保留相邻插图和章末文字，旧快照只带普通墓碑时也能精确删除', () async {
      final at = _now;
      final rows = [_mark(99, at - 2), {..._mark(101, at - 2), 'excerpt': '插图 1'}, {..._mark(102, at - 2), 'excerpt': '插图 2'}];
      await Sync.merge(_peer({'bookmarks': rows}));
      expect(Bookmarks.all().map((b) => b.offset), unorderedEquals([99, 101, 102]));
      await Sync.merge(_peer({'tomb': {'b:a:c:101': at}}));
      expect(Bookmarks.all().map((b) => b.offset), unorderedEquals([99, 102]));
      await Sync.merge(_peer({'bookmarks': rows}));
      expect(Bookmarks.all().map((b) => b.offset), unorderedEquals([99, 102]));
    });

    test('本机删除插图后仅转发墓碑也不影响另一端的文字书签', () async {
      await Bookmarks.toggle('a', '书', 'c', '章', 101, '插图 1', textLength: 100);
      await Bookmarks.remove(Bookmarks.all().single);
      final tomb = Sync.snapshot()['tomb'] as Map;
      expect(tomb, contains('b:a:c:101'));
      expect(Sync.isDeleted('b:a:c:100', 1), isFalse);
      await box.putAll({'sync:tomb': {}, 'bookmarks': [_mark(100, 1)]});
      await Sync.merge(_peer({'tomb': tomb}));
      expect(Bookmarks.all().single.offset, 100);
    });

    test('正文删除墓碑也不能覆盖相邻的插图', () async {
      await box.put('bookmarks', [{..._mark(101, 1), 'excerpt': '插图 1'}]);
      await Sync.merge(_peer({'tomb': {'b:a:c:100': _now}}));
      expect(Bookmarks.all().single.offset, 101);
      expect(Sync.isDeleted('b:a:c:101', 1), isFalse);
    });

    test('文字书签重叠时替换最近项，距离相同取较小偏移', () async {
      for (final (offset, left) in [(132, 170), (135, 170), (138, 100)]) {
        await box.put('bookmarks', [_mark(170, 2), _mark(100, 1)]);
        await Sync.merge(_peer({'bookmarks': [_mark(offset, 3)]}));
        expect(Bookmarks.all().map((b) => b.offset), [offset, left]);
      }
    });

    test('书签删除覆盖同章 ±40 字，保留重建、不同章和距 41 字的书签', () async {
      final at = _now;
      await box.put('bookmarks', [_mark(60, at), _mark(141, at - 1), _mark(61, at, aid: 'b')]);
      await Sync.merge(_peer({
        'tomb': {'b:a:c:100': at, for (var i = 0; i < 1000; i++) 'b:other:$i:100': at},
        'bookmarks': [_mark(140, at), _mark(70, at + 1), _mark(100, at, cid: 'other')],
      }));
      expect(Bookmarks.all().map((b) => (b.aid, b.cid, b.offset)).toSet(), {
        ('a', 'c', 141), ('a', 'c', 70), ('a', 'other', 100), ('b', 'c', 61),
      });
      expect(Sync.isDeleted('b:a:c:60', at), isTrue);
      expect(Sync.isDeleted('b:a:c:140', at + 1), isFalse);
      expect(Sync.isDeleted('b:a:c:141', at), isFalse);
    });

    test('无评分设备转发清空版本，兼容只留有 ratingTs 的旧记录和快照', () async {
      await Sync.merge(_peer({'rating': {'a': 0}, 'ratingTs': {'a': 5, 'b': 6}}));
      expect(box.get('rating:a'), 0);
      expect(box.get('rating:b'), 0);
      await box.put('ratingTs:c', 7);
      final snapshot = Sync.snapshot();
      expect(snapshot['rating'], {'a': 0, 'b': 0, 'c': 0});
      await box.clear();
      await box.putAll({'sync:device': 'third', 'rating:a': 4, 'ratingTs:a': 2, 'rating:c': 5, 'ratingTs:c': 8});
      await Sync.merge(snapshot);
      expect((box.get('rating:a'), box.get('ratingTs:a'), box.get('rating:c')), (0, 5, 5));
    });

    test('显式清零的整书和分卷评分不受旧设备回填影响，未评分项仍能回填', () async {
      await box.putAll({'rating:a': 0, 'ratingTs:a': 5, 'rating:c': 0, 'ratingTs:c': 0, 'vrate:a': {'v1': 0}, 'vrateTs:a': {'v1': 5}});
      await Sync.merge(_peer({'rating': {'a': 5, 'b': 3, 'c': 4}, 'vrate': {'a': {'v1': 2, 'v2': 4}}}));
      expect(box.get('rating:a'), 0);
      expect(box.get('rating:b'), 3);
      expect(box.get('rating:c'), 0);
      expect(box.get('vrate:a'), {'v1': 0, 'v2': 4});
    });

    test('旧设备的 local: 书号不会从记录、书签、进度或已读状态重新进入本机', () async {
      const old = 'local:old';
      await Sync.merge(_peer({
        'history': [_history(old, 4), _history('remote', 3)],
        'bookmarks': [_mark(3, 4, aid: old)],
        'read': {old: ['c']},
        'readchars': {old: 4},
        'rating': {old: 4},
        'progress': {old: ['c', 3, 4]},
        'chars': {old: [{'id': 'x', 'name': '甲'}]},
        'vols': {old: [{'t': '卷', 'c': ['c']}]},
        'vcover': {old: {'卷': 'old.png'}},
        'updates': {'feed': [_history(old, 3)], 'known': {old: 1}, 'at': {old: 2}},
        'shelfOrder': {'all': [old, 'remote']},
      }));
      expect(ReadingHistory.all().single.aid, 'remote');
      expect(Bookmarks.all(), isEmpty);
      expect(box.get('shelfOrder:all'), ['remote']);
      expect(box.keys.whereType<String>().where((k) => k.contains(old)), isEmpty);
      await box.putAll({'progress:$old': ['c', 3, 4], 'history2': [_history(old, 4)], 'bookmarks': [_mark(3, 4, aid: old)]});
      expect(jsonEncode(Sync.snapshot()), isNot(contains(old)));
    });

    test('旧客户端持久化的 profileTs 在转发、比较、落盘和删除判断中保留原版本', () async {
      Map<String, Object> row(int ts) => {'id': 'hero', 'name': '资料$ts', 'ts': 0, 'profileTs': ts};
      await box.put('chars:a', [{...row(200), 'localAvatar': 'mine.png'}]);
      final wire = Sync.snapshot()['chars']['a'].single as Map;
      expect(wire, row(200));
      await Sync.merge(_peer({'chars': {'a': [row(100)]}}));
      expect(box.get('chars:a'), [{'id': 'hero', 'name': '资料200', 'ts': 200, 'localAvatar': 'mine.png'}]);
      await Sync.merge(_peer({'chars': {'a': [row(300)]}}));
      expect(BookCharacters.byId('a', 'hero')!.ts, 300);
      expect(Sync.snapshot()['chars']['a'].single, row(300));
      final now = _now;
      await box.put('chars:a', [row(now)]);
      await Sync.merge(_peer({'tomb': {'ch:a:hero': now - 1}}));
      expect(BookCharacters.byId('a', 'hero')!.ts, now);
      await Sync.merge(_peer({'tomb': {'ch:a:hero': now}}));
      expect(BookCharacters.of('a'), isEmpty);
    });

    test('人物新资料在旧客户端不能触发整行替换，新客户端仍能同步并保留本机裁剪', () async {
      await box.put('chars:a', [{'id': 'hero', 'name': '新简介', 'ts': 10, 'localAvatar': 'private.png'}]);
      final outgoing = Sync.snapshot();
      final wire = (outgoing['chars']['a'] as List).single as Map;
      expect(wire.containsKey('localAvatar'), isFalse);
      // 旧版仅当 ts 较大时覆盖整行并删除旧头像，缺字段同样触发删除。
      expect((wire['ts'] as int?) ?? 0, lessThanOrEqualTo(1));
      await box.putAll({'sync:device': 'second', 'chars:a': [{'id': 'hero', 'name': '旧简介', 'ts': 1, 'localAvatar': 'mine.png'}]});
      await Sync.merge(outgoing);
      final hero = BookCharacters.byId('a', 'hero')!;
      expect((hero.name, hero.ts, hero.localAvatar), ('新简介', 10, 'mine.png'));
    });

    test('人物资料更新保留本机头像，其他设备的路径不进入本机，删除最后一条引用后清理文件', () async {
      final name = await BookCharacters.saveLocalAvatar('id', _png);
      final file = (await BookCharacters.resolveLocalAvatar(name))!;
      Map<String, Object> row(String id, int ts, String path) => {'id': id, 'name': '甲$ts', 'ts': ts, 'localAvatar': path};
      await box.put('chars:a', [row('first', 1, name), row('second', 1, name)]);
      await Sync.merge(_peer({'chars': {'a': [row('first', 2, 'foreign.png'), row('third', 2, 'foreign.png')]}}));
      expect(BookCharacters.byId('a', 'first')!.localAvatar, name);
      expect(BookCharacters.byId('a', 'first')!.name, '甲2');
      expect(BookCharacters.byId('a', 'third')!.localAvatar, isEmpty);
      expect(jsonEncode(Sync.snapshot()['chars']), isNot(contains(name)));
      await Sync.merge(_peer({'tomb': {'ch:a:first': _now}}));
      expect(await file.exists(), isTrue);
      await Sync.merge(_peer({'tomb': {'ch:a:second': _now}}));
      expect(await file.exists(), isFalse);
    });

    test('其他书的统计删除不能清零已记录章节但还没写入时长的新书', () async {
      await ReadingStats.addChapter('a', '1');
      await Sync.merge(_peer({'tomb': {'stats:b': _now}}));
      await ReadingStats.addChapter('a', '1');
      expect(ReadingStats.chapters, 1);
      await ReadingStats.deleteBook('a');
      expect(ReadingStats.chapters, 0);
    });

    test('批量删除统计按来源清空章数、移除当日去重记录，重读能重新累计', () async {
      await ReadingStats.addSeconds('a', 3, cid: 'c');
      await ReadingStats.addChapter('a', 'c');
      await ReadingStats.addSeconds('b', 4, cid: 'c');
      await ReadingStats.addChapter('b', 'c');
      final at = _now;
      final day = ReadingStats.dayKey(DateTime.now());
      final stats = SyncMerge.localStats();
      await box.putAll({
        'sync:stats:first': jsonEncode(stats),
        'sync:stats:second': jsonEncode({...stats, 'book': {'a': 3, 'b': 4, 'c': 5}, 'chapters': 10}),
        'sync:stats:legacy': '{bad',
        'sync:stats:empty': '{"book":{},"chapters":42}',
      });
      await Sync.merge(_peer({'stats': stats, 'tomb': {'stats:a': at, 'stats:b': at}}));
      expect(box.get('sync:stats:legacy'), '{bad');
      expect(jsonDecode(box.get('sync:stats:empty') as String)['chapters'], 0);
      expect(box.get('stats:seen'), isEmpty);
      expect(box.get('stats:chapters'), 0);
      for (final origin in ['first', 'peer']) {
        final s = jsonDecode(box.get('sync:stats:$origin') as String);
        expect(s['chapters'], 0);
        expect(s['book'], isEmpty);
        expect(s['day'], isEmpty);
      }
      expect(ReadingStats.perBook(), {'c': 5});
      expect(ReadingStats.chapters, 10);
      await ReadingStats.addChapter('a', 'c');
      expect(box.get('stats:seen'), ['$day:a:c']);
      expect(ReadingStats.chapters, 11);
      await ReadingStats.deleteBook('a');
      expect(box.get('stats:seen'), isEmpty);
      expect(ReadingStats.chapters, 10);
    });

    test('删除时间之后的同日统计保留去重状态，重放旧删除日志也不会误清', () async {
      final now = DateTime.now();
      final at = now.subtract(const Duration(milliseconds: 1)).millisecondsSinceEpoch;
      await ReadingStats.addSeconds('a', 2, cid: 'c', at: now);
      await ReadingStats.addChapter('a', 'c');
      await box.put('sync:tomb', {'stats:a': at});
      await ReadingStats.recoverPendingPurge();
      await ReadingStats.addChapter('a', 'c');
      expect(ReadingStats.chapters, 1);
      expect(ReadingStats.perBook(), {'a': 2});
    });
  });

  group('备份和偏好', () {
    Future<void> stage(Map<String, dynamic> data, {String? source}) async {
      final zip = p.join(tmp.path, 'restore.zip');
      await Backup.pack(zip, jsonEncode({'backup': 3, 'at': _now, 'box': data}), source ?? tmp.path);
      await box.close();
      await Backup.unpack(zip, support.path);
    }

    test('旧备份包含的安全设置不能关闭本机应用锁或安全屏幕，也不写入新备份', () async {
      const security = {'p.sec.lock': true, 'p.sec.lockAfter': 5, 'p.sec.secure': 1};
      await box.putAll(security);
      for (final key in security.keys) {
        expect(Backup.isLocalKey(key), isTrue);
        expect(Backup.makeData()['box'], isNot(contains(key)));
      }
      await stage({'p.sec.lock': false, 'p.sec.lockAfter': 0, 'p.sec.secure': 0, 'themeMode': 1, 'r.ttsRate': 1.5});
      await Backup.apply(support.path);
      box = await Hive.openBox('session');
      expect(box.get('themeMode'), 1);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(container.read(readerPrefsProvider).ttsRate, 1.5);
      for (final e in security.entries) {
        expect(box.get(e.key), e.value);
      }
      await box.delete('p.sec.secure');
      await Backup.restore(jsonEncode(_peer({'backup': 2, 'extra': {'p.sec.secure': 2}})));
      expect(box.containsKey('p.sec.secure'), isFalse);
    });

    test('每个启动关键字段损坏均在 ready 前失败，数据库和旧附件保持完整', () async {
      final original = File(p.join(support.path, 'avatar', 'same.png'));
      await original.parent.create();
      await original.writeAsBytes(_png);
      await box.put('themeMode', 2);
      for (final invalid in <String, Object>{
        'themeMode': 3, 'palette': 99, 'r.font': '0', 'r.fontSize': 999, 'r.titleStyle': 9, 'r.dual': 1, 'r.ttsVoice': [],
        'history2': [_history('a', 8640000000000001)], 'chars:a': [{'id': 'a', 'name': '甲', 'aliases': 4}],
        'shelfOpts': {'display': 9}, 'p.shelf.tab.a': {'sort': 'x'}, 'p.shelf.hiddenTabs': [false], 'read:a': [2],
        'p.shelf.colsPortrait': -1, 'p.shelf.colsLandscape': 20000,
        'updates:known': {'a': '0'}, 'stats:day': {'2026-01-01': false}, 'node': false, 'font:family': 12,
        'font:path': '..', 'reader_bg:path': 4,
      }.entries) {
        await stage({invalid.key: invalid.value});
        await expectLater(Backup.apply(support.path), throwsA(isA<FormatException>()), reason: invalid.key);
        expect(File(p.join(support.path, 'restore_pending', 'ready')).existsSync(), isFalse);
        await Backup.discardPending(support.path);
        box = await Hive.openBox('session');
        expect(box.get('themeMode'), 2);
        expect(original.readAsBytesSync(), _png);
      }
    });

    test('书签允许缺旧版显示字段，滑动操作、目录选项和书签逐项校验', () async {
      for (final invalid in [
        {'bookmarks': [_mark(9, 9), false]},
        {'bookmarks': [_mark(-1, 9)]},
        {'bookmarks': [{..._mark(1, 9), 'chapter': 0}]},
        {'swipeLeft': 'read'}, {'swipeRight': 9}, {'chl:default': {'reverse': 1}}, {'chl:a': {'unread': 3}}, {'chl:b': {'showIndex': 'false'}},
      ]) {
        await stage(invalid);
        await expectLater(Backup.apply(support.path), throwsFormatException, reason: '$invalid');
        expect(File(p.join(support.path, 'restore_pending', 'ready')).existsSync(), isFalse);
        await Backup.discardPending(support.path);
        box = await Hive.openBox('session');
      }
      await stage({'bookmarks': [_mark(10, 9)], 'swipeLeft': 1, 'chl:default': {'unread': 2}});
      await Backup.apply(support.path);
      box = await Hive.openBox('session');
      expect(Bookmarks.all().single.offset, 10);
      expect(ChapterListOptions.defaults.unread, 2);
    });

    test('本机目录偏好类型不对时使用默认排序', () async {
      await box.put('chl:default', {'reverse': 1, 'showIndex': false, 'cached': '1'});
      expect(ChapterListOptions.defaults.reverse, isFalse);
      expect(ChapterListOptions.defaults.cached, 0);
      await box.putAll({'chl:default': null, 'catReverse': 'false'});
      expect(ChapterListOptions.defaults.reverse, isFalse);
    });

    test('恢复旧版 BMP 和超 8 MiB 照片时在提交前转码，头像时间保持不变', () async {
      final dir = await Directory(p.join(tmp.path, 'avatar')).create();
      for (final (name, bytes) in [('old.bmp', _bmp), ('old.png', _legacyPng())]) {
        final file = await File(p.join(dir.path, name)).writeAsBytes(bytes);
        await stage({'avatar': file.path, 'avatar:ts': 42});
        if (name.endsWith('.bmp')) {
          final obstruction = await File(p.join(support.path, 'font')).writeAsString('占用目录名');
          await expectLater(Backup.apply(support.path), throwsA(isA<FileSystemException>()));
          expect(await File(p.join(support.path, 'restore_pending', 'ready')).exists(), isTrue);
          await obstruction.delete();
        }
        await Backup.apply(support.path);
        box = await Hive.openBox('session');
        final restored = await File(box.get('avatar') as String).readAsBytes();
        expect(box.get('avatar:ts'), 42);
        expect(box.get('avatar'), endsWith('.png'));
        expect(Directory(p.join(support.path, 'avatar')).listSync(), hasLength(1));
        expect(restored.take(8), _png.take(8));
        expect(restored.length, lessThan(SyncMerge.maxAvatarBytes));
        expect(await SyncMerge.validAvatar(restored), isTrue);
      }
    });

    test('备份只携带当前头像，带有有效校验和的截断头像也不能发布 ready', () async {
      final dir = await Directory(p.join(tmp.path, 'avatar')).create();
      final file = await File(p.join(dir.path, 'bad.png')).writeAsBytes(_png.sublist(0, 24));
      await File(p.join(dir.path, 'stale.png')).writeAsBytes(_png);
      await stage({'avatar': file.path});
      final staged = Directory(p.join(support.path, 'restore_pending', 'files', 'avatar'));
      expect(staged.listSync().map((e) => p.basename(e.path)), ['bad.png']);
      await expectLater(Backup.apply(support.path), throwsFormatException);
      expect(File(p.join(support.path, 'restore_pending', 'ready')).existsSync(), isFalse);
    });

    test('读取损坏的本机偏好时回退到默认值，同时保留旧版钳位规则', () async {
      await box.putAll({
        'themeMode': -1, 'r.theme': 100, 'r.lineHeight': false, 'r.ttsPitch': double.nan, 'r.ttsVoice': 42,
        'r.font': -1, 'r.tapZone': 99, 'r.justify': 'false', 'r.headerLeft': '1', 'r.titleTop': 9, 'r.titleBottom': double.infinity,
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(container.read(themeModeProvider), ThemeMode.system);
      expect(container.read(readerPrefsProvider), const ReaderPrefs(titleTop: 3));
    });

    test('Windows 附件路径适配目标目录，清理旧版人物词条中的失效文件名', () async {
      for (final dir in ['avatar', 'font', 'reader_bg', 'char_avatar']) {
        final file = File(p.join(tmp.path, dir, 'a.bin'));
        await file.parent.create();
        await file.writeAsBytes(_png);
      }
      await stage({
        'avatar': r'C:\old\avatar\a.bin', 'font:path': r'C:\old\font\a.bin', 'reader_bg:path': r'C:\old/reader_bg\a.bin',
        'chars:a': [{'id': 'x', 'name': '甲', 'localAvatar': r'C:\old\char_avatar\a.bin'}, {'id': 'y', 'name': '乙', 'localAvatar': 'missing.jpg'}],
      });
      await Backup.apply(support.path);
      box = await Hive.openBox('session');
      for (final dir in ['avatar', 'font', 'reader_bg']) {
        final path = box.get(dir == 'avatar' ? dir : '$dir:path') as String;
        expect(path, p.join(support.path, dir, 'a.bin'));
        expect(await File(path).readAsBytes(), _png);
      }
      expect(BookCharacters.of('a').map((c) => c.localAvatar), ['a.bin', '']);
    });

    test('中断恢复重试会复核附件和安全设置，文件丢失时回滚到原库', () async {
      await box.putAll({'p.sec.lock': true, 'themeMode': 2});
      final old = File(p.join(support.path, 'avatar', 'previous.png'));
      await old.parent.create();
      await old.writeAsBytes(_png);
      final avatar = File(p.join(tmp.path, 'avatar', 'new.png'));
      await avatar.parent.create();
      await avatar.writeAsBytes(_png);
      final obstruction = await File(p.join(support.path, 'font')).writeAsString('占用目录');
      await stage({'themeMode': 1, 'avatar': r'C:\old\new.png'});
      await expectLater(Backup.apply(support.path), throwsA(isA<FileSystemException>()));
      await obstruction.delete();
      final staged = await Hive.openBox('session', path: p.join(tmp.path, 'db', 'ark_restore_staging'));
      await staged.put('p.sec.lock', false); // 旧版本已暂存的备份
      await staged.close();
      final pending = File(p.join(support.path, 'restore_pending', 'files', 'avatar', 'new.png'));
      await pending.delete();
      await expectLater(Backup.apply(support.path), throwsA(isA<FormatException>()));
      expect(old.existsSync(), isTrue);
      box = await Hive.openBox('session');
      expect(box.get('themeMode'), 2);
      await box.close();
      await pending.writeAsBytes(_png);
      await Backup.apply(support.path);
      box = await Hive.openBox('session');
      expect(box.get('themeMode'), 1);
      expect(box.get('p.sec.lock'), isTrue);
      expect(await File(box.get('avatar') as String).readAsBytes(), _png);
    });

    test('并发备份使用独立目录，失败时回收本次目录', () async {
      final paths = await Future.wait([Backup.export(), Backup.export()]);
      expect(paths.map(p.dirname).toSet(), hasLength(2));
      for (final path in paths) {
        expect(p.basename(path), 'ark_novel_backup.zip');
        expect(File(path).lengthSync(), greaterThan(0));
      }
      final before = tmp.listSync().map((e) => e.path).toSet();
      await box.put('invalid', double.nan);
      await expectLater(Backup.export(), throwsA(anything));
      expect(tmp.listSync().map((e) => e.path).toSet(), before);
    });
  });

  group('全书搜索', () {
    final catalogue = [CatVolume(title: '卷', chapters: [CatChapter(title: '章', cid: 'c')])];

    test('加载正文未完成时取消可以立即返回，迟到的读取失败不会污染后续搜索', () async {
      final token = BookSearchCancelToken();
      final loading = Completer<void>(), blocked = Completer<Content?>();
      final search = BookSearchEngine.search(
        aid: 'a', catalogue: catalogue, query: '关键词', cancelToken: token, isCached: (_, _) => true,
        chapterLoader: (_, _) {
          loading.complete();
          return blocked.future;
        },
      );
      await loading.future;
      token.cancel();
      final result = await search.timeout(const Duration(seconds: 2));
      expect(result.cancelled, isTrue);
      expect(result.scannedChapters, 0);
      blocked.completeError(StateError('迟到的读取错误'));
      await Future<void>.delayed(Duration.zero);
    });

    test('工作线程握手期间加载失败时释放端口并传播错误，恢复后仍可检索', () async {
      for (var i = 0; i < 3; i++) {
        await expectLater(BookSearchEngine.search(
          aid: 'a', catalogue: catalogue, query: '甲', isCached: (_, _) => true, chapterLoader: (_, _) async => throw const FormatException('坏章节'),
        ), throwsFormatException);
      }
      final ok = await BookSearchEngine.search(aid: 'a', catalogue: catalogue, query: '甲', currentCid: 'c', currentChapterText: '甲');
      expect(ok.totalHits, 1);
    });

    test('繁简正则重叠后从命中结尾重新查找，派生区间反转时仍运行原式', () async {
      final hant = Hant.parse('书\t書\n', '');
      Future<BookSearchResult> search(String query, String text) => BookSearchEngine.search(
        aid: 'a', catalogue: catalogue, query: query, currentCid: 'c', currentChapterText: text, isRegex: true, hant: hant,
      );
      final overlap = await search('书.', '书書書甲');
      expect(overlap.hits.map((h) => (h.offset, h.matchLength)), [(0, 2), (2, 2)]);
      final range = await search('[书-人]', '书人');
      expect(range.error, isNull);
      expect(range.hits.map((h) => h.offset), [0, 1]);
    });

    test('繁简双正则保留编号和命名反向引用，合并结果按原文顺序去重', () async {
      final hant = Hant.parse('书\t書\n', '');
      const text = '書书 书书 書書 書 甲甲';
      for (final query in [r'(书|甲)\1', r'(?<name>书|甲)\k<name>']) {
        final result = await BookSearchEngine.search(
          aid: 'a', catalogue: catalogue, query: query, currentCid: 'c', currentChapterText: text, isRegex: true, hant: hant,
        );
        expect(result.error, isNull);
        expect(result.hits.map((h) => text.substring(h.offset, h.offset + h.matchLength)), ['书书', '書書', '甲甲']);
        expect(result.totalHits, 3);
      }
    });

    test('正则按码点匹配但导航仍用 UTF-16，摘要两端和长命中截断不拆代理对', () async {
      const text = '甲😀乙𠀀';
      final result = await BookSearchEngine.search(aid: 'a', catalogue: catalogue, query: '.', currentCid: 'c', currentChapterText: text, isRegex: true);
      expect(result.hits.map((h) => (h.offset, h.matchLength)), [(0, 1), (1, 2), (3, 1), (4, 2)]);
      final short = extractSnippet('😀甲𠀀', 2, 1, contextBefore: 1, contextAfter: 1);
      expect(short.snippet.substring(short.highlightStart, short.highlightEnd), '甲');
      final long = extractSnippet('${'字' * 191}😀结尾', 0, 195);
      for (final s in [short, long, extractSnippet('a😀b', 2, 1)]) {
        expect(utf8.decode(utf8.encode(s.snippet)), s.snippet);
        final marked = s.snippet.substring(s.highlightStart, s.highlightEnd);
        expect(utf8.decode(utf8.encode(marked)), marked);
      }
    });
  });

  group('导出', () {
    test('纯插图章节没有缓存图片时报告缺章，保留原 EPUB', () async {
      await ChapterCache.open();
      await ChapterCache.put('book', '1', Content(text: '  ', images: ['https://example.org/missing.png']));
      final novel = NovelPage(
        const Wenku8NovelDetail(
          title: '测试', author: '作者', status: '连载中', imgUrl: '', introduce: '', tags: [],
          lastUpdate: '2026-01-01', heat: null, trending: null, isAnimated: false,
        ),
        [CatVolume(title: '第一卷', chapters: [CatChapter(title: '插图章', cid: '1')])],
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final dest = File(p.join(tmp.path, 'book.epub'))..writeAsStringSync('原件');
      await expectLater(ExportBook.buildToFile(
        aid: 'book', novel: novel, format: ExportFormat.epub, imageStore: container.read(imageStoreProvider), outputPath: dest.path,
      ), throwsA(isA<FormatException>().having((e) => e.message, '缺章', contains('插图章'))));
      expect(dest.readAsStringSync(), '原件');
    });

    test('写入时插图已丢失不生成空章，至少一张有效插图时仍可导出', () async {
      final dest = File(p.join(tmp.path, 'book.epub'))..writeAsStringSync('原件');
      final missing = EpubImageFile(name: 'missing', path: p.join(tmp.path, 'missing.png'));
      Future<void> write(List<EpubImageFile> files) => EpubBuilder.buildToFile(dest.path, title: '书', volumes: [
        EpubVolumeData(title: '卷', chapters: [EpubChapterData(title: '彩页', text: '', imageFiles: files)]),
      ]);
      await expectLater(write([missing]), throwsA(isA<FormatException>().having((e) => e.message, '缺章', contains('彩页'))));
      expect(dest.readAsStringSync(), '原件');
      expect(tmp.listSync().where((e) => e.path.endsWith('.tmp')), isEmpty);
      await write([missing, EpubImageFile(name: 'ok', bytes: _png)]);
      expect(dest.lengthSync(), greaterThan(6));
    });

    test('Windows 设备名、控制字符和带扩展名的长书名按 UTF-8 字节处理', () {
      for (final name in ['CON', 'nul.txt', 'COM1', 'lPt9.epub', 'AUX.', 'prn', 'COM²', 'conout\$']) {
        expect(ExportBook.sanitizeFileName(name), startsWith('_'));
      }
      expect(ExportBook.sanitizeFileName('合法\x01书名'), '合法_书名');
      expect(ExportBook.sanitizeFileName('... ', fallback: 'CON'), '_CON');
      final name = ExportBook.sanitizeFileName('${'书' * 79}😀${'字' * 60}.epub');
      expect(name, endsWith('.epub'));
      expect(utf8.encode(name).length, lessThanOrEqualTo(255));
      expect(utf8.decode(utf8.encode(name)), name);
    });

    for (final format in ExportFormat.values) {
      test('$format 导出中缓存索引存在但内容缺失、损坏，列出章节并保留原件', () async {
        await ChapterCache.open();
        await ChapterCache.put('book', '1', Content(text: '可读', images: []));
        await Hive.box('chapter_index').putAll({'book:2': 10, 'book:3': 10, 'book:5': 10});
        await (await ChapterCache.ensureTextReady()).put('book:3', {'t': 42, 'i': []});
        await (await ChapterCache.ensureTextReady()).put('book:5', {'t': '正文', 'i': [3]});
        final novel = NovelPage(
          const Wenku8NovelDetail(
            title: '测试', author: '作者', status: '连载中', imgUrl: '', introduce: '', tags: [],
            lastUpdate: '2026-01-01', heat: null, trending: null, isAnimated: false,
          ),
          [CatVolume(title: '第一卷', chapters: [for (final i in [1, 2, 3, 4, 5]) CatChapter(title: '第$i章', cid: '$i')])],
        );
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final dest = File(p.join(tmp.path, '原件.${format.name}'))..writeAsStringSync('原件');
        await expectLater(ExportBook.buildToFile(
          aid: 'book', novel: novel, format: format, imageStore: container.read(imageStoreProvider), outputPath: dest.path,
        ), throwsA(isA<FormatException>().having((e) => e.message, '列出缺章', allOf(contains('第2章'), contains('第3章'), contains('第5章'), isNot(contains('第4章'))))));
        expect(dest.readAsStringSync(), '原件');
        expect(tmp.listSync().where((e) => e.path.endsWith('.tmp')), isEmpty);
      });

      test('$format 长中文文件名能原子写入，少于声明章数的流不能替换成品', () async {
        final path = p.join(tmp.path, '${ExportBook.sanitizeFileName('字' * 200)}.${format.name}');
        Future<void> write(ExportVolumeSource volume) => format == ExportFormat.epub
            ? EpubBuilder.buildToFile(path, title: '书', volumes: [volume])
            : TxtBuilder.buildToFile(path, title: '书', volumes: [volume]);
        await write(const EpubVolumeData(title: '正文', chapters: [EpubChapterData(title: '第一章', text: '正文')]));
        final bytes = await File(path).readAsBytes();
        expect(bytes, isNotEmpty);
        await expectLater(write(_ShortVolume()), throwsA(isA<FormatException>().having((e) => e.message, '错误卷名', contains('缺章卷'))));
        expect(await File(path).readAsBytes(), bytes);
        expect(tmp.listSync().where((e) => e.path.endsWith('.tmp')), isEmpty);
      });
    }
  });
}

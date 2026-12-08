import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/backup.dart';
import 'package:ark_novel/next/meta_cache.dart';
import 'package:ark_novel/next/sync.dart';
import 'package:ark_novel/next/webdav_client.dart' show webDavBypassesProxy, webDavProxyFromSessionBox;
import 'package:ark_novel/next/rules.dart';
import 'package:ark_novel/next/stats.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as p;

class _RecordedReq {
  _RecordedReq(this.method, this.uri, this.headers, this.body);

  final String method;
  final Uri uri;
  final Map<String, dynamic> headers;
  final Uint8List body;
}

class _MockAdapter implements HttpClientAdapter {
  _MockAdapter(this.handler);

  final Future<ResponseBody> Function(_RecordedReq req) handler;
  final requests = <_RecordedReq>[];
  var closed = false;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    expect(options.followRedirects, isFalse, reason: options.method);
    final chunks = <int>[];
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        chunks.addAll(chunk);
      }
    }
    final req = _RecordedReq(options.method, options.uri, Map<String, dynamic>.from(options.headers), Uint8List.fromList(chunks));
    requests.add(req);
    return handler(req);
  }

  @override
  void close({bool force = false}) {
    closed = true;
  }
}

ResponseBody _resp(int status, {String body = '', List<int>? bytes, String contentType = 'text/plain; charset=utf-8'}) => ResponseBody.fromBytes(
  bytes ?? utf8.encode(body),
  status,
  headers: {Headers.contentTypeHeader: [contentType]},
);

void main() {
  late Directory tmp;
  late Box box;

  setUpAll(() async {
    tmp = Directory.systemTemp.createTempSync('ark_webdav_client_test');
    Hive.init(tmp.path);
    box = await Hive.openBox('session');
  });

  setUp(() async {
    await box.clear();
    Sync.resetMemoryCache();
    if (Hive.isBoxOpen(MetaCache.boxName)) await Hive.lazyBox(MetaCache.boxName).clear();
  });

  tearDownAll(() async {
    await Hive.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Dio mockDio(_MockAdapter adapter) => Dio(BaseOptions(validateStatus: (s) => s != null && s < 500))..httpClientAdapter = adapter;

  _MockAdapter fixedDav(Map<String, Uint8List> files) => _MockAdapter((req) async {
    if (req.method == 'PROPFIND') {
      final rows = files.keys.where((f) => f.endsWith('.json')).map((f) =>
          '<d:response><d:href>/dav/ArkNovel/$f</d:href><d:propstat><d:prop><d:getetag>fixed</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>');
      return _resp(207, body: '<d:multistatus xmlns:d="DAV:">${rows.join()}</d:multistatus>', contentType: 'application/xml');
    }
    final name = req.uri.pathSegments.last;
    if (req.method == 'PUT') {
      files[name] = req.body;
      return _resp(201);
    }
    final bytes = files[name];
    return bytes == null ? _resp(404) : _resp(200, bytes: bytes);
  });

  WebDavClient clientFor(_MockAdapter adapter, {String url = 'https://dav.example', bool insecure = false}) =>
      WebDavClient(baseUrl: url, folder: 'A', user: 'u', password: 'p', dio: mockDio(adapter), allowInsecureHttp: insecure);

  test('只对 HTTPS、确切的回环主机和显式允许的 HTTP 发送认证请求', () async {
    final adapter = _MockAdapter((_) async => _resp(204));
    for (final host in ['dav.example', 'localhost.example', '127.0.0.1.example', '127.0.0.2', 'localhost@dav.example']) {
      await expectLater(clientFor(adapter, url: 'http://$host').putJson('a', '{}'), throwsA(isA<SyncException>()));
    }
    await expectLater(clientFor(adapter, url: 'ftp://localhost', insecure: true).putJson('a', '{}'), throwsA(isA<SyncException>()));
    expect(adapter.requests, isEmpty);
    for (final host in ['localhost', '127.0.0.1', '[::1]']) {
      await clientFor(adapter, url: 'http://$host').putJson('a', '{}');
    }
    await clientFor(adapter, url: 'http://dav.example', insecure: true).putJson('a', '{}');
    expect(adapter.requests.map((r) => r.headers['Authorization']), everyElement('Basic dTpw'));
  });

  test('同步默认不走文库代理，打开「同步也走网络代理」后才用', () async {
    await box.put('proxy', '127.0.0.1:7890');
    expect(webDavProxyFromSessionBox(), '');
    expect(webDavBypassesProxy(), isTrue);
    await box.put(webDavViaProxyKey, true);
    expect(webDavProxyFromSessionBox(), '127.0.0.1:7890');
    expect(webDavBypassesProxy(), isFalse);
    await box.delete('proxy');
    expect(webDavBypassesProxy(), isFalse);
    await box.delete(webDavViaProxyKey);
  });

  test('局域网 http 地址无需开关即可同步，公网和伪装成局域网的主机名仍要求 HTTPS', () async {
    for (final host in ['192.168.1.5', '10.0.0.2', '172.16.0.1', '172.31.255.255', '169.254.3.4', 'nas.local', 'fd12:3456::1', 'fe80::1']) {
      expect(isLanHost(host), isTrue, reason: host);
    }
    for (final host in ['172.32.0.1', '172.15.0.1', '192.169.1.1', '11.0.0.1', '8.8.8.8', '192.168.1.256', '.local', 'local', 'nas.local.example.com', '192.168.1.5.example', '2001:db8::1', 'dav.example']) {
      expect(isLanHost(host), isFalse, reason: host);
    }
    final adapter = _MockAdapter((_) async => _resp(204));
    await clientFor(adapter, url: 'http://192.168.1.5:5005/dav').putJson('a', '{}');
    await clientFor(adapter, url: 'http://[fd00::2]/dav').putJson('a', '{}');
    await expectLater(clientFor(adapter, url: 'http://203.0.113.9/dav').putJson('a', '{}'), throwsA(isA<SyncException>()));
    expect(adapter.requests.map((r) => r.uri.host), ['192.168.1.5', 'fd00::2']);
  });

  test('HTTPS 返回降级 Location 时停止，即使显式允许 HTTP', () async {
    final adapter = _MockAdapter((_) async => ResponseBody.fromString('', 302, headers: {'location': ['http://localhost/target']}));
    final client = clientFor(adapter, insecure: true);
    await expectLater(client.listJsonFiles(), throwsA(isA<SyncException>()));
    await expectLater(client.putJson('a', '{}'), throwsA(isA<SyncException>()));
    expect(adapter.requests.map((r) => r.uri.scheme), ['https', 'https']);
  });

  test('PROPFIND 必须是合法 DAV 207，多 propstat 只读成功属性', () async {
    var status = 207;
    var body = '<multistatus xmlns="DAV:"/>';
    final client = clientFor(_MockAdapter((_) async => _resp(status, body: body)));
    expect(await client.listJsonFiles(), isEmpty);
    await client.ensureDirectory();
    body = '''<multistatus xmlns="DAV:"><response><href>/peer.json</href>
      <propstat><status>HTTP/1.1 404 Not Found</status><prop><getetag>wrong</getetag><getlastmodified>bad</getlastmodified></prop></propstat>
      <propstat><prop><getetag>&quot;ok&quot;</getetag><getcontentlength>12</getcontentlength></prop><status>HTTP/1.1 200 OK</status></propstat>
      </response></multistatus>''';
    final entry = (await client.listJsonFileEntries()).single;
    expect((entry.etag, entry.contentLength, entry.lastModified), ('"ok"', 12, null));
    for (final invalid in ['', '<html>portal</html>', '<multistatus/>', '<multistatus xmlns="DAV:">', '<multistatus xmlns="DAV:"><response/></multistatus>']) {
      body = invalid;
      await expectLater(client.ensureDirectory(), throwsA(isA<SyncException>()));
      await expectLater(client.listJsonFiles(), throwsA(isA<SyncException>()));
    }
    status = 200;
    body = '<html>portal</html>';
    await expectLater(client.listJsonFiles(), throwsA(isA<SyncException>()));
  });

  test('PUT 拒绝门户与意外状态，GET、MKCOL、DELETE 各按方法检查状态', () async {
    var status = 200;
    var body = '';
    var mime = 'text/plain';
    final client = clientFor(_MockAdapter((r) async => r.method == 'PROPFIND' ? _resp(404) : _resp(status, body: body, contentType: mime)));
    for (final code in [200, 201, 204]) {
      status = code;
      await client.putJson('a', '{}');
    }
    for (final invalid in [(200, 'text/html; charset=UTF-8', ''), (200, 'text/plain', '  <HTML>'), (200, 'text/plain', '<!doctype html>'), (202, 'text/plain', '')]) {
      (status, mime, body) = invalid;
      await expectLater(client.putJson('a', '{}'), throwsA(isA<SyncException>()));
      await expectLater(client.putBytes('a', Uint8List(0)), throwsA(isA<SyncException>()));
    }
    status = 204;
    await expectLater(client.getText('a', what: '读取'), throwsA(isA<SyncException>()));
    await expectLater(client.getBytes('a'), throwsA(isA<SyncException>()));
    await expectLater(client.ensureDirectory(), throwsA(isA<SyncException>()));
    for (final code in [200, 204, 404]) {
      status = code;
      await client.delete('a');
    }
    status = 405;
    await expectLater(client.ensureDirectory(), throwsA(isA<SyncException>()));
    var createdByPeer = false;
    final race = clientFor(_MockAdapter((r) async {
      if (r.method == 'MKCOL') {
        createdByPeer = true;
        return _resp(405);
      }
      return createdByPeer ? _resp(207, body: '<multistatus xmlns="DAV:"/>') : _resp(404);
    }));
    await race.ensureDirectory();
    await expectLater(client.delete('a'), throwsA(isA<SyncException>()));
  });

  test('升级会重读旧 ETag，传播备注删除；无变更的下次同步复用缓存', () async {
    await MetaCache.open();
    await box.put('sync:device', 'local');
    final remote = {
      'v': 3, 'device': 'peer', 'at': DateTime.now().millisecondsSinceEpoch,
      'noteMeta': {'book': {'r': {'counter': 12, 'writer': 'peer', 'deleted': true}}},
    };
    final files = {'peer.json': Uint8List.fromList(utf8.encode(jsonEncode(remote)))};
    final adapter = fixedDav(files);
    final dio = mockDio(adapter);
    await Sync.pullOnly(dio: dio);
    final meta = (await MetaCache.getMetaOnlyMap('sync_meta:etags'))!;
    // 重建升级前的磁盘状态：旧客户端记住了同一 ETag，但没有处理备注删除。
    final oldScope = (jsonDecode(meta['scope'] as String) as List)..[0] = 2;
    await MetaCache.putMetaOnlyMap('sync_meta:etags', {...meta, 'scope': jsonEncode(oldScope)});
    await box.delete('noteMeta:book');
    await box.put('notes:book', {'r': '旧客户端的正文'});
    Sync.resetMemoryCache();
    expect(await Sync.run(dio: dio), 1);
    final sent = jsonDecode(utf8.decode(files['local.json']!));
    expect(RuleNotes.get('book', 'r'), '');
    expect(sent['noteMeta'], remote['noteMeta']);
    final encodes = Sync.snapshotEncodeCount;
    adapter.requests.clear();
    await Sync.run(dio: dio, skipUnchangedUpload: true);
    expect(Sync.snapshotEncodeCount, encodes);
    expect(adapter.requests.where((r) => r.method == 'GET' || r.method == 'PUT'), isEmpty);
    await RuleNotes.set('book', 'r', '重新添加');
    await Sync.run(dio: dio, skipUnchangedUpload: true);
    final edited = jsonDecode(utf8.decode(files['local.json']!));
    expect(edited['notes']['book']['r'], '重新添加');
    expect(edited['noteMeta']['book']['r']['counter'], greaterThan(12));
  });

  test('恢复旧备份会重新下载同 ETag 的进度；打开阅读偏好同步也会重放未变快照', () async {
    await MetaCache.open();
    await box.put('sync:device', 'dLocal');
    final support = Directory(p.join(tmp.path, 'restore'))..createSync();
    final zip = p.join(tmp.path, 'restore.zip');
    await Backup.pack(zip, Backup.make(), support.path);
    final adapter = fixedDav({
      'dOther.json': utf8.encode(jsonEncode({
        'v': 3, 'at': DateTime.now().millisecondsSinceEpoch, 'device': 'dOther',
        'progress': {'2': ['c2', 20, 123]},
        'readerPrefs': {'ts': 42, 'r': {'r.fontSize': 24.0}},
      })),
    });
    final dio = mockDio(adapter);
    expect(await Sync.pullOnly(dio: dio), 1);
    expect(box.get('r.fontSize'), isNull);
    expect(await Sync.pullOnly(dio: dio), 0);
    await box.close();
    await Backup.unpack(zip, support.path);
    await Backup.apply(support.path);
    box = await Hive.openBox('session');
    Sync.resetMemoryCache();
    expect(box.get('progress:2'), isNull);
    expect(await Sync.pullOnly(dio: dio), 1);
    expect(box.get('progress:2'), ['c2', 20, 123]);
    await box.put('p.${P.syncReaderPrefs}', true);
    expect(await Sync.pullOnly(dio: dio), 1);
    expect(box.get('r.fontSize'), 24.0);
    expect(await Sync.pullOnly(dio: dio), 0);
  });

  test('头像暂时下载失败仍合并进度，下次同 ETag 继续拉取头像', () async {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final files = {
      'dOther.json': utf8.encode(jsonEncode({
        'v': 3, 'at': ts, 'device': 'dOther', 'avatar': {'ts': ts, 'file': 'dOther.avatar', 'ext': '.png'},
        'progress': {'2': ['c2', 20, 123]},
      })),
    };
    final dio = mockDio(fixedDav(files));
    expect(await Sync.pullOnly(dio: dio), 1);
    expect(box.get('progress:2'), ['c2', 20, 123]);
    expect(box.get('avatar:ts'), isNull);
    files['dOther.avatar'] = Uint8List.fromList([1, 2, 3]);
    expect(await Sync.pullOnly(dio: dio), 1);
    expect(box.get('avatar:ts'), ts);
    expect(await Sync.pullOnly(dio: dio), 0);
  });

  test('无变化的快照到期前重新 PUT，成功后继续复用缓存', () async {
    await MetaCache.open();
    await box.put('sync:device', 'dLocal');
    final adapter = fixedDav({});
    final dio = mockDio(adapter);
    await Sync.run(dio: dio);
    final meta = (await MetaCache.getMetaOnlyMap('sync_meta:etags'))!;
    await MetaCache.putMetaOnlyMap('sync_meta:etags', {...meta, 'uploadedAt': DateTime.now().subtract(const Duration(days: 89)).millisecondsSinceEpoch});
    Sync.resetMemoryCache();
    adapter.requests.clear();
    await Sync.run(dio: dio, skipUnchangedUpload: true);
    expect(adapter.requests.where((req) => req.method == 'PUT'), hasLength(1));
    adapter.requests.clear();
    await Sync.run(dio: dio, skipUnchangedUpload: true);
    expect(adapter.requests.where((req) => req.method == 'PUT'), isEmpty);
  });

  test('拉取后导入旧统计，再次命中同一 ETag 时保留最新统计', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final fresh = {'v': 3, 'device': 'peer', 'at': now, 'stats': {'chapters': 8}};
    final adapter = fixedDav({'peer.json': utf8.encode(jsonEncode(fresh))});
    final dio = mockDio(adapter);
    await Sync.pullOnly(dio: dio);
    await Sync.importDecodedBackup({...fresh, 'at': now - 1000, 'stats': {'chapters': 1}});
    adapter.requests.clear();
    await Sync.pullOnly(dio: dio);
    expect(adapter.requests.where((r) => r.method == 'GET'), isEmpty);
    expect(ReadingStats.chapters, 8);
  });

  test('仅报告大小的设备快照等长更新仍会重新拉取', () async {
    var offset = 12;
    final now = DateTime.now().millisecondsSinceEpoch;
    final adapter = _MockAdapter((req) async {
      if (req.method == 'PROPFIND') {
        return _resp(207, body: '<multistatus xmlns="DAV:"><response><href>/peer.json</href><propstat>'
            '<prop><getcontentlength>100</getcontentlength></prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>');
      }
      return _resp(200, body: jsonEncode({'v': 3, 'at': now, 'device': 'peer', 'progress': {'a': ['c', offset, now + offset]}}));
    });
    await Sync.pullOnly(dio: mockDio(adapter));
    offset = 34;
    await Sync.pullOnly(dio: mockDio(adapter));
    expect((box.get('progress:a') as List)[1], 34);
    expect(adapter.requests.where((r) => r.method == 'GET'), hasLength(2));
  });

  test('自动同步无变化跳过编码，PUT 中途修改和更改设置会生成新快照', () async {
    await box.put('sync:device', 'dLocal');
    final files = <String, Uint8List>{};
    final dav = fixedDav(files);
    var changed = false;
    final adapter = _MockAdapter((req) async {
      if (!changed && req.method == 'PUT') {
        changed = true;
        await box.put('progress:a', ['c', 23, 50]);
      }
      return dav.handler(req);
    });
    final dio = mockDio(adapter);
    await Sync.run(dio: dio);
    await Sync.run(dio: dio, skipUnchangedUpload: true);
    expect(jsonDecode(utf8.decode(files['dLocal.json']!))['progress']['a'], ['c', 23, 50]);
    final encodes = Sync.snapshotEncodeCount;
    await box.put('userHtml', 'updated'); // 与快照无关的本机状态变化
    await Sync.run(dio: dio, skipUnchangedUpload: true);
    expect(Sync.snapshotEncodeCount, encodes);
    await box.put('p.${P.syncReaderPrefs}', true);
    await Sync.run(dio: dio, skipUnchangedUpload: true);
    expect(Sync.snapshotEncodeCount, greaterThan(encodes));
  });

  test('WebDavClient.ensureDirectory 404 时逐级 MKCOL 创建嵌套目录，且不关闭外部注入 Dio', () async {
    final created = <String>{};
    final adapter = _MockAdapter((req) async {
      final path = req.uri.path;
      if (req.method == 'PROPFIND') {
        return created.contains(path) ? _resp(207, body: '<multistatus xmlns="DAV:"/>') : _resp(404);
      }
      if (req.method == 'MKCOL') {
        created.add(path);
        return _resp(201);
      }
      return _resp(405);
    });
    final dio = mockDio(adapter);
    final client = WebDavClient(baseUrl: 'https://dav.example.com/dav', folder: 'ArkNovel/Sub', user: 'u', password: 'p', dio: dio);
    await client.ensureDirectory();
    client.close();

    expect(created, {'/dav/ArkNovel/', '/dav/ArkNovel/Sub/'});
    expect(adapter.closed, isFalse); // 外部注入 Dio 不被 client.close 关闭
  });

  test('WebDavClient HTTP 错误抛出结构化 SyncException 并携带 statusCode', () async {
    for (final (code, snippet) in const [
      (401, '用户名或应用密码不对'),
      (403, 'HTTP 403'),
      (404, 'HTTP 404'),
      (409, 'HTTP 409'),
    ]) {
      final adapter = _MockAdapter((_) async => _resp(code));
      final client = WebDavClient(baseUrl: 'https://dav.example.com/dav/', folder: 'ArkNovel', user: 'u', password: 'p', dio: mockDio(adapter));
      await expectLater(
        () => client.listJsonFiles(),
        throwsA(isA<SyncException>().having((e) => e.statusCode, 'statusCode', code).having((e) => e.message, 'message', contains(snippet))),
      );
    }
  });

  test('Sync.run 注入 mock Dio：单次复用同一 Dio 完成目录校验、合并有效快照、跳过损坏与过期快照并上传本机', () async {
    await box.putAll({
      'sync:url': 'https://dav.example.com/dav/',
      'sync:user': 'alice',
      'sync:folder': 'ArkNovel',
      'sync:device': 'dLocal',
      'progress:1': ['c1', 10, 1000],
    });
    final now = DateTime.now().millisecondsSinceEpoch;
    final staleAt = now - const Duration(days: 120).inMilliseconds;
    final files = <String, Uint8List>{
      'dOther.json': Uint8List.fromList(utf8.encode(jsonEncode({
        'v': 3,
        'device': 'dOther',
        'at': now,
        'progress': {'1': ['c2', 55, 2000], '2': ['c9', 3, 1500]},
        'history': [],
        'bookmarks': [],
        'read': {},
        'readchars': {},
        'rating': {},
        'rules': [],
        'notes': {},
        'stats': {'day': {}, 'book': {}, 'chapters': 0, 'meta': {}, 'days': {}},
      }))),
      'dStale.json': Uint8List.fromList(utf8.encode(jsonEncode({'v': 3, 'device': 'dStale', 'at': staleAt}))),
      'dBroken.json': Uint8List.fromList(utf8.encode('{not-valid-json')),
    };

    final adapter = _MockAdapter((req) async {
      final name = Uri.decodeComponent(req.uri.pathSegments.where((s) => s.isNotEmpty).last);
      if (req.method == 'PROPFIND') {
        if (req.headers['Depth'] == '0') return _resp(207, body: '<multistatus xmlns="DAV:"/>');
        final xml = [
          '<d:multistatus xmlns:d="DAV:">',
          for (final f in files.keys) '<d:response><d:href>/dav/ArkNovel/$f</d:href></d:response>',
          '</d:multistatus>',
        ].join();
        return _resp(207, body: xml, contentType: 'application/xml');
      }
      if (req.method == 'GET') {
        final data = files[name];
        return data == null ? _resp(404) : _resp(200, bytes: data);
      }
      if (req.method == 'PUT') {
        files[name] = req.body;
        return _resp(201);
      }
      return _resp(405);
    });
    final dio = mockDio(adapter);

    // 有一个损坏文件 dBroken.json：合并完 dOther.json 并上传 dLocal.json 后抛 SyncException 提示跳过的损坏文件
    await expectLater(
      () => Sync.run(dio: dio),
      throwsA(isA<SyncException>().having((e) => e.message, 'message', allOf(contains('已合并 1 台设备'), contains('dBroken.json')))),
    );
    expect(adapter.closed, isFalse);
    // 直接 PROPFIND Depth: 1 省去 Depth: 0 的 1 次 RTT
    expect(adapter.requests.where((r) => r.method == 'PROPFIND' && r.headers['Depth'] == '0').length, 0);
    expect(adapter.requests.where((r) => r.method == 'PROPFIND' && r.headers['Depth'] == '1').length, 1);
    expect(Sync.lastSkipped, ['dStale.json']);
    expect(box.get('progress:1'), ['c2', 55, 2000]);
    expect(box.get('progress:2'), ['c9', 3, 1500]);
    expect(files.containsKey('dLocal.json'), isTrue);
    final uploaded = jsonDecode(utf8.decode(files['dLocal.json']!)) as Map<String, dynamic>;
    expect((uploaded['progress'] as Map)['2'], ['c9', 3, 1500]);
  });

  test('Sync.run 注入 mock Dio 支持推送本机头像与拉取远端更新头像', () async {
    final avatarFile = File(p.join(tmp.path, 'local_avatar.png'))..writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]);
    final now = DateTime.now().millisecondsSinceEpoch;
    await box.putAll({
      'sync:url': 'https://dav.example.com/dav/',
      'sync:user': 'alice',
      'sync:folder': 'ArkNovel',
      'sync:device': 'dLocal',
      'avatar': avatarFile.path,
      'avatar:ts': now - 5000,
    });
    final remoteAvatarBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 9, 8, 7, 6]);
    final files = <String, Uint8List>{
      'dRemote.json': Uint8List.fromList(utf8.encode(jsonEncode({
        'v': 3,
        'device': 'dRemote',
        'at': now,
        'avatar': {'ts': now, 'ext': '.png', 'file': 'dRemote.avatar'},
        'progress': {},
        'history': [],
        'bookmarks': [],
        'read': {},
        'readchars': {},
        'rating': {},
        'rules': [],
        'notes': {},
        'stats': {'day': {}, 'book': {}, 'chapters': 0, 'meta': {}, 'days': {}},
      }))),
      'dRemote.avatar': remoteAvatarBytes,
    };

    final adapter = _MockAdapter((req) async {
      final name = Uri.decodeComponent(req.uri.pathSegments.where((s) => s.isNotEmpty).last);
      if (req.method == 'PROPFIND') {
        if (req.headers['Depth'] == '0') return _resp(207, body: '<multistatus xmlns="DAV:"/>');
        final xml = '<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/ArkNovel/dRemote.json</d:href></d:response></d:multistatus>';
        return _resp(207, body: xml, contentType: 'application/xml');
      }
      if (req.method == 'GET') {
        final data = files[name];
        return data == null ? _resp(404) : _resp(200, bytes: data);
      }
      if (req.method == 'PUT') {
        files[name] = req.body;
        return _resp(201);
      }
      return _resp(405);
    });

    final merged = await Sync.run(dio: mockDio(adapter));
    expect(merged, 1);
    expect(box.get('avatar:ts'), now);
    expect(box.get('sync:avatarFile'), 'dRemote.avatar');
    final savedAvatarPath = box.get('avatar') as String;
    expect(File(savedAvatarPath).readAsBytesSync(), remoteAvatarBytes);
    // 已拉取对方最新头像并记为 sync:avatarUp == now，不重复上传本机旧头像
    expect(files.containsKey('dLocal.avatar'), isFalse);
  });

  test('WebDavClient 解析 ETag/LastModified/ContentLength、复用外部 adapter 不关闭，且 Sync 按 ETag 跳过未变化文件与冗余 PUT', () async {
    await box.putAll({
      'sync:url': 'https://dav.example.com/dav/',
      'sync:user': 'alice',
      'sync:folder': 'ArkNovel',
      'sync:device': 'dLocal',
      'progress:1': ['c1', 10, 1000],
    });
    final now = DateTime.now().millisecondsSinceEpoch;
    var etag = '"v1"';
    final files = <String, Uint8List>{
      'dOther.json': Uint8List.fromList(utf8.encode(jsonEncode({
        'v': 3,
        'device': 'dOther',
        'at': now,
        'progress': {'2': ['c2', 20, 2000]},
        'history': [],
        'bookmarks': [],
        'read': {},
        'readchars': {},
        'rating': {},
        'rules': [],
        'notes': {},
        'stats': {'day': {}, 'book': {}, 'chapters': 0, 'meta': {}, 'days': {}},
      }))),
    };

    final adapter = _MockAdapter((req) async {
      final name = Uri.decodeComponent(req.uri.pathSegments.where((s) => s.isNotEmpty).last);
      if (req.method == 'PROPFIND') {
        final xml = [
          '<d:multistatus xmlns:d="DAV:">',
          for (final entry in files.entries)
            '<d:response><d:href>/dav/ArkNovel/${entry.key}</d:href><d:propstat><d:prop>'
                '<d:getetag>${entry.key == 'dOther.json' ? etag : '"own"'}</d:getetag>'
                '<d:getlastmodified>Thu, 26 Nov 2026 00:00:00 GMT</d:getlastmodified>'
                '<d:getcontentlength>${entry.value.length}</d:getcontentlength>'
                '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
          '</d:multistatus>',
        ].join();
        return _resp(207, body: xml, contentType: 'application/xml');
      }
      if (req.method == 'GET') {
        final data = files[name];
        return data == null ? _resp(404) : _resp(200, bytes: data);
      }
      if (req.method == 'PUT') {
        files[name] = req.body;
        return _resp(201);
      }
      return _resp(405);
    });

    // 通过 adapter 参数注入（非 dio）：WebDavClient.close 不得关闭外部共享适配器
    expect(await Sync.run(adapter: adapter), 1);
    expect(adapter.closed, isFalse);
    expect(box.get('progress:2'), ['c2', 20, 2000]);
    expect(adapter.requests.where((r) => r.method == 'GET' && r.uri.path.endsWith('dOther.json')).length, 1);
    expect(adapter.requests.where((r) => r.method == 'PUT').length, 1);

    // ETag 未变 + 本机内容未变 + skipUnchangedUpload: true（自动同步模式）：跳过 dOther.json 的 GET 和本机的冗余 PUT
    adapter.requests.clear();
    expect(await Sync.run(adapter: adapter, skipUnchangedUpload: true), 0);
    expect(adapter.requests.where((r) => r.method == 'GET').length, 0);
    expect(adapter.requests.where((r) => r.method == 'PUT').length, 0);

    // 远端 ETag 变化后立即重新 GET 并合并
    etag = '"v2"';
    files['dOther.json'] = Uint8List.fromList(utf8.encode(jsonEncode({
      'v': 3,
      'device': 'dOther',
      'at': now + 1000,
      'progress': {'3': ['c3', 30, 3000]},
      'history': [],
      'bookmarks': [],
      'read': {},
      'readchars': {},
      'rating': {},
      'rules': [],
      'notes': {},
      'stats': {'day': {}, 'book': {}, 'chapters': 0, 'meta': {}, 'days': {}},
    })));
    adapter.requests.clear();
    expect(await Sync.run(adapter: adapter, skipUnchangedUpload: true), 1);
    expect(adapter.requests.where((r) => r.method == 'GET' && r.uri.path.endsWith('dOther.json')).length, 1);
    expect(box.get('progress:3'), ['c3', 30, 3000]);
    // 合并后本机快照内容发生变化，应正常 PUT
    expect(adapter.requests.where((r) => r.method == 'PUT').length, 1);

    // 本机 ETag 缓存绝不污染 session 或 Sync.snapshot()
    expect(box.keys.whereType<String>().any((k) => k.contains('etag')), isFalse);
    expect(Sync.snapshot().containsKey('etags'), isFalse);
  });
}

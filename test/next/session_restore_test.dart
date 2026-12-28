import 'dart:async';
import 'dart:io';

import 'package:ark_novel/data/wenku8/wenku8_client.dart';
import 'package:ark_novel/data/wenku8/wenku8_parser.dart';
import 'package:ark_novel/models/common/charset_type.dart';
import 'package:ark_novel/models/user_info.dart';
import 'package:ark_novel/data/wenku8/wenku8_exceptions.dart';
import 'package:ark_novel/models/common/wenku8_node.dart';
import 'package:ark_novel/next/app.dart';
import 'package:ark_novel/next/backup.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/env.dart';
import 'package:ark_novel/next/data.dart';
import 'package:enough_convert/enough_convert.dart';
import 'package:ark_novel/next/fonts.dart';
import 'package:ark_novel/next/net_io.dart';
import 'package:ark_novel/next/session.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

class _Blocked implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async => ResponseBody.fromBytes(const [], 403);

  @override
  void close({bool force = false}) {}
}

class _PendingPruneStore extends Fake implements SessionStore {
  final started = Completer<void>();
  final pending = Completer<int>();

  @override
  Future<int> pruneExpiredCfCookies({Duration maxAge = SessionStore.cfClearanceMaxAge, int? nowMs, bool Function()? active, Iterable<String>? hosts}) {
    if (!started.isCompleted) started.complete();
    return pending.future;
  }

  @override
  String? cookie = 'jieqiUserInfo=old';
  @override
  UserInfo? cachedUser;
  @override
  Wenku8Node get node => Wenku8Node.wwwWenku8Net;
  @override
  Future<void> setCookie(String? value) async => cookie = value;
  @override
  Future<void> setCachedUser(UserInfo? value) async => cachedUser = value;
  @override
  String? cfCookie(String host) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmpDir = Directory.systemTemp.createTempSync('ark_session');
  final tmp = tmpDir.path;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp);

  setUp(() async {
    if (Hive.isBoxOpen('session')) await Hive.box('session').clear();
  });

  tearDownAll(() async {
    await Hive.close();
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  });

  const loginPage = '<form action="login.php"><input name="username"><input name="password" type="password"></form>';
  final userPage = File('test/data/wenku8/fixtures/user_info.html').readAsStringSync();

  /// 直连都被 Cloudflare 拦，走网页兜底：[swapCookies] 表示兜底时收下 WebView 的 cookie（和 session.dart 的 onSession 一样）
  Future<(ProviderContainer, SessionStore)> start(String page, {required bool swapCookies, String? cachedUser}) async {
    final store = await SessionStore.open();
    await store.setCookie('jieqiUserInfo=x');
    await store.setUserHtml(cachedUser);
    late ProviderContainer c;
    final client = Wenku8Client(
      baseUrl: () => 'https://www.wenku8.net',
      charset: () => CharsetType.gbk,
      headers: const {},
      dio: Dio()..httpClientAdapter = _Blocked(),
      challengeFallback: (url, {referer}) async {
        if (swapCookies) await c.read(sessionProvider.notifier).acceptWebCookies('cf_clearance=1', login: false);
        return page;
      },
    );
    c = ProviderContainer(overrides: [sessionStoreProvider.overrideWithValue(store), wenku8ClientProvider.overrideWithValue(client)]);
    addTearDown(c.dispose);
    c.listen(sessionProvider, (_, _) {});
    return (c, store);
  }

  Future<void> settle(ProviderContainer c, bool Function(SessionState) done) async {
    for (var i = 0; i < 100 && !done(c.read(sessionProvider)); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  for (final action in ['异常', '超时', '进入本地书架', '切换账号']) {
    test('本地 Cookie 恢复期间$action：释放等待者且丢弃迟到结果', () async {
      final store = _PendingPruneStore();
      if (action == '异常') store.cachedUser = Wenku8Parser.userInfo(userPage);
      final requests = <Uri>[];
      final client = Wenku8Client(
        baseUrl: () => store.node.node, charset: () => CharsetType.gbk, headers: const {},
        dio: Dio()..httpClientAdapter = _FnAdapter((o) {
          requests.add(o.uri);
          return ResponseBody.fromBytes(const GbkCodec(allowInvalid: true).encode(userPage), 200);
        }),
      );
      final c = ProviderContainer(overrides: [
        sessionStoreProvider.overrideWithValue(store), wenku8ClientProvider.overrideWithValue(client),
        sharedHttpAdapterProvider.overrideWithValue(client.dio.httpClientAdapter),
      ]);
      addTearDown(c.dispose);
      late void Function() expire;
      final auth = runZoned(() => c.read(sessionProvider.notifier), zoneSpecification: ZoneSpecification(createTimer: (self, parent, zone, duration, callback) {
        if (duration == const Duration(seconds: 15)) expire = zone.bindCallback(callback);
        return parent.createTimer(zone, duration, callback);
      }));
      await store.started.future;
      if (action != '异常') expect(c.read(sessionProvider), isA<SessionChecking>());
      if (action == '切换账号') {
        await auth.loginWithCookie('jieqiUserInfo=new');
        store.pending.completeError(StateError('旧恢复失败'));
        await Future<void>.delayed(Duration.zero);
        final user = (c.read(sessionProvider) as SessionLoggedIn).user;
        expect((await auth.shelfSession(user.uid)).isCancelled, false);
        expect(store.cookie, 'jieqiUserInfo=new');
        expect(requests.map((r) => r.path), ['/userdetail.php']);
        return;
      }
      final write = expectLater(c.read(apiProvider).addToBookshelf('9'), throwsA(isA<Wenku8UnexpectedPageException>()));
      if (action == '异常') {
        store.pending.completeError(StateError('本地读取失败'));
      } else if (action == '超时') {
        expire();
      } else {
        auth.enterLocalShelf();
      }
      await auth.ready.timeout(const Duration(seconds: 2));
      await write;
      if (action == '异常') {
        expect(c.read(sessionProvider), isA<SessionLoggedIn>().having((s) => s.offline, 'offline', true));
      } else {
        expect(c.read(sessionProvider), isA<SessionLoggedOut>());
        store.pending.complete(0);
        await Future<void>.delayed(Duration.zero);
        expect(c.read(sessionProvider), isA<SessionLoggedOut>());
      }
      expect(store.cookie, 'jieqiUserInfo=old');
      expect(requests, isEmpty);
    });
  }

  test('跨镜像登录按实际来源保存验证字段，退出等待 WebView 清理完成', () async {
    const net = 'https://www.wenku8.net', cc = 'https://www.wenku8.cc';
    final store = await SessionStore.open();
    await ChapterCache.open();
    await store.setNode(Wenku8Node.wwwWenku8Net);
    await store.setCookie(null);
    await store.setCfCookie(net, null);
    final client = Wenku8Client(baseUrl: () => net, charset: () => CharsetType.gbk, headers: const {},
      dio: Dio()..httpClientAdapter = _FnAdapter((_) => ResponseBody.fromBytes(const GbkCodec(allowInvalid: true).encode(userPage), 200)));
    final started = Completer<void>(), cleaned = Completer<void>();
    final c = ProviderContainer(overrides: [
      sessionStoreProvider.overrideWithValue(store), wenku8ClientProvider.overrideWithValue(client),
      clearWebLoginCookiesProvider.overrideWithValue(() async { started.complete(); await cleaned.future; }),
    ]);
    addTearDown(c.dispose);
    final auth = c.read(sessionProvider.notifier);
    await auth.ready;
    await auth.loginWithCookie('jieqiUserInfo=new;cf_clearance=mirror', origin: cc);
    expect(store.cfCookie(cc), 'cf_clearance=mirror');
    expect(store.cfCookie(net), isNull);
    final logout = auth.logout();
    await started.future.timeout(const Duration(seconds: 3));
    cleaned.complete();
    await logout;
    expect(store.cookie, isNull);
    expect(await client.exportCookies(cc), {'cf_clearance': 'mirror'});
    expect(await client.exportCookies(net), isEmpty);
    expect(c.read(sessionProvider), isA<SessionLoggedOut>());
  });

  test('确认登录途中走网页兜底：拿到用户页后不能停在检查中', () async {
    final (c, _) = await start(userPage, swapCookies: true);
    expect(c.read(sessionProvider), isA<SessionChecking>());
    await settle(c, (s) => s is! SessionChecking);
    expect(c.read(sessionProvider), isA<SessionLoggedIn>());
  });

  test('确认途中换过 cookie 后收到登录页：不可信，保留登录并按离线处理', () async {
    final (c, store) = await start(loginPage, swapCookies: true, cachedUser: userPage);
    await settle(c, (s) => s is SessionLoggedIn && s.offline);
    final s = c.read(sessionProvider);
    expect(s, isA<SessionLoggedIn>());
    expect((s as SessionLoggedIn).offline, true);
    expect(store.cookie, isNotNull);
  });

  test('cookie 没换过时收到登录页：登录确实过期，清除', () async {
    final (c, store) = await start(loginPage, swapCookies: false, cachedUser: userPage);
    await settle(c, (s) => s is SessionLoggedOut);
    expect(c.read(sessionProvider), isA<SessionLoggedOut>());
    expect(store.cookie, isNull);
  });

  test('共享节流队列里的旧账号书架写请求在换登录 cookie 前取消', () async {
    final store = await SessionStore.open();
    await store.setCookie('jieqiUserInfo=a');
    final started = Completer<void>(), resume = Completer<void>();
    final writes = <String>[];
    var userHtml = userPage;
    final client = Wenku8Client(
      baseUrl: () => 'https://www.wenku8.net', charset: () => CharsetType.gbk, headers: const {},
      dio: Dio()..httpClientAdapter = _FnAdapter((o) async {
        if (o.uri.path == '/slow') {
          started.complete();
          await resume.future;
        }
        if (o.uri.path.contains('addbookcase.php')) writes.add(o.uri.path);
        return ResponseBody.fromBytes(const GbkCodec(allowInvalid: true).encode(userHtml), 200);
      }),
    );
    final c = ProviderContainer(overrides: [
      sessionStoreProvider.overrideWithValue(store),
      wenku8ClientProvider.overrideWithValue(client),
      sharedHttpAdapterProvider.overrideWithValue(client.dio.httpClientAdapter),
    ]);
    addTearDown(c.dispose);
    final auth = c.read(sessionProvider.notifier);
    final uid = Wenku8Parser.userInfo(userPage).uid;
    await auth.shelfSession(uid);
    final api = c.read(apiProvider);
    final blocking = client.getPage('https://www.wenku8.net/slow');
    await started.future;
    final write = expectLater(api.addToBookshelf('77'), throwsA(isA<DioException>().having((e) => e.type, 'type', DioExceptionType.cancel)));
    await Future<void>.delayed(Duration.zero);
    userHtml = userPage.replaceFirst('>$uid<', '>789<');
    final switching = auth.loginWithCookie('jieqiUserInfo=b');
    await write;
    resume.complete();
    await Future.wait([blocking, switching]);
    expect((c.read(sessionProvider) as SessionLoggedIn).user.uid, '789');
    expect(writes, isEmpty);
  });

  test('无感重连（silent: true）：保持离线状态不切到 SessionChecking 闪回启动页', () async {
    final (c, _) = await start(loginPage, swapCookies: true, cachedUser: userPage);
    await settle(c, (s) => s is SessionLoggedIn && s.offline);
    final seen = <SessionState>[];
    c.listen(sessionProvider, (_, next) => seen.add(next));
    final err = await c.read(sessionProvider.notifier).restore(silent: true);
    expect(err, isNotNull);
    expect(seen.any((s) => s is SessionChecking), isFalse);
    expect(c.read(sessionProvider), isA<SessionLoggedIn>());
    expect((c.read(sessionProvider) as SessionLoggedIn).offline, isTrue);
  });

  test('校验登录不带 charset=gbk，且 nginx 403 返回具体 HTTP 错误原因', () async {
    final store = await SessionStore.open();
    await store.setCookie('jieqiUserInfo=x');
    await store.setUserHtml(userPage);
    final requested = <Uri>[];
    final client = Wenku8Client(
      baseUrl: () => 'https://www.wenku8.cc',
      charset: () => CharsetType.gbk,
      headers: const {},
      dio: Dio()
        ..httpClientAdapter = _FnAdapter((o) {
          requested.add(o.uri);
          return ResponseBody.fromBytes(const [], 403, headers: {'server': ['nginx']});
        }),
    );
    final c = ProviderContainer(overrides: [sessionStoreProvider.overrideWithValue(store), wenku8ClientProvider.overrideWithValue(client)]);
    addTearDown(c.dispose);
    c.listen(sessionProvider, (_, _) {});
    await settle(c, (s) => s is SessionLoggedIn && s.offline);
    expect(requested.first.query, isEmpty);
    final err = await c.read(sessionProvider.notifier).restore(silent: true);
    expect(err, '网站拒绝了当前请求（HTTP 403）');
  });

  test('acceptWebCookies 按实际 origin 原位覆盖写入，不清空已有登录 cookie', () async {
    final store = await SessionStore.open();
    await store.setCookie('jieqiUserInfo=keepme');
    await store.setUserHtml(userPage);
    await store.setNode(Wenku8Node.wwwWenku8Net);
    final client = Wenku8Client(
      baseUrl: () => 'https://www.wenku8.net',
      charset: () => CharsetType.gbk,
      headers: const {},
      dio: Dio()..httpClientAdapter = _FnAdapter((_) => ResponseBody.fromBytes(const [], 503)),
    );
    final c = ProviderContainer(overrides: [sessionStoreProvider.overrideWithValue(store), wenku8ClientProvider.overrideWithValue(client)]);
    addTearDown(c.dispose);
    c.listen(sessionProvider, (_, _) {});
    await c.read(sessionProvider.notifier).ready;

    // 传入实际 origin 为 wenku8.cc，即使当前 node 是 wenku8.net，也应写入 wenku8.cc 且不丢失 jieqiUserInfo
    await c.read(sessionProvider.notifier).acceptWebCookies('cf_clearance=fresh_cc', login: false, origin: 'https://www.wenku8.cc/index.php');
    expect(store.cfCookie('https://www.wenku8.cc'), 'cf_clearance=fresh_cc');
    expect(store.cfCookieTimestamp('https://www.wenku8.cc'), isNotNull);
    final ccCookies = await client.exportCookies('https://www.wenku8.cc');
    expect(ccCookies['cf_clearance'], 'fresh_cc');
    expect(ccCookies['jieqiUserInfo'], 'keepme');
    final netCookies = await client.exportCookies('https://www.wenku8.net');
    expect(netCookies['jieqiUserInfo'], 'keepme');
  });

  test('首个校验请求前只检查两个恢复站点，旧站点在空闲清理', () async {
    final store = await SessionStore.open();
    await store.setNode(Wenku8Node.wwwWenku8Net);
    await store.setCookie('jieqiUserInfo=x');
    const main = 'https://www.wenku8.net';
    const mirror = 'https://www.wenku8.cc';
    const historical = 'https://history.example';
    await store.setCfCookie(main, 'cf_clearance=expired', timestampMs: 1);
    await store.setCfCookie(historical, 'cf_clearance=past', timestampMs: 1);
    await store.setCfCookie(mirror, 'cf_clearance=fresh');
    final headers = <String>[];
    final client = Wenku8Client(
      baseUrl: () => main, charset: () => CharsetType.gbk, headers: const {},
      dio: Dio()..httpClientAdapter = _FnAdapter((o) {
        headers.add(o.headers['cookie'].toString());
        return ResponseBody.fromBytes(const GbkCodec(allowInvalid: true).encode(userPage), 200);
      }),
    );
    final c = ProviderContainer(overrides: [sessionStoreProvider.overrideWithValue(store), wenku8ClientProvider.overrideWithValue(client)]);
    addTearDown(c.dispose);
    c.listen(sessionProvider, (_, _) {});
    await settle(c, (_) => headers.isNotEmpty);
    expect(headers.first, contains('jieqiUserInfo=x'));
    expect(headers.first, isNot(contains('cf_clearance')));
    expect((await client.exportCookies(mirror))['cf_clearance'], 'fresh');
    expect(store.cfCookie(historical), isNotNull);
    await store.pruneHistoricalCfCookies();
    expect(store.cfCookie(historical), isNull);
  });

  test('pruneExpiredCfCookies 清理过期 cf_clearance，保留有效记录并为旧版无时间戳记录补打时间戳', () async {
    final store = await SessionStore.open();
    final now = DateTime.now().millisecondsSinceEpoch;
    await store.setCfCookie('https://fresh.example', 'cf_clearance=good', timestampMs: now - const Duration(hours: 2).inMilliseconds);
    await store.setCfCookie('https://expired.example', 'cf_clearance=old', timestampMs: now - const Duration(hours: 30).inMilliseconds);
    // 模拟旧版本直接写入但无 cf:ts: 的记录
    await Hive.box('session').put('cf:https://legacy.example', 'cf_clearance=legacy');

    final removed = await store.pruneExpiredCfCookies(nowMs: now);
    expect(removed, 1);
    expect(store.cfCookie('https://fresh.example'), 'cf_clearance=good');
    expect(store.cfCookie('https://expired.example'), isNull);
    expect(store.cfCookie('https://legacy.example'), 'cf_clearance=legacy');
    expect(store.cfCookieTimestamp('https://legacy.example'), now);
  });

  test('nativeNetProvider 响应式切换并持久化，imageDioProvider 切换节点不重建且动态读取 Referer', () async {
    final store = await SessionStore.open();
    await store.setNativeNet(true);
    await store.setNode(Wenku8Node.wwwWenku8Net);
    final c = ProviderContainer(overrides: [sessionStoreProvider.overrideWithValue(store)]);
    addTearDown(c.dispose);

    expect(c.read(nativeNetProvider), isTrue);
    await c.read(nativeNetProvider.notifier).set(false);
    expect(c.read(nativeNetProvider), isFalse);
    expect(store.nativeNet, isFalse);

    final dio1 = c.read(imageDioProvider);
    await c.read(nodeProvider.notifier).set(Wenku8Node.wwwWenku8Cc);
    final dio2 = c.read(imageDioProvider);
    expect(identical(dio1, dio2), isTrue);
  });

  test('restore 超时通过 CancelToken 真正中断底层请求，且 markNeedsVerify 正确更新状态', () async {
    final store = await SessionStore.open();
    await store.setCookie(null);
    await store.setUserHtml(userPage);
    final aborted = Completer<void>();
    final started = Completer<void>();
    final client = Wenku8Client(
      baseUrl: () => 'https://www.wenku8.net',
      charset: () => CharsetType.gbk,
      headers: const {},
      dio: Dio()
        ..httpClientAdapter = _CancelAwareAdapter((options, cancelFuture) {
          started.complete();
          final comp = Completer<ResponseBody>();
          cancelFuture?.then((_) {
            aborted.complete();
            if (!comp.isCompleted) comp.completeError(DioException.requestCancelled(requestOptions: options, reason: 'cancelled'));
          });
          return comp.future;
        }),
    );
    final c = ProviderContainer(overrides: [sessionStoreProvider.overrideWithValue(store), wenku8ClientProvider.overrideWithValue(client)]);
    addTearDown(c.dispose);
    c.listen(sessionProvider, (_, _) {});
    await c.read(sessionProvider.notifier).ready;

    await store.setCookie('jieqiUserInfo=x');
    // 让真正的网络适配器先收到请求，再触发 restore 的超时；冷启动或队列延迟不影响验证。
    const timeout = Duration(seconds: 47);
    late void Function() fireTimeout;
    final result = runZoned(
      () => c.read(sessionProvider.notifier).restore(silent: true, timeout: timeout),
      zoneSpecification: ZoneSpecification(createTimer: (self, parent, zone, duration, callback) {
        if (duration == timeout) fireTimeout = zone.bindCallback(callback);
        return parent.createTimer(zone, duration, callback);
      }),
    );
    await started.future;
    fireTimeout();
    final err = await result;
    await aborted.future;
    expect(err, '连接超时（15 秒）');

    c.read(sessionProvider.notifier).markNeedsVerify();
    final state = c.read(sessionProvider);
    expect(state, isA<SessionLoggedIn>().having((s) => s.needsVerify, 'needsVerify', isTrue));
  });

  test('friendlyError 覆盖 Cronet 与 NSURLSession 常见网络错误文案', () {
    final ro = RequestOptions(path: '/');
    expect(friendlyError(DioException(requestOptions: ro, error: 'NetworkClientException: net::ERR_NAME_NOT_RESOLVED')), contains('无法解析域名'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'net::ERR_CONNECTION_REFUSED')), contains('连接被拒绝'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'net::ERR_CONNECTION_TIMED_OUT')), contains('连接超时'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'net::ERR_INTERNET_DISCONNECTED')), contains('网络已断开'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'net::ERR_SSL_PROTOCOL_ERROR')), contains('TLS'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'net::ERR_PROXY_CONNECTION_FAILED')), contains('代理服务器'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSURLErrorDomain Code=-1001 "The request timed out."')), contains('连接超时'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSURLErrorCannotFindHost Code=-1003')), contains('无法解析域名'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSURLErrorNetworkConnectionLost Code=-1005')), contains('网络连接被中断'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSURLErrorNotConnectedToInternet Code=-1009')), contains('网络已断开'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSURLErrorSecureConnectionFailed Code=-1200')), contains('TLS'));
    // cupertino_http 2.x 实际输出小写 code=-xxxx
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSErrorClientException: bad URL [domain=NSURLErrorDomain, code=-1000], uri=https://www.wenku8.net/')), contains('NSURLError -1000'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSErrorClientException: x [domain=NSURLErrorDomain, code=-1003]')), contains('无法解析域名'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSErrorClientException: x [domain=NSURLErrorDomain, code=-1001]')), contains('连接超时'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSErrorClientException: x [domain=NSURLErrorDomain, code=-1005]')), contains('网络连接被中断'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSErrorClientException: x [domain=NSURLErrorDomain, code=-1009]')), contains('网络已断开'));
    expect(friendlyError(DioException(requestOptions: ro, error: 'NSErrorClientException: x [domain=NSURLErrorDomain, code=-1200]')), contains('TLS'));
  });

  test('CupertinoFallbackAdapter：合法 HTTPS 遇 NSURLError -1000 自动回落 Dart IO，其他错误与带流请求原样抛出', () async {
    var primaryClosed = false;
    var fallbackClosed = false;
    var fallbackCalls = 0;

    final adapter = CupertinoFallbackAdapter(
      primary: _ThrowingAdapter(
        (o) {
          if (o.uri.path == '/bad-url') {
            throw Exception('NSErrorClientException: bad URL [domain=NSURLErrorDomain, code=-1000], uri=${o.uri}');
          }
          if (o.uri.path == '/timeout') {
            throw Exception('NSErrorClientException: timed out [domain=NSURLErrorDomain, code=-1001]');
          }
          return ResponseBody.fromString('primary', 200);
        },
        onClose: () => primaryClosed = true,
      ),
      fallback: () => _ThrowingAdapter(
        (_) {
          fallbackCalls++;
          return ResponseBody.fromString('fallback', 200);
        },
        onClose: () => fallbackClosed = true,
      ),
    );

    final ok = await adapter.fetch(RequestOptions(path: 'https://www.wenku8.net/ok'), null, null);
    expect(ok.statusCode, 200);
    expect(fallbackCalls, 0);

    // 合法 HTTPS 地址遇到 -1000：回落到 fallback 成功
    final recovered = await adapter.fetch(RequestOptions(path: 'https://www.wenku8.net/bad-url'), null, null);
    expect(recovered.statusCode, 200);
    expect(fallbackCalls, 1);

    // 有请求体流时不能重放，原样抛出
    await expectLater(
      adapter.fetch(RequestOptions(path: 'https://www.wenku8.net/bad-url'), Stream<Uint8List>.value(Uint8List.fromList([1])), null),
      throwsA(isA<Exception>()),
    );
    expect(fallbackCalls, 1);

    // 其他错误（如 -1001 超时）不误回落
    await expectLater(adapter.fetch(RequestOptions(path: 'https://www.wenku8.net/timeout'), null, null), throwsA(isA<Exception>()));
    expect(fallbackCalls, 1);

    adapter.close();
    expect(primaryClosed, isTrue);
    expect(fallbackClosed, isTrue);
  });

  test('UserInfo 结构化存储复用受保护的 userHtml 键、兼容旧版 HTML 回退，且 SessionLoggedIn 实现值相等', () async {
    final store = await SessionStore.open();
    final parsed = Wenku8Parser.userInfo(userPage);

    // 写入结构化 UserInfo 后，本地 session Box 存轻量 Map 且仍受 Backup 本地键守卫保护
    await store.setCachedUser(parsed);
    expect(Backup.isLocalKey('userHtml'), isTrue);
    expect(Hive.box('session').get('userHtml'), isA<Map>());
    expect(store.userHtml, isNull);
    final restored = store.cachedUser;
    expect(restored, isNotNull);
    expect(SessionLoggedIn(restored!), equals(SessionLoggedIn(parsed)));
    expect(SessionLoggedIn(restored).hashCode, equals(SessionLoggedIn(parsed).hashCode));
    expect(SessionLoggedIn(restored, offline: true), isNot(equals(SessionLoggedIn(parsed))));
    expect(SessionLoggedIn(restored, needsVerify: true), isNot(equals(SessionLoggedIn(parsed))));

    // 旧版 HTML 字符串格式仍能回退解析
    await store.setUserHtml(userPage);
    expect(store.userHtml, userPage);
    final fromLegacy = store.cachedUser;
    expect(fromLegacy, isNotNull);
    expect(SessionLoggedIn(fromLegacy!), equals(SessionLoggedIn(parsed)));

    await store.setCachedUser(null);
    expect(store.cachedUser, isNull);
  });

  test('FontStore.loadSaved 在非自选字体时跳过磁盘读取，ensureLoaded 幂等按需加载', () async {
    await SessionStore.open();
    final box = Hive.box('session');
    await box.put('r.font', 1);
    await box.put('font:path', '${tmpDir.path}/nonexistent_font.ttf');
    await box.put('font:family', 'TestLazyFont');
    FontStore.ready.value = false;

    await FontStore.loadSaved();
    expect(FontStore.ready.value, isTrue);

    // 切回自选字体后调用 ensureLoaded：先置 ready=false 再安全完成置 true
    var sawFalse = false;
    void listener() {
      if (!FontStore.ready.value) sawFalse = true;
    }

    FontStore.ready.addListener(listener);
    await FontStore.ensureLoaded();
    FontStore.ready.removeListener(listener);
    expect(sawFalse, isTrue);
    expect(FontStore.ready.value, isTrue);

    // 清理测试键
    await box.deleteAll(['r.font', 'font:path', 'font:family']);
  });

  test('NextApp.markReaderActive 引用计数与 previewProxyBase 去尾斜杠行为正确', () {
    expect(NextApp.isReaderActive, isFalse);
    NextApp.markReaderActive(true);
    NextApp.markReaderActive(true);
    expect(NextApp.isReaderActive, isTrue);
    NextApp.markReaderActive(false);
    expect(NextApp.isReaderActive, isTrue);
    NextApp.markReaderActive(false);
    expect(NextApp.isReaderActive, isFalse);
    NextApp.markReaderActive(false); // 多余退出不减成负数
    expect(NextApp.isReaderActive, isFalse);

    expect(previewProxyBase.endsWith('/'), isFalse);
  });
}

class _ThrowingAdapter implements HttpClientAdapter {
  _ThrowingAdapter(this.fn, {this.onClose});

  final FutureOr<ResponseBody> Function(RequestOptions) fn;
  final void Function()? onClose;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async => fn(options);

  @override
  void close({bool force = false}) => onClose?.call();
}

class _CancelAwareAdapter implements HttpClientAdapter {
  _CancelAwareAdapter(this.fn);

  final Future<ResponseBody> Function(RequestOptions options, Future<void>? cancelFuture) fn;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) => fn(options, cancelFuture);

  @override
  void close({bool force = false}) {}
}

class _FnAdapter implements HttpClientAdapter {
  _FnAdapter(this.fn);

  final FutureOr<ResponseBody> Function(RequestOptions) fn;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async => fn(options);

  @override
  void close({bool force = false}) {}
}

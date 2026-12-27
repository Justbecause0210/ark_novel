import 'dart:async';
import 'dart:typed_data';

import 'package:ark_novel/data/wenku8/wenku8_client.dart';
import 'package:ark_novel/data/wenku8/wenku8_urls.dart';
import 'package:ark_novel/models/common/charset_type.dart';
import 'package:ark_novel/next/characters.dart';
import 'package:ark_novel/next/data.dart';
import 'package:ark_novel/next/net_state.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/web_fetch.dart';
import 'package:dio/dio.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _SearchClient extends Wenku8Client {
  _SearchClient() : super(baseUrl: () => 'https://www.wenku8.net', charset: () => CharsetType.gbk, headers: const {});
  final first = Completer<void>();
  final requests = <String>[];

  @override
  Future<String> getPage(String url, {bool charsetParam = true, String? referer, CancelToken? cancelToken, bool retryTransient = true,
      bool deduplicate = true, bool allowChallengeFallback = true}) async {
    requests.add(url);
    if (requests.length == 1) await first.future;
    return '<html><body><div id="content"><table class="grid"></table></div></body></html>';
  }
}

class _WikiAdapter implements HttpClientAdapter {
  int requests = 0;
  final started = Completer<void>();
  final aborted = Completer<void>();

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests++;
    final title = options.queryParameters['titles'];
    if (title == '慢') {
      if (!started.isCompleted) started.complete();
      await cancelFuture;
      if (!aborted.isCompleted) aborted.complete();
    }
    return ResponseBody.fromString('{"query":{"pages":{"-1":{"missing":""}}}}', title == '失败' ? 503 : 200,
        headers: {'content-type': ['application/json']});
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('取消队中 B，C 仍等待 A 并遵守发包间隔', (tester) async {
    final client = _SearchClient();
    const base = 'https://www.wenku8.net';
    final urls = Wenku8Urls(base, CharsetType.gbk);
    final api = Api(client, urls, base, 'guest');
    final a = api.search('A', byAuthor: false, page: 1);
    await tester.pump();
    expect(client.requests, [urls.searchByTitle('A', 1)]);
    final token = CancelToken();
    final b = expectLater(api.search('B', byAuthor: false, page: 1, cancelToken: token), throwsA(isA<DioException>()));
    final c = api.search('C', byAuthor: false, page: 1);
    token.cancel();
    await tester.pump();
    await b;

    // 即使已经等过整个冷却窗口，A 尚未响应，C 仍须留在队列中。
    await tester.pump(const Duration(seconds: 6));
    expect(client.requests, hasLength(1));
    client.first.complete();
    await tester.pump();
    // 响应后仍要等满网站规定的 5 秒间隔。
    await tester.pump(const Duration(seconds: 5));
    expect(client.requests, hasLength(1));
    await tester.pump(const Duration(milliseconds: 200));
    expect(client.requests, [urls.searchByTitle('A', 1), urls.searchByTitle('C', 1)]);
    await Future.wait([a, c]);
  });

  test('排队取消不再准备或创建 WebView，准备和销毁超时后可运行下一项', () async {
    final queue = WebFetchQueue(gap: Duration.zero, pluginTimeout: const Duration(milliseconds: 20));
    final gate = Completer<void>();
    final active = queue.enqueue(() async {}, () => gate.future, null);
    final token = CancelToken();
    var prepared = false, started = false;
    final cancelled = queue.enqueue(() async {
      prepared = true;
    }, () async {
      started = true;
    }, token);
    token.cancel();
    await expectLater(cancelled, throwsA(isA<DioException>()));
    gate.complete();
    await active;
    final stuck = Completer<void>();
    await expectLater(queue.enqueue(() => stuck.future, () async => fail('准备超时后启动'), null), throwsA(isA<TimeoutException>()));
    await expectLater(queue.enqueue(() async {}, () => queue.disposeView(() => stuck.future), null), throwsA(isA<TimeoutException>()));
    expect(await queue.enqueue(() async {}, () async => 42, null), 42);
    expect(prepared, isFalse);
    expect(started, isFalse);
  });

  test('仅 Wi-Fi 在缓存过期后重查，移动网络和插件异常均不放行', () async {
    var now = DateTime(2026);
    ConnectivityResult? network = ConnectivityResult.wifi;
    var checks = 0;
    resetNetStateCache(now: () => now, check: () async {
      checks++;
      if (network == null) throw StateError('插件不可用');
      return [network];
    });
    addTearDown(() => resetNetStateCache());
    expect(await onWifi(), isTrue);
    network = ConnectivityResult.mobile;
    now = now.add(const Duration(milliseconds: 2999));
    expect(await onWifi(), isTrue);
    expect(checks, 1);
    now = now.add(const Duration(milliseconds: 1));
    expect(await onWifi(), isFalse);
    expect(checks, 2);
    now = now.add(const Duration(seconds: 3));
    network = ConnectivityResult.ethernet;
    expect(await onWifi(), isTrue);
    now = now.add(const Duration(seconds: 3));
    network = null;
    expect(await onWifi(), isFalse);
    expect(await isOffline(), isFalse);
  });

  test('跨帧查询区分无词条与网络失败，取消和超时传到底层', () async {
    for (final timeout in [false, true]) {
      final net = _WikiAdapter();
      final container = ProviderContainer(overrides: [sharedHttpAdapterProvider.overrideWithValue(net)]);
      addTearDown(container.dispose);
      final subscription = container.listen(moegirlApiProvider, (_, _) {});
      final api = subscription.read();
      await container.pump();
      expect(await api.fetchIntro('无词条'), isNull);
      await container.pump();
      await expectLater(api.fetchIntro('失败'), throwsA(isA<DioException>()));
      final token = CancelToken();
      final slow = api.fetchIntro('慢', cancelToken: token, timeout: timeout ? const Duration(milliseconds: 100) : null);
      final result = expectLater(slow, throwsA(timeout ? isA<TimeoutException>() : isA<DioException>()));
      await net.started.future;
      if (!timeout) token.cancel();
      await result;
      await net.aborted.future;
      token.cancel();
      subscription.close();
      await container.pump();
      await expectLater(api.fetchIntro('下一批', cancelToken: token), throwsA(isA<DioException>().having((e) => e.type, 'type', DioExceptionType.cancel)));
      expect(net.requests, 3);
    }
  });
}

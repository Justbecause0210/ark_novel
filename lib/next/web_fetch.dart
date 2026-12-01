import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../common/cancel_listener.dart';
import '../data/wenku8/wenku8_client.dart';
import '../models/common/wenku8_node.dart';
import '../models/custom_exception.dart';

int _loginCookieEpoch = 0;
Future<void> _cookieWrites = Future.value();

Future<void> _serializeWebLoginCookies(Future<void> Function() action) {
  final result = _cookieWrites.then((_) => action());
  _cookieWrites = result.then<void>((_) {}, onError: (_) {});
  return result;
}

class WebFetchQueue {
  WebFetchQueue({this.gap = const Duration(seconds: 1), this.pluginTimeout = const Duration(seconds: 8)});
  final Duration gap;
  final Duration pluginTimeout;
  Future<void> _tail = Future.value();

  Future<T> enqueue<T>(Future<void> Function() prepare, Future<T> Function() load, CancelToken? token) {
    var started = false;
    final result = _tail.then((_) async {
      if (token?.cancelError case final error?) throw error;
      final ready = prepare().timeout(pluginTimeout);
      await (token == null ? ready : waitWithCancel(ready, token));
      if (token?.cancelError case final error?) throw error;
      started = true;
      return load();
    });
    _tail = result.then<void>((_) {}, onError: (_) {}).then((_) async {
      if (started) await Future<void>.delayed(gap);
    });
    return token == null ? result : waitWithCancel(result, token);
  }

  Future<void> disposeView(Future<void> Function() dispose) => dispose().timeout(pluginTimeout);
}

final _queue = WebFetchQueue();

/// App 自己的请求被 Cloudflare 拦下时，改用不显示的网页加载同一地址并取整页 HTML。
/// 网页是真浏览器，Cloudflare 通常直接放行；请求前会把本地登录 cookie（`jieqi*`）同步进 WebView，避免切换节点或开 VPN 走兜底时丢登录态。
/// 一次只开一个网页，其余排队。网页也过不去（20 秒内一直停在验证页）就照旧抛 [CloudflareChallengeException]，让界面提示去验证。
Future<String> webFetch(
  String url, {
  String? referer,
  String proxy = '',
  String? loginCookies,
  CancelToken? cancelToken,
  Future<void> Function(String cookies, String? userAgent, String origin)? onSession,
}) {
  final epoch = _loginCookieEpoch;
  final token = cancelToken ?? challengeCancelToken;
  return _queue.enqueue(() async {
    if (!Wenku8Client.isTrustedLoginOrigin(Uri.parse(url))) throw const FormatException('登录来源不可信');
    await applyWebViewProxy(proxy).timeout(_queue.pluginTimeout);
    if (token?.cancelError case final error?) throw error;
    if (epoch == _loginCookieEpoch) await syncWebViewLoginCookies(loginCookies, Wenku8Node.values.map((n) => n.node));
  }, () => _load(url, referer, token, onSession), token);
}

/// 图片请求被 Cloudflare 拦下时，用不显示的网页过一次盾并取回图片字节；同时通过 [onSession] 把该图床的 `cf_clearance` 和 UA 带回给 Dio 并发下载。
Future<Uint8List> webFetchImage(String url, {String? referer, String proxy = '', CancelToken? cancelToken,
    Future<void> Function(String cookies, String? userAgent, String origin)? onSession}) {
  final token = cancelToken ?? challengeCancelToken;
  return _queue.enqueue(() => applyWebViewProxy(proxy), () => _loadImage(url, referer, token, onSession), token);
}

/// 将本地保存的登录 cookie（仅 `jieqi*`）同步写入系统 WebView 的 [CookieManager]，
/// 避免用户只在一个线路登录过、切到另一线路或开 VPN 触发 WebView 兜底时因缺登录态被站点踢去 `login.php`。
Future<void> syncWebViewLoginCookies(String? cookieHeader, Iterable<String> origins, {CookieManager? manager}) => _serializeWebLoginCookies(() async {
  if (cookieHeader == null || cookieHeader.isEmpty || cookieHeader == 'preview') return;
  final pairs = <(String, String)>[];
  for (final raw in cookieHeader.split(';')) {
    final trimmed = raw.trim();
    final eq = trimmed.indexOf('=');
    if (eq <= 0) continue;
    final name = trimmed.substring(0, eq).trim();
    if (!name.startsWith('jieqi')) continue;
    pairs.add((name, trimmed.substring(eq + 1)));
  }
  if (pairs.isEmpty) return;
  final seen = <String>{};
  for (final origin in origins) {
    final uri = Uri.tryParse(origin);
    if (uri == null || !Wenku8Client.isTrustedLoginOrigin(uri)) continue;
    final norm = '${uri.origin}/';
    if (!seen.add(norm)) continue;
    final webUri = WebUri(norm);
    for (final (name, value) in pairs) {
      try {
        await (manager ?? CookieManager.instance()).setCookie(url: webUri, name: name, value: value, path: '/', isSecure: true).timeout(_queue.pluginTimeout);
      } on TimeoutException {
        rethrow;
      } catch (_) {}
    }
  }
});

Future<void> clearWebViewLoginCookies({CookieManager? manager}) {
  ++_loginCookieEpoch;
  return _serializeWebLoginCookies(() async {
    final cm = manager ?? CookieManager.instance();
    for (final node in Wenku8Node.values) {
      final url = WebUri('${node.node}/');
      for (final cookie in await cm.getCookies(url: url)) {
        if (!cookie.name.startsWith('jieqi')) continue;
        // Android 只返回名称和值，还要覆盖主域签发的登录字段。
        final domains = cookie.domain == null ? <String?>{null, '.${url.host.substring(4)}'} : {cookie.domain};
        for (final domain in domains) {
          await cm.deleteCookie(url: url, name: cookie.name, path: cookie.path ?? '/', domain: domain);
        }
      }
    }
  });
}

/// WebView 的代理是整个进程共用的，跟着设置走：请求页面和网页的出口才一致，清空设置后也不会留着旧代理（只有 Android 支持）。
Future<void> applyWebViewProxy(String proxy) async {
  if (!Platform.isAndroid) return;
  try {
    final controller = ProxyController.instance();
    final clean = proxy.replaceFirst(RegExp(r'^https?://', caseSensitive: false), '').trim();
    if (clean.isEmpty) {
      await controller.clearProxyOverride();
    } else {
      await controller.setProxyOverride(settings: ProxySettings(proxyRules: [ProxyRule(url: 'http://$clean')]));
    }
  } catch (_) {}
}

bool _isChallengeTitle(String title) => title.contains('Just a moment') || title.contains('请稍候') || title.contains('Checking your browser');

bool _isBlockedTitle(String title) =>
    title.startsWith('Access denied') || title.contains('Attention Required') || title.contains('已被封锁') || title.contains('have been blocked');

const _challengeDomQuery = "!!document.querySelector('#challenge-form, #challenge-running, .cf-turnstile, #cf-challenge-running')";

String _originOf(String fallbackUrl, WebUri? loadedUri) {
  final loadedHost = loadedUri?.host ?? '';
  final host = loadedHost.isNotEmpty ? loadedHost : (Uri.tryParse(fallbackUrl)?.host ?? '');
  return 'https://$host';
}

bool _isMainSiteHost(String host) => host == 'wenku8.net' || host.endsWith('.wenku8.net') || host == 'wenku8.cc' || host.endsWith('.wenku8.cc');

Uri? _upgradeMainSiteHttp(Uri uri) => uri.scheme == 'http' && _isMainSiteHost(uri.host) ? uri.replace(scheme: 'https') : null;

bool isEmptyShellHtml(String html) {
  final stripped = html.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '').replaceAll(RegExp(r'<[^>]+>'), '').trim();
  if (stripped.isNotEmpty) return false;
  return !RegExp(r'<(form|input|img|iframe|table|a\s)', caseSensitive: false).hasMatch(html);
}

Future<String> _load(
  String url,
  String? referer,
  CancelToken? token,
  Future<void> Function(String cookies, String? userAgent, String origin)? onSession,
) async {
  final done = Completer<String>();
  done.future.ignore(); // 插件可能在 run 返回前回报错误。
  var active = true;
  var sawChallenge = false;
  var upgradingToHttps = false;

  final view = HeadlessInAppWebView(
    initialUrlRequest: URLRequest(url: WebUri(url), headers: referer == null ? null : {'Referer': referer}),
    // 只要 HTML，不下图片，少发请求；拦截主站明文 HTTP 跳转并升级为 HTTPS，避免 Android ERR_CLEARTEXT_NOT_PERMITTED
    initialSettings: InAppWebViewSettings(blockNetworkImage: true, useShouldOverrideUrlLoading: true),
    shouldOverrideUrlLoading: (c, action) async {
      if (!active || token?.isCancelled == true) return NavigationActionPolicy.CANCEL;
      final target = action.request.url;
      if (target == null || action.isForMainFrame == false) return NavigationActionPolicy.ALLOW;
      final upgraded = _upgradeMainSiteHttp(target);
      if (!Wenku8Client.isTrustedLoginOrigin(upgraded ?? target)) {
        if (!done.isCompleted) done.completeError(const FormatException('已拦截指向非可信站点的跳转'));
        return NavigationActionPolicy.CANCEL;
      }
      if (upgraded != null) {
        upgradingToHttps = true;
        await c.loadUrl(urlRequest: URLRequest(url: WebUri.uri(upgraded)));
        return NavigationActionPolicy.CANCEL;
      }
      return NavigationActionPolicy.ALLOW;
    },
    onLoadStop: (c, loadedUri) async {
      try {
        if (!active || token?.isCancelled == true || loadedUri == null || loadedUri.toString() == 'about:blank') return;
        if (upgradingToHttps) {
          if (loadedUri.scheme == 'http') return;
          upgradingToHttps = false;
        }
        if (!Wenku8Client.isTrustedLoginOrigin(loadedUri)) throw const FormatException('登录来源不可信');
        final title = await c.getTitle() ?? '';
        if (_isBlockedTitle(title)) {
          if (!done.isCompleted) done.completeError(Cloudflare403Exception(requestOptions: RequestOptions(path: url)));
          return;
        }
        // Cloudflare 的验证页过了会自己跳走；保留完整 20 秒自然放行等待，避免把 5~8 秒内能自动通过的无感挑战提前掐断
        sawChallenge = _isChallengeTitle(title) || await c.evaluateJavascript(source: _challengeDomQuery) == true;
        if (sawChallenge) return;
        final html = await c.evaluateJavascript(source: 'document.documentElement.outerHTML');
        if (!active || done.isCompleted) return;
        if (html is String) {
          // 取消旧跳转或首帧空白壳（<html><head></head><body></body></html>）不能当有效页面返回，否则调用方会静默解析出空列表
          if (isEmptyShellHtml(html)) return;
          if (onSession != null) {
            try {
              final origin = loadedUri.origin;
              final list = await CookieManager.instance().getCookies(url: WebUri(origin));
              final cookies = list.map((e) => '${e.name}=${e.value}').join('; ');
              final ua = await c.evaluateJavascript(source: 'navigator.userAgent');
              if (active && cookies.isNotEmpty && token?.isCancelled != true) await onSession(cookies, ua is String ? ua : null, origin);
            } catch (_) {}
          }
          if (!done.isCompleted) done.complete(html);
        } else {
          done.completeError(DioException(requestOptions: RequestOptions(path: url), message: 'empty webview html'));
        }
      } catch (e) {
        if (!done.isCompleted) done.completeError(e);
      }
    },
    onReceivedError: (_, request, error) {
      if (upgradingToHttps && request.url.scheme == 'http') return;
      if (request.isForMainFrame != false && !done.isCompleted) done.completeError(DioException(requestOptions: RequestOptions(path: url), message: error.description));
    },
  );
  try {
    await view.run().timeout(const Duration(seconds: 10));
    final loaded = done.future.timeout(const Duration(seconds: 20), onTimeout: () {
      if (sawChallenge) throw CloudflareChallengeException(requestOptions: RequestOptions(path: url));
      throw TimeoutException('网页加载超时');
    });
    return await (token == null ? loaded : waitWithCancel(loaded, token));
  } finally {
    active = false;
    await _queue.disposeView(view.dispose);
  }
}

Future<Uint8List> _loadImage(String url, String? referer, CancelToken? token, Future<void> Function(String cookies, String? userAgent, String origin)? onSession) async {
  final done = Completer<Uint8List>();
  done.future.ignore(); // 插件可能在 run 返回前回报错误。
  var active = true;
  var sawChallenge = false;

  final view = HeadlessInAppWebView(
    initialUrlRequest: URLRequest(url: WebUri(url), headers: referer == null ? null : {'Referer': referer}),
    onLoadStop: (c, loadedUri) async {
      try {
        if (!active || token?.isCancelled == true) return;
        final title = await c.getTitle() ?? '';
        if (_isBlockedTitle(title)) {
          if (!done.isCompleted) done.completeError(Cloudflare403Exception(requestOptions: RequestOptions(path: url)));
          return;
        }
        sawChallenge = _isChallengeTitle(title) || await c.evaluateJavascript(source: _challengeDomQuery) == true;
        if (sawChallenge) return;
        final origin = _originOf(url, loadedUri);
        final res = await c.callAsyncJavaScript(
          functionBody: '''
            const res = await fetch(location.href, { credentials: 'include' });
            if (!res.ok) return { error: 'http:' + res.status };
            const ct = (res.headers.get('content-type') || '').toLowerCase();
            if (ct.includes('text/html')) return { error: 'html:' + (document.title || '') };
            const buf = await res.arrayBuffer();
            const bytes = new Uint8Array(buf);
            if (bytes.length === 0 || (bytes.length > 5 && bytes[0] === 0x3C)) return { error: 'html-body' };
            let bin = '';
            for (let i = 0; i < bytes.length; i += 0x8000) {
              bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
            }
            return { b64: btoa(bin) };
          ''',
        );
        if (!active || done.isCompleted) return;
        if (onSession != null) {
          try {
            final list = await CookieManager.instance().getCookies(url: WebUri(origin));
            final cookies = list.map((e) => '${e.name}=${e.value}').join('; ');
            final ua = await c.evaluateJavascript(source: 'navigator.userAgent');
            if (active && cookies.isNotEmpty && token?.isCancelled != true) await onSession(cookies, ua is String ? ua : null, origin);
          } catch (_) {}
        }
        final map = res?.value is Map ? Map<String, dynamic>.from(res!.value as Map) : null;
        final b64 = map?['b64'] as String?;
        if (b64 != null && b64.isNotEmpty) {
          done.complete(base64Decode(b64));
        } else {
          final err = map?['error'] ?? res?.error ?? 'empty image response';
          done.completeError(DioException(requestOptions: RequestOptions(path: url), message: '$err'));
        }
      } catch (e) {
        if (!done.isCompleted) done.completeError(e);
      }
    },
    onReceivedError: (_, request, error) {
      if (request.isForMainFrame != false && !done.isCompleted) done.completeError(DioException(requestOptions: RequestOptions(path: url), message: error.description));
    },
  );
  try {
    await view.run().timeout(const Duration(seconds: 10));
    final loaded = done.future.timeout(const Duration(seconds: 20), onTimeout: () {
      if (sawChallenge) throw CloudflareChallengeException(requestOptions: RequestOptions(path: url));
      throw TimeoutException('网页加载超时');
    });
    return await (token == null ? loaded : waitWithCancel(loaded, token));
  } finally {
    active = false;
    await _queue.disposeView(view.dispose);
  }
}

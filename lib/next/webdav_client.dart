import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart' show Uint8List, kIsWeb;
import 'package:hive_ce_flutter/hive_flutter.dart';

import 'net_stub.dart' if (dart.library.io) 'net_io.dart';

/// 结构化同步异常：替代直接 `throw '字符串'`，便于调用方按类型与状态码区分处理。
class SyncException implements Exception {
  const SyncException(this.message, {this.statusCode, this.cause});

  final String message;
  final int? statusCode;
  final Object? cause;

  @override
  String toString() => message;
}

/// 拆分并校验 WebDAV 同步子目录路径段（不允许 `..` 目录穿越）。
List<String> splitWebDavFolder(String folder) {
  final segs = folder.split('/').map((s) => s.trim()).where((s) => s.isNotEmpty && s != '.').toList();
  if (segs.any((s) => s == '..')) throw const FormatException('同步文件夹名称不能包含 ..');
  return segs.isEmpty ? const ['ArkNovel'] : segs;
}

String _decodeHref(String s) {
  try {
    return Uri.decodeFull(s);
  } catch (_) {
    return s;
  }
}

/// WebDAV `PROPFIND Depth: 1` 返回的单个 JSON 文件元数据。
class WebDavFileEntry {
  const WebDavFileEntry({required this.name, this.etag, this.lastModified, this.contentLength});

  final String name;
  final String? etag;
  final String? lastModified;
  final int? contentLength;

  /// 用于变更检测的稳定指纹：优先使用 ETag，否则使用 `lastModified + contentLength`。
  String? get fingerprint {
    final e = etag?.trim();
    if (e != null && e.isNotEmpty) return 'etag:$e';
    final lm = lastModified?.trim() ?? '';
    if (lm.isNotEmpty) return 'lm:$lm|len:${contentLength ?? -1}';
    return null;
  }
}

const _dav = 'DAV:';
final _successfulStatus = RegExp(r'^HTTP/\d+(?:\.\d+)?\s+2\d{2}(?:\s|$)');
final _htmlStart = RegExp(r'^\s*(?:<!doctype\s+html\b|<html\b)', caseSensitive: false);
final _xmlAttrRe = RegExp(r'''([A-Za-z_][\w:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')''');
final _xmlNumEntityRe = RegExp(r'&#(x[0-9a-fA-F]+|\d+);');

String _unescapeXml(String raw) {
  if (!raw.contains('&')) return raw;
  var s = raw
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>');
  s = s.replaceAllMapped(_xmlNumEntityRe, (m) {
    final v = m.group(1)!;
    final code = v.startsWith('x') || v.startsWith('X') ? int.tryParse(v.substring(1), radix: 16) : int.tryParse(v);
    return code != null && code > 0 && code <= 0x10FFFF ? String.fromCharCode(code) : m.group(0)!;
  });
  return s.replaceAll('&amp;', '&');
}

class _XmlNode {
  _XmlNode(this.rawName, this.local, this.namespaceUri, this.namespaces);
  final String rawName;
  final String local;
  final String? namespaceUri;
  final Map<String, String> namespaces;
  final List<_XmlNode> children = [];
  final StringBuffer _text = StringBuffer();

  String get innerText {
    if (children.isEmpty) return _text.toString();
    final buf = StringBuffer(_text.toString());
    for (final c in children) {
      buf.write(c.innerText);
    }
    return buf.toString();
  }

  Iterable<_XmlNode> findElements(String name, {String? namespaceUri}) =>
      children.where((c) => c.local == name && (namespaceUri == null || c.namespaceUri == namespaceUri));

  _XmlNode? getElement(String name, {String? namespaceUri}) {
    for (final c in children) {
      if (c.local == name && (namespaceUri == null || c.namespaceUri == namespaceUri)) return c;
    }
    return null;
  }
}

/// 零外部依赖的轻量严格 XML 解析器，用于校验 WebDAV multistatus 命名空间与元素闭合层级。
_XmlNode _parseXmlRoot(String input) {
  final len = input.length;
  var pos = 0;
  final stack = <_XmlNode>[];
  _XmlNode? root;

  void skipSpaces() {
    while (pos < len) {
      final c = input.codeUnitAt(pos);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0xFEFF) {
        pos++;
      } else {
        break;
      }
    }
  }

  while (pos < len) {
    final lt = input.indexOf('<', pos);
    if (lt < 0) {
      final tail = input.substring(pos);
      if (stack.isNotEmpty) {
        stack.last._text.write(_unescapeXml(tail));
      } else if (tail.trim().isNotEmpty) {
        throw const FormatException('unexpected trailing text');
      }
      break;
    }
    if (lt > pos) {
      final text = input.substring(pos, lt);
      if (stack.isNotEmpty) {
        stack.last._text.write(_unescapeXml(text));
      } else if (text.trim().isNotEmpty) {
        throw const FormatException('unexpected text outside root');
      }
    }
    if (input.startsWith('<!--', lt)) {
      final end = input.indexOf('-->', lt + 4);
      if (end < 0) throw const FormatException('unclosed comment');
      pos = end + 3;
      continue;
    }
    if (input.startsWith('<![CDATA[', lt)) {
      final end = input.indexOf(']]>', lt + 9);
      if (end < 0) throw const FormatException('unclosed CDATA');
      if (stack.isNotEmpty) stack.last._text.write(input.substring(lt + 9, end));
      pos = end + 3;
      continue;
    }
    if (input.startsWith('<?', lt)) {
      final end = input.indexOf('?>', lt + 2);
      if (end < 0) throw const FormatException('unclosed PI');
      pos = end + 2;
      continue;
    }
    if (input.startsWith('<!', lt)) {
      final end = input.indexOf('>', lt + 2);
      if (end < 0) throw const FormatException('unclosed declaration');
      pos = end + 1;
      continue;
    }

    // 扫描标签结束 `>`（跳过引号内字符）
    var gt = lt + 1;
    var quote = 0;
    while (gt < len) {
      final ch = input.codeUnitAt(gt);
      if (quote != 0) {
        if (ch == quote) quote = 0;
      } else if (ch == 0x22 || ch == 0x27) {
        quote = ch;
      } else if (ch == 0x3E) {
        break;
      }
      gt++;
    }
    if (gt >= len || quote != 0) throw const FormatException('unclosed tag');
    final inside = input.substring(lt + 1, gt).trim();
    pos = gt + 1;
    if (inside.isEmpty) throw const FormatException('empty tag');

    if (inside.startsWith('/')) {
      final closeName = inside.substring(1).trim();
      if (stack.isEmpty || stack.last.rawName != closeName) throw FormatException('mismatched closing tag: $closeName');
      stack.removeLast();
      continue;
    }

    final selfClosing = inside.endsWith('/');
    final body = selfClosing ? inside.substring(0, inside.length - 1).trimRight() : inside;
    final splitIdx = body.indexOf(RegExp(r'\s'));
    final rawName = splitIdx < 0 ? body : body.substring(0, splitIdx);
    final attrPart = splitIdx < 0 ? '' : body.substring(splitIdx);
    if (rawName.isEmpty) throw const FormatException('missing tag name');

    final ns = Map<String, String>.from(stack.isEmpty ? const <String, String>{} : stack.last.namespaces);
    for (final m in _xmlAttrRe.allMatches(attrPart)) {
      final k = m.group(1)!;
      final v = _unescapeXml(m.group(2) ?? m.group(3) ?? '');
      if (k == 'xmlns') {
        ns[''] = v;
      } else if (k.startsWith('xmlns:')) {
        ns[k.substring(6)] = v;
      }
    }
    final colon = rawName.indexOf(':');
    final prefix = colon < 0 ? '' : rawName.substring(0, colon);
    final local = colon < 0 ? rawName : rawName.substring(colon + 1);
    final uri = ns[prefix];
    final node = _XmlNode(rawName, local, uri, ns);
    if (stack.isEmpty) {
      if (root != null) throw const FormatException('multiple root elements');
      root = node;
    } else {
      stack.last.children.add(node);
    }
    if (!selfClosing) stack.add(node);
  }
  skipSpaces();
  if (stack.isNotEmpty || root == null) throw const FormatException('unclosed or empty XML');
  return root;
}

String? _property(_XmlNode element, String name) => element.getElement(name, namespaceUri: _dav)?.innerText.trim();

/// 只读取 DAV multistatus 中成功 propstat 的属性。
List<WebDavFileEntry> parseWebDavFileEntries(String xml) {
  final _XmlNode root;
  try {
    root = _parseXmlRoot(xml);
  } on FormatException catch (e) {
    throw SyncException('WebDAV 返回了无效 XML', cause: e);
  }
  if (root.local != 'multistatus' || root.namespaceUri != _dav) throw const SyncException('WebDAV 响应缺少 DAV multistatus');
  final entries = <WebDavFileEntry>[];
  for (final response in root.findElements('response', namespaceUri: _dav)) {
    final href = _property(response, 'href');
    if (href == null || href.isEmpty) throw const SyncException('WebDAV 目录条目缺少 href');
    final path = _decodeHref(href);
    if (!path.endsWith('.json')) continue;
    final status = _property(response, 'status');
    if (status != null && !_successfulStatus.hasMatch(status)) continue;
    String? etag;
    String? modified;
    int? length;
    for (final stat in response.findElements('propstat', namespaceUri: _dav)) {
      if (!_successfulStatus.hasMatch(_property(stat, 'status') ?? '')) continue;
      final prop = stat.getElement('prop', namespaceUri: _dav);
      if (prop == null) continue;
      etag ??= _property(prop, 'getetag');
      modified ??= _property(prop, 'getlastmodified');
      length ??= int.tryParse(_property(prop, 'getcontentlength') ?? '');
    }
    entries.add(WebDavFileEntry(name: path.split('/').last, etag: etag, lastModified: modified, contentLength: length));
  }
  return entries;
}

/// 目录里所有 `*.json` 的文件名（从 WebDAV PROPFIND XML 响应里提取 href）。
List<String> parseWebDavListing(String xml) => [for (final e in parseWebDavFileEntries(xml)) e.name];

class _BorrowedHttpClientAdapter implements HttpClientAdapter {
  _BorrowedHttpClientAdapter(this._inner);

  final HttpClientAdapter _inner;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) =>
      _inner.fetch(options, requestStream, cancelFuture);

  @override
  void close({bool force = false}) {}
}

/// 按本地 [SessionStore] 保存的代理与系统网络栈配置构建适配器，让 WebDAV 同步同样走用户配置的代理/原生网络栈。
/// WebDAV 是否也走为文库设置的代理（本机设置，默认不走：坚果云等国内网盘直连更快更稳）。
const webDavViaProxyKey = 'sync:viaProxy';

/// 同步实际要用的代理：没开「同步也走代理」时为空串（直连）。
String webDavProxyFromSessionBox() {
  if (!Hive.isBoxOpen('session')) return '';
  final box = Hive.box('session');
  return (box.get(webDavViaProxyKey) as bool? ?? false) ? (box.get('proxy') as String?) ?? '' : '';
}

/// 文库设了代理、同步却不走代理：不能复用文库的网络适配器。
bool webDavBypassesProxy() => Hive.isBoxOpen('session') && ((Hive.box('session').get('proxy') as String?) ?? '').isNotEmpty && webDavProxyFromSessionBox().isEmpty;

HttpClientAdapter? webDavAdapterFromSessionBox() {
  if (kIsWeb || !Hive.isBoxOpen('session')) return null;
  final box = Hive.box('session');
  final proxy = webDavProxyFromSessionBox();
  final nativeNet = (box.get('nativeNet') as bool?) ?? true;
  HttpClientAdapter io() => IOHttpClientAdapter(
    createHttpClient: () => HttpClient()..findProxy = (_) => proxy.isEmpty ? 'DIRECT' : 'PROXY $proxy',
  );
  if (!nativeNet || proxy.isNotEmpty) return io();
  try {
    return nativeAdapter(io) ?? io();
  } catch (_) {
    // 单元测试（无原生 cupertino/cronet FFI 动态库）或受限环境自动回落到 Dart IO 适配器
    return io();
  }
}

/// 局域网地址（私有 IPv4、链路本地、IPv6 唯一本地地址、`.local` 主机名）：家里的 NAS 多半只有 http，允许不加密连接。
/// 公网地址仍然要求 HTTPS，免得账号密码明文经过外网。
bool isLanHost(String host) {
  final h = host.toLowerCase();
  if (h.endsWith('.local') && h.length > '.local'.length) return true;
  final v4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(h);
  if (v4 != null) {
    final o = [for (var i = 1; i <= 4; i++) int.parse(v4.group(i)!)];
    if (o.any((x) => x > 255)) return false;
    return o[0] == 10 || (o[0] == 172 && o[1] >= 16 && o[1] <= 31) || (o[0] == 192 && o[1] == 168) || (o[0] == 169 && o[1] == 254);
  }
  if (h.contains(':')) {
    final first = int.tryParse(h.split(':').first, radix: 16);
    if (first == null) return false;
    return (first & 0xfe00) == 0xfc00 || (first & 0xffc0) == 0xfe80;
  }
  return false;
}

/// 可注入 [Dio] 的轻量 WebDAV 客户端（GET / PUT / PROPFIND / MKCOL）。
/// 单次同步复用同一个 [Dio] 实例完成目录校验、列表、下载与上传，测试时可直接注入 mock [Dio]。
class WebDavClient {
  WebDavClient({
    required this.baseUrl,
    required this.folder,
    required this.user,
    required this.password,
    this.allowInsecureHttp = false,
    Dio? dio,
    HttpClientAdapter? adapter,
  }) : _ownsDio = dio == null,
       _dio = dio ?? _createDio(adapter: adapter != null ? _BorrowedHttpClientAdapter(adapter) : webDavAdapterFromSessionBox());

  final String baseUrl;
  final String folder;
  final String user;
  final String password;
  final bool allowInsecureHttp;
  final Dio _dio;
  final bool _ownsDio;

  static Dio _createDio({HttpClientAdapter? adapter}) {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        sendTimeout: const Duration(seconds: 30),
        receiveTimeout: const Duration(seconds: 30),
      ),
    );
    if (adapter != null) dio.httpClientAdapter = adapter;
    return dio;
  }

  String get normalizedBase => baseUrl.endsWith('/') ? baseUrl : '$baseUrl/';

  List<String> get folderSegments => splitWebDavFolder(folder);

  String get dirUrl => '$normalizedBase${folderSegments.map(Uri.encodeComponent).join('/')}/';

  Future<Response<T>> _request<T>(
    String method,
    String url, {
    Object? data,
    String? contentType,
    Map<String, dynamic>? headers,
    ResponseType responseType = ResponseType.plain,
  }) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) throw const SyncException('WebDAV 地址无效');
    final loopback = const {'localhost', '127.0.0.1', '::1'}.contains(uri.host);
    if (uri.scheme != 'https' && !(uri.scheme == 'http' && (loopback || allowInsecureHttp || isLanHost(uri.host)))) {
      throw const SyncException('WebDAV 传输凭据需要 HTTPS（局域网地址除外）');
    }
    return _dio.request<T>(url, data: data, options: Options(
      method: method, contentType: contentType, responseType: responseType, followRedirects: false, validateStatus: (_) => true,
      headers: {...?headers, 'Authorization': 'Basic ${base64Encode(utf8.encode('$user:$password'))}'},
    ));
  }

  static void ensureOk(Response<dynamic> r, String what) {
    final code = r.statusCode ?? 0;
    final accepted = switch (r.requestOptions.method) {
      'PROPFIND' => code == 207,
      'MKCOL' => code == 201 || code == 405,
      'GET' => code == 200,
      'PUT' => code == 200 || code == 201 || code == 204,
      'DELETE' => code == 200 || code == 204 || code == 404,
      _ => false,
    };
    if (accepted) {
      if (r.requestOptions.method == 'PUT' && code == 200 &&
          (r.headers.value(Headers.contentTypeHeader)?.split(';').first.trim().toLowerCase() == 'text/html' || _htmlStart.hasMatch(r.data?.toString() ?? ''))) {
        throw SyncException('$what失败：WebDAV 返回了 HTML 页面', statusCode: code);
      }
      return;
    }
    if (code == 401) throw SyncException('$what：用户名或应用密码不对（坚果云要用"第三方应用密码"，不是登录密码）', statusCode: 401);
    if (code == 403) throw SyncException('$what被拒绝（HTTP 403），请检查账号权限或应用密码权限', statusCode: 403);
    if (code == 404) throw SyncException('$what失败：同步地址不存在（HTTP 404），请检查 WebDAV 根地址是否正确', statusCode: 404);
    if (code == 409) throw SyncException('$what失败：上级目录不存在或路径冲突（HTTP 409）', statusCode: 409);
    throw SyncException('$what失败（HTTP $code）', statusCode: code);
  }

  void _checkDirectory(Response<String> response) {
    ensureOk(response, '连接');
    parseWebDavFileEntries(response.data ?? '');
  }

  /// 测试连接并确保目标同步目录存在：目录不存在时逐级 `MKCOL` 创建。
  Future<void> ensureDirectory() async {
    final r = await _request<String>('PROPFIND', dirUrl, headers: {'Depth': '0'});
    if (r.statusCode == 404) {
      var cur = normalizedBase;
      for (final seg in folderSegments) {
        cur = '$cur${Uri.encodeComponent(seg)}/';
        final check = await _request<String>('PROPFIND', cur, headers: {'Depth': '0'});
        if (check.statusCode == 404) {
          final created = await _request<String>('MKCOL', cur);
          ensureOk(created, '创建同步文件夹');
          if (created.statusCode == 405) {
            // 另一个客户端可能已抢先建好；也可能是服务器禁用了 MKCOL。
            _checkDirectory(await _request<String>('PROPFIND', cur, headers: {'Depth': '0'}));
          }
        } else {
          _checkDirectory(check);
        }
      }
    } else {
      _checkDirectory(r);
    }
  }

  /// 直接 `PROPFIND Depth: 1` 列出同步目录中的所有 `*.json` 文件及其元数据（`etag`/`lastModified`/`contentLength`）。
  /// 若目标目录不存在（HTTP 404）则按需调用 [ensureDirectory] 逐级建目录后重试，平时省去 1 次 `Depth: 0` RTT。
  Future<List<WebDavFileEntry>> listJsonFileEntries({bool ensureDirOn404 = true}) async {
    var r = await _request<String>('PROPFIND', dirUrl, headers: {'Depth': '1'});
    if (r.statusCode == 404 && ensureDirOn404) {
      await ensureDirectory();
      r = await _request<String>('PROPFIND', dirUrl, headers: {'Depth': '1'});
    }
    ensureOk(r, '读取目录');
    return parseWebDavFileEntries(r.data ?? '');
  }

  /// 列出同步目录中的所有 `*.json` 文件名。
  Future<List<String>> listJsonFiles({bool ensureDirOn404 = true}) async => [
    for (final e in await listJsonFileEntries(ensureDirOn404: ensureDirOn404)) e.name,
  ];

  /// 读取纯文本文件；[allowNotFound] 为 true 时 HTTP 404 返回 null。
  Future<String?> getText(String fileName, {required String what, bool allowNotFound = false}) async {
    final r = await _request<String>('GET', '$dirUrl${Uri.encodeComponent(fileName)}');
    if (allowNotFound && r.statusCode == 404) return null;
    ensureOk(r, what);
    return r.data ?? '';
  }

  /// 上传 JSON 文本文件。
  Future<void> putJson(String fileName, String body, {String what = '上传'}) async {
    final r = await _request<String>(
      'PUT',
      '$dirUrl${Uri.encodeComponent(fileName)}',
      data: body,
      contentType: 'application/json; charset=utf-8',
    );
    ensureOk(r, what);
  }

  /// 下载二进制文件（如头像）。
  Future<List<int>> getBytes(String fileName, {String what = '下载'}) async {
    final r = await _request<List<int>>('GET', '$dirUrl${Uri.encodeComponent(fileName)}', responseType: ResponseType.bytes);
    ensureOk(r, what);
    return r.data ?? const [];
  }

  /// 上传二进制文件（如头像）。
  Future<void> putBytes(String fileName, Uint8List bytes, {String what = '上传'}) async {
    final r = await _request<String>(
      'PUT',
      '$dirUrl${Uri.encodeComponent(fileName)}',
      data: Stream.fromIterable([bytes]),
      contentType: 'application/octet-stream', headers: {Headers.contentLengthHeader: bytes.length},
    );
    ensureOk(r, what);
  }

  Future<void> delete(String fileName, {String what = '删除'}) async {
    ensureOk(await _request<String>('DELETE', '$dirUrl${Uri.encodeComponent(fileName)}'), what);
  }

  /// 关闭内部自建的 [Dio]；由外部注入的 [Dio] 不在此处关闭。
  void close() {
    if (_ownsDio) _dio.close();
  }
}

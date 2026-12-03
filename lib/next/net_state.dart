import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;

var _checkConnectivity = Connectivity().checkConnectivity;
var _now = DateTime.now;
const _cacheTtl = Duration(seconds: 3);
List<ConnectivityResult>? _cachedResult;
DateTime? _cachedAt;
Future<List<ConnectivityResult>?>? _inflight;

@visibleForTesting
void resetNetStateCache({Future<List<ConnectivityResult>> Function()? check, DateTime Function()? now}) {
  _checkConnectivity = check ?? Connectivity().checkConnectivity;
  _now = now ?? DateTime.now;
  _cachedResult = null;
  _cachedAt = null;
  _inflight = null;
}

Future<List<ConnectivityResult>?> _connectivity() async {
  if (kIsWeb) return null;
  final now = _now();
  if (_cachedResult != null && _cachedAt != null && now.difference(_cachedAt!) < _cacheTtl) {
    return _cachedResult;
  }
  return _inflight ??= () async {
    try {
      final res = await _checkConnectivity();
      _cachedResult = res;
      _cachedAt = _now();
      return res;
    } catch (_) {
      return null;
    } finally {
      _inflight = null;
    }
  }();
}

/// 现在是不是 Wi-Fi（或有线）。仅在明确识别到允许的网络时放行。
Future<bool> onWifi() async {
  final c = await _connectivity();
  if (c == null) return false;
  return c.contains(ConnectivityResult.wifi) || c.contains(ConnectivityResult.ethernet);
}

/// 当前是否处于完全断网状态。查不出来时返回 false（保守放行，不误杀请求）。
Future<bool> isOffline() async {
  final c = await _connectivity();
  if (c == null || c.isEmpty) return false;
  return c.every((r) => r == ConnectivityResult.none);
}

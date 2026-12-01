import 'dart:async';

import 'package:dio/dio.dart';

final _listeners = Expando<Set<void Function(DioException)>>();

/// Dio 的 whenCancel 是一次性 Future。长期复用的令牌只注册一次回调，
/// 每个请求结束时通过返回的函数解除监听，使已完成请求及其响应可立即释放。
void Function() listenForCancel(CancelToken token, void Function(DioException) listener) {
  if (token.cancelError case final error?) {
    listener(error);
    return () {};
  }
  final callbacks = _listeners[token] ??= _attach(token);
  callbacks.add(listener);
  return () => callbacks.remove(listener);
}

Set<void Function(DioException)> _attach(CancelToken token) {
  final callbacks = <void Function(DioException)>{};
  unawaited(token.whenCancel.then((error) {
    final pending = callbacks.toList();
    callbacks.clear();
    for (final callback in pending) {
      callback(error);
    }
  }));
  return callbacks;
}

Future<T> waitWithCancel<T>(Future<T> task, CancelToken token, {void Function()? onCancel}) {
  final done = Completer<T>();
  final detach = listenForCancel(token, (error) {
    if (done.isCompleted) return;
    onCancel?.call();
    done.completeError(error);
  });
  unawaited(task.then<void>((result) {
    detach();
    if (!done.isCompleted) done.complete(result);
  }, onError: (Object error, StackTrace stack) {
    detach();
    if (!done.isCompleted) done.completeError(error, stack);
  }));
  return done.future;
}

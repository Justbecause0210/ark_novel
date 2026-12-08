import 'package:ark_novel/next/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('清理缓存会删离线章节：先弹确认框，取消就不清理', (tester) async {
    var cleared = 0;
    await tester.pumpWidget(StartupErrorApp(error: StateError('boom'), onClearCachesAndRetry: () async => cleared++));
    await tester.tap(find.text('清理缓存并重试'));
    await tester.pumpAndSettle();
    expect(find.text('清理缓存并重试？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(cleared, 0);

    await tester.tap(find.text('清理缓存并重试'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清理'));
    await tester.pumpAndSettle();
    expect(cleared, 1);
  });

  testWidgets('结束中断的恢复不删离线章节，不用确认', (tester) async {
    var ended = 0;
    await tester.pumpWidget(StartupErrorApp(error: StateError('boom'), hasPendingRestore: true, onClearCachesAndRetry: () async => ended++));
    await tester.tap(find.text('结束恢复并启动'));
    await tester.pumpAndSettle();
    expect(ended, 1);
  });
}

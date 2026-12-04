import 'package:ark_novel/next/reader/reader_body.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<(ReaderNav, List<String>)> openReader(WidgetTester tester, {required bool curl, bool preload = false}) async {
    tester.view.physicalSize = const Size(600, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final nav = ReaderNav();
    final events = <String>[];
    final text = List.generate(100, (i) => '第$i段，用于验证分页手势。').join('\n');
    final chapter = Chapter(text: text, images: const [], marks: const []);
    const style = TextStyle(fontSize: 18, height: 1.8);
    TextSpan span(int a, int b) => TextSpan(text: text.substring(a, b), style: style);
    await tester.pumpWidget(MaterialApp(
      home: PagedBody(
        chapter: chapter,
        spanOf: span,
        style: style,
        margin: 20,
        title: '本章',
        curl: curl,
        background: Colors.white,
        color: Colors.black,
        startOffset: 0,
        onOffset: (_) => events.add('offset'),
        onEnd: () => events.add('end'),
        onNext: () => events.add('next'),
        onPrev: () => events.add('prev'),
        onTurn: (dir, _, _) => events.add('turn $dir'),
        prevChapter: preload ? ChapterPeek(chapter: chapter, title: '上章', spanOf: span) : null,
        nextChapter: preload ? ChapterPeek(chapter: chapter, title: '下章', spanOf: span) : null,
        wrap: (w) => w,
        onTapZone: () {},
        onMark: (_) {},
        hasSelection: () => false,
        nav: nav,
      ),
    ));
    await tester.pumpAndSettle();
    expect(nav.page.value.$2, greaterThan(2));
    return (nav, events);
  }

  Future<TestGesture> dragOut(WidgetTester tester, int direction) async {
    final drag = await tester.startGesture(Offset(direction > 0 ? 560 : 40, 400));
    await drag.moveBy(Offset(-24.0 * direction, 0));
    await tester.pump();
    await drag.moveBy(Offset(-405.0 * direction, 0));
    await tester.pump(const Duration(milliseconds: 300));
    return drag;
  }

  testWidgets('普通分页动画中途按住，页码仍随画面更新，阅读位置等停稳后才保存', (tester) async {
    final (nav, events) = await openReader(tester, curl: false);
    final last = nav.page.value.$2 - 1;
    nav.toPage!(last - 1);
    await tester.pumpAndSettle();
    events.clear();
    final drag = await dragOut(tester, 1);
    expect(nav.page.value.$1, last);
    await drag.up();
    await tester.pump();
    final hold = await tester.startGesture(const Offset(300, 400));
    await tester.pump(const Duration(milliseconds: 200));
    expect(events, isEmpty);
    await hold.up();
    await tester.pumpAndSettle();
    final page = tester.widget<PageView>(find.byType(PageView)).controller!.page!;
    expect(page, isIn([last.toDouble(), (last - 1).toDouble()]));
    expect(nav.page.value.$1, page.round());
    expect(events, page.round() == last ? ['offset', 'end'] : isEmpty);
  });

  for (final curl in [false, true]) {
    testWidgets('预览末页后收回不会保存进度或标已读，停稳后才记录（curl=$curl）', (tester) async {
      final (nav, events) = await openReader(tester, curl: curl);
      nav.toPage!(nav.page.value.$2 - 2);
      await tester.pumpAndSettle();
      events.clear();
      final drag = await dragOut(tester, 1);
      expect(events, isEmpty);
      await drag.moveBy(const Offset(405, 0));
      await tester.pump(const Duration(milliseconds: 300));
      await drag.up();
      await tester.pumpAndSettle();
      expect(events, isEmpty);
      final forward = await dragOut(tester, 1);
      await forward.up();
      await tester.pumpAndSettle();
      expect(events, ['offset', 'end']);
    });

    for (final preload in [false, true]) {
      for (final direction in [-1, 1]) {
        testWidgets('跨章拖动收回和松手（curl=$curl, preload=$preload, dir=$direction）', (tester) async {
          final (nav, events) = await openReader(tester, curl: curl, preload: preload);
          final edge = direction > 0 ? nav.page.value.$2 - 1 : 0;
          nav.toPage!(edge);
          await tester.pumpAndSettle();
          events.clear();
          final drag = await dragOut(tester, direction);
          expect(events, isEmpty);
          await drag.moveBy(Offset(405.0 * direction, 0));
          await tester.pump(const Duration(milliseconds: 300));
          await drag.up();
          await tester.pumpAndSettle();
          expect(events.where((e) => e != 'offset' && e != 'end'), isEmpty);

          nav.toPage!(edge);
          await tester.pumpAndSettle();
          events.clear();
          final cancelled = await dragOut(tester, direction);
          await cancelled.moveBy(Offset(-240.0 * direction, 0));
          await tester.pump();
          await cancelled.cancel();
          await tester.pumpAndSettle();
          expect(events, isEmpty);
          expect(nav.page.value.$1, edge);
          final forward = await dragOut(tester, direction);
          expect(events, isEmpty);
          await forward.up();
          await tester.pumpAndSettle();
          expect(events, [preload ? 'turn $direction' : (direction > 0 ? 'next' : 'prev')]);
        });
      }
    }
  }
}

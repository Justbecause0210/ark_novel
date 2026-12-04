import 'package:ark_novel/next/reader/reader_body.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final paged in [true, false]) {
    testWidgets('${paged ? "分页" : "滚动"}模式下拉越线后系统取消，保留原书签', (t) async {
      var changes = 0;
      await t.pumpWidget(MaterialApp(
        home: Scaffold(body: PullBookmark(
          drag: paged,
          onPull: () => changes++,
          marked: () => true,
          color: Colors.black,
          top: 0,
          child: paged
              ? const ColoredBox(color: Colors.white, child: SizedBox.expand())
              : ListView(physics: const ClampingScrollPhysics(), children: const [SizedBox(height: 2000)]),
        )),
      ));
      final gesture = await t.startGesture(const Offset(100, 100));
      await gesture.moveBy(const Offset(0, 30));
      await gesture.moveBy(const Offset(0, 110));
      await t.pump();
      expect(find.text('松手取消书签'), findsOneWidget);
      await gesture.cancel();
      await t.pumpAndSettle();
      expect(changes, 0);
      expect(find.text('松手取消书签'), findsNothing);
    });
  }

  testWidgets('鼠标仅单独按下主键时触发阅读点击', (t) async {
    var taps = 0;
    await t.pumpWidget(MaterialApp(home: TapDetector(
      onTap: (_, _, _) {
        taps++;
        return true;
      },
      child: const SizedBox.expand(),
    )));
    for (final buttons in [kSecondaryMouseButton, kMiddleMouseButton, kPrimaryMouseButton | kSecondaryMouseButton]) {
      await t.tapAt(const Offset(100, 120), kind: PointerDeviceKind.mouse, buttons: buttons);
    }
    expect(taps, 0);
    await t.tapAt(const Offset(100, 120), kind: PointerDeviceKind.mouse);
    expect(taps, 1);
    await t.pumpAndSettle();
  });

  for (final curl in [true, false]) {
    testWidgets('${curl ? "仿真" : "滑动"}翻页动画中可立即反向拖回', (t) async {
      final c = Chapter(text: List.filled(180, '用于分页的正文').join('\n'), images: const [], marks: const []);
      final nav = ReaderNav();
      await t.pumpWidget(MaterialApp(home: PagedBody(
        chapter: c,
        spanOf: (a, b) => TextSpan(text: c.text.substring(a, b)),
        style: const TextStyle(fontSize: 18),
        margin: 20,
        title: '章节',
        curl: curl,
        background: Colors.white,
        color: Colors.black,
        startOffset: 0,
        onOffset: (_) {},
        onEnd: () {},
        onPrev: null,
        onNext: null,
        wrap: (child) => SelectionArea(child: child),
        onTapZone: () {},
        onMark: (_) {},
        hasSelection: () => false,
        nav: nav,
      )));
      await t.pumpAndSettle();
      await t.tapAt(const Offset(700, 200));
      await t.pumpAndSettle();
      expect(nav.page.value.$1, 1);
      await t.tapAt(const Offset(700, 200));
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      final drag = await t.startGesture(const Offset(250, 220));
      await drag.moveBy(const Offset(40, 0));
      await drag.moveBy(const Offset(340, 0));
      await drag.up();
      await t.pumpAndSettle();
      expect(nav.page.value.$1, 1);
    });
  }

  testWidgets('连续点翻后立即长按仍可选词', (t) async {
    var taps = 0;
    String? selection;
    await t.pumpWidget(MaterialApp(home: Scaffold(body: TapDetector(
      onTap: (_, _, _) {
        taps++;
        return true;
      },
      child: SelectionArea(
        onSelectionChanged: (s) => selection = s?.plainText,
        child: const Center(child: Text('reader')),
      ),
    ))));
    final word = find.text('reader');
    for (var i = 0; i < 3; i++) {
      await t.tap(word);
      await t.pump(const Duration(milliseconds: 70));
      expect(selection ?? '', isEmpty);
    }
    expect(taps, 3);
    await t.longPress(word);
    await t.pumpAndSettle();
    expect(selection, 'reader');
    expect(taps, 3);
  });
}

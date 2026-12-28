import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:ark_novel/next/cover_color.dart';
import 'package:ark_novel/next/image_cache.dart';

import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/shelf_spine.dart';
import 'package:ark_novel/next/spine/design.dart';
import 'package:ark_novel/next/spine/jacket.dart';
import 'package:ark_novel/next/widgets.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ShelfSpineLayout：平滑步进函数推开邻书不重叠，外侧书脊等距排列，几何命中精确', () {
    final m = ShelfSpineLayout.metrics(390, 420);
    expect(m.d, lessThanOrEqualTo(390 * 0.56 + 0.01));
    expect(m.ws, inInclusiveRange(38.0, 68.0));

    expect(ShelfSpineLayout.smoothStepB(0), 0);
    expect(ShelfSpineLayout.smoothStepB(1), 0.5);
    expect(ShelfSpineLayout.smoothStepB(-1), -0.5);
    expect(ShelfSpineLayout.smoothStepB(0.4), closeTo(-ShelfSpineLayout.smoothStepB(-0.4), 1e-9));

    final x0 = ShelfSpineLayout.centerX(0, m.ws, m.d, m.gap);
    final x1 = ShelfSpineLayout.centerX(1, m.ws, m.d, m.gap);
    final x2 = ShelfSpineLayout.centerX(2, m.ws, m.d, m.gap);
    expect(x0, 0);
    // 第 1 根书脊左边缘严格位于中央封面右边缘之外，留有缝隙
    expect(x1 - m.ws / 2, greaterThan(m.d / 2));
    // 第 2 根与第 1 根书脊间距恰好为 ws + gap
    expect(x2 - x1, closeTo(m.ws + m.gap, 1e-6));

    // 宽封面左右边缘附近都应命中当前书（0），右侧第 1 根书脊命中 1
    expect(ShelfSpineLayout.hitTest(localDx: 0, page: 0, count: 6, stageW: 1000, ws: m.ws, d: m.d, gap: m.gap), 0);
    expect(ShelfSpineLayout.hitTest(localDx: m.d * 0.45, page: 0, count: 6, stageW: 1000, ws: m.ws, d: m.d, gap: m.gap), 0);
    expect(ShelfSpineLayout.hitTest(localDx: x1, page: 0, count: 6, stageW: 1000, ws: m.ws, d: m.d, gap: m.gap), 1);
    expect(ShelfSpineLayout.hitTest(localDx: x2, page: 0, count: 6, stageW: 1000, ws: m.ws, d: m.d, gap: m.gap), 2);
    expect(ShelfSpineLayout.hitTest(localDx: -m.d * 2, page: 0, count: 6, stageW: 1000, ws: m.ws, d: m.d, gap: m.gap), isNull);

    final activePose = ShelfSpineLayout.pose(0, m.h, m.ws, m.d, m.gap);
    expect(activePose.o, 1.0);
    expect(activePose.rotY, closeTo(math.pi / 2, 1e-6));
    expect(activePose.coverShade, 0.0);
    expect(activePose.dy, 0.0);
    // 高窗口关掉继续阅读条后，上下安全留白充足且书高收束在上限内，不超出舞台上边界
    final tall = ShelfSpineLayout.metrics(1280, 680);
    expect(tall.h, lessThanOrEqualTo(380.0));
    expect(ShelfSpineLayout.stagePad(tall.h), greaterThanOrEqualTo(68.0));
    final spinePose = ShelfSpineLayout.pose(1, m.h, m.ws, m.d, m.gap);
    expect(spinePose.o, 0.0);
    expect(spinePose.rotY, 0.0);
    expect(spinePose.spineShade, 0.0);
  });

  final books = [
    const LibBook(aid: '1', title: '狼与香辛料', img: '', done: true),
    const LibBook(aid: '2', title: '86―不存在的战区―', img: ''),
    const LibBook(aid: '3', title: 'Re:从零开始的异世界生活超长书名测试标题', img: ''),
    const LibBook(aid: '4', title: '败北女角太多了！', img: ''),
  ];

  Widget shelf(
    List<LibBook> list, {
    Key? viewKey,
    double width = 390,
    double height = 620,
    Set<String> selected = const {},
    bool hero = true,
    bool preloadEnabled = true,
    String Function(LibBook)? coverOf,
    int Function(LibBook)? volumeCountOf,
    void Function(String)? log,
    String? initial,
    ValueChanged<String>? onFocus,
  }) => ProviderScope(
    child: MaterialApp(
      home: Scaffold(
        body: RepaintBoundary(
          key: const ValueKey('shelf-capture'),
          child: SizedBox(
            width: width,
            height: height,
            child: ShelfSpineView(
              key: viewKey,
              books: list,
              initialAid: initial,
              onFocusChanged: onFocus,
              selected: selected,
              heroEnabled: hero,
              preloadEnabled: preloadEnabled,
              coverOf: coverOf ?? (_) => '',
              badgeOf: (_) => null,
              subtitleOf: (b) => 'sub-${b.aid}',
              actionOf: (b) => b.aid == '1' ? (label: '继续读', cid: '101') : (label: '开始读', cid: null),
              unreadOf: (b) => b.aid == '2' ? 3 : 0,
              volumeCountOf: volumeCountOf,
              onOpen: (b) => log?.call('open ${b.aid}'),
              onRead: (b, cid) => log?.call('read ${b.aid} $cid'),
              onToggleSelect: (b) => log?.call('toggle ${b.aid}'),
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('快拖离开预热范围后跳过迟到封面的解码，反向拖回时仍会预热', (t) async {
    const url = 'https://example.com/preload.jpg';
    final store = _DelayedCoverStore();
    final books = List.generate(10, (i) => LibBook(aid: '$i', title: '书 $i', img: i == 2 ? url : ''));
    await t.pumpWidget(ProviderScope(
      overrides: [imageStoreProvider.overrideWithValue(store), coverColorProvider(url).overrideWith((_) async => Colors.grey)],
      child: shelf(books, coverOf: (b) => b.img),
    ));
    await t.pump();
    final pc = t.widget<PageView>(find.byType(PageView)).controller!;
    expect(store.loads, 1);
    pc.jumpToPage(8);
    await t.pump();
    final before = store.peeks;
    store.finishLoad();
    await t.pump();
    expect(store.peeks, before, reason: '已经离开的封面不应再交给解码器');
    pc.jumpToPage(0);
    await t.pump();
    await t.pump();
    expect(store.loads, 2);
    expect(store.peeks, greaterThan(before));
  });

  testWidgets('切走分类后跳过迟到的预热，切回来后恢复相邻封面预热', (t) async {
    const url = 'https://example.com/inactive.jpg';
    final store = _DelayedCoverStore();
    final active = ValueNotifier(true);
    addTearDown(active.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [imageStoreProvider.overrideWithValue(store), coverColorProvider(url).overrideWith((_) async => Colors.grey)],
      child: ValueListenableBuilder<bool>(
        valueListenable: active,
        builder: (_, enabled, _) => shelf(books, preloadEnabled: enabled, coverOf: (b) => b.aid == '3' ? url : ''),
      ),
    ));
    await t.pump();
    expect(store.loads, 1);
    active.value = false;
    await t.pump();
    store.finishLoad();
    await t.pump();
    expect(store.peeks, 0);
    active.value = true;
    await t.pump();
    await t.pump();
    expect(store.loads, 2);
    expect(store.peeks, greaterThan(0));
  });

  testWidgets('选中的书在竖插、翻转和展开时都只显示一个勾选标记', (tester) async {
    await tester.pumpWidget(shelf(books, width: 800, initial: '2', selected: {'1', '2', '3'}));
    await tester.pumpAndSettle();
    final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
    for (final page in [1.0, 1.4, 1.5, 1.6, 2.0]) {
      pc.jumpTo(page * pc.position.viewportDimension * pc.viewportFraction);
      await tester.pump();
      for (final b in books) {
        final marks = find.descendant(of: find.byKey(ValueKey('spine-book-${b.aid}')), matching: find.byIcon(Icons.check_rounded));
        expect(marks, b.aid == '4' ? findsNothing : findsOneWidget);
      }
    }
  });

  testWidgets('书脊拖动半个封面切换一本，慢拖就近停靠，轻拨逐本，快划最多再滑四本', (tester) async {
    final many = List.generate(12, (i) => LibBook(aid: '$i', title: '书 $i', img: ''));
    await tester.pumpWidget(shelf(many, initial: '5'));
    await tester.pumpAndSettle();
    final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
    final stage = find.byKey(const ValueKey('shelf-spine-stage'));
    final m = ShelfSpineLayout.metrics(390, 620 - ShelfSpineLayout.infoHeight(1));
    expect(pc.position.viewportDimension * pc.viewportFraction, closeTo(m.d / 2, 0.1));

    await tester.timedDrag(stage, Offset(-m.d * 0.2, 0), const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(pc.page, closeTo(5, 0.01));

    for (final direction in [-1, 1]) {
      for (final speed in [300.0, 1400.0, 4000.0]) {
        pc.jumpToPage(5);
        await tester.pumpAndSettle();
        await tester.fling(stage, Offset(direction * 100.0, 0), speed);
        final released = pc.page!;
        await tester.pumpAndSettle();
        final first = direction < 0 ? released.floor() + 1 : released.ceil() - 1;
        final booksPassed = (pc.page! - first) * -direction + 1;
        if (speed == 300) {
          expect(booksPassed, closeTo(1, 0.01));
        } else if (speed == 1400) {
          expect(booksPassed, inInclusiveRange(2, 3));
        } else {
          expect(booksPassed, closeTo(4, 0.01));
        }
      }
    }
  });

  Finder activeHero() => find.descendant(
    of: find.byWidgetPredicate((w) => w is HeroMode && w.enabled),
    matching: find.byType(Hero),
  );

  testWidgets('两侧都保留书脊遮挡，封面从窄边连续展开', (tester) async {
    await tester.pumpWidget(shelf(books, width: 390, initial: '2'));
    await tester.pumpAndSettle();
    final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
    final step = pc.position.viewportDimension * pc.viewportFraction;
    final cover = find.descendant(of: find.byKey(const ValueKey('spine-book-2')), matching: find.byType(CoverImage));
    Future<double> widthAt(double page) async {
      pc.jumpTo(page * step);
      await tester.pump();
      if (cover.evaluate().isEmpty) return 0;
      final box = tester.renderObject<RenderBox>(cover);
      return box.localToGlobal(box.size.centerRight(Offset.zero)).dx - box.localToGlobal(box.size.centerLeft(Offset.zero)).dx;
    }

    expect(await widthAt(.1), 0);
    var previous = 0.0;
    for (final fraction in [for (int i = 21; i <= 50; i++) i / 200, .35, .5, .7, .9, 1.0]) {
      final fromLeft = await widthAt(2 - fraction);
      final fromRight = await widthAt(fraction);
      expect(fromLeft, closeTo(fromRight, .1), reason: '展开进度 $fraction');
      expect(fromRight, greaterThanOrEqualTo(previous));
      if (fraction <= .25) expect(fromRight - previous, lessThan(3), reason: '展开进度 $fraction');
      if (fraction == .25) expect(fromRight, greaterThan(0));
      previous = fromRight;
    }
  });

  testWidgets('翻转全程按四角投影给相邻书留空，命中位置与看到的书一致', (tester) async {
    await tester.pumpWidget(shelf(books, width: 800, initial: '2'));
    await tester.pumpAndSettle();
    final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
    final step = pc.position.viewportDimension * pc.viewportFraction;
    final stage = tester.getRect(find.byKey(const ValueKey('shelf-spine-stage')));
    final m = ShelfSpineLayout.metrics(stage.width, stage.height);
    for (int n = 0; n <= 32; n++) {
      final page = 1 + n / 32;
      pc.jumpTo(page * step);
      await tester.pump();
      var right = double.negativeInfinity;
      for (final (i, book) in books.indexed) {
        final faces = find.descendant(
          of: find.byKey(ValueKey('spine-book-${book.aid}')),
          matching: find.byWidgetPredicate((w) => w is IllustratedSpine || w is CoverImage),
        );
        final xs = <double>[];
        for (final box in tester.renderObjectList<RenderBox>(faces)) {
          final rect = Offset.zero & box.size;
          for (final corner in [rect.topLeft, rect.bottomLeft, rect.topRight, rect.bottomRight]) {
            xs.add(box.localToGlobal(corner).dx - stage.center.dx);
          }
        }
        final left = xs.reduce(math.min);
        expect(left - right, greaterThan(2), reason: '进度 $page，第 ${i + 1} 本');
        right = xs.reduce(math.max);
        for (final dx in [left + 1, right - 1]) {
          expect(ShelfSpineLayout.hitTest(localDx: dx, page: page, count: books.length, stageW: stage.width, ws: m.ws, d: m.d, gap: m.gap), i);
        }
      }
    }
  });

  testWidgets('翻到不同角度时装订边从顶到底不透底，外侧保留圆角', (tester) async {
    await tester.pumpWidget(shelf(books));
    await tester.pumpAndSettle();
    final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
    final step = pc.position.viewportDimension * pc.viewportFraction;
    final book = find.byKey(const ValueKey('spine-book-1'));
    final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('shelf-capture')));
    const scale = 3.0;
    for (final page in [.38, .5, .62]) {
      pc.jumpTo(page * step);
      await tester.pump();
      RenderBox face(Type type) => tester.renderObject(find.descendant(of: book, matching: find.byType(type)));
      final cover = face(CoverImage), spine = face(IllustratedSpine);
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: scale);
        final pixels = (await image.toByteData())!;
        final stride = image.width;
        image.dispose();
        int alpha(RenderBox face, double x, double y) {
          final p = face.localToGlobal(Offset(x, y), ancestor: boundary) * scale;
          return pixels.getUint8((p.dy.floor() * stride + p.dx.floor()) * 4 + 3);
        }

        final h = cover.size.height;
        for (final y in [.75, h / 4, h / 2, h * .75, h - .75]) {
          expect(alpha(cover, 0, y), greaterThanOrEqualTo(245), reason: '进度 $page，装订边高度 $y');
        }
        expect(alpha(spine, .3, .3), lessThan(100));
        expect(alpha(cover, cover.size.width - .3, .3), lessThan(100));
      });
    }
  });

  testWidgets('翻过中点和原路拖回时，封面与书脊保持挂载', (tester) async {
    await tester.pumpWidget(shelf(books, width: 390));
    await tester.pumpAndSettle();
    final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
    final step = pc.position.viewportDimension * pc.viewportFraction;
    final book = find.byKey(const ValueKey('spine-book-1'));
    Element face(Type type) => tester.element(find.descendant(of: book, matching: find.byType(type)));
    pc.jumpTo(.47 * step);
    await tester.pump();
    final image = face(NetImage), spine = face(IllustratedSpine);
    for (final fraction in [.51, .66, .49]) {
      pc.jumpTo(fraction * step);
      await tester.pump();
      expect(tester.widget<Hero>(activeHero()).tag, fraction > .5 ? 'vols:2' : 'vols:1');
      expect(face(NetImage), same(image));
      expect(face(IllustratedSpine), same(spine));
    }
  });

  testWidgets('书脊方向键按住连续切书，松开后停在最后一本目标书', (tester) async {
    await tester.pumpWidget(shelf(books, width: 800));
    await tester.pumpAndSettle();
    final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
    const key = LogicalKeyboardKey.arrowRight;
    await tester.sendKeyDownEvent(key);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(pc.page!, inExclusiveRange(0.1, 0.5));
    expect(tester.widget<Hero>(activeHero()).tag, 'vols:1');
    await tester.pump(const Duration(milliseconds: 205));
    await tester.pump();
    expect(pc.page, 1);
    expect(tester.widget<Hero>(find.byType(Hero)).tag, 'vols:2');
    await tester.sendKeyRepeatEvent(key);
    await tester.pump(const Duration(milliseconds: 200));
    expect(pc.page!, inExclusiveRange(1.5, 2.0));
    expect(tester.widget<Hero>(activeHero()).tag, 'vols:3');
    final nearest = pc.page!.round();
    await tester.sendKeyUpEvent(key);
    await tester.pumpAndSettle();
    expect(pc.page, nearest);
    expect(find.byType(Hero), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(pc.page, 1);
  });

  testWidgets('快速连按后反向，从当前画面退回，不追赶排队的目标', (tester) async {
    await tester.pumpWidget(shelf(books, width: 800));
    await tester.pumpAndSettle();
    final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final before = pc.page!;
    expect(before, inExclusiveRange(0, 1));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    expect(pc.page, closeTo(before, 0.001));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(pc.page, lessThan(before));
    await tester.pumpAndSettle();
    expect(pc.page, 0);
  });

  testWidgets('收回一半时按住，保留这一帧封面角度，取消触摸后就近展开', (tester) async {
    await tester.pumpWidget(shelf(books, width: 800));
    await tester.pumpAndSettle();
    final stage = tester.getRect(find.byKey(const ValueKey('shelf-spine-stage')));
    final m = ShelfSpineLayout.metrics(800, 620 - ShelfSpineLayout.infoHeight(1));
    final face = find.descendant(of: find.byKey(const ValueKey('spine-book-1')), matching: find.byKey(const ValueKey('cover')));
    await tester.tapAt(stage.center + Offset(ShelfSpineLayout.centerX(3, m.ws, m.d, m.gap), 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 65));
    final matrix = tester.widget<Transform>(face).transform.clone();
    final finger = await tester.startGesture(stage.center);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<Transform>(face).transform, matrix);
    await finger.cancel();
    await tester.pumpAndSettle();
    expect(tester.widget<PageView>(find.byType(PageView)).controller!.page, 0);
    expect(tester.widget<Hero>(find.byType(Hero)).tag, 'vols:1');
  });

  for (final drag in [false, true]) {
    testWidgets('平移中按住冻结位置和封面，再${drag ? '接手拖动' : '选择按下的书'}', (tester) async {
      final opened = <String>[];
      await tester.pumpWidget(shelf(books, width: 800, log: opened.add));
      await tester.pumpAndSettle();
      final stage = tester.getRect(find.byKey(const ValueKey('shelf-spine-stage')));
      final m = ShelfSpineLayout.metrics(800, 620 - ShelfSpineLayout.infoHeight(1));
      final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
      await tester.tapAt(stage.center + Offset(ShelfSpineLayout.centerX(3, m.ws, m.d, m.gap), 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 145));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 130));
      final before = pc.page!;
      expect(before, inExclusiveRange(0.5, 2));
      final finger = await tester.startGesture(stage.center + Offset((1 - before) * (m.ws + m.gap), 0));
      await tester.pump(const Duration(milliseconds: 650));
      expect(opened, isEmpty);
      expect(pc.page, closeTo(before, 0.001));
      expect(find.byType(Hero), findsNothing);
      if (drag) {
        await finger.moveBy(const Offset(45, 0));
        await tester.pump();
        await finger.moveBy(const Offset(65, 0));
        await tester.pump(const Duration(milliseconds: 150));
        expect(pc.page, lessThan(before));
        expect(activeHero(), findsOneWidget);
      }
      await finger.up();
      await tester.pumpAndSettle();
      expect(pc.page, drag ? lessThanOrEqualTo(1) : 1);
      expect(opened, isEmpty);
      expect(find.byType(Hero), findsOneWidget);
    });
  }

  testWidgets('方向键按到书架尽头时末本封面已展开', (tester) async {
    await tester.pumpWidget(shelf(books, initial: '3'));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(tester.widget<PageView>(find.byType(PageView)).controller!.page, 3);
    expect(tester.widget<Hero>(find.byType(Hero)).tag, 'vols:4');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(find.byType(Hero), findsOneWidget);
  });

  testWidgets('Command 点远处书脊加入选择，整架移到目标后才翻开', (tester) async {
    final actions = <String>[];
    final focused = <String>[];
    await tester.pumpWidget(shelf(books, width: 800, log: actions.add, onFocus: focused.add));
    await tester.pumpAndSettle();
    final stage = tester.getRect(find.byKey(const ValueKey('shelf-spine-stage')));
    final m = ShelfSpineLayout.metrics(800, 620 - ShelfSpineLayout.infoHeight(1));
    final offset = ShelfSpineLayout.centerX(3, m.ws, m.d, m.gap);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.tapAt(stage.center + Offset(offset, 0));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    final pc = tester.widget<PageView>(find.byType(PageView)).controller!;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 75));
    expect(pc.page, 0);
    await tester.pump(const Duration(milliseconds: 70));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 145));
    expect(pc.page!, inExclusiveRange(0.5, 2.5));
    expect(find.byType(Hero), findsNothing);
    await tester.pump(const Duration(milliseconds: 160));
    expect(pc.page, 3);
    expect(find.byType(Hero), findsNothing);
    await tester.pumpAndSettle();
    expect(find.byType(Hero), findsOneWidget);
    expect(actions, ['toggle 4']);
    expect(focused.last, '4');
    expect(tester.widget<PageView>(find.byType(PageView)).controller!.page, 3);
  });

  testWidgets('ShelfSpineView：点侧面书脊抽出到中间，再点展开封面打开，长按多选，底部不跳动', (tester) async {
    final log = <String>[];
    String? focused;
    await tester.pumpWidget(shelf(books, log: log.add, onFocus: (aid) => focused = aid));
    await tester.pumpAndSettle();

    expect(find.text('狼与香辛料'), findsOneWidget);
    expect(find.byKey(const ValueKey('shelf-spine-dots')), findsOneWidget);
    final infoBefore = tester.getRect(find.byKey(const ValueKey('shelf-spine-info')));
    final buttonBefore = tester.getRect(find.text('继续读'));

    await tester.tap(find.text('继续读'));
    expect(log, ['read 1 101']);

    // 点右侧书脊：抽出第 2 本到中间，不触发打开
    final stage = tester.getRect(find.byKey(const ValueKey('shelf-spine-stage')));
    final m = ShelfSpineLayout.metrics(390, 620 - ShelfSpineLayout.infoHeight(1.0));
    final spine1X = stage.center.dx + ShelfSpineLayout.centerX(1, m.ws, m.d, m.gap);
    await tester.tapAt(Offset(spine1X, stage.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('86―不存在的战区―'), findsOneWidget);
    expect(focused, '2');
    expect(log, ['read 1 101']);
    expect(tester.getRect(find.byKey(const ValueKey('shelf-spine-info'))), infoBefore);
    expect(tester.getRect(find.text('开始读')).center.dy, buttonBefore.center.dy);

    // 点中央展开封面（偏右侧边缘也应命中第 2 本）：打开分卷页
    await tester.tapAt(Offset(stage.center.dx + m.d * 0.35, stage.center.dy));
    expect(log.last, 'open 2');

    // 长按中央封面触发多选
    await tester.longPressAt(stage.center);
    expect(log.last, 'toggle 2');
  });

  const platforms = TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.android, TargetPlatform.iOS});
  testWidgets('书脊轻微倾斜，翻书键紧邻指示点，切换后仍能续读和打开书籍', (tester) async {
    final log = <String>[];
    final touch = defaultTargetPlatform != TargetPlatform.macOS;
    await tester.pumpWidget(shelf(books, width: touch ? 320 : 800, log: log.add));
    await tester.pumpAndSettle();
    final prev = find.byKey(const ValueKey('shelf-spine-prev'));
    final next = find.byKey(const ValueKey('shelf-spine-next'));
    final dots = tester.getRect(find.byKey(const ValueKey('shelf-spine-dots')));
    final left = tester.getRect(prev);
    final right = tester.getRect(next);
    expect(left.center.dy, closeTo(dots.center.dy, 1));
    expect(right.center.dy, closeTo(dots.center.dy, 1));
    expect(dots.left - left.right, inInclusiveRange(0, 24));
    expect(right.left - dots.right, inInclusiveRange(0, 24));
    expect(tester.widget<IconButton>(prev).onPressed, isNull);
    if (touch) expect(right.shortestSide, greaterThanOrEqualTo(kMinInteractiveDimension));

    final hero = find.byType(Hero);
    final topEdge = tester.getTopRight(hero) - tester.getTopLeft(hero);
    expect(topEdge.direction, inExclusiveRange(-0.035, -0.01));
    expect(find.bySubtype<FilledButton>(), findsOneWidget);
    await tester.tap(find.text('继续读'));
    await tester.tap(next);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始读'));
    expect(log, ['read 1 101', 'open 2']);
    expect(tester.getRect(next), right);
    await tester.tap(prev);
    await tester.pumpAndSettle();
    expect(find.text('狼与香辛料'), findsOneWidget);
  }, variant: platforms);

  testWidgets('手机和桌面书脊均使用本地插画及封面配色，不加载额外缩略图', (tester) async {
    const url = 'https://example.com/snow.jpg';
    await tester.pumpWidget(ProviderScope(
      overrides: [coverColorProvider(url).overrideWith((_) async => Colors.blue)],
      child: shelf(books.take(2).toList(), coverOf: (b) => b.aid == '2' ? url : ''),
    ));
    await tester.pumpAndSettle();
    final spine = find.byKey(const ValueKey('spine-book-2'));
    expect(spine, findsOneWidget);
    expect(find.descendant(of: spine, matching: find.byType(CoverImage)), findsNothing);
    final jacket = tester.widget<IllustratedSpine>(find.descendant(of: spine, matching: find.byType(IllustratedSpine)));
    expect(jacket.design, spineDesign(aid: '2', title: books[1].title, cover: Colors.blue));
    expect(jacket.unread, isTrue);
  }, variant: platforms);

  testWidgets('放大文字时卷标对齐，多选时保持书架位置', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    Widget scaledShelf(Set<String> selected) =>
        shelf(books, width: 420, height: 430, initial: '3', selected: selected, volumeCountOf: (b) => b.aid == '2' ? 123 : 8);
    await tester.pumpWidget(scaledShelf({}));
    await tester.pumpAndSettle();
    final info = find.byKey(const ValueKey('shelf-spine-info'));
    final before = tester.getRect(info);
    final unread = tester.getCenter(find.text('123卷'));
    final read = tester.getCenter(find.text('8卷'));
    expect(unread.dy, closeTo(read.dy, 0.5));
    await tester.pumpWidget(scaledShelf({'3'}));
    await tester.pumpAndSettle();
    expect(find.text('已选中'), findsOneWidget);
    expect(tester.getRect(info), before);
    expect(tester.takeException(), isNull);
  }, variant: platforms);

  testWidgets('桌面小窗扣除工具栏后只剩 320 高度时，保留书本高度且可直接续读', (tester) async {
    final log = <String>[];
    await tester.pumpWidget(shelf(books, width: 460, height: 320, initial: '1', log: log.add));
    await tester.pumpAndSettle();
    final book = find.byKey(const ValueKey('spine-book-2'));
    expect(tester.getSize(book).height, greaterThanOrEqualTo(160));
    expect(tester.getBottomLeft(find.bySubtype<FilledButton>()).dy, lessThanOrEqualTo(320));
    await tester.tap(find.text('继续读'));
    expect(log, ['read 1 101']);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('手机窄屏可点满排页码，横屏能滑动切书、滚动到续读按钮', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final log = <String>[];
    final nine = [...books, for (var i = 5; i <= 9; i++) LibBook(aid: '$i', title: '书 $i', img: '')];
    await tester.pumpWidget(shelf(nine, width: 280, height: 480, log: log.add));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('shelf-spine-dot-1')));
    await tester.pumpAndSettle();
    expect(find.text('sub-2'), findsOneWidget);

    await tester.pumpWidget(shelf(nine, width: 640, height: 240, log: log.add));
    await tester.pumpAndSettle();
    expect(find.text('sub-2'), findsOneWidget);
    final stage = find.byKey(const ValueKey('shelf-spine-stage'));
    await tester.timedDrag(stage, const Offset(75, 0), const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(find.text('sub-1'), findsOneWidget);
    await tester.drag(stage, const Offset(0, -160));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续读'));
    expect(log, ['read 1 101']);
    expect(tester.takeException(), isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('手机使用大字体查看数百本书时，页码旁保留可拖动的滑块', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final many = [for (var i = 0; i < 500; i++) LibBook(aid: 'm$i', title: '书 $i', img: '')];
    await tester.pumpWidget(shelf(many, width: 320, height: 560, initial: 'm499'));
    await tester.pumpAndSettle();
    final slider = find.byKey(const ValueKey('shelf-spine-slider'));
    expect(find.text('500 / 500'), findsOneWidget);
    expect(tester.getSize(find.text('书 499')).height, greaterThanOrEqualTo(48));
    expect(tester.getSize(slider).width, greaterThanOrEqualTo(kMinInteractiveDimension));
    await tester.tapAt(tester.getCenter(slider));
    await tester.pumpAndSettle();
    expect(find.text('500 / 500'), findsNothing);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('书脊在窄窗下保留滑块和首尾状态，单本书隐藏导航', (tester) async {
    final many = [for (var i = 0; i < 20; i++) LibBook(aid: 'm$i', title: '书 $i', img: '')];
    await tester.pumpWidget(shelf(many, width: 360, height: 390, initial: 'm19'));
    await tester.pumpAndSettle();
    final next = find.byKey(const ValueKey('shelf-spine-next'));
    final slider = find.byKey(const ValueKey('shelf-spine-slider'));
    expect(tester.widget<IconButton>(next).onPressed, isNull);
    expect(tester.getCenter(next).dy, closeTo(tester.getCenter(slider).dy, 1));
    expect(find.text('20 / 20'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('shelf-spine-prev')));
    await tester.pumpAndSettle();
    expect(find.text('19 / 20'), findsOneWidget);
    await tester.pumpWidget(shelf([books.first], width: 800));
    await tester.pumpAndSettle();
    expect(next, findsNothing);
    expect(slider, findsNothing);
    expect(find.text('继续读'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: platforms);

  testWidgets('ShelfSpineView：宽屏显示左右箭头，支持桌面悬停抬升与封面倾转、停稳自动停帧', (tester) async {
    await tester.pumpWidget(shelf(books, width: 1080, height: 720));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('shelf-spine-prev')), findsOneWidget);
    expect(find.byKey(const ValueKey('shelf-spine-next')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('shelf-spine-next')));
    await tester.pumpAndSettle();
    expect(find.text('86―不存在的战区―'), findsOneWidget);

    final stage = tester.getRect(find.byKey(const ValueKey('shelf-spine-stage')));
    final m = ShelfSpineLayout.metrics(1080, 720 - ShelfSpineLayout.infoHeight(1.0));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: stage.center);
    addTearDown(mouse.removePointer);

    // 悬停中央封面偏右上方触发 3D 倾转
    await mouse.moveTo(Offset(stage.center.dx + 45, stage.center.dy - 35));
    await tester.pumpAndSettle();

    // 悬停右侧书脊触发上抽抬升
    final spineRight = stage.center.dx + ShelfSpineLayout.centerX(1, m.ws, m.d, m.gap);
    await mouse.moveTo(Offset(spineRight, stage.center.dy));
    await tester.pumpAndSettle();

    // 移出舞台后归位停帧
    await mouse.moveTo(Offset(stage.right + 100, stage.bottom + 100));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('ShelfSpineView：Hero 仅绑定当前书、多选与滑块、减弱动态和矮窗均正常', (tester) async {
    await tester.pumpWidget(shelf(books, hero: false));
    await tester.pumpAndSettle();
    final heroes = tester.widgetList<Hero>(find.byType(Hero, skipOffstage: false)).toList();
    expect(heroes.map((h) => h.tag), ['vols:1']);
    expect(tester.widget<HeroMode>(find.ancestor(of: find.byType(Hero), matching: find.byType(HeroMode)).first).enabled, isFalse);

    // 书多时显示滑块，并停在 initialAid 指定的那本
    final many = [for (var i = 0; i < 20; i++) LibBook(aid: 'm$i', title: '书 $i', img: '')];
    await tester.pumpWidget(shelf(many, viewKey: const ValueKey('many'), initial: 'm5'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shelf-spine-slider')), findsOneWidget);
    expect(find.text('6 / 20'), findsOneWidget);

    // 减弱动态直接切书且 info 内无 SlideTransition
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(390, 620), disableAnimations: true),
        child: shelf(books),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('shelf-spine-dot-3')));
    await tester.pump();
    expect(find.text('败北女角太多了！'), findsOneWidget);
    expect(find.descendant(of: find.byKey(const ValueKey('shelf-spine-info')), matching: find.byType(SlideTransition)), findsNothing);

    // 矮窗超屏不溢出、可滚动
    await tester.pumpWidget(shelf(books, width: 390, height: 260));
    await tester.pumpAndSettle();
    final scrollView = tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView));
    expect(scrollView.physics, isA<ClampingScrollPhysics>());
    expect(tester.takeException(), isNull);
  });

  testWidgets('ShelfSpineView：内层 CoverImage 无二次圆角，开启无障碍快速切书语义稳定', (tester) async {
    final handle = tester.ensureSemantics();
    try {
      final many = [for (var i = 0; i < 30; i++) LibBook(aid: 's$i', title: '测试轻小说 $i', img: '')];
      await tester.pumpWidget(shelf(many, width: 1080, height: 720));
      await tester.pumpAndSettle();

      // 封面由外层统一装帧，避免内层再次裁切造成露边
      final covers = tester.widgetList<CoverImage>(find.byType(CoverImage));
      expect(covers, isNotEmpty);
      for (final c in covers) {
        expect(c.framed, isFalse);
      }

      // 连续高频点击与滑块拖动下无障碍语义树不异常、当前书语义标签同步更新
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.byKey(const ValueKey('shelf-spine-next')));
        await tester.pump(const Duration(milliseconds: 24));
      }
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('测试轻小说 1'), findsAtLeastNWidgets(1));

      final slider = tester.widget<Slider>(find.byKey(const ValueKey('shelf-spine-slider')));
      for (final v in [10.0, 20.0, 29.0, 0.0, 14.0]) {
        slider.onChanged?.call(v);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('测试轻小说 14'), findsAtLeastNWidgets(1));
      expect(tester.takeException(), isNull);
    } finally {
      handle.dispose();
    }
  });

  testWidgets('ShelfSpineView：仅 3 本书宽屏停在中间时点击左右两侧书脊均可准确切换，封面无浅白底衬', (tester) async {
    tester.view.physicalSize = const Size(1080, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final three = books.take(3).toList();
    final log = <String>[];
    String? focused;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1080,
              height: 720,
              child: ShelfSpineView(
                books: three,
                initialAid: '2',
                onFocusChanged: (aid) => focused = aid,
                selected: const {},
                heroEnabled: true,
                coverOf: (b) => 'https://example.com/${b.aid}.jpg',
                badgeOf: (_) => null,
                subtitleOf: (b) => 'sub-${b.aid}',
                actionOf: (_) => (label: '继续读', cid: '101'),
                onOpen: (b) => log.add('open ${b.aid}'),
                onRead: (_, _) {},
                onToggleSelect: (b) => log.add('toggle ${b.aid}'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 封面显式指定底色，不再落回浅白 surfaceContainer
    for (final c in tester.widgetList<CoverImage>(find.byType(CoverImage))) {
      expect(c.backgroundColor, isNotNull);
    }

    final stage = tester.getRect(find.byKey(const ValueKey('shelf-spine-stage')));
    final m = ShelfSpineLayout.metrics(1080, 720 - ShelfSpineLayout.infoHeight(1.0));

    // 点左侧第 1 本书脊（位于 PageView 窄页范围之外的 padEnds 区）-> 切到第 1 本
    final leftSpineX = stage.center.dx + ShelfSpineLayout.centerX(-1, m.ws, m.d, m.gap);
    await tester.tapAt(Offset(leftSpineX, stage.center.dy));
    await tester.pumpAndSettle();
    expect(focused, '1');
    expect(find.text('狼与香辛料'), findsOneWidget);

    // 停在第 1 本时点封面左外侧边缘也能正常打开，不会落空
    await tester.tapAt(Offset(stage.center.dx - m.d * 0.4, stage.center.dy));
    expect(log, ['open 1']);

    // 点右侧最外侧第 3 本书脊（r = +2）-> 直接切到第 3 本
    final thirdSpineX = stage.center.dx + ShelfSpineLayout.centerX(2, m.ws, m.d, m.gap);
    await tester.tapAt(Offset(thirdSpineX, stage.center.dy));
    await tester.pumpAndSettle();
    expect(focused, '3');
  });
}

class _DelayedCoverStore extends Fake implements ImageStore {
  final ready = Completer<Uint8List>();
  int loads = 0, peeks = 0;
  Uint8List? bytes;

  void finishLoad() {
    bytes = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==');
    ready.complete(bytes);
  }

  @override
  Future<Uint8List> load(String rawUrl) {
    loads++;
    return ready.future;
  }

  @override
  Uint8List? peek(String rawUrl) {
    peeks++;
    return bytes;
  }

  @override
  Uint8List? peekThumb(String rawUrl) => null;

  @override
  Future<Uint8List> loadThumb(String rawUrl, {bool lowPriority = false, bool forceRetry = false, bool skipSr = false}) => Completer<Uint8List>().future;

  @override
  void cancelThumb(String rawUrl) {}
}

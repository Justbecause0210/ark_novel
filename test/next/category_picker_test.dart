import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/pages/categories_page.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _default = '默认（不分类）';
const _platforms = TargetPlatformVariant({TargetPlatform.android, TargetPlatform.macOS, TargetPlatform.windows});

Future<BuildContext> _app(WidgetTester tester, {Size size = const Size(390, 844), double scale = 1}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    builder: (context, child) => MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
    home: const Scaffold(),
  ));
  return tester.element(find.byType(Scaffold));
}

List<LibCategory> _categories(int count) => [for (var i = 0; i < count; i++) LibCategory('id$i', '分类 $i')];

Future<void> _press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

Future<void> _tabToCategory(WidgetTester tester, List<LibCategory> cats, int index) async {
  await _press(tester, LogicalKeyboardKey.tab); // 默认
  for (var i = 0; i <= index; i++) {
    await _press(tester, LogicalKeyboardKey.tab);
  }
  expect(tester.getSemantics(find.text(cats[index].name).hitTestable()), isSemantics(isFocused: true));
}

void main() {
  testWidgets('少量分类按内容收起，同名分类独立勾选，取消后重开仍按初始值显示', (tester) async {
    final context = await _app(tester);
    const cats = [LibCategory('a', '同名'), LibCategory('b', '同名')];
    const initial = ['b'];
    final cancelled = pickCategories(context, cats, initial);
    await tester.pumpAndSettle();
    final rows = find.byType(CheckboxListTile);
    List<bool?> values() => tester.widgetList<CheckboxListTile>(rows).map((tile) => tile.value).toList();
    expect(values(), [false, false, true]);
    expect(tester.getSize(find.byType(Scrollable)).height, tester.getRect(rows.last).bottom - tester.getRect(rows.first).top);
    await tester.tap(find.text('同名').first);
    await tester.pumpAndSettle();
    expect(values(), [false, true, true]);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await cancelled, isNull);

    final cleared = pickCategories(tester.element(find.byType(Scaffold)), cats, initial);
    await tester.pumpAndSettle();
    expect(values(), [false, false, true]);
    await tester.tap(find.text(_default));
    await tester.pumpAndSettle();
    expect(values(), [true, false, false]);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(await cleared, isEmpty);
  });

  testWidgets('长列表首尾来回滚动后仍按分类原顺序提交', (tester) async {
    final context = await _app(tester);
    final cats = _categories(128);
    final result = pickCategories(context, cats, ['id124', 'id2']);
    await tester.pumpAndSettle();
    final confirm = tester.getRect(find.text('确定'));
    await tester.tap(find.text('分类 0'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('分类 127').hitTestable(), 450);
    await tester.pumpAndSettle();
    expect(find.text('分类 0').hitTestable(), findsNothing);
    expect(tester.getRect(find.text('确定')), confirm);
    await tester.tap(find.text('分类 127'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text(_default).hitTestable(), -450);
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(find.widgetWithText(CheckboxListTile, '分类 0')).value, isTrue);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(await result, ['id0', 'id2', 'id124', 'id127']);
  });

  testWidgets('小屏大字号的长分类名可以换行，旋转后仍能清空屏外选项和确认', (tester) async {
    final context = await _app(tester, size: const Size(320, 568), scale: 2);
    const name = '名字很长的分类也要完整显示';
    final cats = [const LibCategory('first', name), ..._categories(48)];
    final result = pickCategories(context, cats, ['id47']);
    await tester.pumpAndSettle();
    expect(tester.getSize(find.text(name)).height, greaterThan(kMinInteractiveDimension));
    await tester.tap(find.text(name));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(568, 320);
    await tester.pumpAndSettle();
    expect(find.text('取消').hitTestable(), findsOneWidget);
    await tester.tap(find.text(_default));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(await result, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final (index, key) in [(24, LogicalKeyboardKey.space), (44, LogicalKeyboardKey.enter)]) {
    testWidgets('触控拖回顶部后按 ${key.debugName} 仍勾选键盘聚焦的屏外分类 $index', (tester) async {
      final context = await _app(tester, size: const Size(430, 730));
      final cats = _categories(48);
      final result = pickCategories(context, cats, ['id3']);
      await tester.pumpAndSettle();
      await _tabToCategory(tester, cats, index);
      await tester.scrollUntilVisible(find.text(_default).hitTestable(), -350);
      await tester.pumpAndSettle();
      expect(find.text(cats[index].name).hitTestable(), findsNothing);
      await _press(tester, key);
      expect(find.text(_default).hitTestable(), findsOneWidget);
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(await result, ['id3', cats[index].id]);
    }, variant: _platforms);
  }

  testWidgets('滚轮滚出和滚回后焦点不变，屏外正反向 Tab 仍移到可见的相邻分类', (tester) async {
    final context = await _app(tester, size: const Size(430, 730));
    final cats = _categories(48);
    cats[24] = const LibCategory('id24', '需要换行的很长分类名称，键盘和滚轮交替操作时焦点也要保留');
    final result = pickCategories(context, cats, ['id3']);
    await tester.pumpAndSettle();
    await _tabToCategory(tester, cats, 24);
    final list = find.byType(Scrollable);
    final position = tester.state<ScrollableState>(list).position;
    Future<void> wheelTo(double offset) async {
      tester.binding.handlePointerEvent(PointerScrollEvent(position: tester.getCenter(list), scrollDelta: Offset(0, offset - position.pixels)));
      await tester.pumpAndSettle();
    }

    final original = position.pixels;
    await wheelTo(0);
    expect(find.text(cats[24].name).hitTestable(), findsNothing);
    await wheelTo(original);
    expect(tester.getSemantics(find.text(cats[24].name).hitTestable()), isSemantics(isFocused: true));
    await wheelTo(0);
    await _press(tester, LogicalKeyboardKey.tab);
    expect(tester.getSemantics(find.text(cats[25].name).hitTestable()), isSemantics(isFocused: true));
    await _press(tester, LogicalKeyboardKey.space);
    await wheelTo(0);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await _press(tester, LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(tester.getSemantics(find.text(cats[24].name).hitTestable()), isSemantics(isFocused: true));
    await _press(tester, LogicalKeyboardKey.enter);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(await result, ['id3', 'id24', 'id25']);
  }, variant: _platforms);

  testWidgets('键盘正反向遍历首尾和操作按钮，空格勾选的分类与焦点一致', (tester) async {
    final context = await _app(tester, size: const Size(1024, 600));
    final cats = _categories(40);
    // 首屏外的长名称会换行，反向跳到末项也要能看见它。
    for (var i = 26; i < 32; i++) {
      cats[i] = LibCategory('id$i', '分类 $i 的名字很长，桌面窗口下也需要自动换行才能完整显示，不能把屏外分类当成等高行');
    }
    final result = pickCategories(context, cats, []);
    await tester.pumpAndSettle();
    Future<void> press(LogicalKeyboardKey key) => _press(tester, key);

    void expectFocus(String label, {required bool checked}) {
      final item = find.text(label).hitTestable();
      expect(item, findsOneWidget);
      expect(tester.getSemantics(item), isSemantics(label: label, isFocused: true, hasCheckedState: true, isChecked: checked, hasTapAction: true));
    }

    await press(LogicalKeyboardKey.tab);
    expectFocus(_default, checked: true);
    for (final _ in cats) {
      await press(LogicalKeyboardKey.tab);
    }
    expectFocus(cats.last.name, checked: false);
    await press(LogicalKeyboardKey.space);
    expectFocus(cats.last.name, checked: true);
    await press(LogicalKeyboardKey.tab); // 取消
    await press(LogicalKeyboardKey.tab); // 确定
    await press(LogicalKeyboardKey.tab);
    expectFocus(_default, checked: false);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await press(LogicalKeyboardKey.tab); // 确定
    await press(LogicalKeyboardKey.tab); // 取消
    await press(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expectFocus(cats.last.name, checked: true);
    await press(LogicalKeyboardKey.tab); // 取消
    await press(LogicalKeyboardKey.tab); // 确定
    await press(LogicalKeyboardKey.enter);
    expect(find.byType(AlertDialog), findsNothing);
    expect(await result, [cats.last.id]);
  }, variant: _platforms);
}

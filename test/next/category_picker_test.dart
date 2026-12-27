import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/pages/categories_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _default = '默认（不分类）';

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

  testWidgets('长列表只挂载部分分类，首尾来回滚动后仍按分类原顺序提交', (tester) async {
    final context = await _app(tester);
    final cats = _categories(128);
    final result = pickCategories(context, cats, ['id124', 'id2']);
    await tester.pumpAndSettle();
    expect(find.byType(CheckboxListTile, skipOffstage: false).evaluate().length, lessThan(cats.length ~/ 2));
    final confirm = tester.getRect(find.text('确定'));
    await tester.tap(find.text('分类 0'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('分类 127').hitTestable(), 450);
    await tester.pumpAndSettle();
    expect(find.text('分类 0', skipOffstage: false), findsNothing);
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

  testWidgets('键盘正反向遍历首尾和操作按钮，空格勾选的分类与焦点一致', (tester) async {
    final context = await _app(tester, size: const Size(1024, 600));
    final cats = _categories(40);
    // 首屏外的长名称会换行，反向跳到末项时列表总高度还只是估算值。
    for (var i = 26; i < 32; i++) {
      cats[i] = LibCategory('id$i', '分类 $i 的名字很长，桌面窗口下也需要自动换行才能完整显示，不能把屏外分类当成等高行');
    }
    final result = pickCategories(context, cats, []);
    await tester.pumpAndSettle();
    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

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
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.macOS, TargetPlatform.windows}));
}

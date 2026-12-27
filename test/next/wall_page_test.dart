import 'dart:typed_data';

import 'package:ark_novel/next/pages/wall_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  testWidgets('书籍墙优先显示本机书名，同一轮只读一次其他设备的统计，完读记录变化后取新书名', (tester) async {
    const peer = 'sync:stats:peer';
    var comparisons = 0;
    final box = await Hive.openBox('session', bytes: Uint8List(0), keyComparator: (a, b) {
      if (a == peer && b == peer) comparisons++;
      return (a as String).compareTo(b as String);
    });
    addTearDown(Hive.close);
    final at = DateTime(2026).millisecondsSinceEpoch;
    await box.putAll({
      'stats:meta': {'1': {'t': '本机甲'}},
      peer: '{"meta":{"1":{"t":"同步甲"},"2":{"t":"同步乙"},"3":{"t":"同步丙"}}}',
      for (var i = 1; i <= 3; i++) ...{
        'vols:$i': [{'t': '卷$i', 'c': ['$i']}],
        'vdone:$i': {'卷$i': at + i},
      },
    });

    // 先测一次查询需要多少次键比较，避免依赖 Hive 索引的随机层数或机器速度。
    comparisons = 0;
    box.get(peer);
    final oneLookup = comparisons;
    expect(oneLookup, greaterThan(0));
    comparisons = 0;
    await tester.pumpWidget(const ProviderScope(child: MaterialApp(home: WallPage())));
    expect(find.text('本机甲'), findsOneWidget);
    expect(find.text('同步甲'), findsNothing);
    expect(find.text('同步乙'), findsOneWidget);
    expect(find.text('同步丙'), findsOneWidget);
    expect(comparisons, oneLookup);

    await box.put(peer, '{"meta":{"2":{"t":"更新乙"}}}');
    await box.delete('vdone:3');
    await tester.pumpAndSettle();
    expect(find.text('更新乙'), findsOneWidget);
    expect(find.text('同步乙'), findsNothing);
    expect(find.text('卷3'), findsNothing);

    comparisons = 0;
    await box.delete('vdone:2');
    await tester.pumpAndSettle();
    expect(find.text('本机甲'), findsOneWidget);
    expect(find.text('卷2'), findsNothing);
    expect(comparisons, 0);
  });
}

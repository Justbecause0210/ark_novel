import 'dart:collection';
import 'dart:typed_data';

import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/history.dart';
import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/pages/bookshelf_page.dart';
import 'package:ark_novel/next/read_state.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/volume_covers.dart';
import 'package:ark_novel/next/volumes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive.dart';

class _Guest extends SessionController {
  @override
  SessionState build() => const SessionLoggedOut();
}

// 带插图章的测试目录只参与进度计算，不触发后台下载封面。
class _LocalCovers extends VolumeCoverQueue {
  _LocalCovers(super.ref);

  @override
  String? get(String aid, Vol v) => null;
}

class _KnownCounts extends MapView<String, int> {
  _KnownCounts(super.map);

  final lookups = <Object?>[];

  @override
  int? operator [](Object? key) {
    lookups.add(key);
    return super[key];
  }
}

void main() {
  late Box box;
  const volumes = [
    {'t': '第一卷', 'c': ['100', '101'], 'i': '100'},
    {'t': '第二卷', 'c': ['200', '201', '202'], 'i': '200'},
  ];
  setUp(() async {
    box = await Hive.openBox('session', bytes: Uint8List(0));
    const book = LibBook(aid: '42', title: '测试书', img: '', done: true);
    await box.putAll({
      'lib:books': {'42': book.toMap()},
      'vols:42': volumes,
      'shelf3d:': '42',
    });
  });
  tearDown(Hive.close);

  Future<void> showShelf(WidgetTester tester, int display) async {
    await box.put('shelfDisplay', display);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => const BookshelfPage()),
      GoRoute(path: '/volumes/:aid', builder: (_, state) => Text(state.uri.toString())),
      GoRoute(path: '/reader/:aid/:cid', builder: (_, state) => Text(state.uri.toString())),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [sessionProvider.overrideWith(_Guest.new), volumeCoverQueueProvider.overrideWith(_LocalCovers.new)],
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('书架搜索时各标签独立筛选，同一本书的未读状态每次构建只查一次', (tester) async {
    const books = [
      LibBook(aid: '42', title: '测试书', name: '改名', img: '', done: true, cats: ['o', 'x', 'y']),
      LibBook(aid: '43', title: '外传', name: '测试外传', img: '', cats: ['x', 'y']),
      LibBook(aid: '44', title: '无关', img: '', cats: ['x']),
    ];
    final known = _KnownCounts({'42': 5, '43': 1, '44': 2});
    await box.putAll({
      'lib:books': {for (final b in books) b.aid: b.toMap()},
      'lib:cats': [
        {'id': 'o', 'name': '连载'},
        {'id': 'x', 'name': '收藏'},
        {'id': 'y', 'name': '其他'},
      ],
      'updates:known': known,
      'read:42': ['101', '201', '202'],
      'vols:43': [
        {'t': '插图卷', 'c': ['300'], 'i': '300'},
      ],
      'p.${P.perCat}': true,
      'shelfOpts': const ShelfOptions(display: 0, unread: 1).toMap(),
      // 当前页只看有缓存的书，保持空网格，避免书格角标也读取总章数。
      'p.shelf.tab.': const ShelfOptions(display: 0, cached: 1).toMap(),
      'p.shelf.tab.x': const ShelfOptions(unread: 2).toMap(),
      'p.shelf.tab.y': const ShelfOptions().toMap(),
    });
    await showShelf(tester, 0);
    await tester.tap(find.byTooltip('搜索书架'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '测试');
    await tester.pump(const Duration(milliseconds: 149));
    expect(find.text('默认 3', findRichText: true), findsOneWidget);
    known.lookups.clear();
    await tester.pump(const Duration(milliseconds: 1));

    void checkTabs(int ongoing, int done, int favorites) {
      for (final label in ['默认 0', '连载 $ongoing', '完结 $done', '收藏 $favorites', '其他 2']) {
        expect(find.text(label, findRichText: true), findsOneWidget);
      }
    }

    checkTabs(1, 0, 1); // 两卷只剩跳过的插图，只有插图的卷仍算未读。
    expect(known.lookups, unorderedEquals(['42', '43']));
    await box.put('vols:42', [volumes.first, {'t': '第二卷', 'c': ['200', '201', '202']}]);
    await tester.pump();
    checkTabs(2, 1, 0); // 总数没变，第二卷的 200 改为正文。
    await box.put('read:42', ['100', '101', '200', '201', '202']);
    await tester.pump();
    checkTabs(1, 0, 1);
    await box.put('updates:known', {'42': 2});
    await tester.pump();
    checkTabs(0, 0, 2); // 已读超过总数或总数未知。
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pump();
    expect(find.text('默认 3', findRichText: true), findsOneWidget);
  });

  for (final display in [5, 4, 2]) {
    testWidgets('正文读完优先于末章定位，重新读从第一篇正文开头开始且不清标记（布局 $display）', (tester) async {
      await box.put('progress:42', ['202', 900]);
      await ReadingHistory.record('42', '测试书', '', '202', '终章');
      await ReadState.setRead('42', ['101', '201', '202'], true);
      await showShelf(tester, display);
      expect(find.text('已读完 · 共 2 卷'), findsOneWidget);
      expect(find.textContaining('上次读到'), findsNothing);
      await tester.tap(display == 2 ? find.byTooltip('重新读') : find.text('重新读'));
      await tester.pumpAndSettle();
      expect(find.text('/reader/42/101?offset=0'), findsOneWidget);
      expect(ReadState.readView('42'), {'101', '201', '202'});
      expect(Volumes.done('42'), hasLength(2));
    });

    testWidgets('没有精确位置时按已读章节更新，续读跳过读完的卷和插图（布局 $display）', (tester) async {
      await showShelf(tester, display);
      expect(find.textContaining('还没读'), findsOneWidget);
      await ReadState.setRead('42', ['101'], true);
      await tester.pumpAndSettle();
      expect(find.textContaining('已读 1 / 2 卷'), findsOneWidget);
      if (display == 5) expect(find.text('已读 1 / 2 卷'), findsOneWidget);
      expect(find.textContaining('还没读'), findsNothing);
      expect(find.textContaining('更新了'), findsNothing);
      await tester.tap(display == 2 ? find.byTooltip('继续阅读') : find.text('继续读'));
      await tester.pumpAndSettle();
      expect(find.text('/reader/42/201'), findsOneWidget);
    });
  }

  testWidgets('列表保留未读作品的出版状态，仅有插图时不误判已读完', (tester) async {
    await showShelf(tester, 2);
    expect(find.text('已完结 · 还没读'), findsOneWidget);
    await box.put('vols:42', [
      {'t': '第一卷', 'c': ['100'], 'i': '100'},
    ]);
    await tester.pumpAndSettle();
    expect(find.textContaining('已读完'), findsNothing);
    expect(find.byTooltip('重新读'), findsNothing);
  });

  testWidgets('原本的续读卷只剩一章时重新读也从章首开始', (tester) async {
    await box.put('vols:42', volumes.take(1).toList());
    await box.put('progress:42', ['101', 950]);
    await ReadState.setRead('42', ['101'], true);
    await showShelf(tester, 5);
    await tester.tap(find.text('重新读'));
    await tester.pumpAndSettle();
    expect(find.text('/reader/42/101?offset=0'), findsOneWidget);
  });

  testWidgets('从已读完到新增正文时，跳过旧记录、他书和插图，继续读进入新增章', (tester) async {
    await box.put('progress:42', ['202', 100]);
    await ReadState.setRead('42', ['101', '201', '202'], true);
    await showShelf(tester, 5);
    expect(find.text('已读完 · 共 2 卷'), findsOneWidget);
    await box.put('vols:42', [
      ...volumes,
      {'t': '第三卷', 'c': ['300', '301', '302'], 'i': '300'},
    ]);
    await tester.pumpAndSettle();
    expect(find.textContaining('已读完'), findsNothing);
    expect(find.textContaining('更新了'), findsNothing);
    await box.put('updates', [
      for (final cid in ['100', '202', '300', '301', '302', '301', '999'])
        {'aid': '42', 'title': '测试书', 'img': '', 'chapter': cid, 'cid': cid, 'time': 100},
      {'aid': '99', 'title': '其他书', 'img': '', 'chapter': '其他', 'cid': '999', 'time': 110},
    ]);
    await tester.pumpAndSettle();
    expect(find.textContaining('更新了 2 章'), findsOneWidget);
    await tester.tap(find.text('继续读'));
    await tester.pumpAndSettle();
    expect(find.text('/reader/42/301'), findsOneWidget);
  });

  testWidgets('没有整卷读完时显示已读章数，目录缺失不猜测落点，补齐目录后原地刷新', (tester) async {
    await box.delete('vols:42');
    await box.put('read:42', ['201']);
    await showShelf(tester, 5);
    expect(find.textContaining('已读 1 章'), findsOneWidget);
    expect(find.text('打开'), findsOneWidget);
    await box.put('vols:42', volumes);
    await tester.pumpAndSettle();
    expect(find.textContaining('已读 1 章'), findsOneWidget);
    expect(find.text('继续读'), findsOneWidget);
    await box.put('read:42', ['101', '201', '202']);
    await tester.pumpAndSettle();
    expect(find.text('已读完 · 共 2 卷'), findsOneWidget);
  });
}

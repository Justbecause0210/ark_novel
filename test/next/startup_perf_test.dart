import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/fonts.dart';
import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/pages/bookshelf_page.dart';
import 'package:ark_novel/next/pages/home_shell.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/shelf_tabs.dart';
import 'package:ark_novel/next/volume_covers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive.dart';

class _Guest extends SessionController {
  @override
  SessionState build() => const SessionLoggedOut();
}

class _Images extends Fake implements ImageStore {
  final batches = <Iterable<String>>[];

  @override
  Future<void> warm(Iterable<String> urls, {bool thumbnail = false}) async {
    expect(thumbnail, isTrue);
    batches.add(urls);
  }
}

class _Covers extends VolumeCoverQueue {
  _Covers(super.ref);

  final requests = <String>{};
  @override
  String bookCover(String aid, String fallback) {
    requests.add(aid);
    return '';
  }
}

void main() {
  late Box box;
  setUp(() async => box = await Hive.openBox('session', bytes: Uint8List(0)));
  tearDown(Hive.close);

  testWidgets('字体后台任务等到首帧，直达阅读器可以先触发加载', (tester) async {
    await box.put('r.font', 2);
    FontStore.ready.value = false;
    FontStore.scheduleLoadSaved();
    expect(FontStore.ready.value, isFalse);
    await FontStore.ensureLoaded();
    expect(FontStore.ready.value, isTrue);
    FontStore.ready.value = false;
    await tester.pumpWidget(const SizedBox());
    await tester.idle();
    expect(FontStore.ready.value, isTrue);
  });

  testWidgets('240 本书只预热首屏布局窗口，重排后中断尚未读完的预热批次', (tester) async {
    final books = [for (var i = 0; i < 240; i++) LibBook(aid: '$i', title: '书$i', img: 'small/$i', added: 240 - i)];
    await box.putAll({
      'shelfDisplay': 0,
      'lib:books': {for (final b in books) b.aid: b.toMap()},
      for (final b in books) 'vols:${b.aid}': [{'t': '卷', 'c': ['1'], 'i': '1'}],
      'vcover2:0': {'卷': 'large/0'},
    });
    final images = _Images();
    late _Covers covers;
    final container = ProviderContainer(overrides: [
      sessionProvider.overrideWith(_Guest.new),
      imageStoreProvider.overrideWithValue(images),
      volumeCoverQueueProvider.overrideWith((ref) => covers = _Covers(ref)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const MaterialApp(home: BookshelfPage())));
    await tester.pumpAndSettle();
    final urls = images.batches.expand((batch) => batch).toSet();
    expect(urls, contains('large/0'));
    expect(urls.length, inInclusiveRange(2, 40));
    final warmedAids = urls.map((url) => url.split('/').last).toSet();
    expect(warmedAids, containsAll(covers.requests));
    expect(warmedAids.difference(covers.requests), isNotEmpty); // 相邻一屏只读盘，没有补图请求
    expect(covers.requests, isNot(contains('239')));
    expect(urls, isNot(contains('small/239')));
    final old = images.batches.first.iterator;
    expect(old.moveNext(), isTrue);
    container.read(shelfQueryProvider.notifier).set('书239');
    await tester.pumpAndSettle();
    expect(old.moveNext(), isFalse);
    expect(images.batches.last, contains('small/239'));
  });

  test('显示标签计数等于各自筛选，多归属、同名合并和隐藏分类均参与归属判断', () {
    const cats = [LibCategory('d', '完结'), LibCategory('d2', '完结'), LibCategory('o', '连载'), LibCategory('x', '喜欢'), LibCategory('y', '其他')];
    final books = [
      for (final done in [true, false])
        for (final ids in [<String>[], ['x', 'y', 'x'], ['d2'], ['o'], ['d', 'o', 'x']])
          LibBook(aid: '$done$ids', title: '', img: '', cats: ids, done: done),
    ];
    final lib = LibraryState({for (final b in books) b.aid: b}, cats);
    for (final hidden in [<String>[], ['x', doneShelfTab]]) {
      final tabs = shelfTabs(cats, hidden: hidden);
      expect(shelfTabCounts(lib, tabs), {for (final tab in tabs) tab.id: shelfBooksIn(lib, tab.id).length});
    }
  });

  testWidgets('宽侧栏仅读最新历史，点击继续阅读打开该章节', (tester) async {
    await box.put('history2', [
      {'aid': '4', 'cid': '5', 'title': '最近一本', 'img': '', 'chapter': '最近一章', 'time': 1},
      for (var i = 1; i < 300; i++) {}, // 后面的记录不会被反序列化
    ]);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => const Scaffold(body: SidebarResume())),
      GoRoute(path: '/reader/:aid/:cid', builder: (_, state) => Text(state.uri.path)),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(child: MaterialApp.router(routerConfig: router)));
    await tester.tap(find.text('最近一本'));
    await tester.pumpAndSettle();
    expect(find.text('/reader/4/5'), findsOneWidget);
  });
}

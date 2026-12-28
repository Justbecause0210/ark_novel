import 'dart:async';
import 'dart:io';

import 'package:ark_novel/models/content.dart';
import 'package:ark_novel/models/novel_cover.dart';
import 'package:ark_novel/models/recommend_block.dart';
import 'package:ark_novel/models/user_info.dart';
import 'package:ark_novel/next/app_prefs.dart';
import 'package:ark_novel/next/app_release.dart';
import 'package:ark_novel/next/app_update.dart';
import 'package:ark_novel/next/bookmarks.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/data.dart';
import 'package:ark_novel/next/history.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/library.dart';
import 'package:ark_novel/next/pages/bookmarks_page.dart';
import 'package:ark_novel/next/pages/bookshelf_page.dart';
import 'package:ark_novel/next/pages/discover_page.dart';
import 'package:ark_novel/next/pages/home_shell.dart';
import 'package:ark_novel/next/pages/library_pages.dart';
import 'package:ark_novel/next/pages/login_page.dart';
import 'package:ark_novel/next/pages/profile_page.dart';
import 'package:ark_novel/next/pages/report_page.dart';
import 'package:ark_novel/next/pages/search_page.dart';
import 'package:ark_novel/next/pages/settings_page.dart';
import 'package:ark_novel/next/pages/stats_page.dart';
import 'package:ark_novel/next/pages/sync_page.dart';
import 'package:ark_novel/next/pages/updates_page.dart';
import 'package:ark_novel/next/pages/wall_page.dart';
import 'package:ark_novel/next/read_state.dart';
import 'package:ark_novel/next/routes.dart';
import 'package:ark_novel/next/security.dart';
import 'package:ark_novel/next/session.dart';
import 'package:ark_novel/next/settings.dart';
import 'package:ark_novel/next/shelf_tabs.dart';
import 'package:ark_novel/next/stats.dart';
import 'package:ark_novel/next/sync.dart';
import 'package:ark_novel/next/theme.dart';
import 'package:ark_novel/next/theme_squire.dart';
import 'package:ark_novel/next/updates.dart';
import 'package:ark_novel/next/x_list.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive.dart';

UserInfo _user() => UserInfo(
  avatar: '',
  uid: '1',
  username: 'test',
  userLevel: 'LV1',
  email: 't@example.com',
  registerDate: '2024-01-01',
  contribution: '0',
  experience: '0',
  point: '0',
  maxBookshelfNum: '100',
  maxRecommendNum: '10',
);

class _FakeApi implements Api {
  _FakeApi({this.recommendCompleter});

  final Completer<List<RecommendBlock>>? recommendCompleter;
  final searches = <String>[];

  @override
  Future<PageResult> search(String keyword, {required bool byAuthor, required int page, CancelToken? cancelToken}) async {
    searches.add(keyword);
    return const PageResult([], 1);
  }

  @override
  Future<List<RecommendBlock>> recommend({CancelToken? cancelToken}) {
    if (recommendCompleter != null) return recommendCompleter!.future;
    return Future.value([
      RecommendBlock('今日推荐', [NovelCover('测试轻小说', '', '1001')]),
    ]);
  }

  @override
  Future<PageResult> fetchCompleted(int page, {bool fresh = false, CancelToken? cancelToken}) async => PageResult([NovelCover('完结作品', '', '2001')], 1);

  @override
  Future<PageResult> fetchRanking(String sort, int page, {bool fresh = false, CancelToken? cancelToken}) async => const PageResult([], 1);

  @override
  Future<PageResult> fetchCategory(String tag, String sort, int page, {bool fresh = false, CancelToken? cancelToken}) async =>
      PageResult([NovelCover('题材作品', '', '2002')], 1);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSession extends SessionController {
  _FakeSession(this._initial);

  final SessionState _initial;

  @override
  SessionState build() => _initial;

  void signIn() => state = SessionLoggedIn(_user());
}

class _FakeUpdateController extends UpdateController {
  _FakeUpdateController(this._initial);

  final UpdateProgress _initial;
  bool cancelled = false;

  @override
  UpdateProgress build() => _initial;

  @override
  void cancel() {
    cancelled = true;
    state = UpdateProgress(done: state.done, total: state.total);
  }
}

class _FakeSyncController extends SyncController {
  _FakeSyncController(this._initial);

  final SyncStatus _initial;
  String? syncedFolder;

  @override
  SyncStatus build() => _initial;

  @override
  Future<void> run({bool allowExpired = false, bool forceRefresh = false}) async => syncedFolder = Sync.folder;
}

class _AppUpdates extends AppUpdateController {
  int checks = 0;

  void available(String version) {
    state = AppUpdateState(UpdatePhase.available, release: AppRelease(version, AppPackage.android, 'a' * 64));
  }

  @override
  Future<String?> check({bool automatic = false}) async {
    if (!automatic || ++checks > 1) return null;
    available('2.0.0');
    return '2.0.0';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late SessionStore store;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('ark_pages_polish_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    store = await SessionStore.open();
    await ChapterCache.open();
  });

  tearDownAll(() async {
    await Hive.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<void> resetBox(WidgetTester tester) => tester.runAsync(() => Hive.box('session').clear());

  Future<GoRouter> mountShell(
    WidgetTester tester, {
    String initial = Routes.bookshelf,
    _FakeSyncController? sync,
    _AppUpdates? updates,
    Future<bool> Function(String)? authenticate,
  }) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.runAsync(() => store.setNativeNet(false));
    tester.view.physicalSize = const Size(760, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final router = GoRouter(
      initialLocation: initial,
      routes: [
        GoRoute(path: '/read', builder: (_, _) => const Scaffold(body: Text('阅读中'))),
        GoRoute(path: '/settings/:section', builder: (_, _) => const Scaffold(body: Text('更新详情'))),
        StatefulShellRoute.indexedStack(
          builder: (_, _, shell) => HomeShell(shell: shell),
          branches: [
            for (final path in [Routes.bookshelf, Routes.discover, Routes.updates, Routes.profile, Routes.settings])
              StatefulShellBranch(routes: [
                GoRoute(path: path, builder: (_, _) => switch (path) {
                  Routes.bookshelf => const BookshelfPage(),
                  Routes.settings => const SettingsPage(),
                  _ => const Scaffold(),
                }),
              ]),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    addTearDown(() => shellLibraryPage.value = null);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        sessionStoreProvider.overrideWithValue(store),
        sessionProvider.overrideWith(() => _FakeSession(const SessionLoggedOut())),
        if (sync != null) syncProvider.overrideWith(() => sync),
        if (updates != null) appUpdateProvider.overrideWith(() => updates),
      ],
      child: MaterialApp.router(
        routerConfig: router,
        builder: (_, child) => AppGuard(canAuth: () async => true, onAuthenticate: authenticate, child: child!),
      ),
    ));
    await tester.pumpAndSettle();
    return router;
  }

  testWidgets('DiscoverPage：加载推荐、题材和完结书目，展开标签并切换书架筛选', (tester) async {
    await resetBox(tester);
    final completer = Completer<List<RecommendBlock>>();
    final api = _FakeApi(recommendCompleter: completer);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionStoreProvider.overrideWithValue(store),
          apiProvider.overrideWithValue(api),
          sessionProvider.overrideWith(() => _FakeSession(SessionLoggedIn(_user()))),
        ],
        child: const MaterialApp(home: DiscoverPage()),
      ),
    );
    await tester.pump();
    expect(find.byType(SliverGrid), findsAtLeastNWidgets(1));

    completer.complete([
      RecommendBlock('热门轻小说', [NovelCover('狼与香辛料', '', '101')]),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('热门轻小说'), findsOneWidget);
    expect(find.byType(SliverGrid), findsOneWidget);

    await tester.tap(find.text('题材'));
    await tester.pumpAndSettle();
    expect(find.text('题材作品'), findsOneWidget);
    await tester.tap(find.byTooltip('全部标签'));
    await tester.pumpAndSettle();
    expect(find.byType(Wrap), findsOneWidget);

    // 切到完结 Tab，确认右上角「隐藏书架里的书」筛选按钮存在且可切换
    await tester.tap(find.text('完结'));
    await tester.pumpAndSettle();
    expect(find.text('完结作品'), findsOneWidget);
    final filterBtn = find.byTooltip('隐藏书架里的书');
    expect(filterBtn, findsOneWidget);
    expect(AppPrefs.read(P.hideShelved, false), isFalse);
    await tester.runAsync(() async {
      await tester.tap(filterBtn);
      await Hive.box('session').flush();
    });
    await tester.pumpAndSettle();
    expect(AppPrefs.read(P.hideShelved, false), isTrue);
  });

  testWidgets('更新列表从本地目录补卷名，纯数字章名补单位，旧记录找不到卷时仍可读', (tester) async {
    await resetBox(tester);
    final time = DateTime(2026, 11, 21, 23, 8).millisecondsSinceEpoch;
    await tester.runAsync(() => Hive.box('session').putAll({
      'updates': [
        for (final (cid, title) in [('a', '8'), ('b', '1 直到到达你家'), ('c', '后记')])
          {'aid': '1', 'title': '测试书', 'img': '', 'cid': cid, 'chapter': title, 'time': time},
      ],
      'updates:seen': time,
      'vols:1': [
        {'t': '第十卷', 'c': ['a']},
        {'t': '番外', 'c': ['b']},
      ],
    }));
    await tester.pumpWidget(ProviderScope(
      overrides: [sessionStoreProvider.overrideWithValue(store), updateProvider.overrideWith(() => _FakeUpdateController(const UpdateProgress()))],
      child: const MaterialApp(home: UpdatesPage()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('第十卷 · 第 8 章 · 23:08'), findsOneWidget);
    expect(find.text('番外 · 1 直到到达你家 · 23:08'), findsOneWidget);
    expect(find.text('后记 · 23:08'), findsOneWidget);
  });

  testWidgets('UpdatesPage：含 RefreshIndicator、空态 XEmpty、运行中支持取消按钮', (tester) async {
    await resetBox(tester);
    final ctrl = _FakeUpdateController(const UpdateProgress(running: true, done: 2, total: 10));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionStoreProvider.overrideWithValue(store),
          updateProvider.overrideWith(() => ctrl),
        ],
        child: const MaterialApp(home: UpdatesPage()),
      ),
    );
    await tester.pump();
    expect(find.byType(RefreshIndicator), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(ctrl.cancelled, isTrue);
    expect(find.byType(XEmpty), findsOneWidget);
  });

  testWidgets(
    'SettingsPage 搜索清空、子页定位高亮、网络页 nativeNet 热切换与 Apple 代理提示',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      await resetBox(tester);
      await tester.runAsync(() async {
        await store.setProxy('127.0.0.1:7890');
        await store.setNativeNet(true);
      });

    // 1. 搜索清空按钮
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionStoreProvider.overrideWithValue(store)],
        child: const MaterialApp(home: SettingsPage()),
      ),
    );
    await tester.enterText(find.byType(TextField), '代理');
    await tester.pump();
    expect(find.text('HTTP 代理'), findsOneWidget);
    expect(find.byTooltip('清空搜索'), findsOneWidget);
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pump();
    expect(find.byTooltip('清空搜索'), findsNothing);

    // 2. 网络子页：定位高亮 + Apple 代理提示 + nativeNet 热切换
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionStoreProvider.overrideWithValue(store)],
        child: const MaterialApp(home: SettingsSectionPage(section: SettingsSection.network, highlight: '系统网络栈')),
      ),
    );
    await tester.pump();
    expect(find.textContaining('出口 IP'), findsOneWidget);
    expect(find.textContaining('切换后立即生效'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.byType(Switch));
      await Hive.box('session').flush();
    });
    await tester.pumpAndSettle(const Duration(seconds: 2));
    expect(store.nativeNet, isFalse);
  });

  // 把配置队列的尾部放回真实时钟，避免后一个用例的读取排在已结束的 FakeAsync 上。
  Future<void> drainSyncQueue(WidgetTester tester) async {
    var done = false;
    await tester.runAsync(() async {
      unawaited(Sync.password().then((_) => done = true));
    });
    final watch = Stopwatch()..start();
    while (!done && watch.elapsed < const Duration(seconds: 3)) {
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    }
    await tester.pumpAndSettle();
    expect(done, isTrue);
  }

  for (final width in [390.0, 760.0, 1150.0]) {
    testWidgets('手机「我的」或桌面侧栏直接进入同步，宽度 $width', (tester) async {
      await resetBox(tester);
      Sync.testCredentialStore = (read: () async => null, write: (_) async {});
      addTearDown(() => Sync.testCredentialStore = null);
      tester.view.physicalSize = Size(width, width < 720 ? 800 : 510);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final router = GoRouter(
        initialLocation: width < 720 ? Routes.profile : Routes.bookshelf,
        routes: [
          GoRoute(path: Routes.sync, builder: (_, _) => const SyncPage()),
          StatefulShellRoute.indexedStack(
            builder: (_, _, shell) => HomeShell(shell: shell),
            branches: [
              for (final path in [Routes.bookshelf, Routes.discover, Routes.updates, Routes.profile, Routes.settings])
                StatefulShellBranch(routes: [
                  GoRoute(path: path, builder: (_, _) => path == Routes.profile ? const ProfilePage() : const Scaffold()),
                ]),
            ],
          ),
        ],
      );
      addTearDown(router.dispose);
      addTearDown(() => shellLibraryPage.value = null);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          sessionStoreProvider.overrideWithValue(store),
          sessionProvider.overrideWith(() => _FakeSession(const SessionLoggedOut())),
        ],
        child: MaterialApp.router(routerConfig: router),
      ));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('同步'));
      await tester.tap(find.text('同步'));
      await tester.pumpAndSettle();
      expect(find.byType(SyncPage), findsOneWidget);
      expect(find.text('WebDAV 账号'), findsOneWidget);
      if (width >= 720) expect(find.byKey(const ValueKey('desktop-sidebar')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await drainSyncQueue(tester);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  final sidebarSync = find.byKey(const ValueKey('sidebar-sync'));
  final sidebarSettings = find.byKey(const ValueKey('sidebar-settings'));
  final folder = find.widgetWithText(TextField, '同步文件夹');

  group('主界面', () {
    bool fail = false;
    setUpAll(() async {
      // 提前完成启动维护，避免推进 6 秒触发更新检查时在 FakeAsync 中写磁盘索引。
      await ChapterCache.compressOld();
      // 让动画退场触发的 Hive 写入也由测试时钟驱动。
      await Hive.box('session').close();
      await Hive.lazyBox('meta_cache').close();
      await Hive.openBox('session', bytes: Uint8List(0));
      store = await SessionStore.open(openMetaCache: false);
    });
    tearDownAll(() async {
      await Hive.box('session').close();
      store = await SessionStore.open();
    });
    setUp(() async {
      await Hive.box('session').clear();
      fail = false;
      String? stored;
      Sync.testCredentialStore = (
        read: () async => stored,
        write: (value) async {
          if (fail) throw StateError('模拟存储失败');
          stored = value;
        },
      );
      // 首次运行这组测试时也在真实事件循环中初始化共享队列。
      await Sync.password();
    });
    tearDown(() => Sync.testCredentialStore = null);

    Future<void> openSync(WidgetTester tester) async {
      await tester.tap(sidebarSync);
      await tester.pumpAndSettle();
      // 让上个用例交回真实时钟的队列先完成这一页的读取。
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '立即同步')).onPressed, isNotNull);
    }

    Future<void> reopenSync(WidgetTester tester) async {
      await tester.tap(sidebarSettings);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(sidebarSync);
      await tester.pump();
    }

    testWidgets('退出动画期间 50ms 快速重开，表单、落盘和同步目标保持一致', (tester) async {
      final sync = _FakeSyncController(const SyncStatus());
      await mountShell(tester, initial: Routes.settings, sync: sync);
      await openSync(tester);
      await tester.enterText(folder, 'FastReopen');
      await reopenSync(tester);
      await tester.pumpAndSettle();
      await drainSyncQueue(tester);
      expect(tester.widget<TextField>(folder).controller!.text, 'FastReopen');
      expect(Sync.folder, 'FastReopen');
      await tester.tap(find.text('立即同步'));
      await tester.pumpAndSettle();
      expect(sync.syncedFolder, 'FastReopen');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('快速重开后立即继续编辑，旧页面退场不会抢先保存新输入', (tester) async {
      await mountShell(tester, initial: Routes.settings);
      await openSync(tester);
      await tester.enterText(folder, 'Before');
      await reopenSync(tester);
      expect(folder, findsNWidgets(2));
      await tester.enterText(folder.last, 'Editing');
      await tester.pumpAndSettle();
      expect(Sync.folder, isNot('Editing'));
      await tester.enterText(folder, 'After');
      await tester.tap(sidebarSettings);
      await tester.pumpAndSettle();
      await drainSyncQueue(tester);
      expect(Sync.folder, 'After');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('快速重开后读取到旧空值，仍可主动清空刚保存的模拟凭据', (tester) async {
      final sync = _FakeSyncController(const SyncStatus());
      await mountShell(tester, initial: Routes.settings, sync: sync);
      await openSync(tester);
      final password = find.widgetWithText(TextField, '应用密码');
      await tester.enterText(password, 'fixture');
      await reopenSync(tester);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(password).controller!.text, isNotEmpty);
      expect(await Sync.password(), isNotEmpty);
      await tester.enterText(password, '');
      await tester.tap(find.text('立即同步'));
      await tester.pumpAndSettle();
      expect(sync.syncedFolder, Sync.defaultFolder);
      expect(await Sync.password(), isEmpty);
      await drainSyncQueue(tester);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('从设置进入同步后缩至 680px，保留草稿并提供回到设置的按钮', (tester) async {
      await mountShell(tester, initial: Routes.settings);
      await openSync(tester);
      await tester.enterText(folder, 'Narrow');
      tester.view.physicalSize = const Size(680, 860);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(folder).controller!.text, 'Narrow');
      await tester.tap(find.descendant(of: find.byType(SyncPage), matching: find.byType(BackButton)));
      await tester.pumpAndSettle();
      await drainSyncQueue(tester);
      expect(shellLibraryPage.value, isNull);
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(Sync.folder, 'Narrow');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('退出时保存失败可见，重开仍有未保存草稿且可以重试', (tester) async {
      final sync = _FakeSyncController(const SyncStatus());
      await mountShell(tester, initial: Routes.settings, sync: sync);
      await openSync(tester);
      await tester.enterText(folder, 'Retry');
      fail = true;
      await tester.tap(sidebarSettings);
      await tester.pumpAndSettle();
      await drainSyncQueue(tester);
      expect(find.textContaining('保存 WebDAV 配置失败'), findsOneWidget);
      expect(Sync.folder, Sync.defaultFolder);
      fail = false;
      await openSync(tester);
      expect(tester.widget<TextField>(folder).controller!.text, 'Retry');
      await tester.tap(find.text('立即同步'));
      await tester.pumpAndSettle();
      await drainSyncQueue(tester);
      expect(sync.syncedFolder, 'Retry');
      await tester.pumpWidget(const SizedBox());
    });

    for (final selecting in [false, true]) {
      testWidgets('系统返回先关闭同步，保留书架${selecting ? '多选' : '搜索'}', (tester) async {
        final book = LibBook(aid: '1', title: '书架测试书', img: '');
        await tester.runAsync(() => Hive.box('session').putAll({'shelfDisplay': 2, 'lib:books': {'1': book.toMap()}}));
        await mountShell(tester);
        if (selecting) {
          await tester.longPress(find.text('书架测试书').hitTestable().first);
        } else {
          await tester.tap(find.byTooltip('搜索书架'));
        }
        await tester.pumpAndSettle();
        final close = find.byTooltip(selecting ? '取消多选' : '关闭搜索');
        expect(close.hitTestable(), findsOneWidget);
        await tester.tap(sidebarSync);
        await tester.pumpAndSettle();
        expect(shellLibraryPage.value, Routes.sync);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(shellLibraryPage.value, isNull);
        expect(close.hitTestable(), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(close, findsNothing);
        await drainSyncQueue(tester);
        await tester.pumpWidget(const SizedBox());
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }

    final reminder = find.text('发现 Ark Novel 新版本 v2.0.0');
    Future<void> discover(WidgetTester tester) async {
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    }

    testWidgets('应用更新提醒等到解锁才显示一次，查看可进入应用更新', (tester) async {
      await AppPrefs.write(P.lock, true);
      var unlock = false;
      final updates = _AppUpdates();
      final router = await mountShell(tester, updates: updates, authenticate: (_) async => unlock);
      expect(find.text('Ark Novel 已锁定'), findsOneWidget);
      await discover(tester);
      expect(updates.checks, 1);
      expect(reminder, findsNothing);
      await tester.pump(const Duration(seconds: 8));
      unlock = true;
      await tester.tap(find.text('解锁'));
      await tester.pumpAndSettle();
      expect(reminder, findsOneWidget);
      await tester.tap(find.text('查看'));
      await tester.pumpAndSettle();
      expect(find.text('更新详情'), findsOneWidget);
      router.pop();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(reminder, findsNothing);
      await tester.pumpWidget(const SizedBox());
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    for (final inactive in [false, true]) {
      testWidgets('应用更新提醒在阅读期间保留，回到主界面${inactive ? '且恢复前台' : ''}后才展示', (tester) async {
        final updates = _AppUpdates();
        final router = await mountShell(tester, updates: updates);
        unawaited(router.push<void>('/read'));
        await tester.pumpAndSettle();
        await discover(tester);
        expect(updates.checks, 1);
        expect(reminder, findsNothing);
        if (inactive) tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        router.pop();
        await tester.pumpAndSettle();
        if (inactive) {
          expect(reminder, findsNothing);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          await tester.pumpAndSettle();
        }
        expect(reminder, findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      });
    }

    for (final change in ['关闭开关', '发现更新版本', '打开更新页', '打开设置内的更新面板']) {
      testWidgets('应用更新提醒排队期间$change，不再展示旧提醒', (tester) async {
        final updates = _AppUpdates();
        final router = await mountShell(tester, initial: Routes.settings, updates: updates);
        final context = tester.element(find.byType(HomeShell));
        final messenger = ScaffoldMessenger.of(context);
        messenger.showSnackBar(const SnackBar(content: Text('在先提示'), duration: Duration(minutes: 1)));
        await tester.pumpAndSettle();
        await discover(tester);
        expect(updates.checks, 1);
        switch (change) {
          case '关闭开关':
            ProviderScope.containerOf(context, listen: false).read(appPrefsProvider.notifier).set(P.appUpdateAuto, false);
          case '发现更新版本':
            updates.available('2.1.0');
          case '打开更新页':
            unawaited(router.push<void>(Routes.settingsSection('appUpdate')));
          case '打开设置内的更新面板':
            await tester.tap(find.text('应用更新'));
        }
        await tester.pumpAndSettle();
        expect(find.text('在先提示').hitTestable(), findsOneWidget);
        messenger.removeCurrentSnackBar();
        await tester.pumpAndSettle();
        expect(reminder, findsNothing);
        expect(find.text('查看'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('应用更新提醒显示后再检查到新版本，过期的查看操作不能跳转', (tester) async {
      final updates = _AppUpdates();
      final router = await mountShell(tester, updates: updates);
      await discover(tester);
      final view = tester.widget<SnackBarAction>(find.byType(SnackBarAction));
      updates.available('2.1.0');
      view.onPressed();
      await tester.pumpAndSettle();
      expect(router.canPop(), isFalse);
      expect(reminder, findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('设置低窗 800×300 弹出键盘后标题、搜索和结果可一起滚动', (tester) async {
    await resetBox(tester);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 300);
    tester.view.padding = tester.view.viewPadding = const FakeViewPadding(top: 24);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [sessionStoreProvider.overrideWithValue(store)],
      child: const MaterialApp(home: SettingsPage()),
    ));
    await tester.enterText(find.byType(TextField).first, '同步');
    tester.view.viewInsets = const FakeViewPadding(bottom: 200);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final result = find.descendant(of: find.byType(SliverList), matching: find.text('同步'));
    await tester.ensureVisible(result);
    await tester.pumpAndSettle();
    expect(result.hitTestable(), findsOneWidget);
    await tester.ensureVisible(find.byType(TextField, skipOffstage: false).first);
    await tester.pumpAndSettle();
    expect(find.byType(TextField).first.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('设置首页可直接同步，搜索区分章节与应用更新', (tester) async {
    await resetBox(tester);
    tester.view.physicalSize = const Size(860, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final router = GoRouter(initialLocation: Routes.settings, routes: [
      GoRoute(path: Routes.settings, builder: (_, _) => const SettingsPage()),
      GoRoute(path: Routes.sync, builder: (_, _) => const Scaffold(body: Text('SYNC_ROUTE'))),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [sessionStoreProvider.overrideWithValue(store), appPackageProvider.overrideWithValue(AppPackage.windows)],
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pumpAndSettle();
    expect(find.text('章节更新'), findsOneWidget);
    expect(find.text('应用更新'), findsOneWidget);
    await tester.tap(find.text('同步'));
    await tester.pumpAndSettle();
    expect(find.text('SYNC_ROUTE'), findsOneWidget);
    router.pop();
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'WebDAV');
    await tester.pump();
    expect(find.text('同步'), findsOneWidget);
    for (final keyword in ['在线更新', '每天', '自动检查应用更新', '每天自动检查应用更新']) {
      await tester.enterText(find.byType(TextField).first, keyword);
      await tester.pumpAndSettle();
      expect(find.text('应用更新'), findsOneWidget, reason: keyword);
    }
    await tester.tap(find.text('应用更新'));
    await tester.pumpAndSettle();
    expect(find.text('检查更新'), findsOneWidget);
    expect(find.widgetWithText(XSwitch, '每天自动检查应用更新'), findsOneWidget);
  });

  testWidgets('SyncPage：同步中按钮 Spinner 用 onPrimary 且状态卡圆角跟随主题', (tester) async {
    await resetBox(tester);
    final ruins = appPalettes.firstWhere((p) => p.scene);
    final theme = buildAppTheme(Brightness.dark, ruins);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionStoreProvider.overrideWithValue(store),
          syncProvider.overrideWith(() => _FakeSyncController(const SyncStatus(busy: true))),
        ],
        child: MaterialApp(theme: theme, home: SyncPage(readPassword: () async => '')),
      ),
    );
    await tester.pump();
    final spinner = tester.widget<CircularProgressIndicator>(find.byType(CircularProgressIndicator));
    expect(spinner.color, equals(theme.colorScheme.onPrimary));
    final card = tester.widget<Container>(find.ancestor(of: find.text('未配置同步'), matching: find.byType(Container)).first);
    final dec = card.decoration! as BoxDecoration;
    expect(dec.borderRadius, equals(BorderRadius.circular(6)));
  });

  testWidgets('LoginPage：密码显隐切换、通栏登录按钮、nativeNet 热切换', (tester) async {
    await resetBox(tester);
    await tester.runAsync(() => store.setNativeNet(true));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionStoreProvider.overrideWithValue(store),
          sessionProvider.overrideWith(() => _FakeSession(const SessionLoggedOut())),
        ],
        child: const MaterialApp(home: LoginPage()),
      ),
    );
    await tester.pump();
    // 密码框显隐切换
    final passFinder = find.widgetWithText(TextField, '密码');
    expect(tester.widget<TextField>(passFinder).obscureText, isTrue);
    await tester.tap(find.byTooltip('显示密码'));
    await tester.pump();
    expect(tester.widget<TextField>(passFinder).obscureText, isFalse);

    // 登录主按钮外层通栏 SizedBox(width: double.infinity)
    final loginBtn = find.widgetWithText(FilledButton, '登录');
    final box = tester.widget<SizedBox>(find.ancestor(of: loginBtn, matching: find.byType(SizedBox)).first);
    expect(box.width, equals(double.infinity));

    // 系统网络栈热切换
    await tester.ensureVisible(find.byType(SwitchListTile));
    await tester.runAsync(() async {
      await tester.tap(find.byType(SwitchListTile));
      await Hive.box('session').flush();
    });
    await tester.pumpAndSettle();
    expect(store.nativeNet, isFalse);
  });

  testWidgets('ProfilePage：sceneMotion 开关实时生效且未登录点头像可跳登录页', (tester) async {
    await resetBox(tester);
    final ruinsId = appPalettes.firstWhere((p) => p.scene).id;
    await tester.runAsync(() async {
      await Hive.box('session').put('palette', ruinsId);
      await AppPrefs.write(P.sceneMotion, true);
    });
    var pushedLogin = false;
    final router = GoRouter(
      initialLocation: Routes.profile,
      routes: [
        GoRoute(path: Routes.profile, builder: (_, _) => const ProfilePage()),
        GoRoute(
          path: Routes.login,
          builder: (_, _) {
            pushedLogin = true;
            return const Scaffold(body: Text('LOGIN_ROUTE'));
          },
        ),
      ],
    );
    late ProviderContainer container;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionStoreProvider.overrideWithValue(store),
          sessionProvider.overrideWith(() => _FakeSession(const SessionLoggedOut())),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context);
            return MaterialApp.router(routerConfig: router);
          },
        ),
      ),
    );
    await tester.pump();
    expect(tester.widget<RuinsScene>(find.byType(RuinsScene)).animate, isTrue);

    await tester.runAsync(() async {
      container.read(appPrefsProvider.notifier).set(P.sceneMotion, false);
      await Hive.box('session').flush();
    });
    await tester.pump();
    expect(tester.widget<RuinsScene>(find.byType(RuinsScene)).animate, isFalse);

    await tester.tap(find.byType(CircleAvatar));
    await tester.pumpAndSettle();
    expect(pushedLogin, isTrue);
  });

  testWidgets('HistoryPage 左滑删除带红底与撤销恢复', (tester) async {
    await resetBox(tester);
    await tester.runAsync(() => ReadingHistory.record('10', '测试历史书', '', '100', '第一章'));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionStoreProvider.overrideWithValue(store)],
        child: const MaterialApp(home: HistoryPage()),
      ),
    );
    await tester.pump();
    expect(find.text('测试历史书'), findsOneWidget);
    final dismissible = tester.widget<Dismissible>(find.byType(Dismissible));
    final bg = dismissible.background! as Container;
    expect(bg.color, isNotNull);

    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('删除记录'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await Hive.box('session').flush();
    });
    await tester.pumpAndSettle();
    expect(ReadingHistory.all(), isEmpty);
    expect(find.text('撤销'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(find.text('撤销'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await Hive.box('session').flush();
    });
    ScaffoldMessenger.of(tester.element(find.byType(HistoryPage))).clearSnackBars();
    await tester.pumpAndSettle();
    expect(ReadingHistory.all().length, 1);
    expect(ReadingHistory.all().first.aid, '10');
  });

  testWidgets('CachePage 整本删除二次确认', (tester) async {
    await resetBox(tester);
    await tester.runAsync(() async {
      await ChapterCache.put('30', '1', Content(text: '正文内容', images: []));
      await ChapterCache.setMeta('30', '缓存测试书', 1, '', '1');
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionStoreProvider.overrideWithValue(store)],
        child: const MaterialApp(home: CachePage()),
      ),
    );
    await tester.pump();
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除缓存'));
    await tester.pumpAndSettle();
    expect(find.text('删除离线缓存？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(ChapterCache.count('30'), 1);

    // 从 PopupMenuButton 开始就在 runAsync 真实异步区触发 showMenu -> onSelected -> showDialog -> ChapterCache.remove + compact，避免在 FakeAsync 滞留 Hive 锁
    await tester.runAsync(() => tester.tap(find.byType(PopupMenuButton<String>)));
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('删除缓存')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await Hive.box('chapter_index').flush();
      await Hive.lazyBox('chapters').flush();
      await Hive.box('session').flush();
    });
    await tester.pumpAndSettle();
    expect(ChapterCache.count('30'), 0);
  });

  testWidgets('BookmarksPage 圆角跟随主题', (tester) async {
    await resetBox(tester);
    await tester.runAsync(() => Bookmarks.toggle('40', '书签书', '1', '第一章', 10, '这是一段摘录'));
    final ruins = appPalettes.firstWhere((p) => p.scene);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionStoreProvider.overrideWithValue(store)],
        child: MaterialApp(theme: buildAppTheme(Brightness.light, ruins), home: const BookmarksPage()),
      ),
    );
    await tester.pumpAndSettle();
    final mat = tester.widget<Material>(find.ancestor(of: find.text('书签书'), matching: find.byType(Material)).first);
    expect(mat.borderRadius, equals(BorderRadius.circular(6)));
  });

  testWidgets('游客提交后保留搜索词，取消登录不留历史，登录成功继续搜索', (tester) async {
    await resetBox(tester);
    final session = _FakeSession(const SessionLoggedOut());
    final api = _FakeApi();
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => const SearchPage()),
      GoRoute(path: Routes.login, builder: (context, _) => Scaffold(body: TextButton(
        onPressed: () {
          session.signIn();
          context.pop();
        },
        child: const Text('模拟登录'),
      ))),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        sessionStoreProvider.overrideWithValue(store),
        apiProvider.overrideWithValue(api),
        sessionProvider.overrideWith(() => session),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.enterText(find.byType(TextField), '第二卷');
    await tester.runAsync(() => tester.tap(find.byTooltip('搜索')));
    await tester.pumpAndSettle();
    expect(find.text('模拟登录'), findsOneWidget);
    router.pop();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '第二卷');
    expect(api.searches, isEmpty);
    expect(Hive.box('session').get('searchHistory'), isNull);
    await tester.runAsync(() => tester.tap(find.byTooltip('搜索')));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('模拟登录'));
      await Hive.box('session').flush();
    });
    await tester.pumpAndSettle();
    expect(api.searches, ['第二卷']);
    expect(Hive.box('session').get('searchHistory'), ['第二卷']);
  });

  testWidgets('SearchPage：输入后显示清空按钮，点击后清空输入并隐藏按钮', (tester) async {
    await resetBox(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionStoreProvider.overrideWithValue(store),
          apiProvider.overrideWithValue(_FakeApi()),
          sessionProvider.overrideWith(() => _FakeSession(SessionLoggedIn(_user()))),
        ],
        child: const MaterialApp(home: SearchPage()),
      ),
    );
    await tester.pump();
    expect(find.byTooltip('清空输入'), findsNothing);
    await tester.enterText(find.byType(TextField), '魔禁');
    await tester.pump();
    expect(find.byTooltip('清空输入'), findsOneWidget);
    await tester.tap(find.byTooltip('清空输入'));
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    expect(find.byTooltip('清空输入'), findsNothing);
  });

  testWidgets('WallPage 大字号不溢出且不触发 coverColor 预计算；StatsPage 卡片圆角跟随主题且热力图点击看单日详情', (tester) async {
    await resetBox(tester);
    final now = DateTime.now();
    final todayKey = ReadingStats.dayKey(now);
    await tester.runAsync(() async {
      await Hive.box('session').put('vols:50', [
        {'t': '第一卷', 'c': ['1'], 'i': null},
      ]);
      await Hive.box('session').put('vdone:50', {'第一卷': now.millisecondsSinceEpoch});
      await Hive.box('session').put('stats:info:50', {'t': '测试轻小说', 'a': '作者', 'i': ''});
      await Hive.box('session').put('stats:day', {todayKey: 1800});
      await Hive.box('session').put('stats:book', {'50': 1800});
      await Hive.box('session').put('stats:ch:50', {
        '1': {todayKey: 1800},
      });
    });

    // 1. WallPage 2.0x 大字号不溢出
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionStoreProvider.overrideWithValue(store)],
        child: const MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(size: Size(360, 800), textScaler: TextScaler.linear(2.0)),
            child: WallPage(),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('第一卷'), findsOneWidget);

    // 2. StatsPage 主题圆角 + 热力图点击单日详情
    final ruins = appPalettes.firstWhere((p) => p.scene);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionStoreProvider.overrideWithValue(store)],
        child: MaterialApp(theme: buildAppTheme(Brightness.light, ruins), home: const StatsPage()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    final todayCard = tester.widget<Material>(find.ancestor(of: find.text('今天'), matching: find.byType(Material)).first);
    expect(todayCard.borderRadius, equals(BorderRadius.circular(6)));

    final semantics = tester.ensureSemantics();
    try {
      final todayLabel = '${now.year}年${now.month}月${now.day}日，30 分钟';
      final heatmap = find.byKey(const ValueKey('stats-heatmap'));
      await tester.scrollUntilVisible(heatmap, 300, scrollable: find.byType(Scrollable).first);
      await tester.pump();
      expect(find.semantics.byLabel(todayLabel), findsOneWidget);
      final hmTopLeft = tester.getTopLeft(heatmap);
      final hmSize = tester.getSize(heatmap);
      final weeks = ((hmSize.width + 3) / 16).round();
      final todayCell = hmTopLeft + Offset((weeks - 1) * 16.0 + 6.5, (now.weekday - 1) * 16.0 + 6.5);
      await tester.tapAt(todayCell);
      await tester.pump();
      expect(find.textContaining('${now.year}年${now.month}月${now.day}日 · 30 分钟'), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('ReportPage：AnnotatedRegion<SystemUiOverlayStyle> 浅色状态栏 + 五星热区 ≥44dp 且带 Semantics', (tester) async {
    await resetBox(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionStoreProvider.overrideWithValue(store)],
        child: const MaterialApp(home: ReportPage(aid: '60')),
      ),
    );
    await tester.pump();
    final regions = tester.widgetList<AnnotatedRegion<SystemUiOverlayStyle>>(find.byType(AnnotatedRegion<SystemUiOverlayStyle>)).toList();
    expect(regions.any((r) => r.value == SystemUiOverlayStyle.light), isTrue);

    final star3 = find.bySemanticsLabel('3 星，还不错');
    expect(star3, findsOneWidget);
    final size = tester.getSize(star3);
    expect(size.width, greaterThanOrEqualTo(44));
    expect(size.height, greaterThanOrEqualTo(44));

    await tester.ensureVisible(star3);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(star3);
      await Hive.box('session').flush();
    });
    await tester.pump();
    expect(ReadState.rating('60'), 3);
    expect(find.text('还不错'), findsOneWidget);
  });

  test('shelf_tabs：Set 加速 shelfBooksIn 与秩映射排序 allShelfTabs / shelfTabs', () async {
    final box = Hive.box('session');
    await box.clear();
    await box.put('shelfTabOrder', ['c2', doneShelfTab, '']);

    final lib = LibraryState(
      const {
        '1': LibBook(aid: '1', title: '连载书', img: '', done: false),
        '2': LibBook(aid: '2', title: '完结书', img: '', done: true),
        '3': LibBook(aid: '3', title: '手动归完结', img: '', done: false, cats: ['cat_done']),
        '4': LibBook(aid: '4', title: '手动归连载', img: '', done: true, cats: ['cat_ongoing']),
        '5': LibBook(aid: '5', title: '自定义分类', img: '', done: false, cats: ['c2']),
      },
      const [
        LibCategory('cat_done', '完结'),
        LibCategory('cat_ongoing', '连载'),
        LibCategory('c1', '轻改'),
        LibCategory('c2', '推理'),
      ],
    );

    expect(shelfBooksIn(lib, '').map((b) => b.aid).toSet(), {'1', '2', '3', '4', '5'});
    expect(shelfBooksIn(lib, ongoingShelfTab).map((b) => b.aid).toSet(), {'1', '4', '5'});
    expect(shelfBooksIn(lib, doneShelfTab).map((b) => b.aid).toSet(), {'2', '3', '4'});
    expect(shelfBooksIn(lib, 'c2').map((b) => b.aid).toSet(), {'5'});

    final ordered = allShelfTabs(lib.cats).map((c) => c.id).toList();
    expect(ordered, ['c2', doneShelfTab, '', ongoingShelfTab, 'c1']);

    final shown = shelfTabs(lib.cats, hidden: ['c2', 'c1']).map((c) => c.id).toList();
    expect(shown, [doneShelfTab, '', ongoingShelfTab]);
  });

  testWidgets('SettingsSectionPage：数据页缓存 diskBytes 不重复扫盘；阅读滑块本地预览且松手落盘', (tester) async {
    await resetBox(tester);
    var diskBytesCalls = 0;
    final fakeStore = _CountingImageStore(onDiskBytes: () async {
      diskBytesCalls++;
      return 2 * 1024 * 1024;
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionStoreProvider.overrideWithValue(store),
          imageStoreProvider.overrideWithValue(fakeStore),
        ],
        child: const MaterialApp(home: SettingsSectionPage(section: SettingsSection.data)),
      ),
    );
    await tester.pumpAndSettle();
    expect(diskBytesCalls, 1);
    expect(find.textContaining('2.0 MB'), findsOneWidget);

    // 切换本页无关开关触发 rebuild，不应再次调用 diskBytes()
    await tester.runAsync(() async {
      await tester.tap(find.text('启动时自动清理章节缓存'));
      await Hive.box('session').flush();
    });
    await tester.pumpAndSettle();
    expect(diskBytesCalls, 1);

    // 切到阅读页，测试字号滑块 onChanged 仅更新本地预览，onChangeEnd 才写 readerPrefsProvider
    final container = ProviderContainer(overrides: [sessionStoreProvider.overrideWithValue(store)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: SettingsSectionPage(section: SettingsSection.reading)),
      ),
    );
    await tester.pumpAndSettle();
    final beforeFont = container.read(readerPrefsProvider).fontSize;
    final fontSliderFinder = find.byType(Slider).first;
    await tester.scrollUntilVisible(fontSliderFinder, 300, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    final slider = tester.widget<Slider>(fontSliderFinder);
    slider.onChanged?.call(24);
    await tester.pump();
    expect(container.read(readerPrefsProvider).fontSize, beforeFont);
    expect(find.text('24'), findsOneWidget);
    await tester.runAsync(() async {
      slider.onChangeEnd?.call(24);
      await Hive.box('session').flush();
    });
    await tester.pump();
    expect(container.read(readerPrefsProvider).fontSize, 24);
  });

  testWidgets('AccountAvatar：自定义本地头像使用 ResizeImage 限制解码尺寸', (tester) async {
    await resetBox(tester);
    const png1x1 = <int>[
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
      0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
      0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
      0x42, 0x60, 0x82,
    ];
    final dummyFile = File('${dir.path}/avatar_dummy.png')..writeAsBytesSync(png1x1);
    await tester.runAsync(() async {
      await Hive.box('session').put('avatar', dummyFile.path);
      await Hive.box('session').flush();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionStoreProvider.overrideWithValue(store)],
        child: const MaterialApp(home: Scaffold(body: AccountAvatar(radius: 28))),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
    final avatar = tester.widget<CircleAvatar>(find.byType(CircleAvatar));
    expect(avatar.foregroundImage, isA<ResizeImage>());
    final resized = avatar.foregroundImage! as ResizeImage;
    expect(resized.width, inInclusiveRange(64, 512));
    await tester.pumpWidget(const SizedBox());
  });
}

class _CountingImageStore implements ImageStore {
  _CountingImageStore({required this.onDiskBytes});

  final Future<int> Function() onDiskBytes;

  @override
  Future<int> diskBytes() => onDiskBytes();

  @override
  Future<void> clearDisk() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

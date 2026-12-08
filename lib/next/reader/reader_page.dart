import 'dart:async';
import 'dart:math' as math;

import 'package:battery_plus/battery_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show ValueListenable, compute, defaultTargetPlatform, kIsWeb;
import 'package:flutter/gestures.dart' show PointerDeviceKind, PointerPanZoomUpdateEvent, PointerScrollEvent, PointerScrollInertiaCancelEvent, PointerSignalEvent;
import 'package:flutter/material.dart' hide Text;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../data/wenku8/wenku8_client.dart' show Wenku8Client, runInBackground;
import '../../data/wenku8/wenku8_parser.dart';
import '../../data/wenku8/wenku8_urls.dart';
import '../../models/cat_chapter.dart';
import '../../models/cat_volume.dart';
import '../../models/content.dart';
import '../app.dart' show NextApp;
import '../app_prefs.dart';
import '../book_search.dart';
export '../book_search.dart' show halfWidth;
import '../bookmarks.dart';
import '../cache.dart';
import '../characters.dart';
import '../color_picker.dart';
import '../data.dart';
import '../env.dart';
import '../fonts.dart';
import '../hant.dart';
import '../highlights.dart';
import '../history.dart';
import '../image_cache.dart' show ImageStore, imageStoreProvider, splitCrop;
import '../incognito.dart';
import '../library.dart' show LibraryController, LibraryStore;
import '../main.dart' show enterCompactImageCache, evictInactiveImageCache, exitCompactImageCache;
import '../motion.dart';
import '../net_state.dart';
import '../pages/book_search_sheet.dart';
import '../pages/characters_page.dart';
import '../novel_providers.dart';
import '../pages/rules_page.dart' show showRuleDialog;
import '../progress.dart';
import '../read_state.dart';
import '../routes.dart';
import '../rules.dart';
import '../session.dart' show accessDenied, needsHumanVerification, sessionProvider, wenku8ClientProvider, wenku8UrlsProvider;
import '../settings.dart';
import '../stats.dart';
import '../sync.dart';
import '../text.dart';
import '../unlock.dart';
import '../volume_covers.dart';
import '../volumes.dart';
import '../widgets.dart';
import 'auto_scroll.dart';
import 'paginator.dart';
import 'reader_bg.dart';
import 'jump_history.dart';
import 'reader_body.dart';
import 'reader_chrome.dart';
import 'reader_sheets.dart';
import 'reader_tts.dart';
import 'volume_done.dart';

part 'page/reader_data.dart';
part 'page/reader_overlays.dart';

/// 仅记录当前窗口的需求。真正的活跃请求由 ImageStore 持有，在预取完成时自动摘除。
class ReaderImageWindow {
  (List<String>, List<String>?, List<String>?)? _chapters;
  Set<String> _urls = {};

  void update(ImageStore store, List<String> current, List<String>? prev, List<String>? next) {
    final chapters = (current, prev, next);
    if (chapters == _chapters) return;
    _chapters = chapters;
    final urls = {for (final raw in [...current, ...?next, ...?prev]) if (raw.isNotEmpty) splitCrop(raw).url.replaceFirst('http://', 'https://')};
    final removed = _urls.difference(urls);
    final added = urls.difference(_urls);
    _urls = urls;
    if (removed.isNotEmpty) store.cancelPrefetch(removed);
    if (added.isNotEmpty) store.prefetch(added);
  }
}

/// 阅读器：负责章节调度、进度、书签、键鼠与生命周期；
/// 排版在 `paginator.dart`，正文显示在 `reader_body.dart`，仿真翻页在 `page_curl.dart`，
/// 朗读状态机在 `reader_tts.dart`，弹窗与控制条在 `reader_sheets.dart`。
class ReaderPage extends ConsumerStatefulWidget {
  const ReaderPage({super.key, required this.aid, required this.cid, this.offset});

  final String aid;
  final String cid;

  /// 从书签进来时的章内位置；不传就用保存的阅读进度
  final int? offset;

  @override
  ConsumerState<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends ConsumerState<ReaderPage> with WidgetsBindingObserver, TickerProviderStateMixin {
  // ---- 阅读统计：只在界面可见时计时 ----
  final _watch = Stopwatch()..start();

  void _flushStats() {
    final seconds = _watch.elapsed.inSeconds;
    if (seconds <= 0) return;
    ReadingStats.addSeconds(widget.aid, seconds, cid: _cid);
    final running = _watch.isRunning;
    _watch.reset();
    if (running) _watch.start();
  }

  bool _background = false;

  /// 朗读中退到后台 / 锁屏也算在读，计时不停（暂停了不算）；朗读停下、暂停时若还在后台再停表。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _background = state != AppLifecycleState.resumed;
    if (_background) {
      _autoScroll.stop();
      ReadingProgress.flush();
    }
    if (!_background) {
      _watch.start();
    } else if (!_tts.isListening) {
      _flushStats();
      _watch.stop();
    }
  }

  // ---- 当前章节与位置 ----
  late String _cid = widget.cid;
  bool _bar = false;
  int _epoch = 0; // 同一章内跳转（书签）时递增，让正文重新定位
  // 打开时已经读完的卷：重读它们不再庆祝。要在 initState 里就记下：懒加载的话，第一次用到时（换卷那一刻）
  // 章末已经把刚读完的这卷记成读完，就被当成以前读过的、不庆祝了
  late final Set<String> _doneAtOpen;
  final _celebrated = <String>{};
  int _dir = 1; // 上次换章的方向：1 往后，-1 往前（换章动画往哪边滑）
  int _lead = 0; // 这章第一屏的左页是不是留给上一章（见 PagedBody.lead）
  bool _seamless = false; // 这次换章是翻页翻过来的，不放换章动画
  int _offset = 0; // 当前读到的字符偏移
  Object? _shown; // 正文第一次显示的标记 (cid, epoch)，用来在那一刻初始化 _offset
  int? _initial; // 从书签进来时的起点，只用一次
  String? _recorded;
  String? _selected;
  final _slide = ValueNotifier<double?>(null); // 正在拖底部进度条：拖到的页（滚动模式是百分比），局部刷新不重建整页
  DateTime _scrubUntil = DateTime(0);
  bool get _scrubbing => DateTime.now().isBefore(_scrubUntil);
  void _beginScrub() => _scrubUntil = DateTime.now().add(const Duration(milliseconds: 650));
  final _history = ReaderJumpHistory();
  ReaderLocation? get _back => _history.previous;
  bool _showBackBanner = false;
  Timer? _backBannerTimer;
  String? _bookTitle;
  String _chapterTitle = '';
  CatChapter? _nextChapter;
  final _nav = ReaderNav();
  late final ReaderTtsController _tts;
  late final ReaderAutoScrollController _autoScroll;
  final _pace = ReaderPaceCache();
  int _bookmarkPanel = 0;
  final _sidebarScroll = ScrollController();
  bool _sidebarOpen = false;
  double? _windowBodyWidth;
  double _reservedWidth = 0;
  bool _awaitingResize = false;
  late final _sidebarSlide = AnimationController(vsync: this, duration: AppMotion.standard);
  late final _sidebarPosition = Tween(begin: const Offset(1, 0), end: Offset.zero)
      .chain(CurveTween(curve: AppMotion.decelerate)).animate(_sidebarSlide);
  int _sidebarRequest = 0;
  static const _sidebarChannel = MethodChannel('ark/reader_sidebar');
  bool get _macSidebar => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
  String? _sidebarCharacterId;

  bool _allowsSidebar(ReaderPrefs prefs) =>
      prefs.wideSidebar && (MediaQuery.sizeOf(context).width >= 900 || (_macSidebar && _sidebarOpen));
  static const double _sidebarWidth = 340;

  double _sidebarExtent(ReaderPrefs prefs) {
    final width = MediaQuery.sizeOf(context).width;
    if (!_macSidebar) return _allowsSidebar(prefs) && _sidebarOpen ? _sidebarWidth : 0;
    if (_windowBodyWidth case final base?) {
      // AppKit's method reply and Flutter's resize frame can arrive in either order.
      // Use only the window area already delivered to this frame.
      final growth = (width - base).clamp(0.0, _sidebarWidth);
      if (!_awaitingResize && (growth - _reservedWidth).abs() < 0.01) {
        _windowBodyWidth = null;
      }
      return growth;
    }
    return _reservedWidth;
  }

  Future<bool> _setSidebar(bool open) async {
    if (open == _sidebarOpen) return true;
    final generation = ++_sidebarRequest;
    final currentWidth = MediaQuery.sizeOf(context).width;
    final reduce = AppMotion.reduce(context);
    setState(() {
      if (_macSidebar) _windowBodyWidth ??= currentWidth - _reservedWidth;
      _awaitingResize = _macSidebar;
      _sidebarOpen = open;
    });
    if (!_macSidebar) return true;
    if (!open && !reduce) {
      try {
        await _sidebarSlide.reverse().orCancel;
      } on TickerCanceled {
        return true;
      }
      if (!mounted || generation != _sidebarRequest) return true;
    }
    final double width;
    try {
      width = await _sidebarChannel.invokeMethod<double>('resize', {'open': open}) ?? 0;
    } on PlatformException {
      if (mounted && generation == _sidebarRequest) {
        setState(() {
          _awaitingResize = false;
          _sidebarOpen = _reservedWidth > 0;
          _sidebarSlide.value = _sidebarOpen ? 1 : 0;
        });
      }
      return false;
    }
    if (!mounted || generation != _sidebarRequest) return true;
    setState(() {
      _awaitingResize = false;
      _reservedWidth = width;
      _sidebarOpen = width > 0;
      if (!reduce && _sidebarOpen) {
        _sidebarSlide.forward();
      } else {
        _sidebarSlide.value = _sidebarOpen ? 1 : 0;
      }
    });
    return !open || width > 0;
  }

  Future<void> _toggleSidebar() async {
    final open = !_sidebarOpen;
    final ok = await _setSidebar(open);
    if (mounted && open && !ok && !_sidebarOpen) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('请将窗口向右移，为左侧栏留出空间；全屏时请先退出全屏')));
    }
  }

  List<CatVolume>? _catalogue;
  List<CatChapter> _chapters = const [];
  Map<String, int> _chapterIndex = const {};

  void _useCatalogue(List<CatVolume>? catalogue) {
    if (identical(_catalogue, catalogue)) return;
    _catalogue = catalogue;
    _chapters = catalogue?.expand((v) => v.chapters).toList() ?? const [];
    _chapterIndex = {};
    for (final (i, chapter) in _chapters.indexed) {
      _chapterIndex.putIfAbsent(chapter.cid, () => i);
    }
  }

  CatChapter? _chapterById(String cid) {
    final index = _chapterIndex[cid];
    return index == null ? null : _chapters[index];
  }
  int _settingsTab = 0;
  ({String cid, int start, int end})? _searchFlash;
  Timer? _searchFlashTimer;

  // ---- 网络预取与取消 ----
  final _preloadCancel = CancelToken();
  final _preloaded = <String>{};
  final _inFlightPrefetch = <String>{};
  final _imageWindow = ReaderImageWindow();
  ImageStore? _imageStore;
  VolumeCoverQueue? _coverQueue;
  bool _srPaused = false;
  bool _readerModeEntered = false;
  bool _bgPaused = false;
  bool _compactCacheEntered = false;
  bool _bookQueued = false;
  Animation<double>? _routeAnim;

  void _onRouteStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && mounted) {
      // 阅读页转场到位后，下层路由已进入 Offstage/TickerMode(false) 并卸下封面监听，此时清理可彻底释放后台封面显存
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) evictInactiveImageCache();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final anim = ModalRoute.of(context)?.animation;
    if (!identical(anim, _routeAnim)) {
      _routeAnim?.removeStatusListener(_onRouteStatus);
      _routeAnim = anim;
      if (anim != null) {
        anim.addStatusListener(_onRouteStatus);
        if (anim.status == AnimationStatus.completed) _onRouteStatus(AnimationStatus.completed);
      }
    }
  }

  // ---- 页眉页脚的时间、电量：每分钟刷新一次，只重建页脚 ----
  final _status = ValueNotifier<String>('');
  final _pos = ValueNotifier<int>(0); // 滚动模式页脚用的当前字符偏移
  Timer? _clock;

  Future<void> _tick() async {
    final n = DateTime.now();
    var s = '${n.hour.toString().padLeft(2, '0')}:${n.minute.toString().padLeft(2, '0')}';
    try {
      final level = isWebPreview ? -1 : await Battery().batteryLevel;
      if (level >= 0) s += '  电量 $level%';
    } catch (_) {} // 没有电池的电脑 / 模拟器（返回 -1）/ 取不到就不显示电量
    if (Incognito.on) s += '  无痕';
    if (mounted) _status.value = s;
  }

  // ---- 屏幕常亮、全屏：只在设置变了的时候通知系统 ----
  bool? _keepOn;
  bool? _full;
  double? _bright;
  static const _screen = MethodChannel('ark/screen');

  void _applyBrightness(double want) {
    if (_bright != want) {
      _bright = want;
      _screen.invokeMethod('setBrightness', {'value': want}).ignore();
    }
  }

  void _applyChrome(ReaderPrefs p) {
    if (_keepOn != p.keepScreenOn) {
      _keepOn = p.keepScreenOn;
      WakelockPlus.toggle(enable: p.keepScreenOn);
    }
    if (_full != p.fullscreen) {
      _full = p.fullscreen;
      _setUi();
    }
  }

  /// 全屏时菜单栏出来才显示状态栏；没开全屏就一直显示
  void _setUi() => SystemChrome.setEnabledSystemUIMode(_full == true && !_bar ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);

  // ---- 音量键翻页：安卓原生那边拦下音量键后通过这个通道回调 ----
  static const _vol = MethodChannel('ark/reader_volume_keys');
  bool _volOn = false;
  DateTime _volTurn = DateTime(0);

  /// 开着、而且不在朗读时才拦音量键（朗读时让它调音量）；只在状态变化时通知原生。
  void _syncVolumeKeys(bool want) {
    want = want && !kIsWeb && defaultTargetPlatform == TargetPlatform.android && !_tts.isSpeaking;
    if (want == _volOn) return;
    _volOn = want;
    _vol.invokeMethod('setEnabled', {'enabled': want}).ignore();
  }

  void _leaveReader() {
    _autoScroll.stop();
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(Routes.bookshelf);
    }
  }

  @override
  void initState() {
    super.initState();
    if (_macSidebar) {
      _sidebarChannel.setMethodCallHandler((call) async {
        if (mounted && call.method == 'closed') {
          setState(() {
            _sidebarRequest++;
            _sidebarOpen = false;
            _windowBodyWidth = null;
            _reservedWidth = 0;
            _awaitingResize = false;
            _sidebarSlide.value = 0;
          });
        }
      });
    }
    NextApp.markReaderActive(true);
    final initPrefs = ref.read(readerPrefsProvider);
    if (initPrefs.font == 2) FontStore.ensureLoaded().ignore();
    _autoScroll = ReaderAutoScrollController(
      createTicker: createTicker,
      initialSpeed: initPrefs.autoScrollSpeed,
      initialTurnSeconds: initPrefs.autoTurnSeconds,
      initialMode: initPrefs.mode,
      onScrollStep: (dx) {
        if (!mounted || !ref.read(chapterProvider((widget.aid, _cid))).hasValue) return AutoScrollStep.unavailable;
        final res = _nav.autoScrollStep?.call(dx);
        return res == null ? AutoScrollStep.unavailable : (res ? AutoScrollStep.scrolled : AutoScrollStep.reachedEnd);
      },
      onScrollPause: () => _nav.reportAutoOffset?.call(),
      onNextChapter: () {
        final next = _nextChapter;
        if (!mounted || next == null) return false;
        _go(next.cid, keepAutoScroll: true);
        return true;
      },
      onTurnNext: () {
        if (!mounted || !ref.read(chapterProvider((widget.aid, _cid))).hasValue) return true;
        final (curPage, units) = _nav.page.value;
        if (_nextChapter == null && (units <= 0 || curPage >= units - 1)) return false;
        _nav.next?.call();
        return true;
      },
      onSpeedChanged: (v) => ref.read(readerPrefsProvider.notifier).update(ref.read(readerPrefsProvider).copyWith(autoScrollSpeed: v)),
      onTurnSecondsChanged: (v) => ref.read(readerPrefsProvider.notifier).update(ref.read(readerPrefsProvider).copyWith(autoTurnSeconds: v)),
      onReachedBookEnd: () {
        ReadingProgress.flush();
        if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('已读到最后，自动阅读已停止'), duration: Duration(seconds: 2)));
      },
    );
    _tts = ReaderTtsController(
      readPrefs: () => ref.read(readerPrefsProvider),
      resolveNoticeMeta: _resolveNoticeMeta,
      onSaveProgress: (offset) => ReadingProgress.save(widget.aid, _cid, offset),
      onAdvanceChapter: _advanceTtsChapter,
      onError: (message) {
        if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('朗读出错，已停止：$message')));
      },
      onListeningChanged: _onTtsListeningChanged,
    );
    _vol.setMethodCallHandler((call) async {
      final inv = ref.read(readerPrefsProvider).volumeInvert;
      // 长按：系统连发得很快，隔一段才翻一页，动画才放得完；菜单、弹窗开着时不连翻
      final now = DateTime.now();
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return; // 设置面板、目录这类弹窗开着时不在下面翻页
      if (call.arguments == true && (_bar || now.difference(_volTurn) < const Duration(milliseconds: 300))) return;
      _volTurn = now;
      // 菜单开着时按音量键先只收起菜单，再按才翻页
      if (_bar && (call.method == 'volumeUp' || call.method == 'volumeDown')) return _toggleBar();
      _autoScroll.pauseByUser();
      if (call.method == (inv ? 'volumeUp' : 'volumeDown')) _nav.next?.call();
      if (call.method == (inv ? 'volumeDown' : 'volumeUp')) _nav.prev?.call();
    });
    _tick();
    _clock = Timer.periodic(const Duration(minutes: 1), (_) {
      _tick();
      if (!_background || _tts.isListening) _flushStats();
      _tts.checkSleepTimer();
    });
    _initial = widget.offset;
    _doneAtOpen = Volumes.done(widget.aid).keys.toSet();
    FontStore.ready.addListener(_onFontReady);
    HighlightStore.changes.addListener(_onHighlightsChanged);
    if (!isWebPreview) {
      try {
        final store = ref.read(imageStoreProvider);
        _imageStore = store;
        try {
          store.enterReaderMode();
          _readerModeEntered = true;
        } on Object {
          store.pauseSr();
          _srPaused = true;
        }
      } catch (_) {}
      try {
        final queue = ref.read(volumeCoverQueueProvider);
        _coverQueue = queue;
        queue.pauseBackground();
        LibraryController.pauseBackground();
        _bgPaused = true;
      } catch (_) {}
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _compactCacheEntered) return;
        _compactCacheEntered = true;
        enterCompactImageCache();
      });
    }
    WidgetsBinding.instance.addObserver(this);
    _applyChrome(initPrefs);
    _applyBrightness(initPrefs.customBrightness ? initPrefs.brightness : -1.0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      try {
        if (ref.read(readerPrefsProvider).mode != 0 && !AppPrefs.read('r.tapHintShown', false)) {
          AppPrefs.write('r.tapHintShown', true);
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(content: Text('轻触中央呼出菜单，点两侧翻页，下拉添加书签'), duration: Duration(seconds: 3)),
          );
        }
      } catch (_) {}
    });
  }

  void _onTtsListeningChanged() {
    if (!mounted) return;
    _syncVolumeKeys(ref.read(readerPrefsProvider).volumeKeys);
    if (_background) {
      if (_tts.isListening) {
        _watch.start();
      } else {
        _flushStats();
        _watch.stop();
      }
    }
  }

  Future<({String book, String chapter, String? cover})?> _resolveNoticeMeta() async {
    if (!mounted) return null;
    final novel = ref.read(readerNovelProvider(widget.aid)).value;
    final chapter = _chapterById(_cid)?.title ?? _chapterTitle;
    final img = novel?.detail.imgUrl ?? '';
    String? cover;
    try {
      if (img.isNotEmpty) cover = await ref.read(imageStoreProvider).path(img);
    } catch (_) {}
    if (!mounted) return null;
    return (book: LibraryStore.shown(widget.aid, novel?.detail.title ?? ''), chapter: chapter, cover: cover);
  }

  Future<String?> _advanceTtsChapter() async {
    if (!mounted) return null;
    final prefs = ref.read(readerPrefsProvider);
    _useCatalogue(ref.read(readerNovelProvider(widget.aid)).value?.catalogue);
    final chapters = _chapters;
    final next = _nextIn(chapters, _chapterIndex[_cid] ?? -1, prefs);
    if (next == null) return null;
    _nextChapter = next;
    _go(next.cid, keepTts: true);
    _recordChapter(next.cid, next.title); // 熄屏时界面不重建，build 里记不到读过这章
    final c = await ref.read(chapterProvider((widget.aid, next.cid)).future);
    if (!mounted || _cid != next.cid) return null;
    return c.text;
  }

  Future<void> _startTts(Chapter c) async {
    _autoScroll.stop();
    final started = await _tts.start(c.text, fromOffset: _offset);
    if (!started && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('这一章没有可以朗读的文字')));
    }
  }

  void _toggleAutoScroll(ReaderPrefs prefs) {
    if (_autoScroll.isActive) {
      _autoScroll.stop();
      ReadingProgress.flush();
      return;
    }
    if (_tts.isSpeaking) _tts.stop();
    _autoScroll.start(mode: prefs.mode);
    if (_bar) {
      setState(() => _bar = false);
      _setUi();
    }
  }

  void _onFontReady() {
    if (mounted) setState(() {});
  }

  void _onHighlightsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (_macSidebar) {
      _sidebarChannel.setMethodCallHandler(null);
      if (_sidebarOpen || _windowBodyWidth != null || _reservedWidth > 0) _sidebarChannel.invokeMethod<double>('resize', {'open': false}).ignore();
    }
    NextApp.markReaderActive(false);
    _routeAnim?.removeStatusListener(_onRouteStatus);
    _routeAnim = null;
    if (!_preloadCancel.isCancelled) _preloadCancel.cancel('reader disposed');
    if (_imageStore case final store?) _imageWindow.update(store, const [], null, null);
    if (_compactCacheEntered) {
      _compactCacheEntered = false;
      exitCompactImageCache();
    }
    if (_readerModeEntered) {
      _readerModeEntered = false;
      try {
        _imageStore?.exitReaderMode();
      } catch (_) {}
    } else if (_srPaused) {
      _srPaused = false;
      try {
        _imageStore?.resumeSr();
      } catch (_) {}
    }
    if (_bgPaused) {
      _bgPaused = false;
      _coverQueue?.resumeBackground();
      LibraryController.resumeBackground();
    }
    trimReaderChapterCache();
    ReaderBackground.evictTextureCache();
    clearVolumeEtaCache();
    FontStore.ready.removeListener(_onFontReady);
    HighlightStore.changes.removeListener(_onHighlightsChanged);
    _screen.invokeMethod('setBrightness', {'value': -1.0}).ignore();
    _syncVolumeKeys(false);
    _vol.setMethodCallHandler(null);
    _clock?.cancel();
    _searchFlashTimer?.cancel();
    _backBannerTimer?.cancel();
    _status.dispose();
    _pos.dispose();
    _slide.dispose();
    _sidebarSlide.dispose();
    _sidebarScroll.dispose();
    _nav.page.dispose();
    _autoScroll.dispose();
    _tts.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _flushStats();
    ReadingProgress.flush();
    Sync.auto();
    WakelockPlus.disable();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  /// 下一章；开了"跳过已读章节"时是后面第一个没读过的（全读过就没有下一章）
  CatChapter? _nextIn(List<CatChapter> chapters, int index, ReaderPrefs prefs) {
    if (index < 0) return null;
    if (!prefs.skipRead) return index < chapters.length - 1 ? chapters[index + 1] : null;
    final readSet = ReadState.readView(widget.aid);
    return chapters.skip(index + 1).where((c) => !readSet.contains(c.cid)).firstOrNull;
  }

  /// 记下读到了这一章：阅读历史、章节统计（每章只记一次，正文显示时也走这里）。
  void _recordChapter(String cid, String title) {
    final novel = ref.read(readerNovelProvider(widget.aid)).value;
    if (_recorded == cid || novel == null) return;
    _recorded = cid;
    scheduleMicrotask(() {
      ReadingHistory.record(widget.aid, novel.detail.title, novel.detail.imgUrl, cid, title);
      ReadingStats.addChapter(widget.aid, cid);
      ReadingStats.setMeta(widget.aid, novel.detail.title, novel.detail.author, novel.detail.imgUrl);
    });
  }

  /// 键盘：→ ↓ 空格 PageDown 下一页，← ↑ Shift+空格 PageUp 上一页，] [ 下一章 / 上一章，Esc 呼出 / 收起菜单。
  KeyEventResult _onKey(KeyEvent e, CatChapter? prev, CatChapter? next, int mode) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final key = e.logicalKey;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    final command = HardwareKeyboard.instance.isMetaPressed;
    final alt = HardwareKeyboard.instance.isAltPressed;
    if ((command && (key == LogicalKeyboardKey.bracketLeft || key == LogicalKeyboardKey.bracketRight)) ||
        (alt && (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowRight))) {
      if (e is KeyDownEvent) _moveHistory(forward: key == LogicalKeyboardKey.bracketRight || key == LogicalKeyboardKey.arrowRight);
      return KeyEventResult.handled;
    }
    final scroll = mode == 0;
    if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.pageDown || (key == LogicalKeyboardKey.space && !shift)) {
      _autoScroll.pauseByUser();
      _nav.next?.call();
    } else if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.pageUp || (key == LogicalKeyboardKey.space && shift)) {
      _autoScroll.pauseByUser();
      _nav.prev?.call();
    } else if (key == LogicalKeyboardKey.arrowDown) {
      _autoScroll.pauseByUser();
      scroll ? _nav.scrollBy?.call(80) : _nav.next?.call();
    } else if (key == LogicalKeyboardKey.arrowUp) {
      _autoScroll.pauseByUser();
      scroll ? _nav.scrollBy?.call(-80) : _nav.prev?.call();
    } else if (key == LogicalKeyboardKey.bracketRight && next != null) {
      _jump(next.cid);
    } else if (key == LogicalKeyboardKey.bracketLeft && prev != null) {
      _jump(prev.cid);
    } else if (key == LogicalKeyboardKey.escape) {
      _bar ? _toggleBar() : _leaveReader();
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  final _wheelFilter = ScrollWheelTurnFilter();
  Offset _panDelta = Offset.zero;
  bool _panTurned = false;

  /// 分页模式下滚轮 / macOS 触控板双指翻页：经 [ScrollWheelTurnFilter] 去重，单次轻滑最多翻 1 页。
  void _onWheel(PointerSignalEvent e) {
    if (e is PointerScrollInertiaCancelEvent) {
      _wheelFilter.reset();
      return;
    }
    if (_bar || e is! PointerScrollEvent) return;
    final d = e.scrollDelta.dy != 0 ? e.scrollDelta.dy : e.scrollDelta.dx;
    final turn = _wheelFilter.feed(d, DateTime.now(), kind: e.kind);
    if (turn != 0) _autoScroll.pauseByUser();
    if (turn > 0) _nav.next?.call();
    if (turn < 0) _nav.prev?.call();
  }

  void _onPanZoomUpdate(PointerPanZoomUpdateEvent e) {
    if (_bar || _panTurned) return;
    _panDelta += e.panDelta;
    if (_panDelta.dx.abs() < 48 && _panDelta.dy.abs() < 56) return;
    _panTurned = true;
    _autoScroll.pauseByUser();
    final forward = _panDelta.dx.abs() >= _panDelta.dy.abs() ? _panDelta.dx < 0 : _panDelta.dy < 0;
    forward ? _nav.next?.call() : _nav.prev?.call();
  }

  void _toggleBar() {
    final nextBar = !_bar;
    if (nextBar) _autoScroll.pauseByUser();
    setState(() => _bar = nextBar);
    _setUi();
  }

  /// 跳到某章的某个位置。[offset] 默认章首；往前翻章时传 [kToEnd]，落在上一章的最后一页。
  /// 手动切章会停掉朗读（[keepTts] 是朗读自己读完一章后的自动续读）；往后翻时把离开的这章标为已读。
  /// [lead] 和 [seamless] 是从正文翻进相邻章节时用的：画面已经翻到位了，不再放换章动画。
  void _go(String cid, {int offset = 0, bool keepTts = false, bool keepAutoScroll = false, int lead = 0, bool seamless = false, bool browsing = false, bool keepMenu = false}) {
    if (cid == _cid && offset == _offset) return;
    if (cid != _cid && ref.read(readerPrefsProvider).chapterToast) {
      final t = _chapterById(cid)?.title;
      if (t != null) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t), duration: const Duration(seconds: 2)));
    }
    _flushStats(); // 离开这章前把时间记到这章
    clearVolumeEtaCache();
    if (!keepTts && _tts.isSpeaking) _tts.stop();
    if (keepAutoScroll || _autoScroll.isStepping) {
      _autoScroll.notifyChapterSwitched();
    } else {
      _autoScroll.pauseByUser();
    }
    final next = _nextChapter;
    final forward = !browsing && next != null && cid == next.cid;
    final leavingLocked = ref.read(chapterProvider((widget.aid, _cid))).value?.locked == true;
    // 往后翻出了这一卷、这卷刚好读完：换过去之后弹庆祝卡片
    final finished = forward && !leavingLocked && Volumes.indexOf(widget.aid, cid) != Volumes.indexOf(widget.aid, _cid) ? _justFinished() : null;
    if (forward && !leavingLocked) _markRead();
    ReadingProgress.save(widget.aid, cid, offset == kToEnd ? 0 : offset);
    ReadingProgress.flush();
    if (finished != null) WidgetsBinding.instance.addPostFrameCallback((_) => _celebrate(finished, hasNext: true));
    setState(() {
      if (cid != _cid) _dir = (_chapterIndex[cid] ?? -1) >= (_chapterIndex[_cid] ?? -1) ? 1 : -1;
      _lead = lead;
      _seamless = seamless;
      _offset = offset == kToEnd ? 0 : offset;
      _pos.value = _offset;
      _cid = cid;
      _initial = offset;
      _shown = null;
      _epoch++;
      if (!keepMenu) _bar = false;
    });
  }

  /// 当前这章所在的卷，读完这章就整卷读完了、而且这次还没庆祝过：返回卷序号，否则 null。
  int? _justFinished() {
    if (Incognito.on || !AppPrefs.read(P.volumeDone, true)) return null;
    final i = Volumes.indexOf(widget.aid, _cid);
    if (i < 0) return null;
    final v = Volumes.of(widget.aid)[i];
    if (_doneAtOpen.contains(v.title) || _celebrated.contains(v.title) || v.textCids.isEmpty) return null;
    final read = ReadState.readView(widget.aid);
    return v.textCids.every((c) => c == _cid || read.contains(c)) ? i : null;
  }

  Future<void> _celebrate(int index, {required bool hasNext}) async {
    final v = Volumes.of(widget.aid)[index];
    if (!mounted || !_celebrated.add(v.title)) return;
    if (!hasNext) _markRead(); // 有下一章时 _go 已标过，_cid 也已经换成下一章了
    _flushStats();
    final fallback = ref.read(readerNovelProvider(widget.aid)).value?.detail.imgUrl ?? '';
    final cover = ref.read(volumeCoverQueueProvider).volCover(widget.aid, v, fallback);
    final r = await showVolumeDone(context, aid: widget.aid, vol: v, index: index, cover: cover, hasNext: hasNext);
    if (r == VolumeDoneAction.shelf && mounted) _leaveReader();
  }

  /// 换章时的衔接：翻页模式新的一章像翻过一页那样从翻页方向滑进来、旧的滑出去；滚动模式淡入。关了翻页动画就直接换。
  /// [child] 按章节 id 做 key，所以同一章里改字号、跳书签不会触发。
  Widget _chapterSwitch(ReaderPrefs prefs, Widget child) {
    if (!prefs.pageAnim || AppMotion.reduce(context)) return child;
    return ClipRect(
      child: AnimatedSwitcher(
        duration: _seamless ? Duration.zero : (prefs.mode == 0 ? AppMotion.fast : AppMotion.standard),
        switchInCurve: AppMotion.decelerate,
        switchOutCurve: AppMotion.exit,
        layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [?previous.lastOrNull, ?current]),
        transitionBuilder: (c, a) {
          if (prefs.mode == 0) return FadeTransition(opacity: a, child: c);
          final incoming = c.key == ValueKey(_cid);
          // 离开的那章动画从 1 倒着走到 0，所以终点写在 begin 上
          final from = Offset(incoming ? _dir.toDouble() : -_dir.toDouble(), 0);
          // 结构不能随 _seamless 变，不然正文会被重建
          final position = _seamless ? const AlwaysStoppedAnimation(Offset.zero) : Tween(begin: from, end: Offset.zero).animate(a);
          return SlideTransition(position: position, child: IgnorePointer(ignoring: !incoming, child: c));
        },
        child: child,
      ),
    );
  }

  /// 本卷进度：前面的章按读完算，加上这章读到的比例 [f]，每章一样重。找不到所在的卷时就是本章进度。
  double _volumeProgress(double f, [String? cid]) {
    cid ??= _cid;
    final v = Volumes.of(widget.aid).where((v) => v.cids.contains(cid)).firstOrNull;
    if (v == null) return f;
    return (v.cids.indexOf(cid) + f) / v.cids.length;
  }

  /// 这章是一卷的第一章时，那一卷的封面（宽屏双页才用）
  String? _coverOf(String cid, ReaderPrefs prefs, String fallback) {
    final width = MediaQuery.sizeOf(context).width - _sidebarExtent(prefs);
    if (!prefs.dual || width < 900) return null;
    return volumeCoverOf(ref, widget.aid, cid, fallback);
  }

  /// 正文读到底：受限章节只有一句说明，一打开就“到底”了，不算读过；往后翻过去时 [_go] 照常标记。
  void _onEnd() {
    if (ref.read(chapterProvider((widget.aid, _cid))).value?.locked != true) _markRead();
  }

  void _markRead() {
    final len = ref.read(chapterProvider((widget.aid, _cid))).value?.text.length ?? 0;
    ReadState.mark(widget.aid, _cid, len);
  }

  void _jump(String cid, {int offset = 0}) {
    if (cid == _cid && offset == _offset) return;
    _markBack();
    _go(cid, offset: offset, browsing: true);
  }

  ReaderLocation get _location {
    final len = ref.read(chapterProvider((widget.aid, _cid))).value?.text.length ?? 0;
    final label = ref.read(readerPrefsProvider).mode == 0 ? '${len == 0 ? 0 : (_offset * 100 ~/ len).clamp(0, 100)}%' : '第 ${_nav.page.value.$1 + 1} 页';
    return (cid: _cid, offset: _offset, title: _chapterById(_cid)?.title ?? _chapterTitle, label: label);
  }

  void _markBack() {
    _history.record(_location);
    _backBannerTimer?.cancel();
    _showBackBanner = true;
    _backBannerTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && _showBackBanner) setState(() => _showBackBanner = false);
    });
  }

  void _returnBack() => _moveHistory(forward: false);

  void _moveHistory({required bool forward}) {
    final target = _history.move(_location, forward: forward);
    if (target == null) return;
    _backBannerTimer?.cancel();
    _showBackBanner = false;
    _beginScrub();
    if (target.cid == _cid && target.offset == _offset) {
      setState(() {});
      return;
    }
    _go(target.cid, offset: target.offset, browsing: true, keepMenu: true);
  }

  void _saveOffset(int offset) {
    // 翻了页（点、滑、音量键）就收起菜单；拖底部进度条跳页、朗读/自动阅读跟着翻页时不收
    if (_bar && !_scrubbing && !_tts.isFollowing && !_autoScroll.isStepping && offset != _offset) {
      setState(() => _bar = false);
      _setUi();
    }
    _offset = offset;
    _pos.value = offset;
    ReadingProgress.save(widget.aid, _cid, offset);
    _tts.onUserOffsetChanged(offset, currentText: () => ref.read(chapterProvider((widget.aid, _cid))).value?.text ?? '');
  }

  static final _wsRe = RegExp(r'[\s　]+');

  // ---- 书签 ----
  Future<void> _addBookmark({String? selection}) async {
    final text = ref.read(chapterProvider((widget.aid, _cid))).value?.text ?? '';
    var at = _offset.clamp(0, text.length);
    String excerpt;
    if (selection != null && selection.trim().isNotEmpty) {
      // 选中文字：书签落在选中的那一处（从当前页开头往后找，找不到再退回当前位置）
      final idx = text.indexOf(selection.trim(), (at - 200).clamp(0, text.length));
      if (idx >= 0) at = idx;
      excerpt = selection.trim();
      if (excerpt.length > 40) excerpt = excerpt.substring(0, 40);
    } else {
      excerpt = text.substring(at, (at + 40).clamp(0, text.length)).replaceAll(_wsRe, ' ').trim();
    }
    final added = await Bookmarks.toggle(widget.aid, _bookTitle ?? '', _cid, _chapterTitle, at, excerpt);
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(added ? '已加书签' : '已取消书签'), duration: const Duration(seconds: 1)));
    }
  }

  // ---- 选字菜单与高亮备注 ----
  bool get _hasSelection => (_selected ?? '').isNotEmpty;

  /// 选中的文字变成正则：空白（含缩进、换行）都换成 `\s*`，这样跨段选中也能匹配原文。
  static String _patternOf(String selected) => selected.split(_wsRe).where((e) => e.isNotEmpty).map(RegExp.escape).join(r'\s*');

  /// 只保留我们需要的几项，不带系统自带的全选、分享、搜索、翻译。
  Widget _selectionMenu(BuildContext context, SelectableRegionState state) => AdaptiveTextSelectionToolbar.buttonItems(
    anchors: state.contextMenuAnchors,
    buttonItems: [
      ContextMenuButtonItem(
        label: hz(context, '复制'),
        onPressed: () {
          Clipboard.setData(ClipboardData(text: _selected ?? ''));
          state.clearSelection();
          state.hideToolbar();
        },
      ),
      ContextMenuButtonItem(label: hz(context, '替换/屏蔽'), onPressed: () => _replaceFromSelection(state)),
      ContextMenuButtonItem(label: hz(context, '划线摘录'), onPressed: () => _excerptSelection(state)),
      ContextMenuButtonItem(label: hz(context, '高亮'), onPressed: () => _highlightSelection(state)),
      ContextMenuButtonItem(label: hz(context, '变色'), onPressed: () => _colorSelection(state)),
      ContextMenuButtonItem(
        label: hz(context, '加书签'),
        onPressed: () {
          final text = _selected ?? '';
          state.clearSelection();
          state.hideToolbar();
          _addBookmark(selection: text);
        },
      ),
    ],
  );

  Future<void> _replaceFromSelection(SelectableRegionState state) async {
    final text = (_selected ?? '').trim();
    state.clearSelection();
    state.hideToolbar();
    if (text.isEmpty) return;
    final rule = await showRuleDialog(context, initial: ReplaceRule(pattern: _patternOf(text), replacement: '', kind: RuleKind.replace));
    if (rule == null) return;
    await ReplaceRules.save([...ReplaceRules.all(), rule]);
    if (mounted) ref.invalidate(chapterProvider);
  }

  /// 将选中文字保存为本章自由划线摘录，并弹出颜色/笔记编辑框。
  Future<void> _excerptSelection(SelectableRegionState state) async {
    final selected = (_selected ?? '').trim();
    state.clearSelection();
    state.hideToolbar();
    if (selected.isEmpty) return;
    final text = ref.read(chapterProvider((widget.aid, _cid))).value?.text ?? '';
    if (text.isEmpty) return;
    final matchRange = _locateSelectionRange(text, selected, _offset);
    if (matchRange == null) return;
    final entry = await HighlightStore.add(
      aid: widget.aid,
      cid: _cid,
      chapter: _chapterTitle,
      start: matchRange.$1,
      end: matchRange.$2,
      quote: text.substring(matchRange.$1, matchRange.$2).trim(),
    );
    if (mounted) await _editHighlight(entry);
  }

  /// 在章节正文里定位选中文本对应的 `[start, end)`，优先就近匹配当前偏移附近，支持跨段空白归一化。
  static (int, int)? _locateSelectionRange(String text, String selected, int nearOffset) {
    final anchor = nearOffset.clamp(0, text.length);
    final searchStart = (anchor - 300).clamp(0, text.length);
    var idx = text.indexOf(selected, searchStart);
    if (idx >= 0) return (idx, idx + selected.length);
    idx = text.indexOf(selected);
    if (idx >= 0) return (idx, idx + selected.length);
    final re = RegExp(_patternOf(selected));
    final nearMatch = re.firstMatch(text.substring(searchStart));
    if (nearMatch != null) return (searchStart + nearMatch.start, searchStart + nearMatch.end);
    final anyMatch = re.firstMatch(text);
    if (anyMatch != null) return (anyMatch.start, anyMatch.end);
    return null;
  }

  /// 编辑单条自由划线摘录（切换颜色、写笔记、复制原文或删除）。
  Future<void> _editHighlight(HighlightEntry entry) async {
    final result = await _showHighlightEditDialog(context, entry);
    if (result == null) return;
    if (result.action == 'copied') {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('已复制摘录'), duration: Duration(seconds: 1)));
      return;
    }
    if (result.action == 'delete') {
      await HighlightStore.remove(entry.id);
    } else if (result.action == 'save') {
      await HighlightStore.upsert(
        entry.copyWith(
          note: result.note,
          color: result.color,
          at: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
    if (mounted) setState(() {});
  }

  /// 高亮选中的文字：同一本书里相同的文字只有一条高亮规则，所有出现的地方共用一份备注。随后直接打开备注框。
  Future<void> _highlightSelection(SelectableRegionState state) async {
    final text = (_selected ?? '').trim();
    state.clearSelection();
    state.hideToolbar();
    if (text.isEmpty) return;
    final pattern = _patternOf(text);
    final rules = ReplaceRules.all();
    var rule = rules.where((r) => r.kind == RuleKind.highlight && r.pattern == pattern && (r.aid == widget.aid || r.aid.isEmpty)).firstOrNull;
    if (rule == null) {
      rule = ReplaceRule(pattern: pattern, replacement: '', kind: RuleKind.highlight, color: ruleColors[2], name: text.length <= 8 ? text : '', id: 'h${DateTime.now().microsecondsSinceEpoch}', aid: widget.aid);
      await ReplaceRules.save([...rules, rule]);
      if (mounted) ref.invalidate(chapterProvider);
    }
    if (mounted) await _editNote(rule);
  }

  /// 变色选中的文字：只改字的颜色、不带备注（比如给人物名分色）。同一本书里相同的文字共用一条规则，再选一次可以换色、取消。
  Future<void> _colorSelection(SelectableRegionState state) async {
    final text = (_selected ?? '').trim();
    state.clearSelection();
    state.hideToolbar();
    if (text.isEmpty) return;
    final pattern = _patternOf(text);
    final rules = ReplaceRules.all();
    final old = rules.where((r) => r.kind == RuleKind.color && r.pattern == pattern && r.aid == widget.aid).firstOrNull;
    var color = old?.color ?? ruleColors[5];
    final picked = await showDialog<int>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: Text('变色：${text.length > 12 ? '${text.substring(0, 12)}…' : text}'),
          content: SingleChildScrollView(child: ColorPickerField(color: color, sample: text.length > 8 ? text.substring(0, 8) : text, onChanged: (c) => setLocal(() => color = c))),
          actions: [
            if (old != null) TextButton(onPressed: () => Navigator.pop(context, -1), child: const Text('取消变色')),
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, color), child: const Text('确定')),
          ],
        ),
      ),
    );
    if (picked == null) return;
    if (old != null && picked == -1) {
      await ReplaceRules.remove(old);
    } else {
      final current = ReplaceRules.all();
      await ReplaceRules.save(
        old == null
            ? [...current, ReplaceRule(pattern: pattern, replacement: '', kind: RuleKind.color, color: picked, id: 'c${DateTime.now().microsecondsSinceEpoch}', aid: widget.aid)]
            : [for (final r in current) r.id == old.id ? r.copyWith(color: picked) : r],
      );
    }
    if (mounted) ref.invalidate(chapterProvider);
  }

  // 正文里鼠标拖动是选字，不滚动不翻页（翻页用滚轮、键盘、点两侧）
  Widget _selectable(Widget child) => ScrollConfiguration(
    behavior: ScrollConfiguration.of(context).copyWith(dragDevices: ScrollConfiguration.of(context).dragDevices.difference({PointerDeviceKind.mouse})),
    child: SelectionArea(onSelectionChanged: (c) => _selected = c?.plainText, contextMenuBuilder: _selectionMenu, child: child),
  );

  /// 点高亮文字：显示并修改备注，也可以换颜色、取消高亮。
  Future<void> _editNote(ReplaceRule rule) async {
    final initialText = RuleNotes.get(widget.aid, rule.id);
    final controller = TextEditingController(text: initialText);
    var color = rule.color;
    final result = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: Text(rule.label),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(controller: controller, minLines: 3, maxLines: 8, decoration: const InputDecoration(hint: Text('写点备注：身份、关系、伏笔……', maxLines: 1, overflow: TextOverflow.ellipsis))),
                const SizedBox(height: 12),
                ColorPickerField(color: color, highlight: true, sample: rule.label.length > 8 ? rule.label.substring(0, 8) : rule.label, onChanged: (c) => setLocal(() => color = c)),
              ],
            ),
          ),
          actions: [
            if (rule.aid.isNotEmpty) TextButton(onPressed: () => Navigator.pop(context, 'remove'), child: const Text('取消高亮')),
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
            TextButton(onPressed: () => Navigator.pop(context, 'save'), child: const Text('保存')),
          ],
        ),
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose()); // 弹窗关掉的这一帧还在用
    if (result == null) return;
    final text = controller.text;
    if (result == 'remove') {
      await ReplaceRules.remove(rule);
    } else {
      if (text != initialText) await RuleNotes.set(widget.aid, rule.id, text);
      if (color != rule.color) await ReplaceRules.save([for (final r in ReplaceRules.all()) r.id == rule.id ? r.copyWith(color: color) : r]);
    }
    if (mounted) {
      ref.invalidate(chapterProvider);
      setState(() {});
    }
  }

  Widget _floatingBackButton(ReaderPalette palette, {required bool visible}) => _ReaderFloatingBackButton(palette: palette, visible: visible, onPressed: _leaveReader);

  Widget _loadingState(ReaderPalette palette, String title) => _ReaderLoadingView(
    palette: palette,
    title: title,
    showBack: !_bar,
    onTap: _toggleBar,
    onBack: _leaveReader,
  );

  @override
  Widget build(BuildContext context) {
    ref.listen(incognitoProvider, (_, _) => _tick());
    ref.listen<double>(
      readerPrefsProvider.select((p) => p.customBrightness ? p.brightness : -1.0),
      (_, want) => _applyBrightness(want),
    );
    final incognito = ref.watch(incognitoProvider);
    // 排除 dim 与 brightness，避免拖亮度滑块时重建整页阅读器（dim 由独立 _ReaderDimOverlay 局部消费）
    final prefs = ref.watch(
      readerPrefsProvider.select((p) => p.dim == 0 && p.brightness == 0.5 ? p : p.copyWith(dim: 0, brightness: 0.5)),
    );
    final bgImagePath = ref.watch(readerBgImageProvider);
    _autoScroll.syncPrefs(mode: prefs.mode, scrollSpeed: prefs.autoScrollSpeed, turnSeconds: prefs.autoTurnSeconds);
    _syncVolumeKeys(prefs.volumeKeys);
    _applyChrome(prefs);
    final novel = ref.watch(readerNovelProvider(widget.aid)).value;
    _useCatalogue(novel?.catalogue);
    final chapters = _chapters;
    final index = _chapterIndex[_cid] ?? -1;
    final prev = index > 0 ? chapters[index - 1] : null;
    final next = _nextIn(chapters, index, prefs);
    _nextChapter = next;
    final content = ref.watch(chapterProvider((widget.aid, _cid)));
    // 插图章：一加载好就把整章的图排进下载队列，翻页时不用一张一张现取（网页预览不走图片缓存）
    final images = content.value?.images ?? const <String>[];
    if (!isWebPreview) {
      List<String>? adjacentImages(CatChapter? chapter) {
        if (chapter == null) return null;
        final provider = chapterProvider((widget.aid, chapter.cid));
        return ref.exists(provider) ? ref.read(provider).value?.images : null;
      }
      final before = adjacentImages(prev), after = adjacentImages(next);
      if (_imageStore != null || images.isNotEmpty || before?.isNotEmpty == true || after?.isNotEmpty == true) {
        final ImageStore store = _imageStore ?? ref.read(imageStoreProvider);
        _imageStore = store;
        _imageWindow.update(store, images, before, after);
      }
    }

    final appTheme = Theme.of(context);
    final basePalette = readerPaletteOf(prefs, appTheme.colorScheme);
    final baseHeading = readerHeadingAccent(context, prefs, basePalette);
    final fallbackCover = novel?.detail.imgUrl ?? '';
    // 仅开启暖色护眼（未开灰度/反色）时始终将暖色直算到文字与背景色，仅对插图、卷封面和背景图片施加局部 ColorFiltered，
    // 彻底消除带插图章或双页跨卷章退化为全屏 ColorFiltered saveLayer 的问题
    final directWarm = prefs.warm > 0 && !prefs.grayscale && !prefs.invert;
    final imageWarmFilter = directWarm
        ? ColorFilter.matrix(combineReaderColorMatrix(warm: prefs.warm, grayscale: false, invert: false)!)
        : null;
    final palette = directWarm
        ? ReaderPalette(applyReaderWarmColor(basePalette.bg, prefs.warm), applyReaderWarmColor(basePalette.fg, prefs.warm))
        : basePalette;
    final heading = directWarm && baseHeading != null ? (applyReaderWarmColor(baseHeading.$1, prefs.warm), baseHeading.$2) : baseHeading;
    // 菜单里的强调色：有章节标题色（晴空、角色主题）就用它，和正文是一套
    final rawAccent = baseHeading?.$1 ?? appTheme.colorScheme.primary;
    final accent = directWarm ? applyReaderWarmColor(rawAccent, prefs.warm) : rawAccent;
    final readerTheme = readerThemeData(appTheme, palette, accent);
    final isDarkBg = ThemeData.estimateBrightnessForColor(palette.bg) == Brightness.dark;
    final overlayStyle = (isDarkBg ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: isDarkBg ? Brightness.light : Brightness.dark,
    );

    // 章节一加载好就预加载后面几章（后台低优队列，跳过已在途/已缓存网络拉取）
    if (index >= 0 && content.hasValue) {
      for (final ahead in chapters.skip(index + 1).take(prefs.prefetch)) {
        if (_preloaded.add(ahead.cid)) {
          Future.microtask(() => _prefetchAhead(ahead.cid, prefs.prefetchWifi));
        }
      }
      if (prefs.prefetch > 0 && prefs.prefetchBook && !_bookQueued && !isWebPreview) {
        _bookQueued = true;
        Future.microtask(() => _cacheBook(chapters, index));
      }
    }

    final title = index >= 0 ? chapters[index].title : '';
    _bookTitle = novel == null ? null : LibraryStore.shown(widget.aid, novel.detail.title);
    _chapterTitle = title;
    final f = FontStore.resolve(prefs.font);
    final style = readerStyle(prefs, palette.fg, family: f.family, fallback: f.fallback);
    ref.watch(bookCharactersChangesProvider);
    final noted = RuleNotes.keysView(widget.aid);
    final addon = ref.watch(unlockAddonProvider);
    final bottomPad = MediaQuery.viewPaddingOf(context).bottom;
    final topPad = MediaQuery.viewPaddingOf(context).top;
    final readerBg = ReaderBackground(
      baseColor: palette.bg,
      fgColor: palette.fg,
      texture: prefs.bgTexture,
      imagePath: bgImagePath,
      imageOpacity: prefs.bgImageOpacity,
      imageColorFilter: imageWarmFilter,
    );
    final hasCustomBg = readerBg.hasCustomLayer;
    final pageCurlOwnsBg = prefs.mode >= 2 && content.hasValue && !(prefs.font == 2 && !FontStore.ready.value);
    final bgKey = Object.hash(prefs.bgTexture, bgImagePath, prefs.bgImageOpacity, directWarm ? prefs.warm : 0.0, _searchFlash?.cid, _searchFlash?.start);
    final chromeNeedsEta = prefs.headerLeft == ReaderChromeField.volumeEta ||
        prefs.headerRight == ReaderChromeField.volumeEta ||
        prefs.footerLeft == ReaderChromeField.volumeEta ||
        prefs.footerRight == ReaderChromeField.volumeEta;
    final chromeConfig = ReaderChromeConfig(
      headerLeft: prefs.headerLeft,
      headerRight: prefs.headerRight,
      footerLeft: prefs.footerLeft,
      footerRight: prefs.footerRight,
      bookTitle: _bodyTitle(_bookTitle ?? ''),
      volumeEta: chromeNeedsEta
          ? (frac) => resolveVolumeEtaText(
                aid: widget.aid,
                cid: _cid,
                currentChapterChars: content.value?.text.length ?? 0,
                chapterFraction: frac,
                volumeProgress: _volumeProgress(frac),
                pace: _pace.read(ReadingStats.changes.value, DateTime.now()),
              )
          : null,
    );

    ref.listen(readerPrefsProvider.select((p) => p.wideSidebar), (_, enabled) {
      if (!enabled && _sidebarOpen) unawaited(_setSidebar(false));
    });
    final readingSurface = Focus(
          autofocus: true,
          onKeyEvent: (_, e) => _onKey(e, prev, next, prefs.mode),
          child: Listener(
            onPointerSignal: prefs.mode == 0 ? null : _onWheel,
            onPointerPanZoomStart: prefs.mode == 0
                ? null
                : (_) {
                    _panDelta = Offset.zero;
                    _panTurned = false;
                  },
            onPointerPanZoomUpdate: prefs.mode == 0 ? null : _onPanZoomUpdate,
            child: Scaffold(
              resizeToAvoidBottomInset: false, // 键盘盖在上面，不把正文压矮（压矮会重新分页、跳页）
              backgroundColor: palette.bg,
              body: _filtered(
                prefs,
                skipWarm: directWarm,
                Stack(
                  key: GlobalObjectKey(_nav),
                  children: [
                    // 翻页模式启用 PageCurl 且页内自带背景时，底层只放轻量纯色兜底加载/错误态，避免叠两层 ReaderBackground
                    Positioned.fill(child: pageCurlOwnsBg ? ColoredBox(color: palette.bg) : readerBg),
                    _chapterSwitch(
                      prefs,
                      KeyedSubtree(
                        key: ValueKey(_cid),
                        child: content.when(
                          loading: () => _loadingState(palette, title),
                          error: (e, _) => Theme(
                            data: readerTheme,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                GestureDetector(
                                  behavior: HitTestBehavior.translucent,
                                  onTap: _toggleBar,
                                  child: StatePanel(title: '章节加载失败', detail: e.toString(), error: e, onRetry: () => ref.invalidate(chapterProvider((widget.aid, _cid)))),
                                ),
                                _floatingBackButton(palette, visible: !_bar),
                              ],
                            ),
                          ),
                          data: (c) {
                            // 自选字体还在后台加载（刚启动就从小组件直接进来时）：等它好了再排版，不然分页按别的字体算
                            if (prefs.font == 2 && !FontStore.ready.value) return _loadingState(palette, title);
                            if (_shown != (_cid, _epoch)) {
                              // 这一章第一次显示：起点取书签 / 保存的进度，之后 _offset 随翻页更新
                              _shown = (_cid, _epoch);
                              final saved = ReadingProgress.of(widget.aid);
                              _offset = _initial ?? (saved?.cid == _cid ? saved!.offset : _offset);
                              _initial = null;
                            }
                            _recordChapter(_cid, title);
                            final chapterHighlights = placeHighlights(c.text, HighlightStore.forChapter(widget.aid, _cid));
                            InlineSpan spanOfHighlight(int from, int to, (int, int)? hl) {
                              final activeHl = _tts.text == c.text
                                  ? hl
                                  : (_searchFlash != null && _searchFlash!.cid == _cid ? (_searchFlash!.start, _searchFlash!.end) : null);
                              return buildSpan(c, from, to, style, noted, activeHl, accent, chapterHighlights);
                            }
                            InlineSpan spanOf(int from, int to) => spanOfHighlight(from, to, _tts.highlight.value);
                            final key = ValueKey((_cid, _epoch, prefs.mode));
                            void onMark(Mark m) => _onMarkTap(m, palette, accent);
                            // 相邻章节：有缓存、或者预加载已经取了才接上，不为这个多联网（预加载关了、不在 Wi-Fi 时就还是原来的换章动画）
                            ChapterPeek? peek(CatChapter? ch) {
                              if (ch == null) return null;
                              final p = chapterProvider((widget.aid, ch.cid));
                              if (!ChapterCache.has(widget.aid, ch.cid) && !ref.exists(p)) return null;
                              final v = ref.watch(p).value;
                              if (v == null) return null;
                              final peekHighlights = placeHighlights(v.text, HighlightStore.forChapter(widget.aid, ch.cid));
                              return ChapterPeek(
                                chapter: v,
                                title: _bodyTitle(ch.title),
                                spanOf: (from, to) => buildSpan(v, from, to, style, noted, null, null, peekHighlights),
                                cover: _coverOf(ch.cid, prefs, fallbackCover),
                                volumeProgress: (f) => _volumeProgress(f, ch.cid),
                              );
                            }

                            return prefs.mode == 0
                                ? ScrollBody(
                                    key: key,
                                    chapter: c,
                                    spanOf: spanOf,
                                    spanOfHighlight: spanOfHighlight,
                                    highlight: _tts.highlight,
                                    style: style,
                                    margin: prefs.margin,
                                    paragraphSpacing: prefs.paragraphSpacing,
                                    title: _bodyTitle(title),
                                    headingAccent: heading,
                                    startOffset: _offset,
                                    onOffset: (value) {
                                      if (key.value.$1 == _cid && key.value.$2 == _epoch) _saveOffset(value);
                                    },
                                    onEnd: _onEnd,
                                    // 全书最后一章滑到底再往后：这卷刚读完就庆祝一下
                                    onNext: next == null ? (_justFinished() == null ? null : () => _celebrate(_justFinished()!, hasNext: false)) : () => _go(next.cid),
                                    nextLabel: next == null ? '读完了' : '下一章',
                                    wrap: _selectable,
                                    onTapZone: _toggleBar,
                                    menuOpen: () => _bar,
                                    tapZone: prefs.tapZone,
                                    tapInvert: prefs.tapInvert,
                                    onMark: onMark,
                                    userHighlights: chapterHighlights,
                                    onHighlightTap: _editHighlight,
                                    nav: _nav,
                                    hasSelection: () => _hasSelection,
                                    onPullDown: _addBookmark,
                                    marked: () => Bookmarks.has(widget.aid, _cid, _offset),
                                    onUserInteract: _autoScroll.pauseByUser,
                                    showHeader: prefs.showStatus && chromeConfig.hasHeader,
                                    imageColorFilter: imageWarmFilter,
                                  )
                                : PagedBody(
                                    key: key,
                                    chapter: c,
                                    spanOf: spanOf,
                                    spanOfHighlight: spanOfHighlight,
                                    highlight: _tts.highlight,
                                    style: style,
                                    margin: prefs.margin,
                                    paragraphSpacing: prefs.paragraphSpacing,
                                    title: _bodyTitle(title),
                                    headingAccent: heading,
                                    prevChapter: peek(prev),
                                    nextChapter: peek(next),
                                    volumeCover: _coverOf(_cid, prefs, fallbackCover),
                                    lead: _lead,
                                    arrivedBack: _seamless && _dir < 0,
                                    onTurn: (dir, lead, offset) => _go(dir > 0 ? next!.cid : prev!.cid, offset: offset, lead: lead, seamless: true),
                                    curl: prefs.mode >= 2,
                                    cover: prefs.mode == 3,
                                    dual: prefs.dual,
                                    status: _status,
                                    showFooter: prefs.showStatus,
                                    animate: prefs.pageAnim,
                                    volumeProgress: _volumeProgress,
                                    onPullDown: _addBookmark,
                                    marked: () => Bookmarks.has(widget.aid, _cid, _offset),
                                    background: palette.bg,
                                    pageBackground: hasCustomBg ? readerBg : null,
                                    backgroundKey: bgKey,
                                    imageColorFilter: imageWarmFilter,
                                    chromeConfig: chromeConfig,
                                    onUserInteract: _autoScroll.pauseByUser,
                                    color: palette.fg,
                                    startOffset: _offset,
                                    onOffset: _saveOffset,
                                    onEnd: _onEnd,
                                    onPrev: prev == null ? null : () => _go(prev.cid, offset: kToEnd),
                                    // 全书最后一章再往后翻：这卷刚读完就庆祝一下
                                    onNext: next == null ? (_justFinished() == null ? null : () => _celebrate(_justFinished()!, hasNext: false)) : () => _go(next.cid),
                                    wrap: _selectable,
                                    onTapZone: _toggleBar,
                                    menuOpen: () => _bar,
                                    tapZone: prefs.tapZone,
                                    tapInvert: prefs.tapInvert,
                                    onMark: onMark,
                                    userHighlights: chapterHighlights,
                                    onHighlightTap: _editHighlight,
                                    nav: _nav,
                                    hasSelection: () => _hasSelection,
                                  );
                          },
                        ),
                      ),
                    ),
                    _ReaderLockedBanner(
                      visible: content.value?.locked == true && !_bar,
                      palette: palette,
                      accent: accent,
                      bottomPad: bottomPad,
                      hasAddon: addon != null,
                      unlockEnabled: AppPrefs.read(P.unlock, true),
                      onRetry: () => ref.invalidate(chapterProvider((widget.aid, _cid))),
                      onOpenUnlockSettings: () => context.push(Routes.settingsSection('unlock')).then((_) {
                        if (mounted) ref.invalidate(chapterProvider((widget.aid, _cid)));
                      }),
                    ),
                    if (prefs.mode == 0 && prefs.showStatus && chromeConfig.hasHeader && content.hasValue)
                      _ReaderScrollChromeBar(
                        key: const ValueKey('reader_scroll_header'),
                        isHeader: true,
                        palette: palette,
                        hasCustomBg: hasCustomBg,
                        margin: prefs.margin,
                        edgePad: topPad,
                        leftField: chromeConfig.headerLeft,
                        rightField: chromeConfig.headerRight,
                        chapterTitle: _bodyTitle(title),
                        bookTitle: chromeConfig.bookTitle,
                        status: _status,
                        pos: _pos,
                        chapter: content.value!,
                        volumeProgress: _volumeProgress,
                        volumeEta: chromeConfig.volumeEta,
                      ),
                    if (prefs.mode == 0 && prefs.showStatus && chromeConfig.hasFooter && content.hasValue)
                      _ReaderScrollChromeBar(
                        key: const ValueKey('reader_scroll_footer'),
                        isHeader: false,
                        palette: palette,
                        hasCustomBg: hasCustomBg,
                        margin: prefs.margin,
                        edgePad: bottomPad,
                        leftField: chromeConfig.footerLeft,
                        rightField: chromeConfig.footerRight,
                        chapterTitle: _bodyTitle(title),
                        bookTitle: chromeConfig.bookTitle,
                        status: _status,
                        pos: _pos,
                        chapter: content.value!,
                        volumeProgress: _volumeProgress,
                        volumeEta: chromeConfig.volumeEta,
                      ),
                    // 亮度遮罩：独立 Consumer 仅监听 dim，盖住正文和页脚，不盖菜单栏和朗读/自动阅读条，不挡点击
                    const Positioned.fill(key: ValueKey('reader_dim'), child: _ReaderDimOverlay()),
                    // 翻页模式自动翻页的极细底部倒计时进度条
                    Positioned(
                      key: const ValueKey('reader_auto_turn_progress'),
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: ReaderAutoTurnProgressBar(controller: _autoScroll, palette: palette, accent: accent),
                    ),
                    // 跳转后的 5 秒悬浮撤销条（菜单收起时直接显示，一键返回跳转前位置）
                    _ReaderUndoJumpBanner(
                      key: const ValueKey('reader_undo_jump_bar'),
                      visible: !_bar && _showBackBanner && _back != null,
                      palette: palette,
                      accent: accent,
                      bottomPad: bottomPad,
                      label: _back == null ? '' : (_back!.cid == _cid ? '返回 ${_back!.label}' : '返回「${_back!.title}」'),
                      onReturn: _returnBack,
                      onDismiss: () {
                        _backBannerTimer?.cancel();
                        setState(() => _showBackBanner = false);
                      },
                    ),
                    // 朗读中或自动阅读中且菜单收起时：底部浮现紧凑胶囊控制条
                    Positioned(
                      key: const ValueKey('reader_float_bar'),
                      left: 16,
                      right: 16,
                      bottom: bottomPad + 36,
                      child: ValueListenableBuilder<bool>(
                        valueListenable: _tts.active,
                        builder: (_, speaking, _) => ListenableBuilder(
                          listenable: _autoScroll,
                          builder: (_, _) {
                            final showFloat = !_bar && (speaking || _autoScroll.isActive);
                            return AppReveal(
                              visible: showFloat,
                              offset: const Offset(0, 0.28),
                              beginScale: 0.95,
                              duration: AppMotion.standard,
                              reverseDuration: AppMotion.fast,
                              child: Center(
                                child: speaking
                                    ? ReaderTtsBar(
                                        tts: _tts,
                                        palette: palette,
                                        accent: accent,
                                        onOpenSettings: () => _openTtsSheet(palette, accent),
                                      )
                                    : ReaderAutoScrollBar(
                                        controller: _autoScroll,
                                        palette: palette,
                                        accent: accent,
                                      ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                    // 顶部菜单栏：滑动 + 渐隐过渡，退场完成后彻底卸载子节点
                    Positioned(
                      key: const ValueKey('reader_top_bar'),
                      top: 0,
                      left: 0,
                      right: 0,
                      child: _ReaderSlideBar(
                        visible: _bar,
                        hiddenOffset: const Offset(0, -1),
                        builder: (context) => AnimatedContainer(
                          duration: AppMotion.dur(context, AppMotion.standard),
                          curve: AppMotion.curve,
                          decoration: BoxDecoration(
                            color: palette.bg,
                            border: Border(bottom: BorderSide(color: palette.fg.withValues(alpha: 0.12))), // 不要阴影：阴影会把正文一行字切成两半
                          ),
                          child: Material(
                            type: MaterialType.transparency,
                            child: SafeArea(
                              bottom: false,
                              child: Row(
                                children: [
                                  IconButton(tooltip: hz(context, '返回'), icon: Icon(Icons.arrow_back, color: palette.fg), onPressed: _leaveReader),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: appTheme.textTheme.titleMedium?.copyWith(color: palette.fg)),
                                        if (_bookTitle != null) Text(_bookTitle!, maxLines: 1, overflow: TextOverflow.ellipsis, style: appTheme.textTheme.bodySmall?.copyWith(color: palette.fg.withValues(alpha: 0.6))),
                                      ],
                                    ),
                                  ),
                                  if (incognito)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 4),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                        decoration: BoxDecoration(color: palette.fg.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(999)),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(Icons.visibility_off_outlined, size: 13, color: palette.fg.withValues(alpha: 0.75)),
                                            const SizedBox(width: 4),
                                            Text('无痕', style: TextStyle(fontSize: 11, color: palette.fg.withValues(alpha: 0.75))),
                                          ],
                                        ),
                                      ),
                                    ),
                                  IconButton(
                                    tooltip: hz(context, '书内搜索'),
                                    visualDensity: VisualDensity.compact,
                                    icon: Icon(Icons.search, size: 22, color: palette.fg),
                                    onPressed: () => _openSearchSheet(novel?.catalogue ?? const [], palette, accent),
                                  ),
                                  IconButton(
                                    tooltip: hz(context, '人物词典'),
                                    visualDensity: VisualDensity.compact,
                                    icon: Icon(Icons.people_outline, size: 22, color: palette.fg),
                                    onPressed: _openCharactersPage,
                                  ),
                                  const SizedBox(width: 4),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    // 底部菜单栏：滑动 + 渐隐过渡，退场完成后彻底卸载（避免日常翻页时屏幕外 Slider 重建）
                    Positioned(
                      key: const ValueKey('reader_bottom_bar'),
                      bottom: 0,
                      left: 0,
                      right: 0,
                      child: _ReaderSlideBar(
                        visible: _bar,
                        hiddenOffset: const Offset(0, 1),
                        builder: (context) => AnimatedContainer(
                          duration: AppMotion.dur(context, AppMotion.standard),
                          curve: AppMotion.curve,
                          decoration: BoxDecoration(
                            color: palette.bg,
                            border: Border(top: BorderSide(color: palette.fg.withValues(alpha: 0.12))),
                          ),
                          child: Material(
                            type: MaterialType.transparency,
                            child: SafeArea(
                              top: false,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ValueListenableBuilder<bool>(
                                    valueListenable: _tts.active,
                                    builder: (_, speaking, _) => ListenableBuilder(
                                      listenable: _autoScroll,
                                      builder: (_, _) => AppCollapse(
                                        visible: speaking || _autoScroll.isActive,
                                        duration: AppMotion.fast,
                                        reverseDuration: AppMotion.fast,
                                        child: speaking
                                            ? ReaderTtsBar(
                                                tts: _tts,
                                                palette: palette,
                                                accent: accent,
                                                embedded: true,
                                                onOpenSettings: () => _openTtsSheet(palette, accent),
                                              )
                                            : ReaderAutoScrollBar(
                                                controller: _autoScroll,
                                                palette: palette,
                                                accent: accent,
                                                embedded: true,
                                              ),
                                      ),
                                    ),
                                  ),
                                  // 拖的是本章的页（滚动模式是本章的比例），拖的时候上面显示章节名和页码，松手跳过去；跨章用两边的按钮或目录
                                  if (content.hasValue)
                                    ValueListenableBuilder<(int, int)>(
                                      valueListenable: _nav.page,
                                      builder: (context, pg, _) => ValueListenableBuilder<double?>(
                                        valueListenable: _slide,
                                        builder: (context, slide, _) {
                                          final paged = prefs.mode != 0;
                                          final c = content.value!;
                                          final total = paged ? pg.$2 : 100;
                                          final sliderMax = paged ? total - 1 : 100;
                                          final cur = paged ? pg.$1.toDouble() : 100 * (_nav.scrollFraction?.call() ?? 0.0);
                                          final shown = (slide ?? cur.toDouble()).round();
                                          final label = paged ? '${shown + 1} / $total' : '$shown%';
                                          final targetOffset = slide == null ? null : _nav.previewOffset?.call(paged ? shown.toDouble() : slide / 100);
                                          final excerpt = targetOffset == null ? '' : c.excerptAt(targetOffset);
                                          return Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              if (excerpt.isNotEmpty)
                                                Padding(
                                                  key: const ValueKey('reader_scrub_preview'),
                                                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                                                  child: Text(excerpt, maxLines: 2, overflow: TextOverflow.ellipsis, style: appTheme.textTheme.bodyMedium?.copyWith(color: palette.fg)),
                                                ),
                                              Padding(
                                                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                                                child: Row(
                                                  children: [
                                                    Expanded(
                                                      child: Text(
                                                        slide == null ? label : '$title · $label',
                                                        textAlign: _back == null || slide != null ? TextAlign.center : TextAlign.start,
                                                        maxLines: 1,
                                                        overflow: TextOverflow.ellipsis,
                                                        style: appTheme.textTheme.bodySmall?.copyWith(
                                                          color: palette.fg.withValues(alpha: slide == null ? 0.6 : 1),
                                                          fontWeight: slide == null ? null : FontWeight.w600,
                                                          fontFeatures: const [FontFeature.tabularFigures()],
                                                        ),
                                                      ),
                                                    ),
                                                    AppCollapse(
                                                      visible: _back != null && slide == null,
                                                      axis: Axis.horizontal,
                                                      duration: AppMotion.fast,
                                                      child: _back == null
                                                          ? const SizedBox.shrink()
                                                          : ConstrainedBox(
                                                              constraints: BoxConstraints(maxWidth: (MediaQuery.sizeOf(context).width * 0.4).clamp(80, 220).toDouble()),
                                                              child: TextButton.icon(
                                                                style: TextButton.styleFrom(foregroundColor: palette.fg, visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 10), side: BorderSide(color: palette.fg.withValues(alpha: 0.25))),
                                                                onPressed: _returnBack,
                                                                icon: const Icon(Icons.undo_rounded, size: 16),
                                                                label: Text(_back!.cid == _cid ? '返回${_back!.label}' : '返回「${_back!.title}」', maxLines: 1, overflow: TextOverflow.ellipsis),
                                                              ),
                                                            ),
                                                    ),
                                                    if (_history.next != null && slide == null)
                                                      IconButton(
                                                        tooltip: hz(context, '前进到下一处'),
                                                        icon: const Icon(Icons.redo_rounded),
                                                        onPressed: () => _moveHistory(forward: true),
                                                      ),
                                                  ],
                                                ),
                                              ),
                                              Row(
                                                children: [
                                                  IconButton(
                                                    tooltip: hz(context, '上一章'),
                                                    color: palette.fg,
                                                    disabledColor: palette.fg.withValues(alpha: 0.3),
                                                    icon: const Icon(Icons.skip_previous_rounded),
                                                    onPressed: prev == null
                                                        ? null
                                                        : () {
                                                            _jump(prev.cid);
                                                          },
                                                  ),
                                                  Expanded(
                                                    child: total > 1
                                                        ? SliderTheme(
                                                            data: _menuSlider(context, accent, palette),
                                                            child: Listener(
                                                              onPointerCancel: (_) => _slide.value = null,
                                                              child: Slider(
                                                                min: 0,
                                                                max: sliderMax.toDouble(),
                                                                divisions: paged ? total - 1 : null,
                                                                value: (slide ?? cur.toDouble()).clamp(0, sliderMax).toDouble(),
                                                                onChanged: (v) => _slide.value = v,
                                                                onChangeEnd: (v) {
                                                                  if (_slide.value == null) return;
                                                                  _slide.value = null;
                                                                  if (paged ? v.round() == pg.$1 : (v - cur).abs() < 0.0001) return;
                                                                  _markBack();
                                                                  _beginScrub(); // 跳页（含仿真翻页动画完成时）触发的保存进度不收起菜单
                                                                  paged ? _nav.toPage?.call(v.round()) : _nav.toFraction?.call(v / 100);
                                                                },
                                                              ),
                                                            ),
                                                          )
                                                        : const SizedBox(height: 48),
                                                  ),
                                                  IconButton(
                                                    tooltip: hz(context, '下一章'),
                                                    color: palette.fg,
                                                    disabledColor: palette.fg.withValues(alpha: 0.3),
                                                    icon: const Icon(Icons.skip_next_rounded),
                                                    onPressed: next == null
                                                        ? null
                                                        : () {
                                                            _jump(next.cid);
                                                          },
                                                  ),
                                                ],
                                              ),
                                            ],
                                          );
                                        },
                                      ),
                                    ),
                                  ValueListenableBuilder<bool>(
                                    valueListenable: _tts.active,
                                    builder: (_, speaking, _) => ListenableBuilder(
                                      listenable: _autoScroll,
                                      builder: (_, _) {
                                        final autoActive = _autoScroll.isActive;
                                        return Row(
                                          children: [
                                            if (_allowsSidebar(prefs))
                                              IconButton(
                                                key: const ValueKey('reader_sidebar_toggle'),
                                                tooltip: hz(context, _sidebarOpen ? '收起侧栏' : '展开侧栏'),
                                                icon: Icon(_sidebarOpen ? Icons.chevron_right : Icons.chevron_left, color: palette.fg),
                                                onPressed: _toggleSidebar,
                                              ),
                                            for (final item in <(IconData, String, VoidCallback, VoidCallback?)>[
                                              (Icons.format_list_bulleted_rounded, '目录', () => _openCatalogueSheet(novel?.catalogue ?? const [], palette, accent), null),
                                              (Bookmarks.has(widget.aid, _cid, _offset) ? Icons.bookmark : Icons.bookmark_border, '书签', _addBookmark, null),
                                              (
                                                autoActive ? Icons.stop_circle_outlined : Icons.slow_motion_video_rounded,
                                                autoActive ? '停自动' : '自动阅读',
                                                () => _toggleAutoScroll(prefs),
                                                null,
                                              ),
                                              (
                                                speaking ? Icons.stop_circle_outlined : Icons.record_voice_over_outlined,
                                                speaking ? '停止' : '朗读',
                                                () => speaking ? _tts.stop() : content.whenData(_startTts),
                                                () => _openTtsSheet(palette, accent),
                                              ),
                                              (Icons.settings_outlined, '设置', () => _openSettingsSheet(palette, accent), null),
                                            ])
                                              Expanded(
                                                child: AppPressScale(
                                                  scale: 0.92,
                                                  child: InkWell(
                                                    onTap: item.$3,
                                                    onLongPress: item.$4,
                                                    child: Padding(
                                                      padding: const EdgeInsets.symmetric(vertical: 8),
                                                      child: Column(
                                                        mainAxisSize: MainAxisSize.min,
                                                        children: [
                                                          AppIconSwap(
                                                            child: Icon(item.$1, key: ValueKey(item.$1), size: 21, weight: 300, color: palette.fg.withValues(alpha: 0.85)),
                                                          ),
                                                          const SizedBox(height: 3),
                                                          Text(item.$2, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: palette.fg.withValues(alpha: 0.65))),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                          ],
                                        );
                                      },
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
    final extent = _sidebarExtent(prefs);
    final sidebar = extent > 0;
    final characterId = _sidebarCharacterId;
    final character = sidebar && characterId != null ? BookCharacters.byId(widget.aid, characterId) : null;
    final media = MediaQuery.of(context);
    final readerMedia = sidebar ? media.copyWith(size: Size(media.size.width - extent, media.size.height)) : media;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: PopScope(
        canPop: !_bar,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) _autoScroll.stop();
          if (!didPop && _bar) _toggleBar();
        },
        child: Row(children: [
          SizedBox(
            width: extent,
            child: !sidebar ? null : ClipRect(child: SlideTransition(
              position: _macSidebar ? _sidebarPosition : const AlwaysStoppedAnimation(Offset.zero),
              child: Theme(
                data: readerTheme,
                child: Material(
                  color: palette.bg,
                  child: SafeArea(child: Column(children: [
                    Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                      if (character != null)
                        IconButton(tooltip: hz(context, '返回目录'), icon: const Icon(Icons.arrow_back), onPressed: () => setState(() => _sidebarCharacterId = null)),
                      const Spacer(),
                      IconButton(tooltip: hz(context, '收起侧栏'), icon: const Icon(Icons.chevron_right), onPressed: () => _setSidebar(false)),
                    ]),
                    Expanded(child: character == null
                        ? _cataloguePanel(novel?.catalogue ?? const [], _sidebarScroll, _bookmarkPanel, docked: true)
                        : _characterPanel(character, palette, accent, docked: true)),
                  ])),
                ),
              ),
            )),
          ),
          Expanded(child: MediaQuery(data: readerMedia, child: readingSurface)),
        ]),
      ),
    );
  }

  SliderThemeData _menuSlider(BuildContext context, Color accent, ReaderPalette palette) => SliderTheme.of(context).copyWith(
    activeTrackColor: accent,
    thumbColor: accent,
    overlayColor: accent.withValues(alpha: 0.12),
    inactiveTrackColor: palette.fg.withValues(alpha: 0.15),
    activeTickMarkColor: Colors.transparent,
    inactiveTickMarkColor: Colors.transparent,
    trackHeight: 2,
    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6, elevation: 0, pressedElevation: 0),
    overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
  );

  /// 灰度、反色、暖色滤镜：合成单个 4×5 矩阵，只包一层 `ColorFiltered`；纯文字已直算暖色时跳过暖色矩阵避免离屏 saveLayer。
  Widget _filtered(ReaderPrefs p, Widget child, {bool skipWarm = false}) {
    final matrix = combineReaderColorMatrix(warm: skipWarm ? 0 : p.warm, grayscale: p.grayscale, invert: p.invert);
    if (matrix == null) return child;
    return ColorFiltered(colorFilter: ColorFilter.matrix(matrix), child: child);
  }

  /// 预加载后续单章：走后台低优队列，跳过已在途请求，退出阅读器自动取消。
  /// 全程关闭 Cloudflare 过盾弹窗（含无痕模式预热下一章），避免后台预取突然弹盾。
  Future<void> _prefetchAhead(String cid, bool wifiOnly) async {
    if (!mounted || _preloadCancel.isCancelled) return;
    if (wifiOnly && !await onWifi()) {
      _preloaded.remove(cid);
      return;
    }
    if (!mounted || _preloadCancel.isCancelled) return;
    if (!_inFlightPrefetch.add(cid)) return;
    try {
      if (Incognito.on) {
        if (cid == _nextChapter?.cid) {
          await runInBackground(() => prefetchChapterSilent(ref, widget.aid, cid));
          if (mounted && !_preloadCancel.isCancelled) setState(() {});
        }
        return;
      }
      if (!ChapterCache.has(widget.aid, cid)) {
        final ticket = ChapterCache.ticket(widget.aid, cid);
        final raw = await runInBackground(
          () => _fetchChapterRaw(
            ref.read(wenku8ClientProvider),
            ref.read(wenku8UrlsProvider),
            ref.read(unlockServiceProvider),
            (c) => ref.read(apiProvider).catalogue(widget.aid, cancelToken: c),
            widget.aid,
            cid,
            cancelToken: _preloadCancel,
            allowChallengeFallback: false,
          ),
        );
        if (!mounted || _preloadCancel.isCancelled || Incognito.on) return;
        if (!Wenku8Parser.isCopyrightLockedText(raw.text) || raw.images.isNotEmpty) {
          try {
            await ChapterCache.put(widget.aid, cid, raw, ticket: ticket);
          } catch (_) {}
        }
      }
      if (!mounted || _preloadCancel.isCancelled) return;
      // 仅紧邻的下一章需要预热进内存 chapterProvider 以便无缝翻章秒接；更远章节落盘即可，且不提前下载未来章插图集
      if (cid == _nextChapter?.cid) {
        await runInBackground(() => prefetchChapterSilent(ref, widget.aid, cid));
        if (mounted && !_preloadCancel.isCancelled) setState(() {});
      }
    } catch (_) {
      // 真翻到这章时会再报错
    } finally {
      _inFlightPrefetch.remove(cid);
    }
  }

  /// 后台把整本的正文存到离线缓存（不含插图），一章一章慢慢取；先往后，再补前面。退出阅读器就停，下次打开接着来。
  /// 每章之前都重新看一遍设置和网络：中途关掉开关、离开 Wi-Fi（开了仅 Wi-Fi 时）就停。
  Future<void> _cacheBook(List<CatChapter> chapters, int index) async {
    for (final c in [...chapters.skip(index + 1), ...chapters.take(index)]) {
      if (!mounted || _preloadCancel.isCancelled || Incognito.on) return;
      if (ChapterCache.has(widget.aid, c.cid) || _inFlightPrefetch.contains(c.cid)) continue;
      final prefs = ref.read(readerPrefsProvider);
      if (prefs.prefetch <= 0 || !prefs.prefetchBook) {
        _bookQueued = false; // 开关关掉了：重新打开时 build 会再排一次（已缓存的章直接跳过）
        return;
      }
      if (prefs.prefetchWifi && !await onWifi()) return; // 不在 Wi-Fi：下次打开阅读器再说
      if (!mounted || _preloadCancel.isCancelled) return;
      if (!_inFlightPrefetch.add(c.cid)) continue;
      final ticket = ChapterCache.ticket(widget.aid, c.cid);
      try {
        final raw = await runInBackground(
          () => _fetchChapterRaw(
            ref.read(wenku8ClientProvider),
            ref.read(wenku8UrlsProvider),
            ref.read(unlockServiceProvider),
            (cancel) => ref.read(apiProvider).catalogue(widget.aid, cancelToken: cancel),
            widget.aid,
            c.cid,
            cancelToken: _preloadCancel,
            allowChallengeFallback: false,
          ),
        );
        if (!mounted || _preloadCancel.isCancelled || Incognito.on) return;
        if (Wenku8Parser.isCopyrightLockedText(raw.text) && raw.images.isEmpty) continue;
        await ChapterCache.put(widget.aid, c.cid, raw, ticket: ticket);
      } on ChapterLockedException {
        continue; // 受限书取不到的章（插图），跳过
      } catch (_) {
        return; // 断网、取消或被限流：不重试，下次打开再说
      } finally {
        _inFlightPrefetch.remove(c.cid);
      }
    }
  }

  /// 正文里的章节标题跟阅读设置的「繁体」走（不跟界面繁体）
  String _bodyTitle(String t) => ref.read(readerPrefsProvider).hant ? Hant.loaded?.convert(t) ?? t : t;

  void _openCatalogueSheet(List<CatVolume> volumes, ReaderPalette palette, Color accent) async {
    if (_allowsSidebar(ref.read(readerPrefsProvider))) {
      setState(() => _sidebarCharacterId = null);
      if (await _setSidebar(true) || !mounted) return;
    }
    final panel = ++_bookmarkPanel;
    await showReaderCatalogueSheet(context, palette, accent, (scroll) => _cataloguePanel(volumes, scroll, panel)).whenComplete(() {
      if (panel == _bookmarkPanel) _bookmarkPanel++;
    });
  }

  Widget _cataloguePanel(List<CatVolume> volumes, ScrollController scroll, int panel, {bool docked = false}) {
    return ReaderCataloguePanel(
      docked: docked,
      scrollController: scroll,
      aid: widget.aid,
      bookTitle: _bookTitle ?? '',
      volumes: volumes,
      currentCid: _cid,
      resolveBookmarkPage: (ctx, b) => bookmarkPage(ref, ctx, b.aid, b.cid, b.chapter, b.offset, panel: panel, panelActive: () => mounted && panel == _bookmarkPanel),
      onSelectChapter: (cid) {
        if (cid == _cid) return;
        _jump(cid);
      },
      onSelectBookmark: (b) {
        _jump(b.cid, offset: b.offset);
      },
      onSelectHighlight: (h) {
        _jump(h.cid, offset: h.start);
      },
      onEditHighlight: _editHighlight,
      onEditNote: _editNote,
      onOpenCharacters: _openCharactersPage,
      onBookmarksChanged: () {
        if (mounted) setState(() {});
      },
      onHighlightsChanged: () {
        if (mounted) setState(() {});
      },
    );
  }

  /// 点击正文高亮词：若绑定了人物词典词条优先弹出「角色浮窗底栏」，否则走原备注编辑逻辑。
  void _onMarkTap(Mark m, ReaderPalette palette, Color accent) async {
    final char = BookCharacters.byRuleId(widget.aid, m.rule.id);
    if (char == null) {
      await _editNote(m.rule);
      return;
    }
    if (_allowsSidebar(ref.read(readerPrefsProvider))) {
      setState(() => _sidebarCharacterId = char.id);
      if (await _setSidebar(true) || !mounted) return;
    }
    await showCharacterReaderSheet(context, palette, accent, _characterPanel(char, palette, accent));
  }

  Widget _characterPanel(BookCharacter char, ReaderPalette palette, Color accent, {bool docked = false}) {
    final catalogue = ref.read(readerNovelProvider(widget.aid)).value?.catalogue ?? const <CatVolume>[];
    return ReaderCharacterPanel(
      key: ValueKey(char.id),
      docked: docked,
      aid: widget.aid,
      initial: char,
      currentCid: _cid,
      onSearchAppearances: (terms) {
        if (terms.isEmpty) return;
        _openSearchSheet(
          catalogue,
          palette,
          accent,
          initialQuery: terms.length > 1 ? terms.map(RegExp.escape).join('|') : terms.first,
          initialRegex: terms.length > 1,
          initialScope: BookSearchScope.allCached,
        );
      },
      onOpenDictionary: _openCharactersPage,
      onChanged: () {
        if (mounted) {
          ref.invalidate(chapterProvider);
          setState(() {});
        }
      },
    );
  }

  void _openSearchSheet(
    List<CatVolume> catalogue,
    ReaderPalette palette,
    Color accent, {
    String? initialQuery,
    bool initialRegex = false,
    BookSearchScope? initialScope,
  }) {
    final currentText = ref.read(chapterProvider((widget.aid, _cid))).value?.text;
    showBookSearchSheet(
      context,
      aid: widget.aid,
      catalogue: catalogue,
      currentCid: _cid,
      currentChapterText: currentText,
      initialQuery: initialQuery,
      initialRegex: initialRegex,
      initialScope: initialScope,
      palette: palette,
      accent: accent,
      onSelectHit: _jumpToSearchHit,
    );
  }

  void _jumpToSearchHit(BookSearchHit hit) {
    _searchFlashTimer?.cancel();
    _searchFlash = (cid: hit.cid, start: hit.offset, end: hit.offset + hit.matchLength);
    _searchFlashTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _searchFlash = null);
    });
    if (hit.cid == _cid && hit.offset == _offset) {
      setState(() => _bar = false);
      _setUi();
      return;
    }
    _jump(hit.cid, offset: hit.offset);
  }

  Future<void> _openCharactersPage() async {
    _flushStats();
    if (!_tts.isSpeaking) _watch.stop();
    _syncVolumeKeys(false);
    await context.push(Routes.characters(widget.aid));
    if (!mounted) return;
    ref.invalidate(chapterProvider);
    if (!_background) _watch.start();
    _syncVolumeKeys(ref.read(readerPrefsProvider).volumeKeys);
    setState(() {});
  }

  void _openTtsSheet(ReaderPalette palette, Color accent) {
    showReaderTtsSheet(context, tts: _tts, palette: palette, accent: accent);
  }

  void _openSettingsSheet(ReaderPalette palette, Color accent) {
    showReaderSettingsSheet(
      context,
      initialTab: _settingsTab,
      sidebarOpen: _sidebarOpen,
      onToggleSidebar: _toggleSidebar,
      onTabChanged: (tab) => _settingsTab = tab,
      onOpenTtsSettings: () {
        final prefs = ref.read(readerPrefsProvider);
        final app = Theme.of(context);
        final pal = readerPaletteOf(prefs, app.colorScheme);
        final acc = readerHeadingAccent(context, prefs, pal)?.$1 ?? app.colorScheme.primary;
        _openTtsSheet(pal, acc);
      },
      onOpenMoreSettings: () async {
        _flushStats();
        if (!_tts.isSpeaking) _watch.stop();
        _syncVolumeKeys(false);
        await context.push(Routes.settingsSection('reading'));
        if (!mounted) return;
        if (!_background) _watch.start();
        _syncVolumeKeys(ref.read(readerPrefsProvider).volumeKeys);
      },
    );
  }
}

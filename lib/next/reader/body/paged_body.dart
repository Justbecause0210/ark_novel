part of '../reader_body.dart';

/// 左右翻页（滑动 / 仿真）。页面大小或字号、字体变了会重新分页，并按"当前读到的字符"回到同一处。
class PagedBody extends StatefulWidget {
  const PagedBody({
    super.key,
    required this.chapter,
    required this.spanOf,
    this.spanOfHighlight,
    this.highlight,
    required this.style,
    required this.margin,
    this.frameStyle = 0,
    this.frameOpacity = 0.35,
    this.ruleStyle = 0,
    this.ruleOpacity = 0.3,
    this.paragraphSpacing = 0,
    this.marginV = 0,
    this.indent = 2,
    this.textAlign = TextAlign.justify,
    required this.title,
    required this.curl,
    this.cover = false,
    this.dual = false,
    required this.background,
    required this.color,
    required this.startOffset,
    required this.onOffset,
    required this.onEnd,
    required this.onPrev,
    required this.onNext,
    required this.wrap,
    required this.onTapZone,
    this.menuOpen,
    required this.onMark,
    this.userHighlights = const [],
    this.onHighlightTap,
    this.follow,
    this.canFollow,
    this.nav,
    required this.hasSelection,
    this.status,
    this.tapZone = 0,
    this.tapInvert = 0,
    this.showFooter = true,
    this.animate = true,
    this.volumeProgress,
    this.onPullDown,
    this.marked,
    this.headingAccent,
    this.titleOptions = defaultTitleOptions,
    this.prevChapter,
    this.nextChapter,
    this.volumeCover,
    this.lead = 0,
    this.arrivedBack = false,
    this.onTurn,
    this.pageBackground,
    this.backgroundKey,
    this.imageColorFilter,
    this.imageTint,
    this.chromeConfig,
    this.onUserInteract,
    this.onUserNavigationEnd,
  });

  final int frameStyle;
  final double frameOpacity;
  final int ruleStyle;
  final double ruleOpacity;
  final double paragraphSpacing;
  final double marginV;
  final int indent;
  final TextAlign textAlign;
  final List<HighlightEntry> userHighlights;
  final void Function(HighlightEntry)? onHighlightTap;

  final Widget? pageBackground;
  final Object? backgroundKey;

  /// 可选的局部插图/卷封面色彩滤镜（仅开暖色护眼时用于避免全屏 `ColorFiltered` `saveLayer`）。
  final ColorFilter? imageColorFilter;
  final Color? imageTint;
  final ReaderChromeConfig? chromeConfig;
  final VoidCallback? onUserInteract;

  /// 未翻到新页时也要结束手动导航，此时不能用上报原偏移代替，否则会触发朗读跳句。
  final VoidCallback? onUserNavigationEnd;

  /// 相邻章节已经加载好时传进来：翻到头时接着翻过去，不用另外的换章动画，双页时还用来补空着的半边
  final ChapterPeek? prevChapter;
  final ChapterPeek? nextChapter;

  /// 这章在一卷开头时那一卷的封面：双页时放在第一页前面
  final String? volumeCover;

  /// 双页时第一屏左页是不是留给上一章的最后一页（或上一章接过来的页）：0 或 1
  final int lead;

  /// 是往回翻过来的，落在最后一屏也不算读完
  final bool arrivedBack;

  /// 翻进相邻章节后调用：方向、那章的 [lead]、落点的字符偏移
  final void Function(int dir, int lead, int offset)? onTurn;

  /// 在页面上往下拉：加 / 取消书签；[marked] 是当前页有没有书签
  final VoidCallback? onPullDown;
  final bool Function()? marked;
  final (Color, Widget Function(double width))? headingAccent;
  final TitleOptions titleOptions;

  /// 最近一次排版用的单页大小和一屏几页：书签算页码时用，和正文排版一模一样
  static (Size, int)? lastLayout;

  /// 滑动翻页时要不要动画
  final bool animate;

  /// 本章读到的比例（0~1）换算成本卷进度，页脚右边的百分比用它；没有时显示本章进度
  final double Function(double)? volumeProgress;

  final int tapZone;
  final int tapInvert;
  final bool showFooter;

  final Chapter chapter;
  final SpanOf spanOf;
  final InlineSpan Function(int from, int to, (int, int)? hl)? spanOfHighlight;
  final ValueListenable<(int, int)?>? highlight;
  final TextStyle style;
  final double margin;
  final String title;

  /// 页脚左边的"时间 电量"
  final ValueListenable<String>? status;
  final bool curl;
  final bool cover;

  /// 宽屏双页：一屏显示左右两页，像摊开的书
  final bool dual;
  final Color background;
  final Color color;
  final int startOffset;
  final ValueChanged<int> onOffset;
  final VoidCallback onEnd;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;
  final Widget Function(Widget) wrap;
  final VoidCallback onTapZone;

  /// 菜单开着时点哪里都只收起菜单（[onTapZone]），不翻页、不点备注
  final bool Function()? menuOpen;
  final void Function(Mark) onMark;

  /// 朗读正在读的位置（字符偏移）：不在当前屏幕内时自动翻页 / 滚动过去
  final int? follow;
  final bool Function()? canFollow;
  final ReaderNav? nav;
  final bool Function() hasSelection;

  /// 内存压力告警时清空分页结果、配色与烘焙纸张纹理缓存，释放非活跃章节排版数据。
  static void clearPageCache() {
    PaginateCache.clear();
    _hlColorCache.clear();
    ReaderBackground.evictTextureCache();
  }

  @override
  State<PagedBody> createState() => _PagedBodyState();
}

class _PagedBodyState extends State<PagedBody> {
  final _curl = PageCurlController();
  final _mountedText = <_PageTextState>{};
  int get debugMountedTextKeys => _mountedText.length;
  PageController? _controller;
  List<int> _starts = const [0];
  Object? _layoutSig;
  (int, int, int, int)? _mapping;
  Object _pageKey = Object();
  final _spacing = <(List<int>, int, int, int), _PageSpacing>{};
  int _page = 0;
  int _settledPage = 0;
  int? _slideTarget;
  int _cur = 0; // 当前页开头的字符偏移
  // 重新分页时按它定位：打开时的位置，之后是用户翻到的页的开头。重新分页只会落到包含它的那页，
  // 不改它，所以来回改字号、转屏不会每次往前吸附一点、越漂越远
  int _anchor = 0;
  double _overscroll = 0;
  double? _dragFrom; // 这次拖动开始时在第几页，翻页手感按它算（见 SwipePagePhysics）
  int _cols = 1; // 一屏几页（1 或 2）；_page、翻页动画的"页"都以一屏为单位
  double _head = 0; // 第一页开头章节标题的高度
  double _width = 0;
  Size _imgBox = Size.zero; // 插图页的大小（整页，双页时一半），按它提前解码
  Size _layoutSize = Size.zero;
  FlowPages? _prev, _next;
  int _base = 0; // 滑动翻页时 PageView 的第 0 项是不是上一章（是的话为 1）
  bool _peekScheduled = false;
  bool _scrolling = false;
  bool _restoringPage = false;
  bool _curlDragging = false;
  bool _curlAnimating = false;

  void _followOffset(int f) {
    if (!mounted || _total == 0 || widget.canFollow?.call() == false || (!widget.curl && _controller?.hasClients != true)) return;
    final p = _pageOf(f);
    if (p == _page) return;
    if (widget.curl) {
      _curl.goTo(p);
    } else if (!widget.animate || AppMotion.reduce(context)) {
      _controller?.jumpToPage(p + _base);
    } else {
      _controller?.animateToPage(p + _base, duration: PageMotion.duration(1), curve: PageMotion.glide);
    }
  }

  void _onHighlight() {
    final hl = widget.highlight?.value;
    if (hl != null) _followOffset(hl.$1);
  }

  void _bindNav() => widget.nav?.bind(this, next: () => _step(1), prev: () => _step(-1), toPage: _jump,
    previewOffset: (page) => _offsetOf(page.round()));

  @override
  void initState() {
    super.initState();
    _cur = widget.startOffset;
    _anchor = widget.startOffset;
    widget.highlight?.addListener(_onHighlight);
    PaintingBinding.instance.systemFonts.addListener(_onFontsChanged);
    _bindNav();
  }

  // 同名字体的字形也可能变化。仅丢弃测量结果，等下一次布局时再排版。
  void _onFontsChanged() {
    _layoutSig = null;
    PaginateCache.clear();
  }

  @override
  void didUpdateWidget(PagedBody old) {
    super.didUpdateWidget(old);
    if (old.nav != widget.nav) {
      old.nav?.unbind(this);
      _bindNav();
      _publish();
    }
    _meCache = null; // spanOf、volumeProgress 是阅读页每次 build 新建的闭包
    if (widget.curl != old.curl) {
      _dropController();
      _page = _settledPage;
      _publish();
    }
    if (widget.highlight != old.highlight) {
      old.highlight?.removeListener(_onHighlight);
      widget.highlight?.addListener(_onHighlight);
    }
    final f = widget.follow;
    if (f != null && f != old.follow) _followOffset(f);
  }

  @override
  void dispose() {
    widget.nav?.unbind(this);
    widget.highlight?.removeListener(_onHighlight);
    PaintingBinding.instance.systemFonts.removeListener(_onFontsChanged);
    _controller?.dispose();
    super.dispose();
  }

  Chapter get _c => widget.chapter;

  bool get _hasText => _c.hasBodyText;

  // 本章的 FlowPages：每帧会被 _units、_total、_slot 等用很多次，排版变了或者 widget 换了才重建
  FlowPages? _meCache;
  FlowPages get _me => _meCache ??= FlowPages(chapter: _c, title: widget.title, spanOf: widget.spanOf, starts: _starts, head: _head, cover: _cols == 2 ? widget.volumeCover : null, volumeProgress: widget.volumeProgress);

  int get _lead => _cols == 2 && widget.prevChapter != null ? widget.lead : 0;

  int get _textPages => _me.textPages;

  /// 单页总数
  int get _total => _me.total;

  /// 翻页的单位数（双页时两页算一屏）
  int get _units => _me.units(_cols, _lead);

  int _offsetOf(int unit) => _me.offsetOfUnit(unit, _cols, _lead);

  /// 最后一页在左页、右页已经接上了下一章
  bool get _trailing => (_lead + _me.count) % _cols != 0;

  int get _nextLead => _cols == 2 ? adjacentLead(_lead, _me.count) : 0;

  int get _prevLead => _cols == 2 && _prev != null ? adjacentLead(_lead, _prev!.count) : 0;

  /// 下一屏 / 上一屏在相邻章节里，可以直接翻过去。章节短到接不出新的一屏时不翻，直接换（画面不变）。
  bool get _canTurnNext => _next != null && (!_trailing || _next!.count >= 2);

  bool get _canTurnPrev => _prev != null && (_lead == 0 || _prev!.units(_cols, _prevLead) >= 2);

  /// 已经翻到相邻章节那一屏了：交给阅读页真正换章。新的正文第一帧和这一屏一模一样，看不出切换。
  void _land(int dir) {
    if (dir > 0) {
      final lead = _nextLead;
      widget.onTurn?.call(1, lead, _next!.offsetOfUnit(math.max(0, math.min(lead, _next!.units(_cols, lead) - 1)), _cols, lead));
    } else {
      final lead = _prevLead;
      widget.onTurn?.call(-1, lead, _prev!.offsetOfUnit(math.max(0, _prev!.units(_cols, lead) - 1 - _lead), _cols, lead));
    }
  }

  void _reachEnd() {
    widget.onUserNavigationEnd?.call();
    _next != null ? _land(1) : widget.onNext?.call();
  }

  void _reachStart() {
    widget.onUserNavigationEnd?.call();
    _prev != null ? _land(-1) : widget.onPrev?.call();
  }

  // 相邻章节的标题高度和分页：同一个版面（排版变了就清空）里按章节对象、标题记住，菜单开关、拖滑块这类重建不再重新排标题
  final _peekLayout = <(Chapter, String), (double, List<int>)>{};
  (String?, String?)? _covers; // 上次提前解码过的相邻章节卷封面

  bool get _wantPrev => widget.prevChapter != null && (_page <= 1 || (_cols == 2 && _lead > 0 && _page == 0));
  bool get _wantNext => widget.nextChapter != null;
  bool get _needPrevSync => _cols == 2 && _lead > 0 && _page == 0;
  bool get _needNextSync => _cols == 2 && _trailing && _page >= _units - 1;

  FlowPages? _flowIfCached(ChapterPeek? p) {
    if (p == null) return null;
    final layout = _peekLayout[(p.chapter, p.title)];
    if (layout == null) return null;
    final (head, starts) = layout;
    return FlowPages(chapter: p.chapter, title: p.title, spanOf: p.spanOf, starts: starts, head: head, cover: _cols == 2 ? p.cover : null, volumeProgress: p.volumeProgress);
  }

  FlowPages? _flowOf(ChapterPeek? p, Size size) {
    if (p == null) return null;
    final key = (p.chapter, p.title);
    var layout = _peekLayout[key];
    if (layout == null) {
      if (_peekLayout.length >= 4) _peekLayout.remove(_peekLayout.keys.first);
      final has = p.chapter.hasBodyText;
      final h = has ? PaginateCache.pageHeadingHeight(p.title, widget.style, size, widget.titleOptions) : 0.0;
      layout = _peekLayout[key] = (h, has ? _paged(p.chapter, p.title, size, h) : const [0]);
    }
    final (head, starts) = layout;
    return FlowPages(chapter: p.chapter, title: p.title, spanOf: p.spanOf, starts: starts, head: head, cover: _cols == 2 ? p.cover : null, volumeProgress: p.volumeProgress);
  }

  /// 本帧先显示当前章。空闲时提前排好下一章，上一章只在靠近章首时准备。
  void _schedulePeek() {
    if (_peekScheduled || _scrolling || _layoutSize.isEmpty) return;
    final needPrev = _wantPrev && _flowIfCached(widget.prevChapter) == null;
    final needNext = _wantNext && _flowIfCached(widget.nextChapter) == null;
    if (!needPrev && !needNext) return;
    _peekScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _peekScheduled = false;
      if (!mounted || _scrolling || _layoutSize.isEmpty) return;
      var changed = false;
      if (_wantPrev && _flowIfCached(widget.prevChapter) == null) {
        _prev = _flowOf(widget.prevChapter, _layoutSize);
        changed = true;
      }
      if (_wantNext && _flowIfCached(widget.nextChapter) == null) {
        _next = _flowOf(widget.nextChapter, _layoutSize);
        changed = true;
      }
      if (changed) setState(() {});
    });
  }

  List<int> _paged(Chapter c, String title, Size size, double head) {
    final layoutStyle = PaginateCache.normalizeStyle(widget.style);
    return PaginateCache.paginateCached(
      text: c.text,
      chapter: c,
      style: layoutStyle,
      size: size,
      title: title,
      firstTop: head,
      options: widget.titleOptions,
      paragraphSpacing: widget.paragraphSpacing,
      indent: widget.indent,
      textAlign: widget.textAlign,
      strut: readerStrut(layoutStyle),
    );
  }

  /// 字符偏移所在的那一屏。
  int _pageOf(int offset) {
    if (_total == 0) return 0;
    final int page;
    if (offset >= kToEnd) {
      page = _total - 1;
    } else if (offset > _c.text.length) {
      page = math.min(_textPages + (offset - _c.text.length - 1), _total - 1);
    } else {
      page = _hasText ? pageOfOffset(_starts, offset) : 0;
    }
    return (page + _me.covers + _lead) ~/ _cols;
  }

  /// 底部进度条拖到第几屏
  void _jump(int unit) {
    if (!mounted || (widget.nav != null && !identical(widget.nav?._owner, this))) return;
    final p = unit.clamp(0, math.max(_units - 1, 0)).toInt();
    if (widget.curl) {
      _curl.goTo(p);
      if (p == _settledPage) _checkCurlEnd();
    } else if (_controller?.hasClients != true || (p == _settledPage && !_scrolling)) {
      widget.onUserNavigationEnd?.call();
    } else {
      _controller?.jumpToPage(p + _base);
    }
  }

  void _publish() {
    final nav = widget.nav;
    if (nav == null) return;
    // 在 build 里分页后也要更新，推迟到这一帧画完，免得在 build 期间通知别的组件
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(nav._owner, this)) return;
      nav.page.value = (_page, _units, columns: _cols, leadingSlots: _me.covers + _lead, totalPages: _total);
    });
  }

  void _showPage(int page) {
    _page = page;
    _publish();
    _prefetch();
  }

  // 页码随拖动更新，阅读位置和已读标记只在停稳后提交。
  void _settlePage(int page) {
    if (page < 0) return _land(-1);
    if (page >= _units) return _land(1);
    if (page == _settledPage) return widget.onUserNavigationEnd?.call();
    _settledPage = page;
    _cur = _offsetOf(page);
    _anchor = _cur;
    widget.onOffset(_cur);
    if (page == _units - 1) widget.onEnd();
  }

  /// 本章和相邻章节的卷封面（只在双页时有）提前解码
  void _precacheCovers() {
    if (_imgBox.isEmpty || _cols != 2) return;
    for (final cover in [widget.volumeCover, _prev?.cover, _next?.cover]) {
      if (cover != null) NetImage.precache(context, cover, _imgBox, fit: BoxFit.contain);
    }
  }

  /// 提前解码本屏、下一屏和临近章末时的下一章首图。整章字节预取由阅读页管理。
  void _prefetch() {
    if (_imgBox.isEmpty) return;
    _precacheCovers();
    if (_page >= _units - 2) {
      final nextImgs = _next?.chapter.images;
      if (nextImgs != null && nextImgs.isNotEmpty) {
        NetImage.precache(context, nextImgs.first, _imgBox, fit: BoxFit.contain);
      }
    }
    if (_c.images.isEmpty) return;
    final skip = _lead + _me.covers;
    for (var i = _page * _cols - skip; i < (_page + 2) * _cols - skip; i++) {
      if (i >= _textPages && i < _total) NetImage.precache(context, _c.images[i - _textPages], _imgBox, fit: BoxFit.contain);
    }
  }

  Widget _pageContent(BuildContext context, int unit, bool live, EdgeInsets pad) {
    if (_cols == 1) return _slot(context, unit, live, pad);
    // 页眉、页脚一屏只显示一份：两边都是正文页时，左页放章节名和时间电量，右页放页码进度；
    // 只有一边是正文页（另一边是插图、封面或空着）时，那一页显示完整的一份
    final left = unit * _cols, right = left + 1;
    final split = _isText(left) && _isText(right);
    final mixed = split && _at(left)!.$3 != _at(right)!.$3;
    _Chrome chromeFor(int slot) {
      if (!split) return _Chrome.full;
      if (mixed) return _at(slot)!.$3 ? _Chrome.full : _Chrome.none;
      return slot == left ? _Chrome.left : _Chrome.right;
    }
    // 两页中间不画分隔线，两页正文的宽度均与分页器使用的半屏宽一致。
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var k = 0; k < _cols; k++)
          Expanded(child: _slot(context, left + k, live, pad, chrome: chromeFor(left + k))),
      ],
    );
  }

  /// 第 [slot] 个位置是哪一章的第几页（含封面）；相邻章节没加载好、超出范围时为 null。
  (FlowPages, int, bool)? _at(int slot) {
    final me = _me;
    final i = slot - _lead;
    if (i >= 0 && i < me.count) return (me, i, true);
    final (other, j) = i < 0 ? (_prev, (_prev?.count ?? 0) + i) : (_next, i - me.count);
    return other == null || j < 0 || j >= other.count ? null : (other, j, false);
  }

  /// 第 [slot] 个位置是正文页（不是封面、插图、空白）
  bool _isText(int slot) {
    final at = _at(slot);
    if (at == null) return false;
    final (f, i, _) = at;
    return i >= f.covers && i - f.covers < f.textPages;
  }

  Widget _readerImage(String url, {List<String>? gallery, int index = 0}) => _readerImageWidget(
    url,
    widget.style.color,
    gallery: gallery,
    index: index,
    decodeSize: _imgBox.isEmpty ? null : _imgBox,
    colorFilter: widget.imageColorFilter,
    tint: widget.imageTint,
  );

  /// 排在第 [slot] 个位置的页：前面、后面排不下的是相邻章节的页，还没加载好就空着。
  Widget _slot(BuildContext context, int slot, bool live, EdgeInsets pad, {_Chrome chrome = _Chrome.full}) {
    final at = _at(slot);
    if (at == null) return const SizedBox.shrink();
    final (f, i, mine) = at;
    final page = i < f.covers ? Center(child: _readerImage(f.cover!)) : _single(context, f, i - f.covers, live && mine, pad, chrome);
    final view = MediaQuery.viewPaddingOf(context);
    return CustomPaint(
      painter: widget.frameStyle == 0 ? null : _FramePainter(widget.frameStyle, widget.color.withValues(alpha: widget.color.a * widget.frameOpacity), pad, view),
      child: page,
    );
  }

  Widget _single(BuildContext context, FlowPages f, int i, bool live, EdgeInsets pad, _Chrome chrome) {
    final c = f.chapter;
    if (i >= f.textPages) {
      final imgIdx = i - f.textPages;
      return Center(child: _readerImage(c.images[imgIdx], gallery: c.images, index: imgIdx));
    }
    final end = i + 1 < f.starts.length ? f.starts[i + 1] : c.text.length;
    final faint = TextStyle(fontSize: 11, color: widget.color.withValues(alpha: 0.5));
    final view = MediaQuery.viewPaddingOf(context);
    final cfg = widget.chromeConfig ?? const ReaderChromeConfig();
    final frac = f.total > 0 ? (i + 1) / f.total : 1.0;
    final volProg = f.volumeProgress?.call(frac) ?? frac;
    final volProgressText = '本卷 ${(volProg * 100).floor()}%';
    final pageProgress = '${i + 1}/${f.total} · $volProgressText';
    final chapterEta = formatChapterEta(c.text.length, f.starts[i], cfg.chapterPace);
    final etaText = cfg.needsVolumeEta ? (cfg.volumeEta?.call(frac) ?? volProgressText) : '';
    var hLeft = chrome == _Chrome.right || chrome == _Chrome.none ? ReaderChromeField.empty : cfg.headerLeft;
    var hRight = chrome == _Chrome.left || chrome == _Chrome.none ? ReaderChromeField.empty : cfg.headerRight;
    var hCenter = chrome == _Chrome.right || chrome == _Chrome.none ? ReaderChromeField.empty : cfg.headerCenter;
    // 首屏已展示大号章节标题时，页眉不再重复显示章节名
    if (i == 0 && f.head > 0) {
      if (hLeft == ReaderChromeField.chapterTitle) hLeft = ReaderChromeField.empty;
      if (hCenter == ReaderChromeField.chapterTitle) hCenter = ReaderChromeField.empty;
      if (hRight == ReaderChromeField.chapterTitle) hRight = ReaderChromeField.empty;
    }
    final fLeft = chrome == _Chrome.right || chrome == _Chrome.none ? ReaderChromeField.empty : cfg.footerLeft;
    final fRight = chrome == _Chrome.left || chrome == _Chrome.none ? ReaderChromeField.empty : cfg.footerRight;
    final fCenter = chrome == _Chrome.right || chrome == _Chrome.none ? ReaderChromeField.empty : cfg.footerCenter;
    final useLiveHighlight = live && identical(c, _c) && widget.highlight != null && widget.spanOfHighlight != null;
    final strut = readerStrut(widget.style);
    Widget buildPageText(SpanOf spanBuilder) {
      Widget textAt(int start, int end) {
        final continues = widget.textAlign == TextAlign.justify && end > start && end < c.text.length &&
            c.text.codeUnitAt(end - 1) != 10 && c.text.codeUnitAt(end) != 10;
        final span = continues
            ? _continuedPageSpan(f, start, end, i + 2 < f.starts.length ? f.starts[i + 2] : c.text.length, spanBuilder, strut)
            : spanBuilder(start, end);
        final text = !live || !identical(c, _c)
            ? material.Text.rich(span, textAlign: widget.textAlign, textScaler: TextScaler.noScaling, strutStyle: strut)
            : _trackSelection(widget.nav, start, _PageText(page: i, start: start, span: span, strut: strut, textAlign: widget.textAlign, registry: _mountedText));
        return _RuledText(style: widget.ruleStyle, color: widget.color.withValues(alpha: widget.color.a * widget.ruleOpacity), child: text);
      }
      if (widget.paragraphSpacing <= 0) return textAt(f.starts[i], end);
      final ranges = splitParagraphRanges(c.text, f.starts[i], end);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var idx = 0; idx < ranges.length; idx++)
            Padding(
              padding: idx + 1 < ranges.length ? EdgeInsets.only(bottom: widget.paragraphSpacing) : EdgeInsets.zero,
              child: textAt(ranges[idx].$1, ranges[idx].$2),
            ),
        ],
      );
    }
    return Stack(
      children: [
        // 页尾的换行会多出一个空行超出页面，所以不用 Column：标题单独放，正文往下让出标题的高度
        if (i == 0 && f.head > 0) Positioned(top: pad.top, left: pad.left, right: pad.right, child: chapterHeading(f.title, widget.style, _width, height: f.head, accent: widget.headingAccent, options: widget.titleOptions)),
        Padding(
          padding: i == 0 ? pad.copyWith(top: pad.top + f.head) : pad,
          child: useLiveHighlight
              ? _ScopedHighlightBuilder(
                  highlight: widget.highlight!,
                  start: f.starts[i],
                  end: end,
                  builder: (_, hl) => buildPageText((a, b) => widget.spanOfHighlight!(a, b, hl)),
                )
              : buildPageText(f.spanOf),
        ),
        if (hLeft != ReaderChromeField.empty || hCenter != ReaderChromeField.empty || hRight != ReaderChromeField.empty)
          Positioned(
            top: view.top + 10,
            left: widget.margin,
            right: widget.margin,
            child: ReaderChromeRow(
              centerField: hCenter,
              leftField: hLeft,
              rightField: hRight,
              style: faint,
              chapterTitle: f.title,
              bookTitle: cfg.bookTitle,
              status: widget.status,
              pageProgress: pageProgress,
              pageNumber: '${i + 1} / ${f.total}',
              volumeEta: etaText,
              chapterEta: chapterEta,
              volumeProgressText: volProgressText,
            ),
          ),
        if (widget.showFooter && (fLeft != ReaderChromeField.empty || fCenter != ReaderChromeField.empty || fRight != ReaderChromeField.empty))
          Positioned(
            bottom: view.bottom + 10,
            left: widget.margin,
            right: widget.margin,
            child: ReaderChromeRow(
              centerField: fCenter,
              leftField: fLeft,
              rightField: fRight,
              style: faint,
              chapterTitle: f.title,
              bookTitle: cfg.bookTitle,
              status: widget.status,
              pageProgress: pageProgress,
              pageNumber: '${i + 1} / ${f.total}',
              volumeEta: etaText,
              chapterEta: chapterEta,
              volumeProgressText: volProgressText,
            ),
          ),
      ],
    );
  }

  // 分页表随章与版面变化。只缓存测量结果，显示时始终按最新的朗读和选字高亮构造 span。
  InlineSpan _continuedPageSpan(FlowPages f, int start, int end, int nextEnd, SpanOf spanOf, StrutStyle strut) {
    final key = (f.starts, start, end, nextEnd);
    final spacing = _spacing.remove(key) ?? _measurePageSpacing(f.chapter.text, start, end, nextEnd, spanOf, _width, widget.style, strut);
    if (_spacing.length >= 16) _spacing.remove(_spacing.keys.first);
    _spacing[key] = spacing;
    return _spacedSpan(start, end, spanOf, widget.style, spacing);
  }

  bool _tap(Offset local, Size size, Offset global) {
    if (widget.menuOpen?.call() ?? false) {
      widget.onTapZone();
      return false;
    }
    for (var k = 0; k < _cols; k++) {
      final p = _page * _cols + k - _lead - _me.covers;
      if (p < 0 || p >= _textPages) continue;
      final idx = _hitOffsetInKeys(_mountedText.where((t) => t.widget.page == p).map((t) => (t.widget.start, t.textKey)), global);
      if (idx == null) continue;
      final m = _markAtOffset(_c, idx);
      if (m != null) {
        widget.onMark(m);
        return false;
      }
      final h = _highlightAtOffset(widget.userHighlights, idx);
      if (h != null && widget.onHighlightTap != null) {
        widget.onHighlightTap!(h);
        return false;
      }
    }
    switch (tapActionAt(widget.tapZone, widget.tapInvert, local, size, paged: true)) {
      case TapAction.prev:
        widget.onUserInteract?.call();
        _step(-1, anchor: local.dy / size.height);
      case TapAction.next:
        widget.onUserInteract?.call();
        _step(1, anchor: local.dy / size.height);
      case TapAction.menu:
        widget.onTapZone();
        return false;
    }
    return true;
  }

  /// 换一个新的 PageController。旧的还挂在这一帧要卸载的 PageView 上，等这帧画完再释放。
  void _dropController() {
    final old = _controller;
    if (_scrolling || _curlDragging || _curlAnimating) widget.onUserNavigationEnd?.call();
    _curlDragging = _curlAnimating = false;
    _controller = null;
    _slideTarget = null;
    _dragFrom = null;
    _overscroll = 0;
    _scrolling = false;
    if (old != null) WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  }

  void _cancelPageDrag(PointerCancelEvent _) {
    if (_dragFrom == null) return;
    _overscroll = 0;
    // jumpToPage 先结束原拖动，期间可能正好露出整页邻章。
    _restoringPage = true;
    try {
      _controller?.jumpToPage(_settledPage + _base);
    } finally {
      _restoringPage = false;
      widget.onUserNavigationEnd?.call();
    }
  }

  // PageCurl 只在真正翻过一页时通知索引变化。松手可能尚未开始动画，等这一帧确认已回到静止页。
  void _checkCurlEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.curl && !_curlDragging && !_curlAnimating) widget.onUserNavigationEnd?.call();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _releaseCurl(PointerEvent _) {
    if (!_curlDragging) return;
    _curlDragging = false;
    if (!_curlAnimating) _checkCurlEnd();
  }

  void _step(int delta, {double anchor = 0.84}) {
    if (!mounted || (widget.nav != null && !identical(widget.nav?._owner, this))) return;
    if (!widget.curl) return _slide(delta);
    delta > 0 ? _curl.next(anchor: anchor) : _curl.prev(anchor: anchor);
    // 第一帧前反向连按会直接抵消翻页，既没有动画也没有索引回调。
    if (!_curlAnimating) _checkCurlEnd();
  }

  void _slide(int delta) {
    final controller = _controller;
    if (controller == null || !controller.hasClients) return widget.onUserNavigationEnd?.call();
    final pending = _slideTarget;
    final target = (pending ?? _page) + delta;
    if (pending != null && (target < (_canTurnPrev ? -1 : 0) || target >= _units + (_canTurnNext ? 1 : 0))) return;
    if (target < 0 && (!_canTurnPrev || !widget.animate)) return _reachStart();
    if (target >= _units && (!_canTurnNext || !widget.animate)) return _reachEnd();
    if (widget.animate && !AppMotion.reduce(context)) {
      _slideTarget = target;
      final distance = (target + _base - (controller.page ?? _base.toDouble())).abs();
      controller.animateToPage(target + _base, duration: PageMotion.duration(distance), curve: pending == null ? PageMotion.glide : Curves.easeOutCubic);
    } else {
      controller.jumpToPage(target + _base);
    }
  }

  @override
  Widget build(BuildContext context) {
    final view = MediaQuery.viewPaddingOf(context);
    final pad = EdgeInsets.fromLTRB(widget.margin, view.top + 36 + widget.marginV, widget.margin, view.bottom + 36 + widget.marginV);
    return LayoutBuilder(
      builder: (context, box) {
        final cols = widget.dual && box.maxWidth >= 900 ? 2 : 1;
        final size = Size(box.maxWidth / cols - pad.horizontal, box.maxHeight - pad.vertical);
        if (!size.isFinite || size.isEmpty) {
          _layoutSize = Size.zero;
          _dropController();
          _page = _settledPage;
          _publish();
          return const SizedBox.shrink();
        }
        _layoutSize = size;
        PagedBody.lastLayout = (size, cols);
        // 同样的版面（大小、排版样式、段间距、正文）不重复分页；开关菜单栏、拖滑块、换主题/暖色这类不改字形宽高的重建不会触发全文排版
        final layoutStyle = PaginateCache.normalizeStyle(widget.style);
        final layout = (size, layoutStyle, widget.paragraphSpacing, widget.textAlign, widget.indent, widget.titleOptions, _c.text, widget.title);
        final reflow = layout != _layoutSig;
        if (reflow) {
          _layoutSig = layout;
          _width = size.width;
          _head = _hasText ? PaginateCache.pageHeadingHeight(widget.title, widget.style, size, widget.titleOptions) : 0;
          _starts = _hasText ? _paged(_c, widget.title, size, _head) : const [0];
          _peekLayout.clear();
          _spacing.clear();
        }
        // 前章或封面异步到达只改变页到屏的映射，同一份正文无需重新测量。
        _cols = cols;
        final mapping = (cols, _lead, cols == 2 && widget.volumeCover != null ? 1 : 0, _c.images.length);
        if (reflow || mapping != _mapping) {
          _mapping = mapping;
          _pageKey = Object();
          // 改规则时换句通知可能早于新正文到达，在新的分页上重新解释当前句的位置。
          final active = widget.canFollow?.call() == false ? null : widget.highlight?.value;
          if (active != null && reflow) _anchor = active.$1;
          final keep = _anchor;
          _meCache = null;
          _dropController();
          _page = _settledPage = _pageOf(keep);
          _cur = _offsetOf(_page);
          // 往回翻进来（落在最后一页）：把实际那页的位置报给阅读页，之后按这页定位。
          // 其他情况不报：进度留着原来的位置（页中间也行），换了版面还能回到同一处
          final report = keep >= kToEnd;
          if (report) _anchor = _cur;
          _publish();
          _imgBox = Size(box.maxWidth / cols, box.maxHeight);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            if (report && _cur != widget.startOffset) widget.onOffset(_cur);
            // 往回翻落在上一章最后一页不算读完
            if (_settledPage >= _units - 1 && widget.startOffset < kToEnd && !widget.arrivedBack) widget.onEnd();
            _prefetch();
          });
        }
        // 双页拼接屏立即可见时才同步排可见邻章，其余情况延后到帧后且靠近章首/章末再排
        _prev = _needPrevSync ? _flowOf(widget.prevChapter, size) : _flowIfCached(widget.prevChapter);
        _next = _needNextSync ? _flowOf(widget.nextChapter, size) : _flowIfCached(widget.nextChapter);
        _schedulePeek();
        // 相邻章节后来才加载好（预加载完成）时也要提前解码它们的卷封面，不然翻到那一屏时封面要现解码
        final covers = (_prev?.cover, _next?.cover);
        if (covers != _covers) {
          _covers = covers;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _precacheCovers();
          });
        }
        final Widget pages;
        if (widget.curl) {
          final curl = PageCurl(
            key: ValueKey(_pageKey),
            controller: _curl,
            cover: widget.cover,
            dual: cols == 2,
            pageCount: _units + (_canTurnNext ? 1 : 0),
            firstIndex: _canTurnPrev ? -1 : 0,
            initialIndex: _page,
            background: widget.background,
            pageBackground: widget.pageBackground,
            cacheKey: Object.hash(
              _pageKey,
              widget.background,
              widget.backgroundKey,
              widget.imageColorFilter,
              widget.imageTint,
              widget.chromeConfig?.layoutSignature,
              (widget.frameStyle, widget.frameOpacity, widget.ruleStyle, widget.ruleOpacity, view),
              widget.color,
              widget.showFooter,
              widget.headingAccent?.$1,
              _prev?.starts.length,
              _next?.starts.length,
              (_c.marks, _c.ink, _prev?.chapter.marks, _prev?.chapter.ink, _next?.chapter.marks, _next?.chapter.ink),
              Object.hashAll(widget.userHighlights.map((h) => Object.hash(h.id, h.at, h.color))),
            ),
            cacheInvalidator: widget.status,
            pageBuilder: (context, i, live) {
              if (live && _curlAnimating) _checkCurlEnd();
              _curlAnimating = !live;
              return _pageContent(context, i, live, pad);
            },
            onIndexChanged: (page) {
              if (page >= 0 && page < _units) _showPage(page);
              _settlePage(page);
              _schedulePeek();
            },
            onReachStart: _reachStart,
            onReachEnd: _reachEnd,
            onUserDragStart: () {
              _curlDragging = true;
              widget.onUserInteract?.call();
            },
          );
          pages = Listener(onPointerUp: _releaseCurl, onPointerCancel: _releaseCurl, onPointerPanZoomEnd: _releaseCurl, child: curl);
        } else {
          final base = _canTurnPrev ? 1 : 0;
          if (base != _base) {
            _base = base;
            _dropController();
          }
          _controller ??= PageController(initialPage: _page + _base, keepPage: false);
          final pageView = NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n is ScrollStartNotification) {
                _scrolling = true;
                _overscroll = 0;
                _dragFrom = n.dragDetails == null ? null : _controller?.page;
                if (n.dragDetails != null) {
                  _slideTarget = null;
                  widget.onUserInteract?.call();
                }
              }
              // 第一页往前滑、最后一页往后滑：松手后切到上一章 / 下一章
              if (n is ScrollUpdateNotification) _overscroll = 0;
              if (n is OverscrollNotification && n.dragDetails != null) _overscroll = n.overscroll;
              if (n is ScrollEndNotification) {
                _scrolling = false;
                _slideTarget = null;
                _dragFrom = null;
                final at = _controller?.page ?? 0;
                final unit = at.round() - _base;
                // 只认停稳的时候：手指按住正在滑的页面也会发结束通知
                if (!_restoringPage && (at - at.round()).abs() * n.metrics.viewportDimension <= 1 / n.metrics.devicePixelRatio) {
                  _settlePage(unit);
                  if (n.dragDetails != null && unit == _units - 1 && _overscroll > 0) _reachEnd();
                  if (n.dragDetails != null && unit == 0 && _overscroll < 0) _reachStart();
                }
                _overscroll = 0;
                _schedulePeek();
              }
              return false;
            },
            child: PageView.builder(
              key: ValueKey((_pageKey, _base)),
              controller: _controller,
              // 拖一小段就翻页（不用拖过半屏）；对齐到整页由 SwipePagePhysics 自己做，所以关掉 pageSnapping
              pageSnapping: false,
              physics: SwipePagePhysics(origin: () => _dragFrom, parent: const ClampingScrollPhysics()),
              itemCount: _base + _units + (_canTurnNext ? 1 : 0),
              // 划到相邻章节那一屏时这里先不管，等停稳了才换章（见上面）
              onPageChanged: (i) {
                if (i - _base >= 0 && i - _base < _units) _showPage(i - _base);
              },
              itemBuilder: (context, i) => _pageContent(context, i - _base, true, pad),
            ),
          );
          pages = Listener(onPointerCancel: _cancelPageDrag, child: pageView);
        }
        return TapDetector(
          hasSelection: widget.hasSelection,
          onTap: _tap,
          child: PullBookmark(onPull: widget.onPullDown, marked: widget.marked, drag: true, color: widget.color, top: view.top, child: widget.wrap(pages)),
        );
      },
    );
  }
}

typedef _PageSpacing = ({List<(int, int, double)> runs, double scale});

InlineSpan _spacedSpan(int start, int end, SpanOf spanOf, TextStyle style, _PageSpacing spacing) {
  final (:runs, :scale) = spacing;
  if (scale == 0) return spanOf(start, end);
  var pos = 0;
  final children = <InlineSpan>[];
  for (final (a, b, extra) in runs) {
    if (a > pos) children.add(spanOf(start + pos, start + a));
    final run = spanOf(start + a, start + b) as TextSpan;
    final base = run.style ?? style;
    children.add(TextSpan(text: run.text, children: run.children,
        style: base.copyWith(letterSpacing: (base.letterSpacing ?? 0) + extra * scale)));
    pos = b;
  }
  if (start + pos < end) children.add(spanOf(start + pos, end));
  return TextSpan(style: style, children: children);
}

/// Flutter 把每个 Text 的末行当成段末。仅在测量时带上下一页，以原生两端对齐的
/// 字簇宽度恢复本页末行间距。显示树始终只包含 [start, end) 的原文和原高亮。
_PageSpacing _measurePageSpacing(String text, int start, int end, int nextEnd, SpanOf spanOf, double width, TextStyle style, StrutStyle strut) {
  final page = spanOf(start, end);
  final painter = TextPainter(text: page, textDirection: TextDirection.ltr, textAlign: TextAlign.justify, strutStyle: strut)..layout(maxWidth: width);
  try {
    final lines = painter.computeLineMetrics();
    final line = lines.last;
    if (width - line.width < 0.05) return const (runs: [], scale: 0);
    final rowStart = painter.getLineBoundary(TextPosition(offset: end - start, affinity: TextAffinity.upstream)).start;
    final reference = TextPainter(
      text: spanOf(start, nextEnd), textDirection: TextDirection.ltr, textAlign: TextAlign.justify, strutStyle: strut,
    )..layout(maxWidth: width);
    final runs = <(int, int, double)>[];
    try {
      var pos = rowStart;
      for (final cluster in text.substring(start + rowStart, end).characters) {
        final next = pos + cluster.length;
        final selection = TextSelection(baseOffset: pos, extentOffset: next);
        final before = painter.getBoxesForSelection(selection);
        final after = reference.getBoxesForSelection(selection);
        if (before.isNotEmpty && after.isNotEmpty) {
          final extra = after.last.toRect().width - before.last.toRect().width;
          if (extra.abs() > 0.001) {
            if (runs.isNotEmpty && runs.last.$2 == pos && (runs.last.$3 - extra).abs() < 0.001) {
              runs.last = (runs.last.$1, next, runs.last.$3);
            } else {
              runs.add((pos, next, extra));
            }
          }
        }
        pos = next;
      }
    } finally {
      reference.dispose();
    }
    // 连续西文等没有原生伸展点的行，在可见字簇上均分行尾余量。
    if (runs.isEmpty) {
      final visible = text.substring(start + rowStart, end).trimRight();
      if (visible.isEmpty) return const (runs: [], scale: 0);
      runs.add((rowStart, rowStart + visible.length, (width - line.width) / visible.characters.length));
    }

    // 不同字体的字距舍入略有差异，以引擎复测保住原行数与行首。
    var lo = 0.0, hi = 1.0;
    for (var i = 0; i < 12; i++) {
      final scale = i == 0 ? 1.0 : (lo + hi) / 2;
      painter.text = _spacedSpan(start, end, spanOf, style, (runs: runs, scale: scale));
      painter.layout(maxWidth: width);
      final measured = painter.computeLineMetrics();
      if (measured.length == lines.length && measured.last.width <= width + 0.001 &&
          painter.getLineBoundary(TextPosition(offset: end - start, affinity: TextAffinity.upstream)).start == rowStart) {
        lo = scale;
        if (scale == 1 || width - measured.last.width < 0.05) break;
      } else {
        hi = scale;
      }
    }
    return (runs: runs, scale: lo);
  } finally {
    painter.dispose();
  }
}

class _PageText extends StatefulWidget {
  const _PageText({required this.page, required this.start, required this.span, required this.strut, required this.textAlign, required this.registry});

  final int page, start;
  final TextAlign textAlign;
  final InlineSpan span;
  final StrutStyle strut;
  final Set<_PageTextState> registry;

  @override
  State<_PageText> createState() => _PageTextState();
}

class _PageTextState extends State<_PageText> {
  final textKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    widget.registry.add(this);
  }

  @override
  void dispose() {
    widget.registry.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => material.Text.rich(widget.span, key: textKey, textAlign: widget.textAlign, textScaler: TextScaler.noScaling, strutStyle: widget.strut);
}

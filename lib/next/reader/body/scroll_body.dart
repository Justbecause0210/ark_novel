part of '../reader_body.dart';

/// 上下滚动。进度用字符偏移：保存时取视口顶部对应的字符，恢复时再换算回滚动位置，所以改字号、延迟加载插图都不会跳位置。
class ScrollBody extends StatefulWidget {
  const ScrollBody({
    super.key,
    required this.chapter,
    required this.spanOf,
    this.spanOfHighlight,
    this.highlight,
    required this.style,
    required this.margin,
    this.ruleStyle = 0,
    this.ruleOpacity = 0.3,
    this.paragraphSpacing = 0,
    this.marginV = 0,
    this.indent = 2,
    this.textAlign = TextAlign.justify,
    this.title = '',
    this.headingAccent,
    this.titleOptions = defaultTitleOptions,
    required this.startOffset,
    this.reportInitialPosition = true,
    required this.onOffset,
    required this.onEnd,
    required this.onNext,
    this.nextLabel = '下一章',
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
    this.tapZone = 0,
    this.tapInvert = 0,
    this.onPullDown,
    this.marked,
    this.onUserInteract,
    this.showHeader = false,
    this.imageColorFilter,
    this.imageTint,
  });

  final int tapZone;
  final int tapInvert;

  /// 在章首继续往下拉：加 / 取消书签；[marked] 是当前位置有没有书签
  final VoidCallback? onPullDown;
  final bool Function()? marked;
  final VoidCallback? onUserInteract;
  final bool showHeader;
  final ColorFilter? imageColorFilter;
  final Color? imageTint;
  final Chapter chapter;
  final SpanOf spanOf;
  final InlineSpan Function(int from, int to, (int, int)? hl)? spanOfHighlight;
  final ValueListenable<(int, int)?>? highlight;
  final TextStyle style;
  final double margin;
  final int ruleStyle;
  final double ruleOpacity;
  final double paragraphSpacing;
  final double marginV;
  final int indent;
  final TextAlign textAlign;
  final List<HighlightEntry> userHighlights;
  final void Function(HighlightEntry)? onHighlightTap;

  /// 章节名，显示在正文开头
  final String title;
  final (Color, Widget Function(double width))? headingAccent;
  final TitleOptions titleOptions;
  final int startOffset;
  /// 从书签预览时，初次恢复位置不应改写实际阅读进度。
  final bool reportInitialPosition;
  final ValueChanged<int> onOffset;

  /// 滚到章末
  final VoidCallback onEnd;
  final VoidCallback? onNext;

  /// 章末按钮的字：全书最后一章是「读完了」
  final String nextLabel;
  final Widget Function(Widget) wrap;

  /// 点在空白处（切换菜单栏）
  final VoidCallback onTapZone;

  /// 菜单开着时点哪里都只收起菜单（[onTapZone]），不翻页、不点备注
  final bool Function()? menuOpen;
  final void Function(Mark) onMark;

  /// 朗读正在读的位置（字符偏移）：不在当前屏幕内时自动翻页 / 滚动过去
  final int? follow;
  final bool Function()? canFollow;
  final ReaderNav? nav;
  final bool Function() hasSelection;

  @override
  State<ScrollBody> createState() => _ScrollBodyState();
}

class _ScrollBodyState extends State<ScrollBody> {
  final _controller = ScrollController(keepScrollOffset: false);
  final _viewportKey = GlobalKey();
  var _textList = GlobalKey();
  final _imageList = GlobalKey();
  bool _internalJump = false;
  double? _scrollTarget;
  bool _autoOffsetPending = false;
  final _mountedBlocks = <int, ({int start, int end, GlobalKey key})>{};
  List<(int, int)> _blocks = const [];
  String? _blocksText;
  double? _blocksSpacing;
  Duration? _lastAutoReport;
  bool _reportScheduled = false;
  int _restoreToken = 0;
  int? _headJumpToken;
  int? _settlingToken;
  Object? _layout;
  int? _layoutAnchor;
  int? _pendingOffset;

  int _navigate({bool auto = false}) {
    _scrollTarget = null;
    _layoutAnchor = null;
    _pendingOffset = null;
    if (!auto) _autoOffsetPending = false;
    return ++_restoreToken;
  }

  void _afterLayout(int token, VoidCallback action) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_ownsNav && token == _restoreToken && _controller.hasClients && _controller.position.hasContentDimensions) action();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  // 高度估算回落时 Flutter 还可能回弹并再次通知滚动结束，等最终布局稳定后只提交一次。
  void _settle(int token, {bool report = true, int? restoredImage}) {
    if (_settlingToken == token) return;
    _settlingToken = token;
    void finish() {
      final pos = _controller.position;
      if (pos.isScrollingNotifier.value) return _afterLayout(token, finish);
      _settlingToken = null;
      _pendingOffset = null;
      if (!report) return;
      // 末图较矮时即使滚到底，视口顶部仍有上一段文字。保留已经核实可见的目标图号。
      widget.onOffset(restoredImage == null ? _charAtTop() : widget.chapter.text.length + 1 + restoredImage);
      if (_ownsNav && token == _restoreToken && pos.pixels >= pos.maxScrollExtent - 40) widget.onEnd();
    }
    _afterLayout(token, finish);
  }

  void _syncBlocks() {
    final text = widget.chapter.text;
    if (identical(_blocksText, text) && _blocksSpacing == widget.paragraphSpacing) return;
    _blocksText = text;
    _blocksSpacing = widget.paragraphSpacing;
    if (!widget.chapter.hasBodyText) {
      _blocks = const [];
      return;
    }
    final paras = splitParagraphRanges(text, 0, text.length);
    if (widget.paragraphSpacing > 0) {
      _blocks = paras;
      return;
    }
    // 紧排模式按自然段边界每 ~600 字（最多 8 段）合并为一个惰性块，兼顾虚拟化与 RenderParagraph 数量
    final grouped = <(int, int)>[];
    var i = 0;
    while (i < paras.length) {
      final start = paras[i].$1;
      var end = paras[i].$2;
      var count = 1;
      i++;
      while (i < paras.length && count < 8 && (paras[i].$2 - start) <= 600) {
        end = paras[i].$2;
        count++;
        i++;
      }
      grouped.add((start, end));
    }
    _blocks = grouped;
  }

  void _onBlockMount(int index, int start, int end, GlobalKey key) {
    _mountedBlocks[index] = (start: start, end: end, key: key);
  }

  void _onBlockUnmount(int index, GlobalKey key) {
    final cur = _mountedBlocks[index];
    if (cur != null && identical(cur.key, key)) _mountedBlocks.remove(index);
  }

  RenderSliverMultiBoxAdaptor? get _textSliver => _textList.currentContext?.findRenderObject() as RenderSliverMultiBoxAdaptor?;

  double get _textExtent {
    final images = _imageSliver;
    if (images != null && images.geometry != null) return images.constraints.precedingScrollExtent;
    final text = _textSliver;
    if (text != null && text.geometry != null) return text.constraints.precedingScrollExtent + text.geometry!.scrollExtent;
    return _controller.position.maxScrollExtent;
  }

  double? _mountedContentYForOffset(int target) {
    for (final entry in _mountedBlocks.values) {
      // 字符偏移正好落在块末换行符时也归属该块末尾。
      if (target < entry.start || target > entry.end) continue;
      final ro = _paragraphForKey(entry.key);
      if (ro == null || !ro.attached || !ro.hasSize) continue;
      final dy = ro.getOffsetForCaret(TextPosition(offset: target - entry.start), Rect.zero).dy;
      // 同一帧连续跳转时 pixels 已变而绘制坐标仍旧，直接用 Sliver 内的绝对位置。
      return RenderAbstractViewport.of(ro).getOffsetToReveal(ro, 0).offset + dy;
    }
    return null;
  }

  void _jumpToOffset(int offset, int token, {bool animate = false, bool report = true, int attempt = 0, double? lower, double? upper, double? firstGuess}) {
    final pos = _controller.position;
    final max = pos.maxScrollExtent;
    final target = offset.clamp(0, _blocks.isEmpty ? 0 : _blocks.last.$2);
    final exactY = _mountedContentYForOffset(target);
    if (exactY != null) {
      if (animate && exactY >= pos.pixels && exactY <= pos.pixels + pos.viewportDimension - 120) {
        // 已可见的新句也要打断上一句尚未结束的 animateTo，否则旧动画会把它带出视口。
        if (pos.isScrollingNotifier.value && pos.userScrollDirection == ScrollDirection.idle) _jumpWithoutReporting(pos.pixels);
        if (attempt > 0) _settle(token, report: report);
        return;
      }
      final to = (animate ? exactY - 80 : exactY).clamp(0.0, max);
      if (animate && !AppMotion.reduce(context) && (to - pos.pixels).abs() > 0.5) {
        _pendingOffset = null;
        _controller.animateTo(to, duration: AppMotion.standard, curve: AppMotion.decelerate);
      } else {
        _jumpWithoutReporting(to);
        _settle(token, report: report);
      }
      return;
    }

    final sliver = _textSliver;
    if (attempt >= 20 || max <= 0 || sliver == null || sliver.geometry == null || _blocks.isEmpty) {
      return _settle(token, report: report);
    }
    _pendingOffset = target;
    final start = sliver.constraints.precedingScrollExtent;
    final end = _textExtent;
    // 初估只取正文范围。后续按已布局的块缩小上下界，未触及的另一端跟随懒列表的高度估算。
    final first = sliver.firstChild, last = sliver.lastChild;
    if (first != null && target < _blocks[sliver.indexOf(first)].$1) {
      upper = math.min(upper ?? double.infinity, start + sliver.childScrollOffset(first)!);
    }
    if (last != null && target > _blocks[sliver.indexOf(last)].$2) {
      lower = math.max(lower ?? 0, start + sliver.childScrollOffset(last)! + last.size.height);
    }
    final hi = math.min(max, math.min(upper ?? end, math.max(0.0, end - 1)));
    final lo = math.min(hi, lower ?? start);
    final estimate = firstGuess ?? start + target / widget.chapter.text.length * (end - start);
    final guess = attempt == 0 ? estimate.clamp(lo, hi) : (lo + hi) / 2;
    if ((guess - pos.pixels).abs() < .5) return _settle(token, report: report);
    _jumpWithoutReporting(guess);
    _afterLayout(token, () => _jumpToOffset(target, token, animate: animate, report: report, attempt: attempt + 1, lower: lower, upper: upper));
  }

  void _followOffset(int f) {
    if (!_ownsNav || widget.canFollow?.call() == false || !_controller.hasClients || !_controller.position.hasContentDimensions) return;
    _jumpToOffset(f, _navigate(), animate: true);
  }

  void _onHighlight() {
    final hl = widget.highlight?.value;
    if (hl != null) _followOffset(hl.$1);
  }

  void _reportAutoOffset() {
    if (!_autoOffsetPending || _reportScheduled) return;
    _reportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reportScheduled = false;
      if (!_ownsNav || !_controller.hasClients || !_autoOffsetPending) return;
      _autoOffsetPending = false;
      widget.onOffset(_charAtTop());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool? _autoStep(double dy) {
    if (!_ownsNav || !_controller.hasClients) return null;
    _navigate(auto: true);
    final pos = _controller.position;
    if (pos.maxScrollExtent <= 0 || pos.pixels >= pos.maxScrollExtent - 1.5) {
      widget.onEnd();
      return false;
    }
    final next = (pos.pixels + dy).clamp(0.0, pos.maxScrollExtent);
    _jumpWithoutReporting(next);
    _autoOffsetPending = true;
    final now = WidgetsBinding.instance.currentSystemFrameTimeStamp;
    final last = _lastAutoReport;
    if (last == null || now - last >= const Duration(milliseconds: 500) || next >= pos.maxScrollExtent - 1.5) {
      _lastAutoReport = now;
      _reportAutoOffset();
    }
    if (next >= pos.maxScrollExtent - 1.5) {
      widget.onEnd();
      return false;
    }
    return true;
  }

  bool get _ownsNav => mounted && (widget.nav == null || identical(widget.nav?._owner, this));

  // 百分比定位沿用滚动范围；把正文段映射到字符，预览和松手共用同一个落点。
  int? _scrubTextOffset(double fraction) {
    if (!_ownsNav || !_controller.hasClients || !_controller.position.hasContentDimensions || !widget.chapter.hasBodyText) return null;
    final pos = _controller.position;
    final target = fraction * pos.maxScrollExtent;
    final textExtent = _textExtent;
    if (target >= textExtent || textExtent <= 0) return null;
    return (target / textExtent * widget.chapter.text.length).floor().clamp(0, widget.chapter.text.length - 1);
  }

  void _bindNav() => widget.nav?.bind(this,
    next: () => _page(1), prev: () => _page(-1), scrollBy: _nudge, autoScrollStep: _autoStep, reportAutoOffset: _reportAutoOffset,
    previewOffset: _scrubTextOffset,
    scrollFraction: () {
      if (!_ownsNav || !_controller.hasClients || !_controller.position.hasContentDimensions) return null;
      final pos = _controller.position;
      return pos.maxScrollExtent <= 0 ? 0 : (pos.pixels / pos.maxScrollExtent).clamp(0.0, 1.0);
    },
    toFraction: (f) {
      if (!_ownsNav || !_controller.hasClients) return;
      final token = _navigate();
      final target = _scrubTextOffset(f);
      if (target != null && f > 0 && f < 1) {
        _jumpToOffset(target, token, firstGuess: f * _controller.position.maxScrollExtent);
      } else if (f >= 1) {
        _pendingOffset = kToEnd;
        _restore(kToEnd, token, report: true);
      } else {
        if (f == 0) {
          final list = _textSliver;
          final first = list?.firstChild;
          // 远距离回章首时，SliverList 会倒序构建途经的每个块。至少能跳过 64 块才重建正文列表。
          if (list != null && first != null && list.indexOf(first) >= 64 && !widget.hasSelection()) {
            setState(() => _headJumpToken = token);
          }
        }
        _jumpWithoutReporting(f.clamp(0.0, 1.0) * _controller.position.maxScrollExtent);
        _settle(token);
      }
    },
  );

  @override
  void initState() {
    super.initState();
    widget.highlight?.addListener(_onHighlight);
    _bindNav();
  }

  @override
  void didUpdateWidget(ScrollBody old) {
    super.didUpdateWidget(old);
    if (old.nav != widget.nav) {
      old.nav?.unbind(this);
      _bindNav();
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
    _restoreToken++;
    widget.highlight?.removeListener(_onHighlight);
    _mountedBlocks.clear();
    _controller.dispose();
    super.dispose();
  }

  void _nudge(double dy) {
    if (!_ownsNav || !_controller.hasClients) return;
    final p = _controller.position;
    final pending = _scrollTarget;
    _navigate();
    final to = ((pending ?? p.pixels) + dy).clamp(0.0, p.maxScrollExtent);
    if (AppMotion.reduce(context)) {
      _controller.jumpTo(to);
    } else {
      final distance = (to - p.pixels).abs() / p.viewportDimension;
      _scrollTarget = to;
      _controller.animateTo(to, duration: PageMotion.duration(distance), curve: pending == null ? PageMotion.glide : Curves.easeOutCubic);
    }
  }

  /// 滚一屏（留一点重叠）；已经到底再往后就去下一章。
  void _page(int dir) {
    if (!_ownsNav) return;
    if (!_controller.hasClients) return;
    final p = _controller.position;
    if (dir > 0 && p.pixels >= p.maxScrollExtent - 2) {
      _navigate();
      return widget.onNext?.call();
    }
    _nudge(dir * p.viewportDimension * 0.9);
  }

  void _jumpWithoutReporting(double offset) {
    _internalJump = true;
    try {
      _controller.jumpTo(offset);
    } finally {
      _internalJump = false;
    }
  }

  // 通过 Sliver 的已布局子项识别图片，无需为每张图持有 GlobalKey。
  RenderSliverMultiBoxAdaptor? get _imageSliver => _imageList.currentContext?.findRenderObject() as RenderSliverMultiBoxAdaptor?;

  static const _maxRestoreAttempts = 32;

  void _restoreImage(int index, int token, {required bool report, int attempt = 0, double? lower, double? upper}) {
    final sliver = _imageSliver;
    if (attempt >= _maxRestoreAttempts || sliver == null || sliver.geometry == null) return _settle(token, report: false);
    final pos = _controller.position;
    final start = sliver.constraints.precedingScrollExtent;
    void retry(double target, {double? lo, double? hi}) {
      _jumpWithoutReporting(target.clamp(0.0, pos.maxScrollExtent));
      _afterLayout(token, () => _restoreImage(index, token, report: report, attempt: attempt + 1, lower: lo, upper: hi));
    }
    if (sliver.firstChild == null) return retry(start);
    final first = sliver.firstChild!;
    final last = sliver.lastChild!;
    for (RenderBox? child = first; child != null; child = sliver.childAfter(child)) {
      if (sliver.indexOf(child) == index) {
        // 首图在正文未布局完时就可能挂载。每次跳转后重新核对图片索引和前置正文实际高度。
        final target = (start + sliver.childScrollOffset(child)!).clamp(0.0, pos.maxScrollExtent);
        if (attempt > 0 && (pos.pixels - target).abs() < .5) return _settle(token, report: report, restoredImage: index);
        return retry(target);
      }
    }
    // 图片高度各异，用最近已布局的图片作为锚点逼近；每次布局后重新读取实际位置。
    final anchor = index < sliver.indexOf(first) ? first : last;
    final estimate = start + sliver.childScrollOffset(anchor)! + (index - sliver.indexOf(anchor)) * anchor.size.height;
    if (index < sliver.indexOf(first)) {
      upper = pos.pixels;
    } else {
      lower = pos.pixels;
    }
    final guess = lower != null && upper != null ? (lower + upper) / 2 : estimate;
    retry(guess, lo: lower, hi: upper);
  }

  void _restoreEnd(int token, {required bool report, int attempt = 0}) {
    final pos = _controller.position;
    if (attempt >= _maxRestoreAttempts || (attempt > 0 && (pos.maxScrollExtent - pos.pixels).abs() < .5)) {
      return _settle(token, report: report);
    }
    _jumpWithoutReporting(pos.maxScrollExtent);
    _afterLayout(token, () => _restoreEnd(token, report: report, attempt: attempt + 1));
  }

  void _restore(int off, int token, {required bool report, bool relayout = false}) {
    final pos = _controller.position;
    if (off >= kToEnd) {
      _restoreEnd(token, report: report);
    } else if (off > widget.chapter.text.length && widget.chapter.images.isNotEmpty) {
      final idx = (off - widget.chapter.text.length - 1).clamp(0, widget.chapter.images.length - 1);
      _restoreImage(idx, token, report: report);
    } else if (off > 0 || (relayout && pos.pixels > 0)) {
      _jumpToOffset(off, token, report: report);
    } else {
      _pendingOffset = null;
      if (report && pos.maxScrollExtent <= 40) widget.onEnd();
    }
  }

  int _charAtTop() {
    final scrollRo = _viewportKey.currentContext?.findRenderObject();
    if (scrollRo is! RenderBox) return 0;
    final top = scrollRo.localToGlobal(Offset.zero).dy;
    final sliver = _imageSliver;
    if (sliver != null && _controller.position.pixels >= sliver.constraints.precedingScrollExtent) {
      for (RenderBox? child = sliver.firstChild; child != null; child = sliver.childAfter(child)) {
        if (child.localToGlobal(Offset(0, child.size.height)).dy > top) {
          return widget.chapter.text.length + 1 + sliver.indexOf(child);
        }
      }
      return widget.chapter.text.length + widget.chapter.images.length;
    }
    if (_mountedBlocks.isEmpty) return widget.chapter.images.isEmpty ? 0 : widget.chapter.text.length + 1;
    final indices = _mountedBlocks.keys.toList()..sort();
    for (final idx in indices) {
      final entry = _mountedBlocks[idx]!;
      final ro = _paragraphForKey(entry.key);
      if (ro == null) continue;
      final pTop = ro.localToGlobal(Offset.zero).dy;
      if (!pTop.isFinite) continue; // SelectionArea 保活的屏外段落仍挂载，但没有绘制坐标。
      // 顶上只露出不到 1 像素的那一行看不见，从下一行算起；不然切排版后会往回多出一行
      if (pTop + ro.size.height <= top + 1) continue;
      final y = top - pTop + 1;
      return y <= 0 ? entry.start : entry.start + ro.getPositionForOffset(Offset(0, y)).offset;
    }
    return _mountedBlocks[indices.last]!.end;
  }

  int? _hitOffset(Offset global) {
    for (final entry in _mountedBlocks.values) {
      final hit = _hitOffsetInKey(entry.key, entry.start, global);
      if (hit != null) return hit;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: _buildBody);

  Widget _buildBody(BuildContext context, BoxConstraints box) {
    final width = box.maxWidth - widget.margin * 2;
    final height = box.maxHeight - widget.marginV * 2;
    if (!width.isFinite || !height.isFinite || width <= 0 || height <= 0) {
      if (_layout != null && _controller.hasClients) {
        _layoutAnchor ??= _pendingOffset ?? (_controller.position.pixels > 0 ? _charAtTop() : 0);
        _restoreToken++;
        _layout = null;
        _scrollTarget = null;
      }
      return const SizedBox.shrink();
    }
    final c = widget.chapter;
    _syncBlocks();
    final hasText = c.hasBodyText;
    // 连续调整排版时保留第一次调整前的字符，直到用户实际移动读位。
    final layout = (width, PaginateCache.normalizeStyle(widget.style), widget.indent, widget.marginV,
        widget.paragraphSpacing, widget.textAlign, hasText ? widget.titleOptions : null);
    if (_layout == null || (_layout != layout && _controller.hasClients && (_controller.position.pixels > 0 || _pendingOffset != null))) {
      final initial = _layout == null && _layoutAnchor == null;
      final anchor = initial ? widget.startOffset : (_layoutAnchor ??= _pendingOffset ?? _charAtTop());
      _pendingOffset = anchor;
      final token = ++_restoreToken;
      _afterLayout(token, () => _restore(anchor, token, report: initial && widget.reportInitialPosition, relayout: !initial));
    }
    // 同一帧可能再次跳转。到布局时才换 key，让新导航仍能用原列表的坐标。
    if (_headJumpToken == _restoreToken && _controller.hasClients && _controller.offset == 0 && !widget.hasSelection()) {
      _textList = GlobalKey();
    }
    _headJumpToken = null;
    _layout = layout;
    final imgDecodeSize = Size(width, height);
    final head = hasText ? PaginateCache.headingHeightCached(widget.title, widget.style, width, options: widget.titleOptions) : 0.0;
    final viewPadding = MediaQuery.viewPaddingOf(context);
    final padTop = viewPadding.top + (widget.showHeader ? 36 : 24);
    final bottomPad = viewPadding.bottom + 48; // 底部留出页脚的高度，别挡字
    final strut = readerStrut(widget.style);
    final spacing = widget.paragraphSpacing;
    final textBottomPad = c.images.isEmpty && widget.onNext == null ? bottomPad : 0.0;

    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.depth != 0 || _internalJump) return false;
        if (n is ScrollStartNotification && n.dragDetails != null) {
          _navigate();
          widget.onUserInteract?.call();
        } else if (n is UserScrollNotification && n.direction != ScrollDirection.idle) {
          // 鼠标滚轮和触控板滚动未必附带 dragDetails。
          _navigate();
        } else if (n is ScrollEndNotification) {
          _scrollTarget = null;
          if (_pendingOffset == null) _settle(_restoreToken);
        }
        return false;
      },
      child: TapDetector(
        hasSelection: widget.hasSelection,
        onTap: (local, size, global) {
          if (widget.menuOpen?.call() ?? false) {
            widget.onTapZone();
            return false;
          }
          final idx = _hitOffset(global);
          if (idx != null) {
            final m = _markAtOffset(c, idx);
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
          switch (tapActionAt(widget.tapZone, widget.tapInvert, local, size, paged: false)) {
            case TapAction.prev:
              widget.onUserInteract?.call();
              _page(-1);
            case TapAction.next:
              widget.onUserInteract?.call();
              _page(1);
            case TapAction.menu:
              widget.onTapZone();
              return false;
          }
          return true;
        },
        child: PullBookmark(
          onPull: widget.onPullDown,
          marked: widget.marked,
          color: widget.style.color ?? Colors.grey,
          top: viewPadding.top,
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: widget.marginV),
            child: widget.wrap(CustomScrollView(
              key: _viewportKey,
              controller: _controller,
              slivers: [
                if (head > 0)
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(widget.margin, padTop, widget.margin, hasText ? 0 : textBottomPad),
                    sliver: SliverToBoxAdapter(
                      child: chapterHeading(widget.title, widget.style, width, height: head, accent: widget.headingAccent, options: widget.titleOptions),
                    ),
                  )
                else
                  SliverToBoxAdapter(child: SizedBox(height: padTop)),
                if (hasText && _blocks.isNotEmpty)
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(widget.margin, 0, widget.margin, textBottomPad),
                    sliver: SliverList.builder(
                      key: _textList,
                      itemCount: _blocks.length,
                      itemBuilder: (context, idx) {
                        final (start, end) = _blocks[idx];
                        final gap = spacing > 0 && idx + 1 < _blocks.length ? spacing : 0.0;
                        final block = _ScrollTextBlock(
                          index: idx,
                          start: start,
                          end: end,
                          bottomSpacing: gap,
                          ruleStyle: widget.ruleStyle,
                          ruleColor: (widget.style.color ?? Colors.black).withValues(alpha: (widget.style.color?.a ?? 1) * widget.ruleOpacity),
                          textAlign: widget.textAlign,
                          strut: strut,
                          spanOf: widget.spanOf,
                          spanOfHighlight: widget.spanOfHighlight,
                          highlight: widget.highlight,
                          onMount: _onBlockMount,
                          onUnmount: _onBlockUnmount,
                        );
                        return _trackSelection(widget.nav, start, block);
                      },
                    ),
                  ),
                if (c.images.isNotEmpty)
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(widget.margin, 0, widget.margin, widget.onNext == null ? bottomPad : 0),
                    sliver: SliverList.builder(
                      key: _imageList,
                      itemCount: c.images.length,
                      itemBuilder: (context, idx) => Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: _readerImageWidget(
                          c.images[idx],
                          widget.style.color,
                          gallery: c.images,
                          index: idx,
                          decodeSize: imgDecodeSize,
                          colorFilter: widget.imageColorFilter,
                          tint: widget.imageTint,
                        ),
                      ),
                    ),
                  ),
                if (widget.onNext != null)
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(widget.margin, 32, widget.margin, bottomPad),
                    sliver: SliverToBoxAdapter(
                      child: OutlinedButton(onPressed: widget.onNext, child: Text(widget.nextLabel)),
                    ),
                  ),
              ],
            )),
          ),
        ),
      ),
    );
  }
}

/// 滚屏正文单个惰性虚拟化块：仅在挂载时登记命中检测索引，并独立订阅区间内的朗读高亮更新（只重建受影响的 1~2 块）。
class _ScrollTextBlock extends StatefulWidget {
  const _ScrollTextBlock({
    required this.index,
    required this.start,
    required this.end,
    required this.ruleStyle,
    required this.ruleColor,
    required this.bottomSpacing,
    required this.textAlign,
    required this.strut,
    required this.spanOf,
    required this.spanOfHighlight,
    required this.highlight,
    required this.onMount,
    required this.onUnmount,
  });

  final int index;
  final int start;
  final int end;
  final int ruleStyle;
  final Color ruleColor;
  final double bottomSpacing;
  final TextAlign textAlign;
  final StrutStyle strut;
  final SpanOf spanOf;
  final InlineSpan Function(int from, int to, (int, int)? hl)? spanOfHighlight;
  final ValueListenable<(int, int)?>? highlight;
  final void Function(int index, int start, int end, GlobalKey key) onMount;
  final void Function(int index, GlobalKey key) onUnmount;

  @override
  State<_ScrollTextBlock> createState() => _ScrollTextBlockState();
}

class _ScrollTextBlockState extends State<_ScrollTextBlock> {
  final _key = GlobalKey();

  @override
  void initState() {
    super.initState();
    widget.onMount(widget.index, widget.start, widget.end, _key);
  }

  @override
  void didUpdateWidget(_ScrollTextBlock old) {
    super.didUpdateWidget(old);
    if (widget.index != old.index) {
      old.onUnmount(old.index, _key);
      widget.onMount(widget.index, widget.start, widget.end, _key);
    } else if (widget.start != old.start || widget.end != old.end) {
      widget.onMount(widget.index, widget.start, widget.end, _key);
    }
  }

  @override
  void dispose() {
    widget.onUnmount(widget.index, _key);
    super.dispose();
  }

  Widget _buildRich((int, int)? hl) {
    final span = widget.spanOfHighlight != null ? widget.spanOfHighlight!(widget.start, widget.end, hl) : widget.spanOf(widget.start, widget.end);
    final rich = material.Text.rich(span, key: _key, textAlign: widget.textAlign, textScaler: TextScaler.noScaling, strutStyle: widget.strut);
    final text = _RuledText(style: widget.ruleStyle, color: widget.ruleColor, child: rich);
    if (widget.bottomSpacing <= 0) return text;
    return Padding(padding: EdgeInsets.only(bottom: widget.bottomSpacing), child: text);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.highlight != null && widget.spanOfHighlight != null) {
      return _ScopedHighlightBuilder(
        highlight: widget.highlight!,
        start: widget.start,
        end: widget.end,
        builder: (_, hl) => _buildRich(hl),
      );
    }
    return _buildRich(null);
  }
}

/// 下拉加书签：往下拉时整页跟着手指往下移（越拉越沉），顶上露出一条，中间是书签图标和提示；
/// 拉过 [_threshold] 图标变实心、轻震一下，松手加 / 取消书签，页面带一点回弹缩回去。平时什么都不显示。
/// 翻页模式（[drag]）直接认竖向拖动；滚动模式只认滚到顶后继续往下拉（滚动视图的越界通知）。
class PullBookmark extends StatefulWidget {
  const PullBookmark({super.key, required this.child, required this.onPull, required this.marked, required this.color, required this.top, this.drag = false});

  final Widget child;
  final VoidCallback? onPull;
  final bool Function()? marked;
  final Color color;
  final double top; // 状态栏高度
  final bool drag;

  @override
  State<PullBookmark> createState() => _PullBookmarkState();
}

class _PullBookmarkState extends State<PullBookmark> with SingleTickerProviderStateMixin {
  static const _threshold = 72.0, _max = 120.0;
  final _pull = ValueNotifier<double>(0); // 手指拉下的距离（原始值）
  int _springGen = 0;
  bool _marked = false; // 仅在下拉起手读取一次，禁止拖动每帧反序列化书签库
  late final _back = AnimationController.unbounded(vsync: this);
  late final _motion = Listenable.merge([_pull, _back]);

  @override
  void dispose() {
    _pull.dispose();
    _back.dispose();
    super.dispose();
  }

  /// 页面实际下移的距离：越往下越拉不动；松手后由临界阻尼弹簧无过冲回位
  double get _shown {
    if (_back.isAnimating) return math.max(0.0, _back.value);
    final pull = _pull.value;
    return pull <= 0 ? 0 : _max * (1 - math.exp(-pull / _max));
  }

  void _update(double v) {
    _springGen++;
    if (_back.isAnimating) _back.stop();
    final prev = _pull.value;
    final next = v.clamp(0.0, _max * 3);
    if (prev <= 0 && next > 0) {
      _marked = widget.marked?.call() ?? false;
    }
    final was = prev >= _threshold;
    _pull.value = next;
    if (!was && next >= _threshold) HapticFeedback.mediumImpact();
  }

  void _release({bool commit = true}) {
    final cur = _pull.value;
    if (cur <= 0) return;
    if (commit && cur >= _threshold) widget.onPull?.call();
    final start = _shown;
    _pull.value = 0;
    final gen = ++_springGen;
    if (AppMotion.reduce(context) || start <= 0.5) {
      _back.value = 0;
      return;
    }
    _back.animateWith(SpringSimulation(AppMotion.smoothSpring, start, 0, 0, tolerance: AppMotion.pixelTolerance)).then((_) {
      if (mounted && gen == _springGen && _back.value != 0) _back.value = 0;
    });
  }

  bool _onScroll(ScrollNotification n) {
    if (n.depth != 0) return false;
    if (n is OverscrollNotification && n.dragDetails != null && n.overscroll < 0) {
      _update(_pull.value - n.overscroll);
    } else if (n is ScrollUpdateNotification && n.dragDetails != null) {
      // iOS 回弹式滚动：顶部越界是负的 pixels；正常往下滚就收回
      n.metrics.pixels < 0 ? _update(-n.metrics.pixels) : (_pull.value > 0 ? _update(_pull.value - (n.scrollDelta ?? 0)) : null);
    } else if (n is ScrollEndNotification) {
      _release();
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.onPull == null) return widget.child;
    final accent = Theme.of(context).colorScheme.primary;
    final body = AnimatedBuilder(
      animation: _motion,
      child: widget.child,
      builder: (context, child) {
        final shown = _shown;
        final pull = _pull.value;
        final ready = pull >= _threshold;
        final progress = (pull / _threshold).clamp(0.0, 1.0);
        return Stack(
          children: [
            Transform.translate(offset: Offset(0, shown), child: child),
            // 页面下移后露出来的那一条（画在页面上面：仿真翻页的页面不透明）
            if (shown > 1)
              Positioned(
                top: widget.top,
                left: 0,
                right: 0,
                height: math.max(0, shown),
                child: IgnorePointer(
                  child: Opacity(
                    opacity: (shown / 48).clamp(0.0, 1.0),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Transform.scale(
                          scale: 0.8 + 0.25 * progress,
                          child: AppIconSwap(
                            duration: AppMotion.instant,
                            child: Icon(
                              ready ? (_marked ? Icons.bookmark_remove : Icons.bookmark_added) : (_marked ? Icons.bookmark : Icons.bookmark_add_outlined),
                              key: ValueKey((ready, _marked)),
                              size: 26,
                              color: ready ? accent : widget.color.withValues(alpha: 0.55),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        AnimatedDefaultTextStyle(
                          duration: AppMotion.dur(context, AppMotion.instant),
                          curve: AppMotion.curve,
                          style: TextStyle(fontSize: 13, color: ready ? accent : widget.color.withValues(alpha: 0.55), fontWeight: ready ? FontWeight.w600 : FontWeight.w400),
                          child: Text(ready ? (_marked ? '松手取消书签' : '松手添加书签') : (_marked ? '下拉取消书签' : '下拉添加书签')),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
    // Flutter 对已经识别的拖动在系统取消时也会派发结束回调。先收回提示，避免结束回调切换书签。
    return Listener(
      onPointerCancel: (_) => _release(commit: false),
      child: widget.drag
        ? GestureDetector(
            supportedDevices: const {PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus}, // 鼠标拖动留给选字，触控板双指留给翻页
            onVerticalDragUpdate: (d) => _update(_pull.value + d.delta.dy),
            onVerticalDragEnd: (_) => _release(),
            onVerticalDragCancel: () => _release(commit: false),
            child: body,
          )
        : NotificationListener<ScrollNotification>(onNotification: _onScroll, child: body),
    );
  }
}


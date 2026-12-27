part of '../reader_page.dart';

/// Mac 上的阅读器菜单：不再用盖住正文的上下实心栏，改成几块浮在正文上的圆角胶囊。
/// 左上返回和目录（让开红绿灯），顶部正中书名和章节名，右上所有设置，底部居中进度框。
const double _macLightsWidth = 80; // 红绿灯占的宽度
const double _macPillTop = 6;
const double _macButton = 36;

/// 半透明毛玻璃底的圆角胶囊。
class _MacGlass extends StatelessWidget {
  const _MacGlass({super.key, required this.palette, required this.child, this.radius = 999, this.padding = const EdgeInsets.symmetric(horizontal: 4)});

  final ReaderPalette palette;
  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final shape = BorderRadius.circular(radius);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: shape,
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: palette.isDark ? 0.3 : 0.08), blurRadius: 18, offset: const Offset(0, 4))],
      ),
      child: ClipRRect(
        borderRadius: shape,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Color.alphaBlend(palette.fg.withValues(alpha: 0.04), palette.bg).withValues(alpha: 0.86),
              borderRadius: shape,
              border: Border.all(color: palette.fg.withValues(alpha: 0.1)),
            ),
            child: Material(type: MaterialType.transparency, child: Padding(padding: padding, child: child)),
          ),
        ),
      ),
    );
  }
}

class _MacIconButton extends StatelessWidget {
  const _MacIconButton({super.key, required this.icon, required this.tooltip, required this.onPressed, required this.color, this.selected = false, this.size = _macButton});

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final Color color;
  final bool selected;

  /// 按钮边长；手机上用 44，手指好点
  final double size;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: hz(context, tooltip),
    onPressed: onPressed,
    constraints: BoxConstraints.tightFor(width: size, height: size),
    padding: EdgeInsets.zero,
    style: IconButton.styleFrom(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      backgroundColor: selected ? color.withValues(alpha: 0.1) : null,
    ),
    icon: AppIconSwap(child: Icon(icon, key: ValueKey(icon), size: 20, color: color.withValues(alpha: 0.85))),
  );
}

class _MacDivider extends StatelessWidget {
  const _MacDivider(this.color);

  final Color color;

  @override
  Widget build(BuildContext context) => Container(width: 1, height: 18, margin: const EdgeInsets.symmetric(horizontal: 4), color: color.withValues(alpha: 0.14));
}

extension _MacReaderMenu on _ReaderPageState {
  /// 全书进度：前面的章节算读完，加上本章读到的比例。
  double _bookProgress(int index, int chapterCount, int length) {
    if (index < 0 || chapterCount == 0) return 0;
    final inChapter = length == 0 ? 0.0 : (_offset / length).clamp(0.0, 1.0);
    return ((index + inChapter) / chapterCount).clamp(0.0, 1.0);
  }

  void _openReaderStats(ReaderPalette palette, Color accent, NovelPage? novel) {
    final chapters = _chapters;
    final index = _chapterIndex[_cid] ?? -1;
    final length = ref.read(chapterProvider((widget.aid, _cid))).value?.text.length ?? 0;
    _flushStats(); // 先把这次读的时间记上
    showReaderStatsDialog(
      context,
      aid: widget.aid,
      title: _bookTitle ?? novel?.detail.title ?? '',
      author: novel?.detail.author ?? '',
      cover: novel?.detail.imgUrl ?? '',
      totalChapters: chapters.length,
      progress: _bookProgress(index, chapters.length, length),
      palette: palette,
      accent: accent,
    );
  }

  /// 顶部三块胶囊：左上返回和目录，正中书名和章节名，右上设置。
  Widget _macTopMenu({
    required ReaderPrefs prefs,
    required ReaderPalette palette,
    required ReaderPalette basePalette,
    required Color accent,
    required NovelPage? novel,
    required AsyncValue<Chapter> content,
    required String title,
    required bool incognito,
  }) {
    final fg = palette.fg;
    final catalogue = novel?.catalogue ?? const <CatVolume>[];
    final left = _MacGlass(
      palette: palette,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _MacIconButton(icon: Icons.arrow_back_rounded, tooltip: '返回', color: fg, onPressed: _leaveReader),
          _MacIconButton(
            key: const ValueKey('reader_sidebar_toggle'),
            icon: _sidebarOpen ? Icons.view_sidebar_rounded : Icons.view_sidebar_outlined,
            tooltip: '目录',
            color: fg,
            selected: _sidebarOpen,
            onPressed: () {
              _clearSidebarCharacter();
              _toggleSidebar();
            },
          ),
        ],
      ),
    );
    final right = _MacGlass(
      palette: palette,
      child: ValueListenableBuilder<bool>(
        valueListenable: _tts.active,
        builder: (context, speaking, _) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (incognito)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Tooltip(
                  message: hz(context, '无痕模式'),
                  child: Icon(Icons.visibility_off_outlined, size: 16, color: fg.withValues(alpha: 0.6)),
                ),
              ),
            _MacIconButton(
              key: const ValueKey('reader_mac_tts'),
              icon: speaking ? Icons.stop_circle_outlined : Icons.headphones_outlined,
              tooltip: speaking ? '停止朗读' : '朗读',
              color: fg,
              selected: speaking,
              onPressed: () => speaking ? _tts.stop() : content.whenData(_startTts),
            ),
            _MacIconButton(
              key: const ValueKey('reader_mac_stats'),
              icon: Icons.data_usage_rounded,
              tooltip: '阅读统计',
              color: fg,
              onPressed: () => _openReaderStats(palette, accent, novel),
            ),
            _MacIconButton(
              icon: basePalette.isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
              tooltip: basePalette.isDark ? '日间模式' : '夜间模式',
              color: fg,
              onPressed: () {
                final current = ref.read(readerPrefsProvider);
                // 用应用自己的配色判断「跟随应用」是深是浅；这里的 context 套着阅读器主题，夜间时会被当成深色，切回日间就丢了原来的背景
                ref.read(readerPrefsProvider.notifier).update(toggleReaderNight(current, Theme.of(this.context).colorScheme));
              },
            ),
            _MacDivider(fg),
            _MacIconButton(
              key: const ValueKey('reader_mac_settings'),
              icon: Icons.text_fields_rounded,
              tooltip: '排版设置',
              color: fg,
              onPressed: () => _openSettingsSheet(palette, accent),
            ),
            _macMoreMenu(prefs: prefs, palette: palette, accent: accent, catalogue: catalogue),
          ],
        ),
      ),
    );
    return LayoutBuilder(
      builder: (context, c) {
        // 中间的书名框居中于整个窗口，两边各让出左右胶囊里较宽的那个
        final rightWidth = 5 * _macButton + (incognito ? 28 : 0) + 22;
        const leftWidth = _macLightsWidth + 2 * _macButton + 20;
        final side = math.max(leftWidth, rightWidth) + 12;
        final centerMax = math.min(460.0, c.maxWidth - 2 * side);
        return SizedBox(
          height: _macPillTop + 48,
          child: Stack(
            children: [
              if (centerMax >= 140)
                Positioned(
                  top: _macPillTop,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: centerMax),
                      child: _MacGlass(
                        key: const ValueKey('reader_mac_title'),
                        palette: palette,
                        radius: 14,
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 5),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _bookTitle ?? title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 14, height: 1.3, fontWeight: FontWeight.w600, color: fg),
                            ),
                            if (_bookTitle != null && title.isNotEmpty)
                              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, height: 1.3, color: fg.withValues(alpha: 0.6))),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              Positioned(top: _macPillTop, left: _macLightsWidth, child: left),
              Positioned(top: _macPillTop, right: 12, child: right),
            ],
          ),
        );
      },
    );
  }

  /// 右上「更多」：现有的其他功能都收在这里。
  Widget _macMoreMenu({
    required ReaderPrefs prefs,
    required ReaderPalette palette,
    required Color accent,
    required List<CatVolume> catalogue,
    bool phone = false,
    NovelPage? novel,
  }) {
    final fg = palette.fg;
    final autoActive = _autoScroll.isActive;
    final marked = _bookmarked;
    MenuItemButton item(IconData icon, String label, VoidCallback onPressed, {Key? key}) => MenuItemButton(
      key: key,
      leadingIcon: Icon(icon, size: 18, color: fg.withValues(alpha: 0.8)),
      onPressed: onPressed,
      child: Padding(padding: const EdgeInsets.only(right: 24), child: Text(label, style: TextStyle(fontSize: 14, color: fg))),
    );
    return MenuAnchor(
      controller: _macMoreController,
      consumeOutsideTap: true, // 点菜单外面只收起菜单，不要顺带收起阅读菜单或翻页
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(Color.alphaBlend(palette.fg.withValues(alpha: 0.04), palette.bg)),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: fg.withValues(alpha: 0.1)))),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 6)),
        elevation: const WidgetStatePropertyAll(6),
      ),
      alignmentOffset: const Offset(0, 8),
      menuChildren: [
        // 手机的加书签和搜索在顶部
        if (!phone) item(marked ? Icons.bookmark : Icons.bookmark_border, marked ? '已加书签' : '添加书签', _addBookmark, key: const ValueKey('reader_mac_more_bookmark')),
        if (!phone) item(Icons.search_rounded, '书内搜索', () => _openSearchSheet(catalogue, palette, accent)),
        item(Icons.photo_library_outlined, '全书插图', () => _openGallery(catalogue)),
        item(Icons.people_outline, '人物词典', _openCharactersPage),
        item(autoActive ? Icons.stop_circle_outlined : Icons.slow_motion_video_rounded, autoActive ? '停止自动阅读' : '自动阅读', () => _toggleAutoScroll(prefs)),
        item(Icons.record_voice_over_outlined, '朗读设置', () => _openTtsSheet(palette, accent)),
        if (phone) item(Icons.data_usage_rounded, '阅读统计', () => _openReaderStats(palette, accent, novel), key: const ValueKey('reader_phone_more_stats')),
        // 平板宽屏的停靠侧栏
        if (phone && _allowsSidebar(prefs))
          item(_sidebarOpen ? Icons.chevron_right : Icons.chevron_left, _sidebarOpen ? '收起侧栏' : '展开侧栏', _toggleSidebar, key: const ValueKey('reader_sidebar_toggle')),
        const Divider(height: 9),
        if (!phone) item(Icons.keyboard_outlined, '快捷键', () => showReaderShortcuts(context)),
        item(Icons.tune_rounded, '更多设置', _openMoreSettings, key: const ValueKey('reader_mac_more_settings')),
      ],
      builder: (context, controller, _) => _MacIconButton(
        key: const ValueKey('reader_mac_more'),
        icon: Icons.more_horiz_rounded,
        tooltip: '更多',
        color: fg,
        size: phone ? 44 : _macButton,
        selected: controller.isOpen,
        onPressed: () => controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }

  /// 底部居中的圆角进度框；朗读或自动阅读时，上面再浮一块控制条。
  Widget _macBottomMenu({
    required ReaderPrefs prefs,
    required ReaderPalette palette,
    required Color accent,
    required AsyncValue<Chapter> content,
    required CatChapter? prev,
    required CatChapter? next,
    required String title,
    required double bottomPad,
    bool phone = false,
    ReaderPalette? basePalette,
    NovelPage? novel,
  }) {
    final fg = palette.fg;
    final chapters = _chapters;
    final index = _chapterIndex[_cid] ?? -1;
    final width = MediaQuery.sizeOf(context).width;
    final boxWidth = phone ? math.min(560.0, width - 24) : math.min(680.0, width - 48);
    // 切章到下一帧重建之间，旧滑块还可能收到移动或抬手事件。
    final scrubKey = ValueKey((_cid, _epoch, prefs.mode));
    bool current() => mounted && scrubKey.value == (_cid, _epoch, ref.read(readerPrefsProvider).mode);
    void preview(double? value) {
      if (current()) _slide.value = value;
    }

    Widget chapterButton(String label, CatChapter? target) => TextButton(
      onPressed: target == null ? null : () => _jump(target.cid),
      style: TextButton.styleFrom(
        foregroundColor: fg,
        disabledForegroundColor: fg.withValues(alpha: 0.3),
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
      ),
      child: Text(label),
    );
    return Padding(
      // 手机让开底部手势条
      padding: EdgeInsets.only(bottom: phone ? MediaQuery.paddingOf(context).bottom + 10 : bottomPad + 14),
      child: Column(
        key: _macBottomKey,
        mainAxisSize: MainAxisSize.min,
        children: [
          ValueListenableBuilder<bool>(
            valueListenable: _tts.active,
            builder: (_, speaking, _) => ListenableBuilder(
              listenable: _autoScroll,
              builder: (_, _) {
                if (!speaking && !_autoScroll.isActive) {
                  return phone ? Padding(padding: const EdgeInsets.only(bottom: 10), child: SizedBox(width: boxWidth, child: _phoneTtsButton(palette, content))) : const SizedBox.shrink();
                }
                return Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: speaking
                      ? ReaderTtsBar(tts: _tts, palette: palette, accent: accent, onOpenSettings: () => _openTtsSheet(palette, accent))
                      : ReaderAutoScrollBar(controller: _autoScroll, palette: palette, accent: accent),
                );
              },
            ),
          ),
          // 手机上加载中也要能点目录、设置，只是先不显示进度
          if (content.hasValue || phone)
            SizedBox(
              width: boxWidth,
              child: _MacGlass(
                key: const ValueKey('reader_mac_progress'),
                palette: palette,
                radius: phone ? 22 : 18,
                padding: EdgeInsets.fromLTRB(8, 4, 8, phone ? 2 : 8),
                child: Column(mainAxisSize: MainAxisSize.min, children: [if (content.hasValue) ValueListenableBuilder<ReaderPagePosition>(
                  valueListenable: _nav.page,
                  builder: (context, pg, _) => ValueListenableBuilder<double?>(
                    valueListenable: _slide,
                    builder: (context, slide, _) {
                      final paged = prefs.mode != 0;
                      final c = content.value!;
                      final total = paged ? pg.$2 : 100;
                      final sliderMax = paged ? total - 1 : 100;
                      final cur = paged ? pg.$1.toDouble() : 100 * (_nav.scrollFraction?.call() ?? 0.0);
                      final shown = (slide ?? cur).round();
                      final targetOffset = slide == null ? null : _nav.previewOffset?.call(paged ? shown.toDouble() : slide / 100);
                      final excerpt = targetOffset == null ? '' : c.excerptAt(targetOffset);
                      final pageText = paged ? '本章 ${_nav.pageLabel(shown, withTotal: true)} 页' : '本章 $shown%';
                      final info = [
                        if (index >= 0) '第 ${index + 1} / ${chapters.length} 章',
                        pageText,
                        '全书 ${(100 * _bookProgress(index, chapters.length, c.text.length)).round()}%',
                        formatChapterEta(c.text.length, _offset, _pace.read(ReadingStats.changes.value, DateTime.now()).charsPerMin).replaceFirst('本章约 ', '本章约剩 '),
                      ].join(phone ? ' · ' : '   ');
                      final dim = fg.withValues(alpha: 0.55);
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (excerpt.isNotEmpty)
                            Padding(
                              key: const ValueKey('reader_scrub_preview'),
                              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                              child: Text(excerpt, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: fg)),
                            ),
                          Row(
                            key: scrubKey,
                            children: [
                              chapterButton('上一章', prev),
                              Expanded(
                                child: total > 1
                                    ? SliderTheme(
                                        data: _menuSlider(context, accent, palette),
                                        child: Listener(
                                          onPointerCancel: (_) => preview(null),
                                          child: Slider(
                                            min: 0,
                                            max: sliderMax.toDouble(),
                                            divisions: paged ? total - 1 : null,
                                            value: (slide ?? cur).clamp(0, sliderMax).toDouble(),
                                            onChanged: preview,
                                            onChangeEnd: (v) {
                                              if (_slide.value == null || !current()) return;
                                              _slide.value = null;
                                              if (paged ? v.round() == pg.$1 : (v - cur).abs() < 0.0001) return;
                                              _markBack();
                                              _beginScrub();
                                              paged ? _nav.toPage?.call(v.round()) : _nav.toFraction?.call(v / 100);
                                            },
                                          ),
                                        ),
                                      )
                                    : const SizedBox(height: 40),
                              ),
                              chapterButton(next == null ? '读完了' : '下一章', next),
                            ],
                          ),
                          // 手机上不显示章数、页数这行小字，只在拖动进度条或能返回上一处时出现
                          if (!phone || slide != null || _back != null || _history.next != null) Row(
                            children: [
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  slide == null ? (phone ? '' : info) : '$title · ${paged ? _nav.pageLabel(shown, withTotal: true) : '$shown%'}',
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: slide == null ? dim : fg,
                                    fontWeight: slide == null ? null : FontWeight.w600,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                ),
                              ),
                              if (_back != null && slide == null)
                                phone
                                    // 手机没有悬停提示，直接写出返回到哪
                                    ? ConstrainedBox(
                                        constraints: BoxConstraints(maxWidth: (width * 0.4).clamp(80, 200).toDouble()),
                                        child: TextButton.icon(
                                          style: TextButton.styleFrom(foregroundColor: fg, visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 8)),
                                          onPressed: _returnBack,
                                          icon: const Icon(Icons.undo_rounded, size: 16),
                                          label: Text(_back!.cid == _cid ? '返回${_back!.label}' : '返回「${_back!.title}」', maxLines: 1, overflow: TextOverflow.ellipsis),
                                        ),
                                      )
                                    : _MacIconButton(
                                        icon: Icons.undo_rounded,
                                        tooltip: _back!.cid == _cid ? '返回${_back!.label}' : '返回「${_back!.title}」',
                                        color: fg,
                                        onPressed: _returnBack,
                                      ),
                              if (_history.next != null && slide == null)
                                _MacIconButton(icon: Icons.redo_rounded, tooltip: '前进到下一处', color: fg, onPressed: () => _moveHistory(forward: true)),
                              const SizedBox(width: 4),
                            ],
                          ),
                        ],
                      );
                    },
                  ),
                ),
                if (phone) _phoneActions(prefs: prefs, palette: palette, basePalette: basePalette ?? palette, accent: accent, novel: novel),
                ]),
              ),
            ),
        ],
      ),
    );
  }
}

extension _MacReaderSidebar on _ReaderPageState {
  /// 左侧悬浮侧栏：浮在正文上，点正文空白处或按 Esc 收起，不改窗口大小。
  Widget _macFloatingSidebar({
    required ReaderPalette palette,
    required Color accent,
    required ThemeData readerTheme,
    required NovelPage? novel,
    required BookCharacter? character,
  }) {
    if (!_sidebarOpen && _sidebarSlide.isDismissed) return const SizedBox.shrink();
    final size = MediaQuery.sizeOf(context);
    final width = math.min(_ReaderPageState._sidebarWidth - 40, size.width - 40);
    final fg = palette.fg;
    // 目录、封面和人物卡片在动画期间复用。只让淡入与滑动组件监听曲线，退场后卸载侧栏。
    return AnimatedBuilder(
      animation: _sidebarSlide,
      builder: (context, child) => _sidebarSlide.isDismissed ? const SizedBox.shrink() : child!,
      child: Stack(
        children: [
          // 点侧栏外面收起
          Positioned.fill(
            child: GestureDetector(
              key: const ValueKey('reader_sidebar_barrier'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _setSidebar(false),
            ),
          ),
          Positioned(
            key: const ValueKey('reader_floating_sidebar'),
            left: 10,
            top: 40, // 让开红绿灯
            bottom: 10,
            width: width,
            child: FadeTransition(
              opacity: _sidebarCurve,
              child: SlideTransition(
                position: Tween(begin: const Offset(-0.08, 0), end: Offset.zero).animate(_sidebarCurve),
                child: Theme(
                  data: readerTheme,
                  child: Material(
                    color: Color.alphaBlend(fg.withValues(alpha: 0.03), palette.bg),
                    elevation: 12,
                    shadowColor: Colors.black.withValues(alpha: palette.isDark ? 0.6 : 0.25),
                    clipBehavior: Clip.antiAlias,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: fg.withValues(alpha: 0.1))),
                    child: character == null
                        ? _cataloguePanel(
                            novel?.catalogue ?? const [],
                            _sidebarScroll,
                            _bookmarkPanel,
                            docked: true,
                            floatingHeader: _macBookCard(palette, novel),
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(children: [
                                IconButton(tooltip: hz(context, '返回目录'), icon: const Icon(Icons.arrow_back), onPressed: _clearSidebarCharacter),
                                const Spacer(),
                                IconButton(tooltip: hz(context, '收起侧栏'), icon: const Icon(Icons.close_rounded), onPressed: () => _setSidebar(false)),
                              ]),
                              Expanded(child: _characterPanel(character, palette, accent, docked: true)),
                            ],
                          ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 侧栏顶上的书本卡片：封面、书名、作者、连载状态。
  Widget _macBookCard(ReaderPalette palette, NovelPage? novel) {
    final fg = palette.fg;
    final detail = novel?.detail;
    final title = _bookTitle ?? detail?.title ?? '';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: DecoratedBox(
        decoration: BoxDecoration(color: fg.withValues(alpha: 0.05), borderRadius: BorderRadius.circular(12)),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 44,
                height: 62,
                child: CoverImage(detail?.imgUrl ?? Wenku8Parser.coverUrl(widget.aid), aid: widget.aid, thumbnail: true),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, height: 1.3, fontWeight: FontWeight.w700, color: fg)),
                    if (detail != null && detail.author.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Text(detail.author, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: fg.withValues(alpha: 0.6))),
                      ),
                    if (detail != null && detail.status.isNotEmpty)
                      Text(detail.status, maxLines: 1, style: TextStyle(fontSize: 12, color: fg.withValues(alpha: 0.5))),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

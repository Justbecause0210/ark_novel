import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/painting.dart';

import '../settings.dart';
import 'chapter_heading.dart';

export 'chapter_heading.dart' show headingHeight, headingStyle;

/// 超过该长度的长章按自然段分块测量，避免单个超大 [TextPainter] 阻塞主线程。
const _chunkThreshold = 16000;
const _chunkTarget = 6000;

typedef _ParagraphBounds = ({double bottom, double end});

/// 共享排版与章节标题高度 LRU 缓存：由 `PagedBody`、`ScrollBody` 与 `_bookmarkPage` 共同复用，
/// 避免切章、打开书签或跨组件重复整章排版；键不强引用整章正文字符串。
class PaginateCache {
  PaginateCache._();

  static const int maxEntries = 12;
  static const int maxHeadingEntries = 32;
  static const _maxParagraphsPerLayout = 1024;

  static final _pages = <Object, List<int>>{};
  // 只保留当前章和前后章三个版面的数值边界。弱键生成的标识不持有章节或正文。
  static final _chapterIds = Expando<Object>();
  static final _paragraphs = <Object, Map<int, _ParagraphBounds>>{};
  // 标题自然高度按标题和版面缓存，正文首行高度仅按字体样式缓存，两者共用容量上限。
  static final _headings = <Object, double>{};

  @visibleForTesting
  static int get debugMeasuredParagraphs => _paragraphs.values.fold(0, (count, bounds) => count + bounds.length);

  static TextStyle normalizeStyle(TextStyle style) => style.copyWith(color: const Color(0xFF000000));

  static int _textFingerprint(String text) {
    final len = text.length;
    if (len == 0) return 0;
    return Object.hash(text.hashCode, text.codeUnitAt(0), text.codeUnitAt(len >> 1), text.codeUnitAt(len - 1));
  }

  static ({Object body, Object page}) _pageKey({
    required String text,
    required TextStyle layoutStyle,
    required StrutStyle strut,
    required Size size,
    required String title,
    required double firstTop,
    required TitleOptions options,
    required double paragraphSpacing,
    required TextDirection textDirection,
    required TextAlign textAlign,
    required int indent,
  }) => (
    body: (size.width, layoutStyle, strut, paragraphSpacing, text.length, _textFingerprint(text), textDirection, textAlign, indent),
    page: (size.height, firstTop, title, options),
  );

  /// 缓存章节标题高度（LRU 上限 [maxHeadingEntries]）。
  static double headingHeightCached(String title, TextStyle body, double width, {TitleOptions options = defaultTitleOptions}) {
    if (!width.isFinite || width <= 0 || title.trim().isEmpty) return 0;
    final layoutStyle = normalizeStyle(body);
    final key = (title, layoutStyle, width, options);
    final hit = _headings.remove(key);
    if (hit != null) return _headings[key] = hit;
    final h = headingHeight(title, layoutStyle, width, options: options);
    if (_headings.length >= maxHeadingEntries) _headings.remove(_headings.keys.first);
    return _headings[key] = h;
  }

  /// 分页的所有章首都给固定行高的正文至少留一行，滚动模式仍按自然高度展示。
  static double pageHeadingHeight(String title, TextStyle body, Size size, TitleOptions options) {
    if (!size.isFinite || size.isEmpty) return 0;
    final natural = headingHeightCached(title, body, size.width, options: options);
    if (natural == 0) return 0;
    final style = normalizeStyle(body);
    var line = _headings.remove(style);
    if (line == null) {
      final probe = TextPainter(
        text: TextSpan(text: '国', style: style),
        textDirection: TextDirection.ltr,
        strutStyle: StrutStyle.fromTextStyle(style, forceStrutHeight: true),
      )..layout();
      line = probe.height.ceilToDouble() + 1;
      probe.dispose();
      if (_headings.length >= maxHeadingEntries) _headings.remove(_headings.keys.first);
    }
    _headings[style] = line;
    return math.min(natural, math.max(0, size.height - line));
  }

  /// 命中时直接返回缓存的分页结果，未命中返回 null（供书签分帧队列判断是否需排队）。
  static List<int>? peek({
    required String text,
    required TextStyle style,
    required Size size,
    required String title,
    double? firstTop,
    TitleOptions options = defaultTitleOptions,
    double paragraphSpacing = 0,
    StrutStyle? strut,
    TextDirection textDirection = TextDirection.ltr,
    TextAlign textAlign = TextAlign.start,
    int indent = 2,
  }) {
    if (!size.isFinite || size.isEmpty) return null;
    if (text.isEmpty) return const [0];
    final layoutStyle = normalizeStyle(style);
    final head = firstTop ?? pageHeadingHeight(title, layoutStyle, size, options);
    final key = _pageKey(
      text: text,
      layoutStyle: layoutStyle,
      strut: strut ?? StrutStyle.fromTextStyle(layoutStyle, forceStrutHeight: true),
      size: size,
      title: title,
      firstTop: head,
      options: options,
      paragraphSpacing: paragraphSpacing,
      textDirection: textDirection,
      textAlign: textAlign,
      indent: indent,
    );
    final hit = _pages.remove(key);
    if (hit != null) return _pages[key] = hit;
    return null;
  }

  /// 查询或计算并缓存整章分页结果（LRU 上限 [maxEntries] 章）。
  /// 分页阅读传入不可变的 [chapter] 对象作为弱键（不能是字符串等基础类型），以便高度变化时复用段落测量。
  static List<int> paginateCached({
    required String text,
    Object? chapter,
    required TextStyle style,
    required Size size,
    required String title,
    double? firstTop,
    TitleOptions options = defaultTitleOptions,
    double paragraphSpacing = 0,
    StrutStyle? strut,
    TextDirection textDirection = TextDirection.ltr,
    TextAlign textAlign = TextAlign.start,
    int indent = 2,
  }) {
    if (text.isEmpty || !size.isFinite || size.isEmpty) return const [0];
    final layoutStyle = normalizeStyle(style);
    final effectiveStrut = strut ?? StrutStyle.fromTextStyle(layoutStyle, forceStrutHeight: true);
    final head = firstTop ?? pageHeadingHeight(title, layoutStyle, size, options);
    final key = _pageKey(
      text: text,
      layoutStyle: layoutStyle,
      strut: effectiveStrut,
      size: size,
      title: title,
      firstTop: head,
      options: options,
      paragraphSpacing: paragraphSpacing,
      textDirection: textDirection,
      textAlign: textAlign,
      indent: indent,
    );
    final hit = _pages.remove(key);
    if (hit != null) return _pages[key] = hit;
    final List<int> starts;
    if (chapter != null && paragraphSpacing > 0) {
      final id = _chapterIds[chapter] ??= Object();
      final layout = (id, key.body);
      final bounds = _paragraphs.remove(layout) ?? <int, _ParagraphBounds>{};
      if (_paragraphs.length >= 3) _paragraphs.remove(_paragraphs.keys.first);
      _paragraphs[layout] = bounds;
      starts = _paginateParagraphs(text, layoutStyle, size, textAlign: textAlign, indent: indent, textDirection: textDirection,
          strut: effectiveStrut, firstTop: head, paragraphSpacing: paragraphSpacing, bounds: bounds);
    } else {
      starts = paginate(text, layoutStyle, size,
          textAlign: textAlign, indent: indent, textDirection: textDirection, strut: effectiveStrut, firstTop: head, paragraphSpacing: paragraphSpacing);
    }
    if (_pages.length >= maxEntries) _pages.remove(_pages.keys.first);
    return _pages[key] = List<int>.unmodifiable(starts);
  }

  static void clear() {
    _pages.clear();
    _paragraphs.clear();
    _headings.clear();
    _standInSpacing.clear();
  }
}

/// 两端对齐时 Flutter 会把行首的可断行空白（含全角空格）压成零宽，多行段落的首行缩进因此消失。
/// 这时把段首两个全角空格换成同样长度的不断行空格 U+2007 显示，并用字距补成全角宽：字符数不变，偏移照旧。
const readerIndentStandIn = '\u2007';

final _standInSpacing = <(String?, double, FontWeight?, double, double), double?>{};

/// 让一个 [readerIndentStandIn] 的宽度等于 [factor] 个全角空格所需的字号；量不出宽度时返回 null。
/// 用字号而不是字距补宽：字距会被拆到字形两侧，段首会向左越出版心。
double? _standInFontSize(TextStyle base, double factor) {
  final key = (base.fontFamily, base.fontSize ?? 14, base.fontWeight, base.letterSpacing ?? 0, factor);
  if (_standInSpacing.containsKey(key)) return _standInSpacing[key];
  return _standInSpacing[key] = () {
    // 单个空白字符量宽会被当成行尾空白，夹在两个字之间量才准
    double advance(String ch) {
      final p = TextPainter(text: TextSpan(text: '国$ch国', style: base.copyWith(letterSpacing: 0)), textDirection: TextDirection.ltr)..layout();
      final w = p.getBoxesForSelection(const TextSelection(baseOffset: 2, extentOffset: 3)).first.left -
          p.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 1)).first.right;
      p.dispose();
      return w;
    }
    if (_standInSpacing.length > 64) _standInSpacing.clear();
    final standIn = advance(readerIndentStandIn);
    if (standIn < 0.01) return null;
    return (base.fontSize ?? 14) * (advance('\u3000') + (base.letterSpacing ?? 0)) * factor / standIn;
  }();
}

/// 只调整原文段首的两个全角空格。切片可能从高亮或分页边界开始，须在原文中判断段首。
TextSpan readerIndentSpan(String text, int from, int to, TextStyle base, int indent, {TextStyle? style, bool justify = false}) {
  final slice = text.substring(from, to);
  final standInSize = justify && indent > 0 ? _standInFontSize(base, indent / 2) : null;
  final standIn = standInSize != null;
  if ((indent == 2 && !standIn) || slice.isEmpty) return TextSpan(text: slice, style: style);
  final children = <InlineSpan>[];
  var copied = 0;
  var pos = from;
  if (pos > 0 && text.codeUnitAt(pos - 1) == 0x3000) pos--;
  while (pos < to) {
    if ((pos == 0 || text.codeUnitAt(pos - 1) == 10) && text.startsWith('　　', pos)) {
      final start = math.max(from, pos) - from;
      final end = math.min(to, pos + 2) - from;
      if (start > copied) children.add(TextSpan(text: slice.substring(copied, start)));
      final factor = indent / 2;
      children.add(standIn
          ? TextSpan(text: readerIndentStandIn * (end - start), style: TextStyle(fontSize: standInSize, letterSpacing: 0))
          : TextSpan(text: slice.substring(start, end), style: TextStyle(
              fontSize: math.max(0.01, (base.fontSize ?? 14) * factor),
              letterSpacing: (base.letterSpacing ?? 0) * factor,
            )));
      copied = end;
    }
    final newline = slice.indexOf('\n', math.max(0, pos - from));
    if (newline < 0) break;
    pos = from + newline + 1;
  }
  if (children.isEmpty) return TextSpan(text: slice, style: style);
  if (copied < slice.length) children.add(TextSpan(text: slice.substring(copied)));
  return TextSpan(style: style, children: children);
}

/// 把一章文字按页面大小切页，返回每页第一个字符的偏移（第一页恒为 0）。
///
/// 只负责排版，不关心界面：翻页、进度保存、改字号后重新切页都只用这一个函数。
/// [strut] 要和实际显示正文时用的一样：变色、高亮的文字所在的行会比普通行高一点，不统一行高的话，
/// 切页时量出来每页装得下的行数，和显示出来的对不上，最后一行就被页脚盖住。
/// [firstTop] 是第一页顶上让给章节标题的高度（[headingHeight]）。
/// [paragraphSpacing] 为自然段之间额外留白（像素），大于 0 时按自然段逐段排版累加高度，字符偏移与原文完全一致。
List<int> paginate(
  String text,
  TextStyle style,
  Size size, {
  TextDirection textDirection = TextDirection.ltr,
  TextAlign textAlign = TextAlign.start,
  int indent = 2,
  StrutStyle? strut,
  double firstTop = 0,
  double paragraphSpacing = 0,
}) {
  if (text.isEmpty || !size.isFinite || size.isEmpty) return [0];
  if (paragraphSpacing > 0) {
    return _paginateParagraphs(text, style, size,
        textAlign: textAlign, indent: indent, textDirection: textDirection, strut: strut, firstTop: firstTop, paragraphSpacing: paragraphSpacing);
  }
  if (text.length <= _chunkThreshold) {
    return _paginateRange(text, style, size, textAlign: textAlign, indent: indent, textDirection: textDirection, strut: strut, firstTop: firstTop);
  }
  return _paginateChunked(text, style, size, textAlign: textAlign, indent: indent, textDirection: textDirection, strut: strut, firstTop: firstTop);
}

List<int> _paginateRange(String text, TextStyle style, Size size,
    {required TextAlign textAlign, required int indent, required TextDirection textDirection, StrutStyle? strut, required double firstTop}) {
  final painter = TextPainter(text: readerIndentSpan(text, 0, text.length, style, indent, style: style, justify: textAlign == TextAlign.justify), textAlign: textAlign,
      textDirection: textDirection, strutStyle: strut)..layout(maxWidth: size.width);
  final starts = <int>[0];
  var pageTop = -firstTop;
  for (final line in painter.computeLineMetrics()) {
    final bottom = line.baseline + line.descent;
    if (bottom - pageTop > size.height && line.baseline - line.ascent > pageTop) {
      final top = line.baseline - line.ascent;
      final offset = painter.getPositionForOffset(Offset(0, top + line.height / 2)).offset;
      // 超高标题挤到首行或末尾换行产生空行时，不能只移动页顶却不记录断点。
      if (offset <= starts.last || offset >= text.length) continue;
      pageTop = top;
      starts.add(offset);
    }
  }
  painter.dispose();
  return starts;
}

/// 超长章节按自然段（`\n`）分块测量：块间仅在非末尾的硬换行处断开，保持逐行高度累加与全局字符偏移与单 [TextPainter] 完全一致。
List<int> _paginateChunked(String text, TextStyle style, Size size,
    {required TextAlign textAlign, required int indent, required TextDirection textDirection, StrutStyle? strut, required double firstTop}) {
  final starts = <int>[0];
  var pageTop = -firstTop;
  var yOffset = 0.0;
  var chunkStart = 0;
  final len = text.length;

  while (chunkStart < len) {
    var chunkEnd = len;
    var hasNext = false;
    if (len - chunkStart > _chunkTarget) {
      final probe = chunkStart + _chunkTarget;
      // 优先在目标位置附近找非末尾的自然段换行；找不到再往后找，确保不把同一自然段从中劈开
      var nl = text.indexOf('\n', probe);
      if (nl < 0 || nl >= len - 1) {
        final back = text.lastIndexOf('\n', probe);
        if (back > chunkStart && back < len - 1) nl = back;
      }
      if (nl >= chunkStart && nl < len - 1) {
        chunkEnd = nl;
        hasNext = true;
      }
    }

    final chunk = text.substring(chunkStart, chunkEnd);
    final painter = TextPainter(text: readerIndentSpan(chunk, 0, chunk.length, style, indent, style: style, justify: textAlign == TextAlign.justify), textAlign: textAlign,
      textDirection: textDirection, strutStyle: strut)..layout(maxWidth: size.width);
    final lines = painter.computeLineMetrics();
    for (final line in lines) {
      final top = yOffset + line.baseline - line.ascent;
      final bottom = yOffset + line.baseline + line.descent;
      if (bottom - pageTop > size.height && top > pageTop) {
        final localOffset = painter.getPositionForOffset(Offset(0, (line.baseline - line.ascent) + line.height / 2)).offset;
        final offset = chunkStart + localOffset;
        if (offset <= starts.last || offset >= len) continue;
        pageTop = top;
        starts.add(offset);
      }
    }
    if (lines.isNotEmpty) {
      final last = lines.last;
      yOffset += last.baseline + last.descent;
    } else if (painter.height > 0) {
      yOffset += painter.height;
    }
    painter.dispose();

    if (!hasNext) break;
    chunkStart = chunkEnd + 1; // 跳过作为块分隔符的单个 '\n'
  }
  return starts;
}

/// 段间距大于 0 时按自然段逐段排版：每段后累加 [paragraphSpacing] 像素留白，与 `_ParagraphRichText` 逐像素对齐。
/// 启用固定行高（`strut.forceStrutHeight == true`）时对保守单行短段跳过 `TextPainter.layout`，直接按单行 strut 度量累加。
List<int> _paginateParagraphs(
  String text,
  TextStyle style,
  Size size, {
  required TextDirection textDirection,
  required TextAlign textAlign,
  required int indent,
  StrutStyle? strut,
  required double firstTop,
  required double paragraphSpacing,
  Map<int, _ParagraphBounds>? bounds,
}) {
  final starts = <int>[0];
  var pageTop = -firstTop;
  var yOffset = 0.0;
  var pStart = 0;
  final len = text.length;

  double? singleTop;
  double? singleBottom;
  final fontSize = style.fontSize ?? 14.0;
  final extraSpace = math.max(0.0, style.letterSpacing ?? 0.0) + math.max(0.0, style.wordSpacing ?? 0.0);
  // 保守单字符宽上界（覆盖 CJK 全角、宽标点、Ahem 等宽测试字体及西文宽字形）
  final maxCharAdvance = (fontSize + extraSpace) * 1.25;
  final canProbeFast = indent == 2 && strut != null &&
      strut.forceStrutHeight == true &&
      textDirection == TextDirection.ltr &&
      size.width > 0 &&
      (style.fontWeight == null || style.fontWeight!.value <= 500);
  if (canProbeFast) {
    final probe = TextPainter(
      text: TextSpan(text: ' ', style: style),
      textAlign: textAlign,
      textDirection: textDirection,
      strutStyle: strut,
    )..layout(maxWidth: size.width);
    final probeLines = probe.computeLineMetrics();
    if (probeLines.length == 1) {
      singleTop = probeLines.first.baseline - probeLines.first.ascent;
      singleBottom = probeLines.first.baseline + probeLines.first.descent;
    }
    probe.dispose();
  }

  while (pStart < len) {
    final nl = text.indexOf('\n', pStart);
    final pEnd = nl < 0 ? len : nl;

    // 只有所有行都放得下才跳过测量。跨页段仍用 TextPainter 逐行定位，保留真实字符偏移。
    final previous = bounds?[pStart];
    if (previous != null && previous.bottom - pageTop <= size.height) {
      yOffset = previous.end;
    } else if (singleTop != null && singleBottom != null && _canSkipSingleLineLayout(text, pStart, pEnd, maxCharAdvance, size.width)) {
      final top = yOffset + singleTop;
      final bottom = yOffset + singleBottom;
      if (bottom - pageTop > size.height && top > pageTop && pStart > starts.last) {
        pageTop = top;
        starts.add(pStart);
      }
      yOffset += singleBottom;
    } else {
      final para = text.substring(pStart, pEnd);
      final painter = TextPainter(
        text: para.isEmpty ? TextSpan(text: ' ', style: style) : readerIndentSpan(para, 0, para.length, style, indent, style: style, justify: textAlign == TextAlign.justify),
        textAlign: textAlign,
        textDirection: textDirection,
        strutStyle: strut,
      )..layout(maxWidth: size.width);
      final lines = painter.computeLineMetrics();
      var maxBottom = double.negativeInfinity;
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        final top = yOffset + line.baseline - line.ascent;
        final bottom = yOffset + line.baseline + line.descent;
        if (bottom > maxBottom) maxBottom = bottom;
        if (bottom - pageTop > size.height && top > pageTop) {
          final localOffset = para.isEmpty ? 0 : painter.getPositionForOffset(Offset(0, (line.baseline - line.ascent) + line.height / 2)).offset;
          final offset = pStart + localOffset;
          if (offset <= starts.last || offset >= len) continue;
          pageTop = top;
          starts.add(offset);
        }
      }
      if (lines.isNotEmpty) {
        final last = lines.last;
        yOffset += last.baseline + last.descent;
      } else if (painter.height > 0) {
        yOffset += painter.height;
      }
      painter.dispose();
      // 断页比较与段尾累加的浮点运算顺序不同，分别保留原值。超出上限的段落照常排版。
      if (bounds != null && previous == null && bounds.length < PaginateCache._maxParagraphsPerLayout) {
        bounds[pStart] = (bottom: maxBottom, end: yOffset);
      }
    }

    if (nl < 0) break;
    yOffset += paragraphSpacing;
    pStart = nl + 1;
  }
  return starts;
}

bool _canSkipSingleLineLayout(String text, int start, int end, double maxCharAdvance, double maxWidth) {
  final len = end - start;
  if (len == 0) return true;
  if (len * maxCharAdvance >= maxWidth - 1.0) return false;
  for (var i = start; i < end; i++) {
    final cu = text.codeUnitAt(i);
    if (cu < 0x20) return false; // 控制字符（\t \r 等）
    if (cu >= 0x0300 && cu <= 0x036F) return false; // 组合变音符号
    if (cu >= 0x0590 && cu <= 0x08FF) return false; // RTL 脚本
    if (cu >= 0x200B && cu <= 0x200F) return false; // 零宽/方向控制
    if (cu >= 0x2028 && cu <= 0x202F) return false; // 行分隔/BiDi 控制
    if (cu >= 0x2060 && cu <= 0x206F) return false; // 格式控制
    if (cu >= 0xD800 && cu <= 0xDFFF) return false; // 代理对 / Emoji
    if (cu >= 0xFB00 && cu <= 0xFEFF) return false; // 表现形式/变体选择符/BOM
  }
  return true;
}

/// 字符偏移所在的页码（二分查找）。
int pageOfOffset(List<int> starts, int offset) {
  if (starts.isEmpty) return 0;
  var lo = 0;
  var hi = starts.length - 1;
  while (lo < hi) {
    final mid = (lo + hi + 1) >> 1;
    if (starts[mid] <= offset) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  return lo;
}

final _speakable = RegExp(r'[\p{L}\p{N}]', unicode: true);

bool _isBlankCu(int cu) => cu == 0x0A || cu == 0x20 || cu == 0x3000;

bool _isSentenceStopCu(int cu) => switch (cu) {
  0x0A || 0x3002 || 0xFF01 || 0xFF1F || 0x21 || 0x3F || 0x2026 => true,
  _ => false,
};

bool _isTrailingStopCu(int cu) => switch (cu) {
  0x3002 || 0xFF01 || 0xFF1F || 0x21 || 0x3F || 0x2026 || 0x201D || 0x300D || 0x300F || 0xFF09 || 0x22 || 0x27 => true,
  _ => false,
};

bool _hasSpeakable(String text, int start, int end) {
  var needsUnicodeCheck = false;
  for (var i = start; i < end; i++) {
    final cu = text.codeUnitAt(i);
    if ((cu >= 0x4E00 && cu <= 0x9FFF) ||
        (cu >= 0x30 && cu <= 0x39) ||
        (cu >= 0x41 && cu <= 0x5A) ||
        (cu >= 0x61 && cu <= 0x7A) ||
        (cu >= 0x3041 && cu <= 0x3096) ||
        (cu >= 0x30A1 && cu <= 0x30FA) ||
        (cu >= 0x3400 && cu <= 0x4DBF) ||
        (cu >= 0xAC00 && cu <= 0xD7AF) ||
        (cu >= 0xFF10 && cu <= 0xFF19) ||
        (cu >= 0xFF21 && cu <= 0xFF3A) ||
        (cu >= 0xFF41 && cu <= 0xFF5A)) {
      return true;
    }
    if (cu > 0x7F &&
        !(cu >= 0x2000 && cu <= 0x206F) &&
        !(cu >= 0x3000 && cu <= 0x303F) &&
        !(cu >= 0xFF00 && cu <= 0xFF0F) &&
        !(cu >= 0xFF1A && cu <= 0xFF20) &&
        !(cu >= 0xFF3B && cu <= 0xFF40) &&
        !(cu >= 0xFF5B && cu <= 0xFF65)) {
      needsUnicodeCheck = true;
    }
  }
  return needsUnicodeCheck && _speakable.hasMatch(text.substring(start, end));
}

/// 把正文切成句子：按 。！？… 和换行切，太短的并入下一句，纯符号分隔线跳过；返回每句的 [start, end)。
List<(int, int)> splitSentences(String text) {
  final out = <(int, int)>[];
  final len = text.length;
  int? start;
  for (var i = 0; i < len; i++) {
    final cu = text.codeUnitAt(i);
    if (start == null) {
      if (!_isBlankCu(cu)) start = i;
      continue;
    }
    if (!_isSentenceStopCu(cu)) continue;
    var end = i + 1;
    if (cu != 0x0A) {
      while (end < len && _isTrailingStopCu(text.codeUnitAt(end))) {
        end++;
      }
    }
    if (!_hasSpeakable(text, start, end)) {
      i = end - 1;
      start = null;
      continue;
    }
    if (cu != 0x0A && end - start < 8 && end < len && text.codeUnitAt(end) != 0x0A) {
      i = end - 1;
      continue; // 太短，并入下一句
    }
    out.add((start, end));
    i = end - 1;
    start = null;
  }
  if (start != null && _hasSpeakable(text, start, len)) out.add((start, len));
  return out;
}

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ark_novel/models/cat_chapter.dart';
import 'package:ark_novel/models/cat_volume.dart';
import 'package:ark_novel/next/hant.dart';
import 'package:ark_novel/next/highlights.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/reader/page_physics.dart';
import 'package:ark_novel/next/reader/paginator.dart';
import 'package:ark_novel/next/reader/reader_bg.dart';
import 'package:ark_novel/next/reader/reader_body.dart';
import 'package:ark_novel/next/reader/reader_gallery.dart';
import 'package:ark_novel/next/reader/reader_image_viewer.dart';
import 'package:ark_novel/next/reader/reader_page.dart' show chapterProvider;
import 'package:ark_novel/next/settings.dart';
import 'package:ark_novel/next/text.dart' show hantSpan;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show MethodChannel, SystemChannels;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as p;

const _style = TextStyle(fontFamily: 'Ahem', fontSize: 20, height: 1, color: Colors.black);

Widget _paged(Chapter chapter, ReaderNav nav, {
  bool curl = false,
  bool dual = false,
  int start = 0,
  double gap = 0,
  String title = '',
  String? cover,
  ChapterPeek? previous,
  ValueNotifier<(int, int)?>? highlight,
  InlineSpan Function(int, int, (int, int)?)? span,
  bool selectable = false,
}) => MaterialApp(home: PagedBody(
  chapter: chapter, nav: nav, style: _style, margin: 22, title: title, curl: curl, dual: dual, animate: false, paragraphSpacing: gap,
  prevChapter: previous, lead: 1, volumeCover: cover, startOffset: start, color: Colors.black, background: Colors.white, showFooter: false,
  spanOf: (a, b) => TextSpan(text: chapter.text.substring(a, b), style: _style), spanOfHighlight: span, highlight: highlight,
  onOffset: (_) {}, onEnd: () {}, onPrev: null, onNext: null, onTapZone: () {}, onMark: (_) {}, hasSelection: () => false,
  wrap: (w) => selectable ? SelectionArea(child: w) : w,
));

final class _SelectedFile extends PlatformFile {
  _SelectedFile(this.uri);

  @override
  final Uri uri;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Picker extends FilePickerPlatform {
  _Picker(this.pick);

  final Future<PlatformFile?> Function() pick;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle, String? initialDirectory, FileType type = FileType.any, List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading, int compressionQuality = 0, AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(), WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(), WebOptions webOptions = const WebOptions(),
  }) => pick();
}

class _OfflineImages extends Fake implements ImageStore {
  @override
  final srVersion = ValueNotifier<int>(0);

  @override
  Uint8List? peek(String rawUrl) => null;

  @override
  Future<Uint8List> load(String rawUrl) => Future.error(StateError('offline'));

  @override
  void cancel(String rawUrl) {}
}

Widget _scroll(Chapter chapter, ReaderNav nav, {
  int start = 0,
  List<int>? reports,
  SpanOf? span,
  bool selectable = false,
  bool Function()? hasSelection,
  VoidCallback? onEnd,
  ValueNotifier<(int, int)?>? highlight,
  String title = '',
}) => ProviderScope(
  overrides: [imageStoreProvider.overrideWithValue(_OfflineImages())],
  child: MaterialApp(home: Scaffold(body: ScrollBody(
    chapter: chapter, nav: nav, style: _style, margin: 22, marginV: 8, paragraphSpacing: 4, title: title, highlight: highlight,
    spanOf: span ?? (a, b) => TextSpan(text: chapter.text.substring(a, b), style: _style),
    startOffset: start, onOffset: reports?.add ?? (_) {}, onEnd: onEnd ?? () {}, onNext: () {}, onTapZone: () {},
    onMark: (_) {}, hasSelection: hasSelection ?? () => false, wrap: (w) => selectable ? SelectionArea(child: w) : w,
  ))),
);

ScrollPosition _position(WidgetTester t) => t.state<ScrollableState>(find.byType(Scrollable).first).position;

void _resize(WidgetTester t, Size size) {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  addTearDown(t.view.reset);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('动画中断按最近页停稳，重新起拖按真实小数起点判断距离与方向', () {
    int snap(double page, [double? from, double velocity = 0]) =>
        SwipePagePhysics.targetPage(current: page, from: from, velocity: velocity, viewport: 400);
    expect(snap(1.7), 2);
    expect(snap(1.3), 1);
    expect(snap(1.68, 1.7), 2);
    expect(snap(1.32, 1.3), 1);
    expect(snap(1.6, 1.7), 1);
    expect(snap(1.4, 1.3), 2);
    expect(snap(1.72, 1.7, 600), 2);
    expect(snap(1.28, 1.3, -600), 1);
    expect(snap(1.4, 1.3, -600), 1);
    for (final velocity in [0.0, 600.0]) {
      expect(snap(2.70, 1.95, velocity), 3);
      expect(snap(1.30, 2.05, -velocity), 1);
    }
  });

  test('窄窗口的标题边框占满版心时不再预留空白', () {
    for (final id in [2, 8]) {
      expect(headingHeight('第一章 标题', _style, 20, options: (style: id, align: 0, top: 0, bottom: 1.2)), 0);
    }
  });

  for (final (mode, count, gap) in [('普通', 30, 0.0), ('长章分块', 4100, 0.0), ('段间距', 30, 8.0)]) {
    test('$mode 排版遇到超高默认标题时首页恰好留下一行正文', () {
      const box = Size(200, 120);
      final text = '第一行\n' * count;
      final title = '长标题' * 60;
      final pages = PaginateCache.paginateCached(text: text, style: _style, size: box, title: title, paragraphSpacing: gap);
      expect(pages[1], 4);
      final head = PaginateCache.pageHeadingHeight(title, _style, box, defaultTitleOptions);
      expect(head, inInclusiveRange(80, 100));
      final direct = paginate(text, _style, box, strut: readerStrut(_style), firstTop: 1000, paragraphSpacing: gap);
      expect(direct[1], 4);
    });
  }

  for (final count in [2, 4100]) {
    test('末尾换行不产生空页（$count 行）', () {
      final text = '第一行\n' * count;
      final pages = paginate(text, _style, const Size(200, 40), strut: readerStrut(_style));
      expect(pages.length, count ~/ 2);
      expect(pages.last, text.length - 8);
    });
  }

  test('无效版心不测量标题、不污染分页缓存', () {
    for (final box in [Size.zero, const Size(-1, 100), const Size(200, -1), const Size(200, double.infinity), const Size(double.nan, 200)]) {
      expect(PaginateCache.pageHeadingHeight('章名', _style, box, defaultTitleOptions), 0);
      expect(PaginateCache.paginateCached(text: '正文', style: _style, size: box, title: '章名'), [0]);
      expect(PaginateCache.peek(text: '正文', style: _style, size: box, title: '章名'), isNull);
    }
  });

  test('朗读跳过日文中点分隔线并保留假名', () {
    const text = '・・・\nあ。\n・\nカ。';
    expect(splitSentences(text).map((p) => text.substring(p.$1, p.$2)), ['あ。', 'カ。']);
  });

  test('跨层和同级样式共享最长词组，WidgetSpan 隔开词组，重复使用的节点按位置切回', () {
    final h = Hant.parse('发\t發\n头\t頭\n后\t後\n', '头发\t頭髮\n皇后\t皇后\n皇后头发\t皇后秀髮\n');
    final recognizer = TapGestureRecognizer();
    addTearDown(recognizer.dispose);
    const style = TextStyle(color: Colors.blue);
    final word = TextSpan(text: '发', style: style, recognizer: recognizer, semanticsLabel: '头发', semanticsIdentifier: 'hair');
    const widget = WidgetSpan(child: SizedBox());
    final source = TextSpan(text: '🌙皇', children: [
      const TextSpan(text: '后', children: [TextSpan(text: '头')]),
      word, const TextSpan(text: '头'), widget, word,
    ]);
    final result = hantSpan(source, h) as TextSpan;
    expect(result.toPlainText(includeSemanticsLabels: false), '🌙皇后秀髮頭\uFFFC發');
    final hair = result.children![1] as TextSpan;
    expect(hair.text, '髮');
    expect(hair.recognizer, same(recognizer));
    expect(hair.style, same(style));
    expect(hair.semanticsLabel, '頭髮');
    expect(hair.semanticsIdentifier, 'hair');
    expect(result.children![3], same(widget));
  });

  test('背景和查看器在相邻物理尺寸共用解码键与向上取整的目标', () async {
    final bytes = Uint8List(1);
    for (final file in [false, true]) {
      ReaderBudgetImage provider(Size size) => file ? ReaderBudgetImage.file('bg', size) : ReaderBudgetImage.bytes(bytes, size);
      final a = provider(const Size(801, 603)), b = provider(const Size(802, 604));
      expect(await a.obtainKey(ImageConfiguration.empty), await b.obtainKey(ImageConfiguration.empty));
      expect(a.viewport, b.viewport);
      expect(a.viewport.width, greaterThanOrEqualTo(802));
      expect(a.viewport.height, greaterThanOrEqualTo(604));
      expect(await a.obtainKey(ImageConfiguration.empty), isNot(await provider(const Size(1200, 900)).obtainKey(ImageConfiguration.empty)));
    }
  });

  testWidgets('分页阅读收到字体更新后丢弃同名版面，退出后解除监听', (t) async {
    PaginateCache.clear();
    addTearDown(PaginateCache.clear);
    _resize(t, const Size(320, 400));
    final chapter = Chapter(text: '这是一个会折成多行的段落，测试同名字体重新载入。\n' * 10, images: const [], marks: const []);
    final nav = ReaderNav();
    Future<ByteData?> fontsChanged() => t.binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/system', SystemChannels.system.codec.encodeMessage(const {'type': 'fontsChange'}), (_) {});
    await t.pumpWidget(_paged(chapter, nav, gap: 8));
    await t.pumpAndSettle();
    expect(PaginateCache.debugMeasuredParagraphs, 10);
    await fontsChanged();
    expect(PaginateCache.debugMeasuredParagraphs, 0);
    await t.pumpWidget(_paged(chapter, nav, gap: 8));
    await t.pumpAndSettle();
    expect(PaginateCache.debugMeasuredParagraphs, 10);
    await t.pumpWidget(const SizedBox());
    await fontsChanged();
    expect(PaginateCache.debugMeasuredParagraphs, 10);
  });

  for (final curl in [false, true]) {
    testWidgets('双页前章异步到达与移除按同一正文位置重新映射，复用分页（curl=$curl）', (t) async {
      _resize(t, const Size(994, 152));
      final chapter = Chapter(text: '正文\n' * 32, images: const [], marks: const []);
      final nav = ReaderNav();
      final prev = ChapterPeek(chapter: const Chapter(text: '前章', images: [], marks: []), title: '', spanOf: (_, _) => const TextSpan(text: '前章'));
      Future<void> show(ChapterPeek? previous) async {
        await t.pumpWidget(_paged(chapter, nav, dual: true, curl: curl, previous: previous, start: 12));
        await t.pumpAndSettle();
      }
      await show(null);
      expect(nav.page.value, (0, 4, columns: 2, leadingSlots: 0, totalPages: 8));
      PaginateCache.clear();
      await show(prev);
      expect(nav.page.value, (1, 5, columns: 2, leadingSlots: 1, totalPages: 8));
      expect(nav.previewOffset!(1), 12);
      expect(PaginateCache.peek(text: chapter.text, style: _style, size: const Size(453, 80), title: '', textAlign: TextAlign.justify), isNull);
      await show(null);
      expect(nav.page.value, (0, 4, columns: 2, leadingSlots: 0, totalPages: 8));
    });
  }

  testWidgets('双页补齐封面和插图后，读位仍在当前屏，页数按新内容发布', (t) async {
    _resize(t, const Size(994, 152));
    final nav = ReaderNav();
    final text = '正文\n' * 32;
    Future<void> show(String? cover, List<String> pictures) async {
      final chapter = Chapter(text: text, images: pictures, marks: const []);
      await t.pumpWidget(ProviderScope(overrides: [imageStoreProvider.overrideWithValue(_OfflineImages())],
        child: _paged(chapter, nav, dual: true, start: 36, cover: cover)));
      await t.pumpAndSettle();
    }
    await show(null, const []);
    expect(nav.page.value, (1, 4, columns: 2, leadingSlots: 0, totalPages: 8));
    await show('https://example.test/cover', const []);
    expect(nav.page.value, (2, 5, columns: 2, leadingSlots: 1, totalPages: 8));
    await show('https://example.test/cover', const ['https://example.test/p1', 'https://example.test/p2']);
    expect(nav.page.value, (2, 6, columns: 2, leadingSlots: 1, totalPages: 10));
    expect(nav.previewOffset!(2), 36);
  });

  testWidgets('滑动切仿真后再翻页，切回滑动时保留仿真的落点', (t) async {
    _resize(t, const Size(497, 152));
    final chapter = Chapter(text: '正文\n' * 40, images: const [], marks: const []);
    final nav = ReaderNav();
    await t.pumpWidget(_paged(chapter, nav));
    nav.toPage!(2);
    await t.pumpAndSettle();
    await t.pumpWidget(_paged(chapter, nav, curl: true));
    nav.toPage!(5);
    await t.pumpAndSettle();
    expect(nav.page.value.$1, 5);
    await t.pumpWidget(_paged(chapter, nav));
    await t.pumpAndSettle();
    expect(t.widget<PageView>(find.byType(PageView)).controller!.page, 5);
    nav.next!();
    await t.pumpAndSettle();
    expect(nav.page.value.$1, 6);
  });

  testWidgets('版心暂时不可用时不覆盖分页尺寸，窗口恢复后回到原页', (t) async {
    const size = Size(497, 152);
    _resize(t, size);
    final chapter = Chapter(text: '正文\n' * 100, images: const [], marks: const []);
    final nav = ReaderNav();
    await t.pumpWidget(_paged(chapter, nav, title: '标题'));
    nav.toPage!(5);
    await t.pumpAndSettle();
    final before = nav.page.value;
    for (final invalid in [const Size(497, 70), const Size(32, 230)]) {
      t.view.physicalSize = invalid;
      await t.pumpAndSettle();
      expect(PagedBody.lastLayout, (const Size(453, 80), 1));
      expect(nav.page.value, before);
      t.view.physicalSize = size;
      await t.pumpAndSettle();
      expect(t.widget<PageView>(find.byType(PageView)).controller!.page, 5);
    }
  });

  testWidgets('嵌套划线跨页后外层仍可见可点击，右端点不命中', (t) async {
    final text = '山' * 120;
    final chapter = Chapter(text: text, images: const [], marks: const []);
    final highlights = placeHighlights(text, [
      for (final (a, b) in [(2, 102), (12, 22)])
        HighlightEntry(id: 'h$a', aid: 'a', cid: 'c', chapter: '章', start: a, end: b, quote: text.substring(a, b), at: 1),
    ]);
    final key = GlobalKey();
    for (final start in [52, 102]) {
      final span = buildSpan(chapter, start, start + 8, _style, {}, null, null, highlights);
      await t.pumpWidget(Directionality(textDirection: TextDirection.ltr, child: RichText(key: key, text: span)));
      final paragraph = t.renderObject<RenderParagraph>(find.byKey(key));
      final box = paragraph.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 1)).single;
      final hit = highlightAt(highlights, key, start, paragraph.localToGlobal(box.toRect().center));
      final style = span.getSpanForPosition(const TextPosition(offset: 0))!.style;
      expect(style?.decoration == TextDecoration.underline, start < 102);
      expect(hit?.id, start < 102 ? 'h2' : null);
    }
  });

  testWidgets('跨页末行的对齐测量复用到高亮重建，仍更新实际字色', (t) async {
    _resize(t, const Size(497, 152));
    final chapter = Chapter(text: '山' * 800, images: const [], marks: const []);
    final nav = ReaderNav();
    final highlight = ValueNotifier<(int, int)?>(null);
    addTearDown(highlight.dispose);
    var references = 0;
    InlineSpan span(int a, int b, (int, int)? hl) {
      if (a == 0 && b > 88) references++;
      return buildSpan(chapter, a, b, _style, {}, hl, Colors.amber);
    }
    await t.pumpWidget(_paged(chapter, nav, span: span, highlight: highlight));
    await t.pumpAndSettle();
    expect(references, greaterThan(0));
    references = 0;
    highlight.value = (85, 88);
    await t.pumpAndSettle();
    final body = t.renderObject<RenderParagraph>(find.text('山' * 88, findRichText: true).first);
    expect(body.text.getSpanForPosition(const TextPosition(offset: 86))!.style?.backgroundColor, isNotNull);
    expect(references, 0);
    await t.pumpWidget(_paged(chapter, nav, span: span, highlight: highlight));
    await t.pumpAndSettle();
    expect(references, 0);
    t.view.physicalSize = const Size(501, 152);
    await t.pumpAndSettle();
    expect(references, greaterThan(0));
  });

  testWidgets('Windows 和 Android 选字上报章内 UTF-16 选区', (t) async {
    const chapter = Chapter(text: '繁星🌙', images: [], marks: []);
    final nav = ReaderNav();
    await t.pumpWidget(_paged(chapter, nav, selectable: true));
    await t.pumpAndSettle();
    t.state<SelectionAreaState>(find.byType(SelectionArea)).selectableRegion.selectAll(SelectionChangedCause.keyboard);
    await t.pump();
    expect(nav.selectionRange, (0, 4));
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.android}));

  testWidgets('翻页中窗口缩到无效尺寸，进度与恢复后的实际页面一致', (t) async {
    const size = Size(450, 230);
    _resize(t, size);
    final nav = ReaderNav();
    await t.pumpWidget(_paged(Chapter(text: '段落\n' * 100, images: const [], marks: const []), nav));
    final drag = await t.startGesture(const Offset(410, 100));
    await drag.moveBy(const Offset(-40, 0));
    await drag.moveBy(const Offset(-300, 0));
    await t.pump();
    expect(nav.page.value.$1, 1);
    t.view.physicalSize = const Size(30, 230);
    await t.pump();
    await drag.cancel();
    t.view.physicalSize = size;
    await t.pumpAndSettle();
    expect(t.widget<PageView>(find.byType(PageView)).controller!.page, 0);
    expect(nav.page.value.$1, 0);
  });

  testWidgets('换句通知早于新正文时，按新分页重新定位当前句', (t) async {
    _resize(t, const Size(450, 230));
    final nav = ReaderNav();
    final highlight = ValueNotifier<(int, int)?>((0, 2));
    addTearDown(highlight.dispose);
    const old = Chapter(text: '目标句。', images: [], marks: []);
    await t.pumpWidget(_paged(old, nav, highlight: highlight));
    final prefix = '新增的一行。\n' * 80;
    highlight.value = (prefix.length, prefix.length + 4);
    await t.pumpWidget(_paged(Chapter(text: '$prefix目标句。', images: const [], marks: const []), nav, highlight: highlight));
    await t.pumpAndSettle();
    expect(nav.page.value.$2, greaterThan(8));
    expect(nav.page.value.$1, nav.page.value.$2 - 1);
  });

  for (final image in [true, false]) {
    testWidgets('惰性正文连续增高后准确落到${image ? '首张插图' : '章末'}且只提交一次', (t) async {
      _resize(t, const Size(360, 300));
      final long = '${'长' * 1750}\n';
      final text = '${'短\n' * 100}${long * 7}${'尾\n' * 100}';
      final chapter = Chapter(text: text, images: image ? const ['https://example.test/1', 'https://example.test/2'] : const [], marks: const []);
      final nav = ReaderNav();
      final reports = <int>[];
      var ends = 0;
      await t.pumpWidget(_scroll(chapter, nav, start: image ? text.length + 1 : 0, reports: reports, onEnd: () => ends++));
      if (!image) nav.toFraction!(1);
      await t.pumpAndSettle();
      if (image) {
        final images = t.renderObject<RenderSliverMultiBoxAdaptor>(find.byType(SliverList).last);
        expect(images.indexOf(images.firstChild!), 0);
        expect(_position(t).pixels, closeTo(images.constraints.precedingScrollExtent, 1));
        expect(reports, [text.length + 1]);
        expect(ends, 0);
      } else {
        expect(_position(t).extentAfter, lessThan(1));
        expect(ends, 1);
        expect(reports, hasLength(1));
      }
    });
  }

  testWidgets('单张短插图无法顶齐时保存实际图号，不退回到末段文字', (t) async {
    _resize(t, const Size(400, 760));
    final chapter = Chapter(text: '正文\n' * 120, images: const ['https://example.test/1'], marks: const []);
    final reports = <int>[];
    final target = chapter.text.length + 1;
    await t.pumpWidget(_scroll(chapter, ReaderNav(), start: target, reports: reports));
    await t.pumpAndSettle();
    expect(_position(t).extentAfter, lessThan(1));
    expect(reports, [target]);
  });

  testWidgets('窗口拉宽章名缩短时保留正文首字符锚点', (t) async {
    _resize(t, const Size(210, 300));
    final nav = ReaderNav();
    final reports = <int>[];
    final chapter = Chapter(text: '第一行\n${'其他行\n' * 150}', images: const [], marks: const []);
    await t.pumpWidget(_scroll(chapter, nav, title: '非常长的章名' * 9, reports: reports));
    await t.pumpAndSettle();
    nav.scrollBy!(290);
    await t.pumpAndSettle();
    expect(reports, [0]);
    t.view.physicalSize = const Size(1000, 300);
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('第一行', findRichText: true)).dy, closeTo(8, 1));
    expect(reports, [0]);
  });

  testWidgets('新朗读句已可见时立即停下旧的跟读滚动', (t) async {
    _resize(t, const Size(360, 300));
    final chapter = Chapter(text: '行\n' * 120, images: const [], marks: const []);
    final highlight = ValueNotifier<(int, int)?>(null);
    addTearDown(highlight.dispose);
    await t.pumpWidget(_scroll(chapter, ReaderNav(), highlight: highlight));
    await t.pumpAndSettle();
    highlight.value = (36, 37);
    await t.pump();
    await t.pump(const Duration(milliseconds: 30));
    final here = _position(t).pixels;
    final visible = (here / 24).ceil() * 2;
    highlight.value = (visible, visible + 1);
    await t.pumpAndSettle();
    expect(_position(t).pixels, closeTo(here, 1));
  });

  testWidgets('正文最后一字后有大量插图时只提交正文落点，不能提前标记读完', (t) async {
    _resize(t, const Size(360, 300));
    final text = '${'第几段正文测试。\n' * 300}终';
    final chapter = Chapter(text: text, images: List.generate(64, (i) => 'https://example.test/$i'), marks: const []);
    final reports = <int>[];
    var endings = 0;
    await t.pumpWidget(_scroll(chapter, ReaderNav(), start: text.length - 1, reports: reports, onEnd: () => endings++));
    await t.pumpAndSettle();
    expect(endings, 0);
    expect(reports, [text.length - 1]);
    expect(t.getTopLeft(find.text('终', findRichText: true)).dy, closeTo(8, 1));
  });

  testWidgets('段落长短悬殊时逐帧收窄范围，恢复到正确段落且只保存一次', (t) async {
    _resize(t, const Size(360, 300));
    final text = '${'甲\n' * 160}${'长' * 3000}\n落点\n${'乙\n' * 240}';
    final target = text.indexOf('落点');
    final reports = <int>[];
    final chapter = Chapter(text: text, images: const [], marks: const []);
    await t.pumpWidget(_scroll(chapter, ReaderNav(), start: target, reports: reports));
    await t.pumpAndSettle();
    expect(reports, [target]);
    expect(t.getTopLeft(find.text('落点', findRichText: true)).dy, closeTo(8, 1));
  });

  for (final action in ['章首', '章末', '插图', '微调', '朗读', '手势']) {
    testWidgets('等待下一帧修正时改用$action，过期回调不再拉回旧位置', (t) async {
      _resize(t, const Size(360, 300));
      final chapter = Chapter(text: '正文段落\n' * 300, images: List.generate(30, (i) => 'https://example.test/$i'), marks: const []);
      final nav = ReaderNav();
      final highlight = ValueNotifier<(int, int)?>(null);
      addTearDown(highlight.dispose);
      final reports = <int>[];
      await t.pumpWidget(_scroll(chapter, nav, reports: reports, highlight: highlight));
      await t.pumpAndSettle();
      nav.toFraction!(.35);
      final pos = _position(t);
      final intermediate = pos.pixels;
      expect(intermediate, greaterThan(200));
      switch (action) {
        case '章首':
          nav.toFraction!(0);
        case '章末':
          nav.toFraction!(1);
        case '插图':
          nav.toFraction!(.85);
        case '微调':
          nav.scrollBy!(-100);
        case '朗读':
          highlight.value = (0, 2);
        case '手势':
          await t.timedDrag(find.byType(CustomScrollView), const Offset(0, 180), const Duration(milliseconds: 800));
      }
      await t.pumpAndSettle();
      switch (action) {
        case '章首':
          expect(pos.pixels, 0);
          expect(reports, [0]);
        case '章末':
          expect(pos.pixels, closeTo(pos.maxScrollExtent, 1));
        case '插图':
          expect(pos.pixels / pos.maxScrollExtent, closeTo(.85, .005));
        case '微调':
          expect(pos.pixels, closeTo(intermediate - 100, 1));
        case '朗读':
          expect(pos.pixels, 0);
          expect(reports, [0]);
        case '手势':
          expect(pos.pixels, lessThan(intermediate - 60));
      }
    });
  }

  for (final select in [false, true]) {
    testWidgets('${select ? '长按选字' : '轻点正文'}后跳到远处，屏外保活段不影响顶部读位', (t) async {
      _resize(t, const Size(360, 300));
      final text = List.generate(240, (i) => '第$i段 hello').join('\n');
      final chapter = Chapter(text: text, images: const [], marks: const []);
      final nav = ReaderNav();
      final reports = <int>[];
      await t.pumpWidget(_scroll(chapter, nav, reports: reports, selectable: true, hasSelection: () => nav.selectionRange != null));
      await t.pumpAndSettle();
      final old = find.text('第4段 hello', findRichText: true);
      final paragraph = t.renderObject<RenderParagraph>(old);
      if (select) {
        await t.longPress(old);
      } else {
        await t.tap(old);
      }
      await t.pumpAndSettle();
      final selection = nav.selectionRange;
      expect(selection, select ? isNotNull : isNull);
      final preview = nav.previewOffset!(.75)!;
      final start = text.lastIndexOf('\n', preview - 1) + 1;
      final line = text.substring(start, text.indexOf('\n', start));
      nav.toFraction!(.75);
      await t.pumpAndSettle();
      expect(paragraph.attached, isTrue);
      expect(paragraph.localToGlobal(Offset.zero).dy.isFinite, isFalse);
      expect(t.getTopLeft(find.text(line, findRichText: true)).dy, closeTo(t.getTopLeft(find.byType(CustomScrollView)).dy, 0.01));
      expect(reports, [start]);
      expect(nav.selectionRange, selection);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets('段落坐标全部无效时，沿用最后一个已挂载段落的末尾', (t) async {
    _resize(t, const Size(360, 300));
    final chapter = Chapter(text: List.filled(60, '正文。').join('\n'), images: const [], marks: const []);
    final nav = ReaderNav();
    final reports = <int>[];
    await t.pumpWidget(Transform(transform: Matrix4.zero(), child: _scroll(chapter, nav, reports: reports)));
    await t.pumpAndSettle();
    nav.toFraction!(1);
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('正文。', findRichText: true).first).dy.isFinite, isFalse);
    expect(reports, [chapter.text.length]);
  });

  testWidgets('长章拖回章首只构建开头的正文，首帧落点与继续滚动的进度一致', (t) async {
    _resize(t, const Size(360, 300));
    final text = List.generate(360, (i) => '第$i段${i.isEven ? '。' : '长短混排。' * 8}').join('\n');
    final chapter = Chapter(text: text, images: const ['https://example.test/1'], marks: const []);
    final nav = ReaderNav();
    final reports = <int>[], built = <int>[];
    final target = text.indexOf('第280段');
    await t.pumpWidget(_scroll(chapter, nav, start: target, reports: reports, span: (a, b) {
      built.add(a);
      return TextSpan(text: text.substring(a, b), style: _style);
    }));
    await t.pumpAndSettle();
    expect(reports, [target]);
    final pos = _position(t);
    final images = t.renderObject<RenderSliverList>(find.byType(SliverList, skipOffstage: false).last);
    built.clear();
    nav.toFraction!(0);
    await t.pump();
    expect(_position(t), same(pos));
    expect(pos.pixels, 0);
    expect(t.getTopLeft(find.text('第0段。', findRichText: true)).dy, closeTo(32, 0.01));
    await t.pumpAndSettle();
    expect(reports, [target, 0]);
    expect(built, contains(0));
    expect(built, everyElement(lessThan(text.indexOf('第40段'))));
    expect(t.renderObject<RenderSliverList>(find.byType(SliverList, skipOffstage: false).last), same(images));
    nav.next!();
    await t.pumpAndSettle();
    expect(reports.last, greaterThan(0));
    nav.prev!();
    await t.pumpAndSettle();
    expect(reports.last, 0);
  });

  testWidgets('跳回章首被同帧定位打断时保留原列表和正确的目标段', (t) async {
    _resize(t, const Size(360, 300));
    final text = List.generate(360, (i) => '第$i段。').join('\n');
    final chapter = Chapter(text: text, images: const [], marks: const []);
    final nav = ReaderNav();
    final reports = <int>[];
    await t.pumpWidget(_scroll(chapter, nav, start: text.indexOf('第290段'), reports: reports));
    await t.pumpAndSettle();
    final list = t.renderObject<RenderSliverList>(find.byType(SliverList));
    final preview = nav.previewOffset!(.55)!;
    final start = text.lastIndexOf('\n', preview - 1) + 1;
    reports.clear();
    nav.toFraction!(0);
    nav.toFraction!(.55);
    await t.pumpAndSettle();
    expect(reports, [start]);
    expect(t.renderObject<RenderSliverList>(find.byType(SliverList)), same(list));
    final line = text.substring(start, text.indexOf('\n', start));
    expect(t.getTopLeft(find.text(line, findRichText: true)).dy, closeTo(8, 0.01));
  });

  testWidgets('保留选区或只回退一屏时复用原正文列表', (t) async {
    _resize(t, const Size(360, 300));
    final chapter = Chapter(text: '正文。\n' * 240, images: const [], marks: const []);
    final nav = ReaderNav();
    var selecting = true;
    await t.pumpWidget(_scroll(chapter, nav, start: 640, hasSelection: () => selecting));
    await t.pumpAndSettle();
    final list = t.renderObject<RenderSliverList>(find.byType(SliverList));
    for (final selected in [true, false]) {
      selecting = selected;
      if (!selected) {
        nav.next!();
        await t.pumpAndSettle();
      }
      expect(_position(t).pixels, greaterThan(0));
      nav.toFraction!(0);
      await t.pumpAndSettle();
      expect(_position(t).pixels, 0);
      expect(t.renderObject<RenderSliverList>(find.byType(SliverList)), same(list));
    }
  });

  testWidgets('打断微调后跳到章首，下一次微调从章首开始', (t) async {
    _resize(t, const Size(360, 300));
    final chapter = Chapter(text: '正文段落\n' * 300, images: const [], marks: const []);
    final nav = ReaderNav();
    await t.pumpWidget(_scroll(chapter, nav));
    await t.pumpAndSettle();
    nav.scrollBy!(800);
    await t.pump();
    await t.pump(const Duration(milliseconds: 40));
    nav.toFraction!(0);
    await t.pumpAndSettle();
    expect(_position(t).pixels, 0);
    nav.scrollBy!(80);
    await t.pumpAndSettle();
    expect(_position(t).pixels, 80);
  });

  testWidgets('惰性列表首段很长时，估算高度回落后仍定位正文，真正跳到章末只标记一次', (t) async {
    _resize(t, const Size(360, 300));
    final text = '${'长' * 1800}\n${'甲\n' * 120}目标\n${'乙\n' * 120}';
    final chapter = Chapter(text: text, images: const ['https://example.test/p1', 'https://example.test/p2'], marks: const []);
    final nav = ReaderNav();
    final reports = <int>[];
    var endings = 0;
    await t.pumpWidget(_scroll(chapter, nav, start: text.indexOf('目标'), reports: reports, onEnd: () => endings++));
    await t.pumpAndSettle();
    expect(reports, [text.indexOf('目标')]);
    expect(endings, 0);
    nav.toFraction!(1);
    await t.pumpAndSettle();
    expect(reports, hasLength(2));
    expect(endings, 1);
  });

  testWidgets('滚动模式缩到边距以内再放大，保留最近一次阅读位置', (t) async {
    const size = Size(360, 300);
    _resize(t, size);
    final nav = ReaderNav();
    final chapter = Chapter(text: '正文段落\n' * 300, images: const [], marks: const []);
    await t.pumpWidget(_scroll(chapter, nav, title: '标题'));
    await t.pumpAndSettle();
    nav.scrollBy!(1350);
    await t.pumpAndSettle();
    for (final invalid in [const Size(30, 300), const Size(360, 12)]) {
      final before = _position(t).pixels;
      expect(before, greaterThan(1000));
      t.view.physicalSize = invalid;
      await t.pumpAndSettle();
      expect(find.byType(CustomScrollView), findsNothing);
      t.view.physicalSize = size;
      await t.pumpAndSettle();
      expect(_position(t).pixels, closeTo(before, 24));
    }
  });

  test('更换和清除背景按调用顺序提交，只删除原来引用的文件，失败后队列仍可用', () async {
    final root = await Directory.systemTemp.createTemp('reader_bg_');
    final dir = await Directory(p.join(root.path, kReaderBgDir)).create();
    final old = await File(p.join(dir.path, 'bg_old.jpg')).writeAsBytes([0xff, 0xd8, 0xff]);
    final unrelated = await File(p.join(dir.path, 'keep')).writeAsString('keep');
    final source = await File(p.join(root.path, 'new.jpg')).writeAsBytes([0xff, 0xd8, 0xff, 42]);
    final platform = FilePickerPlatform.instance;
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    Hive.init(root.path);
    final box = await Hive.openBox('session');
    await box.put(kReaderBgPathKey, old.path);
    final container = ProviderContainer();
    addTearDown(() async {
      FilePickerPlatform.instance = platform;
      messenger.setMockMethodCallHandler(channel, null);
      container.dispose();
      await Hive.close();
      await root.delete(recursive: true);
    });
    final controller = container.read(readerBgImageProvider.notifier);
    final first = Completer<PlatformFile?>();
    FilePickerPlatform.instance = _Picker(() => first.future);
    final pending = controller.pick();
    final clearing = controller.clear();
    await Future<void>.delayed(Duration.zero);
    first.complete(_SelectedFile(source.uri));
    expect(await pending, isTrue);
    await clearing;
    expect(container.read(readerBgImageProvider), isNull);
    expect(box.get(kReaderBgPathKey), isNull);
    expect(await old.exists(), isFalse);
    expect(await unrelated.exists(), isTrue);
    FilePickerPlatform.instance = _Picker(() async => _SelectedFile(old.uri));
    await expectLater(controller.pick(), throwsA(isA<FileSystemException>()));
    FilePickerPlatform.instance = _Picker(() async => _SelectedFile(source.uri));
    await Future.wait([controller.pick(), controller.clear(), controller.pick()]);
    final saved = container.read(readerBgImageProvider)!;
    expect(box.get(kReaderBgPathKey), saved);
    expect(await File(saved).readAsBytes(), [0xff, 0xd8, 0xff, 42]);
    expect(await dir.list().map((file) => file.path).toList(), unorderedEquals([saved, unrelated.path]));
  });

  testWidgets('双击缩放途中开始手势，后续动画不再改写手动变换', (t) async {
    await t.pumpWidget(ProviderScope(
      overrides: [imageStoreProvider.overrideWithValue(_OfflineImages())],
      child: MaterialApp(home: Builder(builder: (context) => TextButton(
        onPressed: () => showReaderImageViewer(context, urls: const ['https://example.test/view']),
        child: const Text('看图'),
      ))),
    ));
    await t.tap(find.text('看图'));
    await t.pumpAndSettle();
    final finder = find.byType(InteractiveViewer);
    await t.tap(finder);
    await t.pump(const Duration(milliseconds: 60));
    await t.tap(finder);
    await t.pump();
    await t.pump(const Duration(milliseconds: 35));
    final viewer = t.widget<InteractiveViewer>(finder);
    final transform = viewer.transformationController!;
    final zoom = transform.value.getMaxScaleOnAxis();
    expect(zoom, inExclusiveRange(1.05, 2.5));
    viewer.onInteractionStart?.call(ScaleStartDetails());
    expect(transform.value.getMaxScaleOnAxis(), zoom);
    final manual = Matrix4.diagonal3Values(1.8, 1.8, 1);
    transform.value = manual;
    await t.pumpAndSettle();
    expect(transform.value, manual);
  });

  testWidgets('插图墙单章缓存异常仍显示同卷已加载的插图', (t) async {
    const aid = 'gallery-test';
    final provider = chapterProvider((aid, 'ready'));
    final corrupt = chapterProvider((aid, 'corrupt'));
    final container = ProviderContainer(overrides: [
      imageStoreProvider.overrideWithValue(_OfflineImages()),
      provider.overrideWith((_) async => const Chapter(text: '', images: ['https://example.test/ready'], marks: [])),
      corrupt.overrideWith((_) async => Chapter(text: '', images: <Object>[1].cast<String>(), marks: const [])),
    ]);
    addTearDown(container.dispose);
    final subscription = container.listen(provider, (_, _) {});
    addTearDown(subscription.close);
    await container.read(provider.future);
    final other = container.listen(corrupt, (_, _) {});
    addTearDown(other.close);
    await container.read(corrupt.future);
    // 故意不打开 Hive 索引，模拟某一章磁盘缓存不可用。
    await t.pumpWidget(UncontrolledProviderScope(container: container, child: MaterialApp(home: ReaderGallery(
      aid: aid, currentCid: 'ready', volumes: [
        CatVolume(title: '本卷', chapters: [
          CatChapter(cid: 'broken', title: '插图'), CatChapter(cid: 'ready', title: '正文'), CatChapter(cid: 'corrupt', title: '插图'),
        ]),
      ],
    ))));
    await t.pumpAndSettle();
    expect(find.bySemanticsLabel('插图 1'), findsOneWidget);
    expect(find.text('本卷插图未缓存，点击加载'), findsNWidgets(2));
    await t.tap(find.text('本卷插图未缓存，点击加载').last);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.bySemanticsLabel('插图 1'), findsOneWidget);
  });

  testWidgets('先显示当前卷，其他卷限流并发查询，补齐后保持当前卷内的滚动位置', (t) async {
    _resize(t, const Size(390, 490));
    final gate = Completer<void>();
    final reads = <String>[];
    var active = 0, peak = 0;
    Future<List<String>?> read(String aid, String cid) async {
      reads.add(cid);
      if (cid == 'current') return List.generate(24, (i) => 'https://example.test/current/$i');
      active++;
      if (active > peak) peak = active;
      await gate.future;
      active--;
      if (cid == 'bad') throw const FormatException();
      return ['https://example.test/$cid'];
    }
    await t.pumpWidget(ProviderScope(overrides: [imageStoreProvider.overrideWithValue(_OfflineImages())], child: MaterialApp(
      home: ReaderGallery(aid: 'wall', currentCid: 'current', readCachedImages: read, volumes: [
        CatVolume(title: '前卷', chapters: [CatChapter(cid: 'bad', title: '插图'), for (var i = 0; i < 24; i++) CatChapter(cid: 'p$i', title: '正文')]),
        CatVolume(title: '当前卷', chapters: [CatChapter(cid: 'current', title: '正文')]),
        CatVolume(title: '后卷', chapters: [CatChapter(cid: 'last', title: '正文')]),
      ]),
    )));
    await t.pump();
    await t.pump();
    expect(reads.first, 'current');
    expect(peak, inInclusiveRange(2, 6));
    expect(find.text('当前卷').hitTestable(), findsOneWidget);
    _position(t).jumpTo(180);
    await t.pump();
    final before = t.getTopLeft(find.bySemanticsLabel('插图 7'));
    gate.complete();
    await t.pumpAndSettle();
    expect(reads, hasLength(27));
    expect(peak, lessThanOrEqualTo(6));
    expect(t.getTopLeft(find.bySemanticsLabel('插图 7')), before);
    _position(t).jumpTo(0);
    await t.pumpAndSettle();
    expect(find.text('前卷').hitTestable(), findsOneWidget);
    expect(find.bySemanticsLabel('插图 1'), findsOneWidget);
  });
}

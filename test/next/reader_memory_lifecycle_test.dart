import 'package:ark_novel/data/wenku8/wenku8_parser.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/reader/reader_bg.dart';
import 'package:ark_novel/next/reader/reader_body.dart';
import 'package:ark_novel/next/reader/reader_page.dart';
import 'package:ark_novel/next/rules.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

class _WindowStore extends Fake implements ImageStore {
  final added = <String>[], removed = <String>[];

  @override
  void prefetch(Iterable<String> urls) => added.addAll(urls);

  @override
  void cancelPrefetch([Iterable<String>? urls]) => removed.addAll(urls!);
}

void main() {
  for (final spacing in [0.0, 6.0]) {
    testWidgets('长章切换正文后仅当前所有者处理导航，离屏注销文本键（段距 $spacing）', (t) async {
      final nav = ReaderNav();
      final text = List.generate(300, (i) => '段首$i，测试正文。' * 5).join('\n');
      const mark = Mark(0, 3, ReplaceRule(pattern: '段首0', replacement: '', kind: RuleKind.highlight));
      final chapter = Chapter(text: text, images: const [], marks: const [mark]);
      const style = TextStyle(fontSize: 20, height: 1.5);
      InlineSpan span(int a, int b) => TextSpan(text: text.substring(a, b), style: style);
      var scrollReports = 0, clicks = 0;
      final scroll = ScrollBody(key: const ValueKey('scroll'), chapter: chapter, spanOf: span, style: style, margin: 16, startOffset: 0, nav: nav,
        onOffset: (_) => scrollReports++, onEnd: () {}, onNext: null, wrap: (w) => w, onTapZone: () {}, onMark: (_) {}, hasSelection: () => false);
      Widget paged(int id) => PagedBody(key: ValueKey(id), chapter: chapter, title: '', spanOf: span, style: style, margin: 16, curl: false,
        paragraphSpacing: spacing, background: Colors.white, color: Colors.black, startOffset: 0, nav: nav, onOffset: (_) {}, onEnd: () {},
        onPrev: null, onNext: null, wrap: (w) => w, onTapZone: () {}, onMark: (_) => clicks++, hasSelection: () => false);
      Future<void> show(List<Widget> bodies) async {
        await t.pumpWidget(MaterialApp(home: Scaffold(body: Stack(fit: StackFit.expand, children: bodies))));
        await t.pumpAndSettle();
      }
      await show([scroll]);
      final oldScroll = nav.scrollBy!;
      await show([scroll, paged(1)]);
      expect(nav.scrollBy, isNull);
      final reports = scrollReports;
      oldScroll(500);
      await t.pumpAndSettle();
      expect(scrollReports, reports);
      await show([paged(1), paged(2)]);
      await show([paged(2)]);
      expect(nav.scrollBy, isNull);
      final dynamic state = t.state(find.byType(PagedBody));
      final initialKeys = state.debugMountedTextKeys as int;
      for (final page in [2, 5, 10, 15, 20, 0]) {
        nav.toPage!(page);
        await t.pumpAndSettle();
        expect(state.debugMountedTextKeys, inInclusiveRange(1, 30));
      }
      expect(state.debugMountedTextKeys, initialKeys);
      final paragraph = t.renderObject<RenderParagraph>(find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().startsWith('段首0')).first);
      final box = paragraph.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 1)).first;
      await t.tapAt(paragraph.localToGlobal(box.toRect().center));
      await t.pump();
      expect(clicks, 1);
      await show([]);
      expect(state.debugMountedTextKeys, 0);
      expect(nav.toPage, isNull);
      expect(nav.next, isNull);
    });
  }

  testWidgets('侧栏改变正文宽度后，滚动阅读保留原段落', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1080, 760);
    addTearDown(t.view.reset);
    final text = List.generate(150, (i) => '第$i段的出场人物和故事。' * 15).join('\n');
    final chapter = Chapter(text: text, images: const [], marks: const []);
    const style = TextStyle(fontSize: 18, height: 1.5);
    var offset = 0;
    final body = ScrollBody(chapter: chapter, spanOf: (a, b) => TextSpan(text: text.substring(a, b)), style: style, margin: 16, startOffset: 0,
      onOffset: (value) => offset = value, onEnd: () {}, onNext: null, wrap: (w) => w, onTapZone: () {}, onMark: (_) {}, hasSelection: () => false);
    await t.pumpWidget(MaterialApp(home: Scaffold(body: body)));
    await t.pumpAndSettle();
    await t.timedDrag(find.byType(Scrollable), const Offset(0, -600), const Duration(milliseconds: 500));
    await t.pumpAndSettle();
    final before = offset;
    expect(before, greaterThan(0));
    t.view.physicalSize = const Size(740, 760);
    await t.pumpAndSettle();
    // 轻推一个像素，让滚动控件重新报告实际位于屏幕顶部的字符。
    final pos = t.state<ScrollableState>(find.byType(Scrollable)).position;
    pos.jumpTo(pos.pixels + 1);
    await t.pumpAndSettle();
    expect((offset - before).abs(), lessThan(80));
  });

  test('插图窗口保留共用地址，离开窗口取消，翻回重新提交', () {
    final store = _WindowStore();
    final window = ReaderImageWindow();
    window.update(store, ['a', 'shared'], null, ['b']);
    for (var i = 0; i < 60; i++) {
      window.update(store, ['p$i', 'shared'], null, ['p${i + 1}']);
    }
    expect(store.removed, isNot(contains('shared')));
    expect(store.added.length - store.removed.length, 3);
    window.update(store, ['a'], null, null);
    expect(store.added.where((u) => u == 'a'), hasLength(2));
    window.update(store, [], null, null);
    expect(store.removed, unorderedEquals(store.added));
  });

  test('空白、纯文字、纯插图与混合章的页数和首偏移', () {
    for (final (body, images, count, first) in [
      ('　　', <String>[], 0, 3), ('', ['a'], 1, 1), ('正文', <String>[], 2, 0), ('正文', ['a'], 3, 0),
    ]) {
      final c = Chapter(text: body, images: images, marks: const []);
      final pages = FlowPages(chapter: c, title: '', spanOf: (_, _) => const TextSpan(), starts: const [0, 1], head: 0);
      expect(pages.total, count);
      expect(pages.offsetOfUnit(0, 1, 0), first);
    }
  });

  test('大 HTML 后台解析保留正文分段和图片地址', () async {
    final html = '<div id="content">${'正文<br>' * 9000}<img src="https://example.test/img.png"></div>';
    final expected = Wenku8Parser.chapterContent(html);
    final parsed = await parseReaderChapter(html);
    expect(parsed.text, expected.text);
    expect(parsed.images, expected.images);
  });

  testWidgets('多个书签共享同一在途分页，已关闭面板跳过排版', (t) async {
    Future<List<int>> pages(String text, bool active) => paginateReaderBookmarks(
      active: () => active, text: text, style: const TextStyle(fontSize: 20), box: const Size(250, 400), title: '', paragraphSpacing: 0,
    );
    final text = '一段正文。' * 1000;
    final first = pages(text, false), second = pages(text, true);
    expect(second, same(first));
    expect((await second).length, greaterThan(1));
    expect(await pages('无人等待的章', false), isEmpty);
  });

  test('阅读器插图和背景解码同时受长边、总像素约束', () {
    for (final fit in [BoxFit.contain, BoxFit.cover]) {
      for (final original in [const Size(2, 80000), const Size(80000, 3), const Size.square(9000)]) {
        final out = readerDecodeTarget(original, const Size.square(6000), fit: fit);
        expect(out.longestSide, lessThanOrEqualTo(2560));
        expect(out.shortestSide, greaterThanOrEqualTo(1));
        expect(out.width * out.height, lessThanOrEqualTo(3 * 1024 * 1024));
      }
    }
  });
}

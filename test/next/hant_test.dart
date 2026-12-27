import 'dart:convert' show utf8;
import 'dart:io';

import 'package:archive/archive.dart' show GZipDecoder;
import 'package:ark_novel/next/hant.dart';
import 'package:ark_novel/next/text.dart';
import 'package:flutter/widgets.dart' hide Text;
import 'package:flutter_test/flutter_test.dart';

void main() {
  String read(String f) => File('assets/opencc/$f').readAsStringSync();
  late final chars = read('STCharacters.txt');
  late final phrasesGz = File('assets/opencc/STPhrases.txt.gz').readAsBytesSync();
  late final phrases = utf8.decode(GZipDecoder().decodeBytes(phrasesGz));
  late final tw = read('TWVariants.txt');
  late final fixes = read('ArkFixes.txt');
  late final hant = Hant.parse(chars, phrases, tw, fixes);

  test('词组优先，区分一简多繁', () {
    expect(hant.convert('头发'), '頭髮');
    expect(hant.convert('发现'), '發現');
    expect(hant.convert('后来她去了皇后的宫殿'), contains('後來'));
  });

  test('逐字转换，不在词表里的原样保留', () {
    expect(hant.convert('这是简体'), '這是簡體');
    expect(hant.convert('为了'), '為了'); // 台湾写法，不是「爲」
    expect(hant.convert('abc 123，「」\n'), 'abc 123，「」\n');
    expect(hant.convert('魔女'), '魔女');
  });

  test('转换前后长度不变，书签和进度位置通用', () {
    const text = '第一章\n　　少女轻轻地叹了口气，说：“我们回去吧。”这里的头发、面条、干净都要转对。';
    expect(hant.convert(text).length, text.length);
  });

  test('修正表：OpenCC 在小说里常见的误转', () {
    expect(hant.convert('不是只有你'), '不是只有你');
    expect(hant.convert('一只猫和两只脚'), '一隻貓和兩隻腳');
    expect(hant.convert('棒球后卫'), '棒球後衛');
    expect(hant.convert('她克制不住'), '她克制不住');
    expect(hant.convert('挨揍了'), '挨揍了');
    expect(hant.convert('台词'), '台詞');
    expect(hant.convert('彷佛'), '彷彿');
  });

  testWidgets('界面繁体：UiHant 下的 Text 转繁体，没有时原样', (tester) async {
    Widget app(Hant? h) => Directionality(
      textDirection: TextDirection.ltr,
      child: UiHant(hant: h, child: const Column(children: [Text('设置'), Text.rich(TextSpan(text: '书架', children: [TextSpan(text: '后来')]))])),
    );
    await tester.pumpWidget(app(null));
    expect(find.text('设置'), findsOneWidget);
    await tester.pumpWidget(app(hant));
    expect(find.text('設置'), findsOneWidget);
    expect(find.text('書架後來', findRichText: true), findsOneWidget);
  });

  test('Hant.parseAsync 与 Hant.parseAsyncGz 后台 Isolate 解析结果与同步 Hant.parse 完全一致', () async {
    final asyncHant = await Hant.parseAsync(chars, phrases, tw, fixes);
    final asyncGzHant = await Hant.parseAsyncGz(chars, phrasesGz, tw, fixes);

    const samples = [
      '头发、发现、后来她去了皇后的宫殿',
      '不是只有你，一只猫和两只脚，棒球后卫',
      '她克制不住，挨揍了，台词，彷佛，为了',
      '第一章\n　　少女轻轻地叹了口气，说：“我们回去吧。”abc 123',
    ];
    for (final s in samples) {
      final expected = hant.convert(s);
      expect(asyncHant.convert(s), expected, reason: s);
      expect(asyncGzHant.convert(s), expected, reason: s);
      expect(asyncGzHant.convert(s).length, s.length);
    }
  });

  test('紧凑 Trie 最长匹配、前缀回退、覆盖优先级与 _post 触发字符优化', () {
    final h = Hant.parse(
      '发\t發\n只\t隻\n克\t剋\n制\t制\n三\t叁\n四\t肆\n六\t陆\n',
      '发现\t發現\n发\t誤\n一二三四五六\t壹貳參肆伍陸\n一二\t壹貳\n一二三四\t甲乙丙丁\n',
      '陆\t陸\n',
      '一二\t覆蓋\n=剋制\t克制\n',
    );
    // 完整最长命中
    expect(h.convert('一二三四五六'), '壹貳參肆伍陸');
    // 前缀走到「一二三四五」后中断，正确回退到次长有效节点「一二三四」，后接单字「五」「六」（六再走 TWVariants）
    expect(h.convert('一二三四五七'), '甲乙丙丁五七');
    // 前缀「一二三」回退到「一二」（且 ArkFixes 覆盖原词组）+ 单字「三」
    expect(h.convert('一二三'), '覆蓋叁');
    // 长度为 1 的 phrase 条目不进入 Trie，走单字表
    expect(h.convert('发'), '發');
    // 命中 _post 触发字符「剋」
    expect(h.convert('克制'), '克制');
    // 原文本身已是繁体「剋制」且无字符变更时依然触发 _post
    expect(h.convert('剋制'), '克制');
    // 不含触发字符，跳过 _post
    expect(h.convert('发现'), '發現');
    // 无需变更时直接返回相同字符串实例
    const ascii = 'Hello Ark Novel 12345';
    expect(identical(h.convert(ascii), ascii), isTrue);
  });

  test('真 LRU 缓存淘汰顺序与 2000 字 / 64K 总字符上限受控释放', () {
    final h = Hant.parse('发\t發\n', '');
    final a = 'a' * 1500;
    final b = 'b' * 1500;
    final c = 'c' * 1500;
    h.convert(a);
    h.convert(b);
    h.convert(c);
    // 再次命中 a，应移到尾部（最新）
    h.convert(a);
    expect(h.cacheKeysForTest, [b, c, a]);

    // 超过 2000 字的长文本不进缓存
    final huge = '发' * 2001;
    expect(h.convert(huge), '發' * 2001);
    expect(h.cacheLength, 3);

    // 连续写入大量 1500 字文本，总字符数严格受控在 64K 以内
    for (var i = 0; i < 60; i++) {
      h.convert('发${i.toString().padLeft(4, '0')}${'x' * 1495}');
    }
    expect(h.cacheChars, lessThanOrEqualTo(64 * 1024));
    expect(h.cacheLength, greaterThan(0));
  });

  test('Hant.unload 清空静态缓存实例', () {
    final h = Hant.parse('发\t發\n', '');
    Hant.loaded = h;
    Hant.unload();
    expect(Hant.loaded, isNull);
  });

  test('hantSpan 在文字无需变更时直接复用原 TextSpan', () {
    final h = Hant.parse('发\t發\n现\t現\n', '');
    const unchanged = TextSpan(text: 'abc 123', children: [TextSpan(text: 'XYZ')]);
    expect(identical(hantSpan(unchanged, h), unchanged), isTrue);

    const changed = TextSpan(text: 'abc', children: [TextSpan(text: '发现')]);
    final out = hantSpan(changed, h) as TextSpan;
    expect(identical(out, changed), isFalse);
    expect((out.children!.single as TextSpan).text, '發現');
  });
}

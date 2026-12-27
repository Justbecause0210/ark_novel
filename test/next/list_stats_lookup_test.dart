import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:ark_novel/models/content.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:ark_novel/next/pages/bookmarks_page.dart';
import 'package:ark_novel/next/pages/rules_page.dart';
import 'package:ark_novel/next/pages/storage_page.dart';
import 'package:ark_novel/next/stats.dart';
import 'package:ark_novel/next/widgets.dart' show CoverImage;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

class _Images extends Fake implements ImageStore {
  @override
  Future<int> diskBytes() async => 0;
}

class _CountingHistory extends UnmodifiableListView<Map> {
  _CountingHistory(super.source);

  int reads = 0;

  @override
  Map operator [](int index) {
    reads++;
    return super[index];
  }
}

void main() {
  const remoteKey = 'sync:stats:peer';
  const aids = ['1', '2', '3'];
  late Directory dir;
  late Box box;
  var remoteMatches = 0;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('ark_list_stats_');
    Hive.init(dir.path);
    box = await Hive.openBox('session', keyComparator: (a, b) {
      if (a == remoteKey && b == remoteKey) remoteMatches++;
      return (a as String).compareTo(b as String);
    });
    await box.putAll({
      'bookmarks': [for (final aid in aids) {'aid': aid, 'cid': '1', 'offset': 0, 'time': 1, 'book': '书签$aid'}],
      'rules': [
        for (final aid in aids) {'id': 'r$aid', 'a': aid, 'p': '词$aid', 'r': '', 'e': true, 'k': aid == '3' ? 1 : 0},
        {'id': 'global', 'p': '通用', 'r': '', 'e': true},
      ],
    });
    await ChapterCache.open();
    for (final aid in aids) {
      await ChapterCache.put(aid, '2', Content(text: '正文', images: []));
    }
  });

  tearDownAll(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  Map<String, Object> meta(String name) => {'t': name, 'i': '$name.png'};
  String remote(String prefix) => jsonEncode({'meta': {for (final aid in aids) aid: meta('$prefix$aid')}});
  Map<String, Object> history(String aid, String title) => {'aid': aid, 'cid': '1', 'title': title, 'img': '封面$title', 'chapter': '正文', 'time': 1};

  test('单本查询命中即停，批量查询与未命中不反复扫描历史', () async {
    final rows = _CountingHistory([for (var i = 0; i < 30; i++) history('h$i', '历史$i')]);
    await box.putAll({
      'history2': rows,
      'stats:meta': {'s': meta('统计')},
      'lib:books': {'l': {'title': '书架'}},
    });
    rows.reads = 0;
    final stats = ReadingStatsView();
    expect(stats.info('s').title, '统计');
    expect(stats.info('l').title, '书架');
    expect(rows.reads, 0);
    expect(stats.info('h0').title, '历史0');
    expect(rows.reads, 1);
    expect(stats.info('h1').title, '历史1');
    expect(rows.reads, lessThanOrEqualTo(3));
    expect(stats.info('h29').title, '历史29');
    expect(stats.info('h2').title, '历史2');
    expect(stats.info('missing').title, '书号 missing');
    expect(stats.info('other').title, '书号 other');
    expect(rows.reads, lessThanOrEqualTo(1 + rows.length));
    rows.reads = 0;
    expect(ReadingStats.info('h0').title, '历史0');
    expect(rows.reads, 1);
  });

  test('书名优先用统计和书架，回退时只认首条有效历史，空标题也保留', () async {
    await box.putAll({
      'stats:meta': {'s': meta('统计'), 'h': {'t': '', 'a': '作者', 'i': '统计封面'}},
      'lib:books': {for (final aid in ['s', 'l']) aid: {'title': '书架', 'img': '书架封面'}},
      'history2': [
        for (final aid in ['s', 'l']) history(aid, '历史'),
        42,
        {...history('h', '无效'), 'time': 8640000000000001},
        history('h', '首条'), history('h', '重复'),
        {...history('b', ''), 'img': ''}, history('b', '非空'),
      ],
    });
    await ChapterCache.setMeta('b', '离线', 1, '离线封面', '1');
    final stats = ReadingStatsView();
    expect(stats.info('s'), (title: '统计', author: '', img: '统计.png'));
    expect(stats.info('l'), (title: '书架', author: '', img: '书架封面'));
    expect(stats.info('h'), (title: '首条', author: '作者', img: '统计封面'));
    expect(stats.info('b'), (title: '', author: '', img: ''));
    expect(stats.info('h').title, '首条');
  });

  test('同一视图能读到替换后的历史，清空后回退到离线信息或书号', () async {
    await ChapterCache.setMeta('x', '离线', 1, '离线封面', '1');
    await box.put('history2', [history('x', '旧')]);
    final stats = ReadingStatsView();
    expect(stats.info('y').title, '书号 y');
    expect(stats.info('x').title, '旧');
    await box.put('history2', [history('y', '新')]);
    expect(stats.info('y'), (title: '新', author: '', img: '封面新'));
    expect(stats.info('x'), (title: '离线', author: '', img: '离线封面'));
    await box.put('history2', []);
    expect(stats.info('y').title, '书号 y');
    await box.put('history2', [history('x', '恢复')]);
    expect(stats.info('x').title, '恢复');
    await box.delete('history2');
    expect(stats.info('x').title, '离线');
  });

  for (final page in const <Widget>[BookmarksPage(), RulesPage(), StoragePage()]) {
    testWidgets('${page.runtimeType} 构建时只读一次远端统计，重建时更新并优先用本机信息', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
      await tester.runAsync(() => box.putAll({'stats:meta': {'1': meta('本机1')}, remoteKey: remote('同步')}));

      // Hive 一次查找可能比较同一键多次。用同一个 Box 上的一次 get 校准，避免按耗时断言。
      remoteMatches = 0;
      box.get(remoteKey);
      final oneRead = remoteMatches;
      expect(oneRead, greaterThan(0));

      void checkBooks(String prefix) {
        final titles = ['本机1', '${prefix}2', '${prefix}3'];
        if (page is BookmarksPage) {
          final covers = tester.widgetList<CoverImage>(find.byType(CoverImage));
          expect({for (final c in covers) c.aid: c.url}, {for (final (i, aid) in aids.indexed) aid: '${titles[i]}.png'});
          expect(find.text('书签1'), findsOneWidget);
        } else if (page is RulesPage) {
          for (final title in titles) {
            expect(find.textContaining('仅《$title》'), findsOneWidget);
          }
          expect(find.textContaining(' · 全局'), findsOneWidget);
        } else {
          for (final title in titles) {
            expect(find.text(title), findsOneWidget);
          }
        }
      }

      remoteMatches = 0;
      await tester.pumpWidget(ProviderScope(
        overrides: [imageStoreProvider.overrideWithValue(_Images())],
        child: MaterialApp(home: TickerMode(enabled: false, child: page)),
      ));
      checkBooks('同步');
      expect(remoteMatches, oneRead);

      await tester.runAsync(() => box.put(remoteKey, remote('更新')));
      remoteMatches = 0;
      tester.element(find.byWidget(page)).markNeedsBuild();
      await tester.pump();
      checkBooks('更新');
      expect(remoteMatches, oneRead);

      await tester.runAsync(() => box.put('stats:meta', {for (final aid in aids) aid: meta('本机$aid')}));
      remoteMatches = 0;
      tester.element(find.byWidget(page)).markNeedsBuild();
      await tester.pump();
      checkBooks('本机');
      expect(remoteMatches, 0);
    });
  }
}

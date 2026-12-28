import 'package:hive_ce_flutter/hive_flutter.dart';

import 'sync_merge.dart';
import 'sync_validation.dart';

class Bookmark {
  const Bookmark({required this.aid, required this.book, required this.cid, required this.chapter, required this.offset, required this.excerpt, required this.time});

  final String aid;
  final String book;
  final String cid;
  final String chapter;

  /// 章内字符偏移
  final int offset;

  /// 书签处的一小段文字，列表里用来认出位置
  final String excerpt;
  final DateTime time;
}

/// 书签：全局一个列表，新的在前。正文允许 40 字偏差，章首和插图只认原位。
class Bookmarks {
  Bookmarks._();

  static const textTolerance = 40;
  static const chapterStartExcerpt = '（章首书签）';

  static Box get _box => Hive.box('session');

  static final _unset = Object();
  static Object? _cachedRaw = _unset;
  static List<Bookmark> _cachedAll = const [];
  static Map<String, List<Bookmark>> _cachedByAid = const {};
  static Map<(String, String), List<int>> _cachedByChapter = const {};
  static Set<String> _cachedAids = const {};
  static Map<String, Set<String>> _cachedCidsByAid = const {};

  /// 旧快照可缺显示文字；书号、位置或时间无效的记录无法定位，逐条忽略。
  static Iterable<Map<String, dynamic>> storedRecords(Object? raw) sync* {
    if (raw is! List) return;
    for (final item in raw) {
      if (item is! Map) continue;
      final aid = item['aid'], cid = item['cid'], offset = item['offset'], time = item['time'];
      if (aid is! String || aid.isEmpty || cid is! String || cid.isEmpty || offset is! int || offset < 0 ||
          time is! int || time < 0 || time > 8640000000000000) {
        continue;
      }
      yield {
        'aid': aid, 'cid': cid, 'offset': offset, 'time': time,
        for (final k in const ['book', 'chapter', 'excerpt']) k: item[k] is String ? item[k] : '',
      };
    }
  }

  static void _ensureCache() {
    if (!Hive.isBoxOpen('session')) {
      _cachedRaw = _unset;
      _cachedAll = const [];
      _cachedByAid = const {};
      _cachedByChapter = const {};
      _cachedAids = const {};
      _cachedCidsByAid = const {};
      return;
    }
    final raw = _box.get('bookmarks');
    if (identical(raw, _cachedRaw)) return;
    final all = <Bookmark>[];
    final byAid = <String, List<Bookmark>>{};
    final byChapter = <(String, String), List<int>>{};
    final aids = <String>{};
    final cidsByAid = <String, Set<String>>{};
    for (final e in storedRecords(raw)) {
      final aid = e['aid'] as String;
      final cid = e['cid'] as String;
      final offset = e['offset'] as int;
      final b = Bookmark(
        aid: aid,
        book: e['book'] as String,
        cid: cid,
        chapter: e['chapter'] as String,
        offset: offset,
        excerpt: e['excerpt'] as String,
        time: DateTime.fromMillisecondsSinceEpoch(e['time'] as int),
      );
      all.add(b);
      (byAid[aid] ??= <Bookmark>[]).add(b);
      (byChapter[(aid, cid)] ??= <int>[]).add(offset);
      aids.add(aid);
      (cidsByAid[aid] ??= <String>{}).add(cid);
    }
    _cachedRaw = raw;
    _cachedAll = List<Bookmark>.unmodifiable(all);
    _cachedByAid = {for (final e in byAid.entries) e.key: List<Bookmark>.unmodifiable(e.value)};
    _cachedByChapter = {for (final e in byChapter.entries) e.key: List<int>.unmodifiable(e.value)};
    _cachedAids = Set<String>.unmodifiable(aids);
    _cachedCidsByAid = {for (final e in cidsByAid.entries) e.key: Set<String>.unmodifiable(e.value)};
  }

  static List<Bookmark> all([String? aid]) {
    _ensureCache();
    return List<Bookmark>.of(aid == null ? _cachedAll : (_cachedByAid[aid] ?? const []));
  }

  static Future<void> _save(List<Bookmark> list, [Bookmark? removed]) {
    _cachedRaw = _unset;
    final deletions = {if (removed != null) _key(removed): removed.time.millisecondsSinceEpoch};
    return SyncMerge.writeWithTombstones(deletions.keys, {'bookmarks': [
      for (final b in list) {'aid': b.aid, 'book': b.book, 'cid': b.cid, 'chapter': b.chapter, 'offset': b.offset, 'excerpt': b.excerpt, 'time': b.time.millisecondsSinceEpoch},
    ]}, minimumTimes: deletions);
  }

  static int? _target(String aid, String cid, int offset, int? textLength) {
    _ensureCache();
    final offsets = _cachedByChapter[(aid, cid)];
    return offsets == null ? null : nearestOffset(offsets, offset, textLength: textLength);
  }

  /// 本机和同步共用位置规则。正文只命中最近的一枚，同距取靠前的。
  static int? nearestOffset(Iterable<int> offsets, int offset, {int? textLength}) {
    int? best;
    var distance = textTolerance + 1;
    for (final candidate in offsets) {
      if (candidate == offset) return candidate;
      if (offset == 0 || candidate == 0) continue;
      if (textLength != null && (offset > textLength || candidate > textLength)) continue;
      final delta = (candidate - offset).abs();
      if (delta < distance || (delta == distance && best != null && candidate < best)) {
        best = candidate;
        distance = delta;
      }
    }
    return best;
  }

  static bool has(String aid, String cid, int offset, {int? textLength}) => _target(aid, cid, offset, textLength) != null;

  /// 有书签的书号集合（书架筛选直接查，不逐本构造对象）。
  static Set<String> bookmarkedAids() {
    _ensureCache();
    return _cachedAids;
  }

  /// 指定书中有书签的章节 cid 集合（目录列表渲染图标用）。
  static Set<String> bookmarkedCids(String aid) {
    _ensureCache();
    return _cachedCidsByAid[aid] ?? const <String>{};
  }

  /// 已有就删除，没有就添加；返回添加后是否存在。
  static Future<bool> toggle(String aid, String book, String cid, String chapter, int offset, String excerpt, {int? textLength}) async {
    final target = _target(aid, cid, offset, textLength);
    final list = all();
    if (target != null) {
      final index = list.indexWhere((b) => b.aid == aid && b.cid == cid && b.offset == target);
      final removed = list.removeAt(index);
      await _save(list, removed);
      return false;
    }
    final deleted = SyncMerge.deletedAt('b:$aid:$cid:$offset', textLength: textLength) ?? 0;
    await _save([Bookmark(aid: aid, book: book, cid: cid, chapter: chapter, offset: offset, excerpt: excerpt, time: _after(deleted)), ...list]);
    return true;
  }

  static String _key(Bookmark b) => 'b:${b.aid}:${b.cid}:${b.offset}';

  static DateTime _after(int time) => DateTime.fromMillisecondsSinceEpoch(nextSyncTime(DateTime.now().millisecondsSinceEpoch, time));

  static Future<void> remove(Bookmark b) async {
    await removeWithUndo(b);
  }

  /// 只删除列表显示的那个版本。撤销绑定本次墓碑，允许原本共存的相邻插图，保留随后同步的变更。
  static Future<Future<bool> Function()?> removeWithUndo(Bookmark b) async {
    final key = _key(b);
    final list = all();
    final index = list.indexWhere((e) => _key(e) == key && e.time.millisecondsSinceEpoch == b.time.millisecondsSinceEpoch);
    if (index < 0) return null;
    list.removeAt(index);
    bool near(Bookmark e) => e.aid == b.aid && e.cid == b.cid &&
        (e.offset == b.offset || e.offset != 0 && b.offset != 0 && (e.offset - b.offset).abs() <= textTolerance);
    final neighbors = {for (final e in list.where(near)) (e.offset, e.time)};
    final write = _save(list, b);
    // writeWithTombstones 在首个 await 前写入 Hive 内存，等待落盘期间同步可能再次修改墓碑。
    final deleted = SyncMerge.tombs()[key]!;
    await write;
    return () async {
      if (SyncMerge.tombs()[key] != deleted || SyncMerge.isDeleted(key, deleted + 1)) return false;
      final current = all();
      if (current.where(near).any((e) => e.offset == b.offset || !neighbors.contains((e.offset, e.time)))) return false;
      final restored = Bookmark(aid: b.aid, book: b.book, cid: b.cid, chapter: b.chapter, offset: b.offset, excerpt: b.excerpt, time: _after(deleted));
      await _save([restored, ...current]);
      return true;
    };
  }
}

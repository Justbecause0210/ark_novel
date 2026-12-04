import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

import 'app_prefs.dart';

enum ShelfSort {
  added('加入时间'),
  name('名称'),
  lastRead('最近阅读'),
  updated('最近更新'),
  unread('未读章数'),
  total('总章数'),
  random('随机'),
  custom('自定义');

  const ShelfSort(this.label);

  final String label;
}

/// 书架的排序、筛选、显示方式，记在本地。筛选是三态：0 不限 1 必须满足 2 必须不满足（Mihon 那样）。
class ShelfOptions {
  const ShelfOptions({this.sort = ShelfSort.added, this.reverse = false, this.display = 3, this.unread = 0, this.started = 0, this.cached = 0, this.bookmarked = 0, this.completed = 0});

  final ShelfSort sort;

  /// 排序方向反过来（每种排序都有自己默认的方向）
  final bool reverse;

  /// 0 网格 1 紧凑网格 2 列表 3 卷册（一本书画成一摞卷） 4 立体 5 书脊（竖插书脊、当前书 3D 抽出展示封面）
  final int display;

  /// 筛选：有未读 / 已开始读 / 有缓存 / 有书签 / 已完结
  final int unread;
  final int started;
  final int cached;
  final int bookmarked;
  final int completed;

  bool get filtering => unread + started + cached + bookmarked + completed > 0;

  ShelfOptions copyWith({ShelfSort? sort, bool? reverse, int? display, int? unread, int? started, int? cached, int? bookmarked, int? completed}) => ShelfOptions(
    sort: sort ?? this.sort,
    reverse: reverse ?? this.reverse,
    display: display ?? this.display,
    unread: unread ?? this.unread,
    started: started ?? this.started,
    cached: cached ?? this.cached,
    bookmarked: bookmarked ?? this.bookmarked,
    completed: completed ?? this.completed,
  );

  Map<String, Object> toMap() => {'sort': sort.index, 'reverse': reverse, 'display': display, 'unread': unread, 'started': started, 'cached': cached, 'bookmarked': bookmarked, 'completed': completed};

  static ShelfOptions fromMap(Map m) => ShelfOptions(
    sort: ShelfSort.values[((m['sort'] as int?) ?? 0).clamp(0, ShelfSort.values.length - 1)],
    reverse: (m['reverse'] as bool?) ?? false,
    display: (m['display'] as int?) ?? 3,
    unread: (m['unread'] as int?) ?? 0,
    started: (m['started'] as int?) ?? 0,
    cached: (m['cached'] as int?) ?? 0,
    bookmarked: (m['bookmarked'] as int?) ?? 0,
    completed: (m['completed'] as int?) ?? 0,
  );

  @override
  bool operator ==(Object other) =>
      other is ShelfOptions &&
      other.sort == sort &&
      other.reverse == reverse &&
      other.display == display &&
      other.unread == unread &&
      other.started == started &&
      other.cached == cached &&
      other.bookmarked == bookmarked &&
      other.completed == completed;

  @override
  int get hashCode => Object.hash(sort, reverse, display, unread, started, cached, bookmarked, completed);
}

class _OptionsController extends Notifier<ShelfOptions> {
  Box get _box => Hive.box('session');

  @override
  ShelfOptions build() {
    final saved = _box.get('shelfOpts');
    if (saved is Map) return ShelfOptions.fromMap(saved);
    // 旧版本分开存的：排序、显示方式、三个开关筛选
    final f = ((_box.get('shelfFilter') as List?) ?? const []).cast<String>();
    final sort = (_box.get('shelfSort') as int?) ?? 0;
    return ShelfOptions(
      sort: ShelfSort.values[sort.clamp(0, ShelfSort.values.length - 1)],
      display: (_box.get('shelfDisplay') as int?) ?? 3,
      unread: f.contains('unread') ? 1 : 0,
      cached: f.contains('cached') ? 1 : 0,
      completed: f.contains('done') ? 1 : 0,
    );
  }

  void set(ShelfOptions v) {
    _box.putAll({'shelfOpts': v.toMap(), 'sync:prefsTs': DateTime.now().millisecondsSinceEpoch});
    state = v;
  }
}

/// 这个标签页用的筛选 / 排序 / 显示：开了"每个标签单独设置"就用它自己存的，没存过用全局的。
ShelfOptions shelfOptionsFor(ShelfOptions base, String tabId) {
  if (!AppPrefs.read(P.perCat, false)) return base;
  final m = AppPrefs.read<Object?>('shelf.tab.$tabId', null);
  return m is Map ? ShelfOptions.fromMap(m) : base;
}

final shelfOptionsProvider = NotifierProvider<_OptionsController, ShelfOptions>(_OptionsController.new);

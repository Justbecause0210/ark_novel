import 'dart:async';

import 'package:flutter/foundation.dart' show ValueNotifier, mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

import '../data/wenku8/wenku8_client.dart';
import '../data/wenku8/wenku8_exceptions.dart';
import 'cache.dart' show PageStore;
import 'catalog.dart';
import 'data.dart';
import 'progress.dart';
import 'session.dart';
import 'sync.dart';
import 'sync_merge.dart';
import 'sync_validation.dart';

final _titleEdgeTrimRe = RegExp(r'^[\s\-—–_]+|[\s\-—–_]+$');

/// 有多个译名的书，网站把第二个译名用括号包在书名最后：「败北女角太多了！(败犬女主太多了！)」。
/// 拆成 [前面的, 括号里的] 给改名时挑；只看最后一组括号（前面的括号是书名本身的一部分），拆不出两个返回空。
List<String> titleAlternatives(String title) {
  final t = title.trim();
  if (!t.endsWith(')') && !t.endsWith('）')) return const [];
  var depth = 0;
  for (var i = t.length - 1; i >= 0; i--) {
    final c = t[i];
    if (c == ')' || c == '）') depth++;
    if (c == '(' || c == '（') depth--;
    if (depth > 0) continue;
    String clean(String s) => s.replaceAll(_titleEdgeTrimRe, '');
    final main = clean(t.substring(0, i)), alt = clean(t.substring(i + 1, t.length - 1));
    return main.isEmpty || alt.isEmpty || main == alt ? const [] : [main, alt];
  }
  return const [];
}

/// 本地书架里的一本书。书架页只读本地，网站书架只是定期对一下。
class LibBook {
  const LibBook({required this.aid, required this.title, required this.img, this.added = 0, this.cats = const [], this.bid, this.done = false, this.name, this.ts = 0});

  final String aid;
  final String title;
  final String img;

  /// 加入时间（毫秒）
  final int added;

  /// 所属分类 id，空表示在"默认"里
  final List<String> cats;

  /// 网站书架里这条记录的 id（在网站上移出要用）；null 表示还没同步到网站，或者只在本地
  final String? bid;

  /// 已完结（打开过详情页才知道）
  final bool done;

  /// 自己起的显示名称；null 用网站上的书名 [title]（同步、打开详情会更新 [title]，不动它）
  final String? name;

  /// 最近一次修改改名或分类的时间（毫秒），WebDAV 跨设备同步时按它决定哪边更新
  final int ts;

  String get shown => name ?? title;

  Map<String, Object?> toMap() => {'aid': aid, 'title': title, 'img': img, 'added': added, 'cats': cats, 'bid': bid, 'done': done, 'name': name, 'ts': ts};

  static LibBook fromMap(Map m) => LibBook(
    aid: m['aid'] as String,
    title: m['title'] as String,
    img: (m['img'] as String?) ?? '',
    added: (m['added'] as int?) ?? 0,
    cats: ((m['cats'] as List?) ?? const []).cast<String>(),
    bid: m['bid'] as String?,
    done: (m['done'] as bool?) ?? false,
    name: m['name'] as String?,
    ts: (m['ts'] as int?) ?? 0,
  );

  LibBook copyWith({String? title, String? img, List<String>? cats, String? bid, bool? done, int? ts}) =>
      LibBook(aid: aid, title: title ?? this.title, img: img ?? this.img, added: added, cats: cats ?? this.cats, bid: bid ?? this.bid, done: done ?? this.done, name: name, ts: ts ?? this.ts);

  LibBook withName(String? name, {int? ts}) => LibBook(aid: aid, title: title, img: img, added: added, cats: cats, bid: bid, done: done, name: name, ts: ts ?? this.ts);

  LibBook withoutBid() => LibBook(aid: aid, title: title, img: img, added: added, cats: cats, done: done, name: name, ts: ts);
}

class LibCategory {
  const LibCategory(this.id, this.name, [this.ts = 0]);

  final String id;
  final String name;
  final int ts;
}

/// 网站书架上的一本，[shelf] 是网站的书架分组 0~5。
typedef RemoteBook = ({String bid, String title, String img, int shelf});

/// 把网站书架对到本地，[ops] 是还没推到网站的本地操作（aid → add / remove）：
/// - 网站上有、本地没有、也不是本地刚移出的：加进本地；首次导入时网站书架 2~6 的书放进同名分类（`shelfN`）
/// - 本地同步过（有 bid）、网站上没了、也不是本地刚加入的：说明在网站上被移出了，本地也移出
/// - 网站整个是空的：多半是页面不对，不按它删本地的书
Map<String, LibBook> reconcile(Map<String, LibBook> local, Map<String, RemoteBook> remote, Map<String, String> ops, {
  required int now, bool firstImport = false, bool complete = true, Map<String, int> tomb = const {},
}) {
  final out = <String, LibBook>{};
  for (final stored in local.values) {
    // 首次对当前账号：旧账号的 bid 不能用来判断这本书已从网站移出。
    final b = firstImport ? stored.withoutBid() : stored;
    final r = remote[b.aid];
    if (r != null) {
      out[b.aid] = b.copyWith(bid: r.bid, img: b.img.isEmpty ? r.img : null);
    } else if (b.bid == null || !complete || remote.isEmpty || ops[b.aid] == 'add') {
      out[b.aid] = b;
    }
  }
  for (final MapEntry(key: aid, value: r) in remote.entries) {
    if (out.containsKey(aid) || ops[aid] == 'remove') continue;
    final added = nextSyncTime(now, tomb['lib:$aid'] ?? 0);
    out[aid] = LibBook(aid: aid, title: r.title, img: r.img, added: added, bid: r.bid, cats: firstImport && r.shelf > 0 ? ['shelf${r.shelf}'] : const []);
  }
  return out;
}

/// 网站书架对账移出的书里，上次对账（[since]）之后本机还读过的：要提示一下，可以加回来。
/// 网站不告诉什么时候移出的，只能拿上次对账的时间近似；第一次对账（[since] 为 0）不算。
List<LibBook> removedButRead(Map<String, LibBook> before, Map<String, LibBook> after, {required int since, required int Function(String aid) lastRead}) => [
  if (since > 0)
    for (final b in before.values)
      if (!after.containsKey(b.aid) && lastRead(b.aid) > since) b,
];

/// 加回书架的书：加入时间重新算（比删除的墓碑新，同步不会再删），分类只留还在的，自己起的名字照旧；
/// bid 清掉（网站上可能早就移出了），推到网站、下次对账再拿新的。
LibBook restoredBook(LibBook b, Set<String> cats, int now) =>
    LibBook(aid: b.aid, title: b.title, img: b.img, added: now, cats: [for (final c in b.cats) if (cats.contains(c)) c], done: b.done, name: b.name, ts: now);

Box get _box => Hive.box('session');

/// 不经 Riverpod 的只读查询（网页备份、图片缓存清理时判断哪些要留着）。
class LibraryStore {
  LibraryStore._();

  static Map get _raw => Hive.isBoxOpen('session') ? ((_box.get('lib:books') as Map?) ?? const {}) : const {};

  static bool contains(String aid) => _raw.containsKey(aid);

  static const _patchPrefix = 'lib:bookPatch:';
  static int _patchRevision = 0;
  static bool isBookPatch(String key) => key.startsWith(_patchPrefix);

  static const _revisionField = '_localBookRevision';

  static Map? get(String aid) {
    final base = _raw[aid] as Map?;
    if (base == null) return null;
    final patch = _box.get('$_patchPrefix$aid') as Map?;
    final book = patch != null && patch['base'] == base[_revisionField] ? patch['book'] as Map : base;
    // 旧版导入可能已写入非字符串书名。只修正读出的副本，空标题可由正常快照补回。
    final badTitle = book['title'] is! String;
    final badName = book['name'] != null && book['name'] is! String;
    if (!badTitle && !badName && !book.containsKey(_revisionField)) return book;
    final row = Map.of(book)..remove(_revisionField);
    if (badTitle) row['title'] = '';
    if (badName) row.remove('name');
    return row;
  }

  /// 备份和跨设备快照保持原有完整书架格式。热路径单书查询走 get。
  static Map<String, Map> snapshot() => {for (final aid in aids()) aid: get(aid)!};

  /// 基线内的版本和书籍属于同一个 Hive 帧。进程在写入新基线后、清理旧补丁前退出，旧补丁也不会遮住新基线。
  static Future<void> putMerged(Map<String, Object?> values) async {
    final books = values['lib:books'] as Map?;
    if (books == null) return _box.putAll(values);
    final consumed = <String, Map>{};
    for (final aid in {...aids(), ...books.keys.cast<String>()}) {
      final patch = _box.get('$_patchPrefix$aid') as Map?;
      if (patch != null) consumed[aid] = patch;
    }
    if (consumed.isEmpty) return _box.putAll(values);
    final versioned = Map.of(books);
    for (final e in consumed.entries) {
      final book = books[e.key] as Map?;
      if (book != null) versioned[e.key] = {...book, _revisionField: ((e.value['base'] as int?) ?? 0) + 1};
    }
    await _box.putAll({...values, 'lib:books': versioned});
    // 落盘过程中可能再次改名，只有同一份旧补丁可以回收。
    final obsolete = [for (final e in consumed.entries) if (identical(_box.get('$_patchPrefix${e.key}'), e.value)) '$_patchPrefix${e.key}'];
    if (obsolete.isNotEmpty) await _box.deleteAll(obsolete);
  }

  /// 书架上这本书的显示名称：自己改过名就是改的名字，否则 [fallback]（不在书架上也是 [fallback]）
  static String shown(String aid, String fallback) => (get(aid)?['name'] as String?) ?? fallback;

  static Iterable<String> aids() => _raw.keys.cast<String>();

  static Iterable<String> covers() => aids().map((id) => (get(id)?['img'] as String?) ?? '').where((e) => e.isNotEmpty);

  /// 同步时被移出书架（别的设备删了、网站书架上没了），但本机在那之后还读过的书。主界面看到就提示一下，可以一键加回（[LibraryController.restore]）。
  static final removedElsewhere = ValueNotifier<List<LibBook>>(const []);

  /// 加入网站书架被拒绝（如网站藏书上限已满）时的温和提示，避免用户误以为已同步到网站。
  static final syncNotice = ValueNotifier<String?>(null);

  static void noteRemovedElsewhere(Iterable<LibBook> books) {
    final list = [...removedElsewhere.value];
    for (final b in books) {
      if (!list.any((e) => e.aid == b.aid)) list.add(b);
    }
    if (list.length != removedElsewhere.value.length) removedElsewhere.value = list;
  }
}

class LibraryState {
  const LibraryState(this.books, this.cats);

  final Map<String, LibBook> books;
  final List<LibCategory> cats;
}

/// 本地书架：加入 / 移出先改本地，再排队推到网站；[sync] 拉网站书架对一遍。分类只在本地。
class LibraryController extends Notifier<LibraryState> {
  // 同步合并完会重建这个 provider：放在实例上的话，新实例不知道旧实例还在推送，会同时推一遍
  static bool _syncing = false;
  static LibraryController? _pendingPush;

  static void _finishSync() {
    _syncing = false;
    final pending = _pendingPush;
    _pendingPush = null;
    // 只再跑普通推送。结果未知的 sent / verify 必须等下次拉取网站书架再核对。
    if (pending != null) unawaited(pending._push());
  }

  static int _bgPauseCount = 0;
  static Completer<void>? _bgResumeCompleter;

  static bool get isBackgroundPaused => _bgPauseCount > 0;

  static void pauseBackground() {
    _bgPauseCount++;
    _bgResumeCompleter ??= Completer<void>();
  }

  static void resumeBackground() {
    if (_bgPauseCount > 0 && --_bgPauseCount == 0) {
      _bgResumeCompleter?.complete();
      _bgResumeCompleter = null;
    }
  }

  static void resetBackgroundPause() {
    _bgPauseCount = 0;
    _bgResumeCompleter?.complete();
    _bgResumeCompleter = null;
  }

  @override
  LibraryState build() => _load();

  Object? _baseBooks, _baseCats;
  int _seenRevision = -1;

  void _rememberBase() {
    _baseBooks = _box.get('lib:books');
    _baseCats = _box.get('lib:cats');
    _seenRevision = LibraryStore._patchRevision;
  }

  LibraryState _load() {
    _rememberBase();
    return LibraryState(
      {for (final id in LibraryStore.aids()) id: LibBook.fromMap(LibraryStore.get(id)!)},
      [for (final m in ((_baseCats as List?) ?? const []).cast<Map>()) LibCategory(m['id'] as String, m['name'] as String, (m['ts'] as int?) ?? 0)],
    );
  }

  void _refresh() {
    if (!identical(_baseBooks, _box.get('lib:books')) || !identical(_baseCats, _box.get('lib:cats')) || _seenRevision != LibraryStore._patchRevision) {
      state = _load();
    }
  }

  Future<void> _save(Map<String, LibBook> books, [List<LibCategory>? cats]) async {
    final booksChanged = !identical(books, state.books);
    state = LibraryState(books, cats ?? state.cats);
    final saving = LibraryStore.putMerged({
      if (booksChanged) 'lib:books': {for (final b in books.values) b.aid: b.toMap()},
      if (cats != null) 'lib:cats': [for (final c in cats) {'id': c.id, 'name': c.name, 'ts': c.ts}],
    });
    _rememberBase();
    await saving;
  }

  Future<void> _patch(Map<String, LibBook> changes) async {
    if (changes.isEmpty) return;
    state = LibraryState({...state.books, ...changes}, state.cats);
    _seenRevision = ++LibraryStore._patchRevision;
    try {
      await _box.putAll({
        for (final b in changes.values)
          '${LibraryStore._patchPrefix}${b.aid}': {'base': (LibraryStore._raw[b.aid] as Map)[LibraryStore._revisionField], 'book': b.toMap()},
      });
    } catch (_) {
      LibraryStore._patchRevision++;
      if (ref.mounted) _refresh();
      rethrow;
    }
  }

  Map<String, Map> _ops() => ((_box.get('lib:ops') as Map?) ?? const {}).map((k, v) => MapEntry(k as String, Map.from(v as Map)));

  /// 把操作队列记到 [uid] 名下。队列还属于对过账的旧账号时先清空：旧账号的操作不能发给新账号，
  /// 而换号后在新账号下排的操作要留着。游客（从没对过账）排的操作照常保留。
  /// Hive 在返回前就更新了内存，调用后可以直接读 [_ops]。
  Future<void> _claimOps(String? uid) {
    if (uid == null || _box.get('lib:opsFor') == uid) return Future<void>.value();
    // 老版本无 opsFor 时队列跟随上次导入账号；两者皆空才是首次登录的游客队列。
    final owner = _box.get('lib:opsFor') ?? _box.get('lib:imported');
    // Hive 可在两个帧之间中断：先清旧队列，再交接归属。
    return _box.putAll({if (owner != null && owner != uid) 'lib:ops': <String, Map>{}, 'lib:opsFor': uid});
  }

  String? get _uid => switch (ref.read(sessionProvider)) {
    SessionLoggedIn(:final user) => user.uid,
    _ => null,
  };

  /// 把一个操作并进 [ops]：加了又移（或反过来）且还没推到网站，两个操作抵消（正在推送中的那条不能抵消）。
  /// 移出又加回时返回原来的 bid（书还用它），否则返回 null。
  String? _enqueue(Map<String, Map> ops, String aid, Map op) {
    final prev = ops.remove(aid);
    // 没有 phase 的旧操作也可能已经发出；只有明确还没发过的一对相反操作才抵消。
    if (prev != null && prev['op'] != op['op'] && prev['phase'] == 'queued') {
      return prev['op'] == 'remove' ? prev['bid'] as String? : null;
    }
    ops[aid] = {...op, 'phase': prev == null || prev['phase'] == 'queued' ? 'queued' : 'verify'};
    return null;
  }

  Future<void> _queue(String aid, Map op) async {
    final claiming = _claimOps(_uid);
    final ops = _ops();
    final bid = _enqueue(ops, aid, op);
    final saving = bid != null && state.books[aid] != null ? _save({...state.books, aid: state.books[aid]!.copyWith(bid: bid)}) : Future<void>.value();
    await Future.wait([claiming, saving, _box.put('lib:ops', ops)]);
  }

  Future<void> add(String aid, String title, String img, {List<String> cats = const []}) async {
    _refresh();
    if (state.books.containsKey(aid)) return;
    final now = nextSyncTime(DateTime.now().millisecondsSinceEpoch, SyncMerge.tombs()['lib:$aid'] ?? 0);
    await Future.wait([
      _save({...state.books, aid: LibBook(aid: aid, title: title, img: img, added: now, cats: cats, ts: now)}),
      _queue(aid, {'op': 'add'}),
    ]);
    unawaited(_push());
  }

  Future<void> remove(Iterable<String> aids) async {
    _refresh();
    final books = {...state.books};
    final removed = <String, int>{};
    final uid = _uid;
    final claiming = _claimOps(uid);
    // 首次对账可能只推完部分操作。排队时就隔离旧账号编号，剩下的移出要等当前账号核对。
    final bound = uid != null && _box.get('lib:imported') == uid;
    final ops = _ops();
    for (final aid in aids) {
      final b = books.remove(aid);
      if (b != null) {
        removed['lib:$aid'] = b.added;
        _enqueue(ops, aid, {'op': 'remove', 'bid': bound ? b.bid : null});
      }
    }
    // 先在同一轮事件里提交全部改动，再等落盘；等待期间新增的书不能被旧 books 覆盖。
    await Future.wait([claiming, _save(books), _box.put('lib:ops', ops), SyncMerge.writeWithTombstones(removed.keys, const {}, minimumTimes: removed)]);
    if (removed.isNotEmpty) PageStore.invalidateLooseCount();
    unawaited(_push());
  }

  /// 把同步时被移出的书加回来（见 [LibraryStore.removedElsewhere]），分类和自己起的名字照旧。
  Future<void> restore(List<LibBook> books) async {
    _refresh();
    final now = DateTime.now().millisecondsSinceEpoch;
    final cats = {for (final c in state.cats) c.id};
    final tomb = SyncMerge.tombs();
    final back = [
      for (final b in books)
        if (!state.books.containsKey(b.aid)) restoredBook(b, cats, nextSyncTime(now, tomb['lib:${b.aid}'] ?? 0)),
    ];
    if (back.isEmpty) return;
    // 不走 [_queue]：同步排的「移出」要直接换成「加入」，不能当成本机加了又移、互相抵消（网站上可能早就移出了）
    final claiming = _claimOps(_uid);
    final ops = _ops();
    for (final b in back) {
      ops[b.aid] = {'op': 'add', 'phase': ops.containsKey(b.aid) ? 'verify' : 'queued'};
    }
    await Future.wait([
      claiming,
      _save({...state.books, for (final b in back) b.aid: b}),
      _box.put('lib:ops', ops),
    ]);
    unawaited(_push());
  }

  /// 改显示名称；空的或和原书名一样就恢复原名
  Future<void> rename(String aid, String? name) async {
    _refresh();
    final b = state.books[aid];
    if (b == null) return;
    final n = name?.trim();
    final now = DateTime.now().millisecondsSinceEpoch;
    await _patch({aid: b.withName(n == null || n.isEmpty || n == b.title ? null : n, ts: now)});
  }

  Future<void> setCats(Iterable<String> aids, List<String> cats) {
    _refresh();
    final now = DateTime.now().millisecondsSinceEpoch;
    return _save({...state.books, for (final aid in aids) if (state.books[aid] != null) aid: state.books[aid]!.copyWith(cats: cats, ts: now)});
  }

  /// 打开详情页拿到最新信息时顺手记下（书名、封面、是否完结）。
  Future<void> noteDetail(String aid, {required String title, required String img, required String status}) async {
    _refresh();
    final b = state.books[aid];
    if (b == null) return;
    final next = b.copyWith(title: title, img: img.isEmpty ? null : img, done: status.contains('完'));
    if (next.title != b.title || next.img != b.img || next.done != b.done) await _patch({aid: next});
  }

  Future<void> addCategory(String name) {
    _refresh();
    final now = DateTime.now().millisecondsSinceEpoch;
    return _save(state.books, [...state.cats, LibCategory('c${DateTime.now().microsecondsSinceEpoch}', name, now)]);
  }

  Future<void> renameCategory(String id, String name) {
    _refresh();
    final now = DateTime.now().millisecondsSinceEpoch;
    return _save(state.books, [for (final c in state.cats) c.id == id ? LibCategory(id, name, now) : c]);
  }

  Future<void> reorderCategories(List<LibCategory> cats) {
    _refresh();
    final ids = cats.map((c) => c.id).toSet();
    final current = {for (final c in state.cats) c.id: c};
    return _save(state.books, [for (final c in cats) if (current[c.id] != null) current[c.id]!, ...state.cats.where((c) => !ids.contains(c.id))]);
  }

  /// 删除分类：里面的书不删，只是不再属于它（没有别的分类就回到"默认"）。
  Future<void> deleteCategory(String id) async {
    _refresh();
    final now = DateTime.now().millisecondsSinceEpoch;
    await Future.wait([
      _save(
        {for (final b in state.books.values) b.aid: b.cats.contains(id) ? b.copyWith(cats: b.cats.where((c) => c != id).toList(), ts: now) : b},
        state.cats.where((c) => c.id != id).toList(),
      ),
      Sync.tombstone(['cat:$id']),
    ]);
  }

  bool _prefetching = false;

  bool get _online {
    final s = ref.read(sessionProvider);
    return s is SessionLoggedIn && !s.offline;
  }

  bool _sameAccount(String uid) {
    if (!ref.mounted) return false;
    final s = ref.read(sessionProvider);
    return s is SessionLoggedIn && !s.offline && s.user.uid == uid;
  }

  /// 只推本地排队的操作，不拉网站书架（加入 / 移出后马上调）。
  Future<void> _push() async {
    if (!ref.mounted || !_online) return;
    if (_syncing) {
      _pendingPush = this;
      return;
    }
    final uid = (ref.read(sessionProvider) as SessionLoggedIn).user.uid;
    // 新账号先拉书架建立自己的绑定，不能把旧账号的队列和 bid 发给它。
    if (_box.get('lib:imported') != uid || _box.get('lib:opsFor') != uid) return;
    _syncing = true;
    try {
      await _flush(ref.read(apiProvider), null, uid);
    } finally {
      _finishSync();
    }
  }

  /// 推送排队的操作。[remote] 不为空时据此跳过网站上已经是那样的、补上缺的 bid，并把结果写回 [remote]。
  /// 加入被网站明确拒绝（例如书架满了）：书只留在本地；删除失败、登录失效或网络问题：保留操作，下次重试。
  Future<String?> _flush(Api api, Map<String, RemoteBook>? remote, String uid, {bool complete = true}) async {
    bool ownsQueue() => _sameAccount(uid) && _box.get('lib:opsFor') == uid;
    Map? currentOp(String aid) => (_box.get('lib:ops') as Map?)?[aid] as Map?;
    for (final aid in _ops().keys) {
      if (!ownsQueue()) return null;
      var op = currentOp(aid);
      if (op == null) continue; // 处理前面的请求时，用户可能已撤销这一步。
      final adding = op['op'] == 'add';
      final seen = remote?.containsKey(aid) ?? false;
      final bid = remote?[aid]?.bid ?? op['bid'] as String?;
      if (remote == null && op['phase'] != 'queued') continue; // 上次结果未知，等拉到网站当前状态再决定。
      if (remote == null && !adding && bid == null) continue;
      if (remote != null && !complete && !seen && (!adding || op['phase'] != 'queued')) continue;
      final send = remote == null || adding != seen;
      try {
        if (send) {
          if (op['phase'] == 'queued') {
            op = {...op, 'phase': 'sent'};
            await _box.put('lib:ops', {..._ops(), aid: op});
            if (!ownsQueue()) return null;
            if (!mapEquals(op, currentOp(aid))) continue;
          }
          if (adding) {
            await api.addToBookshelf(aid);
            if (ownsQueue() && mapEquals(op, currentOp(aid))) {
              // 此次创建尚未取得新 bid。否则整库对账可能把上次删除遗留的旧绑定当成刚被移除。
              _refresh();
              final book = state.books[aid];
              if (book?.bid != null) await _patch({aid: book!.withoutBid()});
            }
          } else {
            await api.removeFromBookshelf(bid!);
            remote?.remove(aid);
          }
        }
      } on Wenku8ActionRejectedException catch (e) {
        if (!adding || !_shelfFull.hasMatch(e.message)) return e.toString();
        if (ownsQueue() && mapEquals(op, currentOp(aid))) LibraryStore.syncNotice.value = '网站书架已满（${e.message}），新加的书已保存在本机书架';
      } catch (e) {
        return e.toString();
      }
      if (!ownsQueue()) return null;
      if (mapEquals(op, currentOp(aid))) await _box.put('lib:ops', _ops()..remove(aid));
    }
    return null;
  }

  static final _shelfFull = RegExp(r'(书架|書架|藏书|藏書)(已经|已經|已)?[满滿]|(藏书|藏書|收藏)(数[量目]?|數[量目]?)[已經经]*(达到|達到|超过|超過)(了)?(上限|限制)');
  static const _allShelves = [0, 1, 2, 3, 4, 5];

  List<int> _shelvesForSync(String uid, {required bool fullScan}) {
    if (fullScan) return _allShelves;
    final saved = _box.get('lib:shelves');
    if (saved is Map && saved['uid'] == uid && saved['ids'] is List) {
      final ids = <int>{0};
      for (final item in saved['ids'] as List) {
        if (item is int && item >= 0 && item < 6) ids.add(item);
      }
      return ids.toList()..sort();
    }
    return _allShelves;
  }

  /// 和网站书架同步：首次导入或手动刷新扫全部 6 个书架并记录非空书架编号；后台定时同步仅扫曾经有书的书架（默认仅默认书架 0，减少至 1 次请求）。
  /// 距上次不到 30 分钟时跳过（[force] 除外）。返回出错信息，成功或跳过返回 null；[force]（用户下拉）时跳过也说明原因。
  Future<String?> sync({bool force = false, bool details = true, Duration shelfDelay = const Duration(seconds: 1)}) {
    // 用户下拉时正好有一次同步在跑（比如刚重新连上网站后自动触发的）：等它的结果，不报「正在同步」
    final running = _inflight;
    if (force && running != null) return running;
    final task = _sync(force: force, details: details, shelfDelay: shelfDelay);
    if (_syncing && _inflight == null) {
      _inflight = task;
      task.whenComplete(() {
        if (identical(_inflight, task)) _inflight = null;
      }).ignore();
    }
    return task;
  }

  static Future<String?>? _inflight;

  Future<String?> _sync({required bool force, required bool details, required Duration shelfDelay}) async {
    final s = ref.read(sessionProvider);
    if (s is! SessionLoggedIn) return null;
    if (s.offline) return force ? '现在是离线模式（没连上网站），点顶部的提示重新连接后再下拉' : null;
    if (_syncing) return force ? '正在同步，稍等一下' : null;
    final now = DateTime.now().millisecondsSinceEpoch;
    final owner = _box.get('lib:imported');
    final first = owner != s.user.uid;
    final since = first ? 0 : ((_box.get('lib:sync') as int?) ?? 0);
    if (!first && !force && now - since < 30 * 60 * 1000) return null;
    _syncing = true;
    try {
      // 旧账号的操作不能发送给新账号；换号后在新账号下排的、游客排的照常推送。
      await _claimOps(s.user.uid);
      if (!_sameAccount(s.user.uid)) return null;
      final api = ref.read(apiProvider);
      final remote = <String, RemoteBook>{};
      final bidOwners = <String, String>{};
      final shelvesToScan = [..._shelvesForSync(s.user.uid, fullScan: first || force)];
      final nonEmptyShelves = <int>{0};
      for (var i = 0; i < shelvesToScan.length; i++) {
        final shelf = shelvesToScan[i];
        if (i > 0 && shelfDelay > Duration.zero) await Future<void>.delayed(shelfDelay); // 连续读太快，网站会回 429
        if (!_sameAccount(s.user.uid)) return null;
        final shelfBooks = (await api.bookshelf(shelf, fresh: true)).list;
        if (!_sameAccount(s.user.uid)) return null;
        if (shelfBooks.isNotEmpty) nonEmptyShelves.add(shelf);
        for (final b in shelfBooks) {
          if (bidOwners.putIfAbsent(b.bid, () => b.aid) != b.aid) {
            throw const Wenku8UnexpectedPageException('网站书架编号冲突，已保留本地书架');
          }
          remote.putIfAbsent(b.aid, () => (bid: b.bid, title: b.title, img: b.img, shelf: shelf));
        }
        if (i + 1 == shelvesToScan.length && shelvesToScan.length < _allShelves.length) {
          final missingBook = state.books.values.any((book) => book.bid != null && !remote.containsKey(book.aid));
          final missingOperation = _ops().entries.any((entry) => !remote.containsKey(entry.key) && (entry.value['op'] == 'remove' || entry.value['phase'] != 'queued'));
          if (missingBook || missingOperation) shelvesToScan.addAll(_allShelves.where((id) => !shelvesToScan.contains(id)));
        }
      }
      final complete = shelvesToScan.length == _allShelves.length;
      final flushError = await _flush(api, remote, s.user.uid, complete: complete);
      // 网络期间账号可能已改变，或 WebDAV 已重建书架：旧结果不再对账。
      if (!_sameAccount(s.user.uid)) return null;
      _refresh();
      var cats = state.cats;
      if (first) {
        // 第一次导入：网站书架 2~6 里有书的，建同名分类，书放进去，以后网站上只用默认书架
        final used = remote.values.map((r) => r.shelf).where((n) => n > 0).toSet();
        cats = [...cats, for (final n in used.toList()..sort()) if (!cats.any((c) => c.id == 'shelf$n')) LibCategory('shelf$n', shelfNames[n])];
      }
      final ops = {for (final e in _ops().entries) e.key: e.value['op'] as String};
      final next = reconcile(state.books, remote, ops, now: now, firstImport: first, complete: complete, tomb: SyncMerge.tombs());
      // 网站上被移除的：记下删除，不然别的设备下次同步又把它带回来
      final removed = {for (final b in state.books.values) if (!next.containsKey(b.aid)) 'lib:${b.aid}': b.added};
      final readAfter = removedButRead(state.books, next, since: since, lastRead: ReadingProgress.lastRead);
      await Future.wait([
        _save(next, cats),
        SyncMerge.writeWithTombstones(removed.keys, const {}, minimumTimes: removed),
        _box.putAll({
          'lib:imported': s.user.uid,
          'lib:sync': now,
          'lib:shelves': {'uid': s.user.uid, 'ids': nonEmptyShelves.toList()..sort()},
        }),
      ]);
      if (removed.isNotEmpty) PageStore.invalidateLooseCount();
      LibraryStore.noteRemovedElsewhere(readAfter);
      if (details && _sameAccount(s.user.uid)) unawaited(prefetchDetails());
      return flushError;
    } catch (e) {
      return e.toString();
    } finally {
      _finishSync();
    }
  }

  /// 书架里还没存过详情的书，后台一本本取下来存好（离线也能看简介）；目录由检查更新顺带存。
  /// 网络出问题就停，下次接着取（已有的会跳过）。批量落盘减少大书架反复全表序列化。
  Future<void> prefetchDetails() async {
    if (!_online || _prefetching) return;
    _prefetching = true;
    final pending = <String, ({String title, String img, String status})>{};
    Future<void> flushPending() async {
      if (pending.isEmpty || !ref.mounted) return;
      _refresh();
      final changed = <String, LibBook>{};
      for (final MapEntry(key: aid, value: d) in pending.entries) {
        final b = state.books[aid];
        if (b == null) continue;
        final u = b.copyWith(title: d.title, img: d.img.isEmpty ? null : d.img, done: d.status.contains('完'));
        if (u.title != b.title || u.img != b.img || u.done != b.done) {
          changed[aid] = u;
        }
      }
      pending.clear();
      await _patch(changed);
    }

    try {
      final api = ref.read(apiProvider);
      for (final b in state.books.values.toList()) {
        while (_bgPauseCount > 0 && ref.mounted) {
          final c = _bgResumeCompleter;
          if (c == null) break;
          await c.future;
        }
        if (!ref.mounted || !_online) break;
        if (api.hasDetail(b.aid)) continue;
        final d = await runInBackground(() => api.detail(b.aid));
        pending[b.aid] = (title: d.title, img: d.imgUrl, status: d.status);
        if (pending.length >= 8) await flushPending();
      }
    } catch (_) {
    } finally {
      await flushPending();
      _prefetching = false;
    }
  }
}

final libraryProvider = NotifierProvider<LibraryController, LibraryState>(LibraryController.new);

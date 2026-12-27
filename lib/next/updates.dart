import 'package:battery_plus/battery_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

import '../data/wenku8/wenku8_client.dart';
import '../data/wenku8/wenku8_exceptions.dart';
import 'app_prefs.dart';
import 'data.dart';
import 'library.dart';
import 'net_state.dart';
import 'progress.dart';
import 'read_state.dart';
import 'session.dart' show accessDenied, friendlyError, isCloudflare;
import 'volumes.dart';
import 'sync_validation.dart';

class UpdateEntry {
  const UpdateEntry({required this.aid, required this.title, required this.img, required this.chapter, required this.cid, required this.time});

  final String aid;
  final String title;
  final String img;
  final String chapter;
  final String cid;
  final DateTime time;
}

/// 书架更新追踪：对比每本书上次看到的目录，新增的章节记入"更新"列表。
class UpdateStore {
  UpdateStore._();

  static Box get _box => Hive.box('session');

  // 列表按发现时间倒序；旧版本可能在不同轮次重复写入同一章。
  static Iterable<Map> _distinctChapters(Iterable<Map> rows) sync* {
    final seen = <(String, String)>{};
    for (final e in rows) {
      if (seen.add((e['aid'] as String, e['cid'] as String))) yield e;
    }
  }

  static Iterable<Map> get _rows => _distinctChapters(validRows(_box.get('updates'), validUpdate));

  static List<UpdateEntry> feed() => _rows.map((e) {
    return UpdateEntry(aid: e['aid'] as String, title: e['title'] as String, img: e['img'] as String, chapter: e['chapter'] as String, cid: e['cid'] as String, time: DateTime.fromMillisecondsSinceEpoch(e['time'] as int));
  }).toList();

  static int get lastCheck => (_box.get('updates:check') as int?) ?? 0;

  /// 上次打开"更新"页的时间，比它新的条目显示为未读。
  static int get lastSeen => (_box.get('updates:seen') as int?) ?? 0;

  static Future<void> markSeen() => _box.put('updates:seen', DateTime.now().millisecondsSinceEpoch);

  static int unread() {
    final seen = lastSeen;
    return _rows.where((e) => ((e['time'] as int?) ?? 0) > seen).length;
  }

  /// 这本书最近一次发现更新的时间（毫秒），没有为 0。
  static int updatedAt(String aid) => (_box.get('updates:at:$aid') as int?) ?? 0;

  static Map get _known => (_box.get('updates:known') as Map?) ?? {};

  static Future<void> save(Map<String, int> known, List<Map> feed, {required Map<String, int> at, bool completed = true}) => _box.putAll({
    'updates:known': known,
    'updates': _distinctChapters(feed).take(300).toList(),
    if (completed) 'updates:check': DateTime.now().millisecondsSinceEpoch,
    for (final e in at.entries) 'updates:at:${e.key}': e.value,
  });

  /// 用原来的 vols:aid 作为 CID 基准，和本书发现的动态、章数一起提交。
  /// 动态排在基准之前，即使写磁盘时中断，重查也只会遇到可去重的旧动态。
  static Future<void> _commitBook(String aid, int? before, int count, List<Map> additions, Map<String, Object> catalogue) async {
    final writes = <String, Object>{};
    if (additions.isNotEmpty) {
      final rows = _distinctChapters([...additions.reversed, ..._rows]).toList();
      final order = {for (final (i, row) in rows.indexed) row: i};
      rows.sort((a, b) {
        final byTime = (b['time'] as int).compareTo(a['time'] as int);
        return byTime != 0 ? byTime : order[a]!.compareTo(order[b]!);
      });
      writes['updates'] = rows.take(300).toList();
      writes['updates:at:$aid'] = additions.first['time'] as int;
    }
    if (before != count && _known[aid] == before) writes['updates:known'] = (knownCounts()..[aid] = count);
    writes.addAll(catalogue);
    if (writes.isNotEmpty) await _box.putAll(writes);
  }

  /// 只存基准，不算检查完成。
  static Future<void> saveBaseline(Map<String, int> known) => _box.put('updates:known', known);

  static Map<String, int> knownCounts() => _known.map((k, v) => MapEntry(k as String, v as int));

  /// 上次检查时这本书的总章数（书架每本书都要查，不复制整张表）
  static int known(String aid) => (_known[aid] as int?) ?? 0;

  /// 打开详情页或分卷页拿到最新目录时顺手刷新这本书的已知总章数，避免读完最新章回到书架仍挂着旧未读角标。
  static Future<void> noteKnownCount(String aid, int count) async {
    if (!LibraryStore.contains(aid) || count <= 0 || known(aid) >= count) return;
    final next = knownCounts()..[aid] = count;
    await _box.put('updates:known', next);
  }
}

class UpdateProgress {
  const UpdateProgress({this.done = 0, this.total = 0, this.running = false, this.error, this.errorObject});

  final int done;
  final int total;
  final bool running;
  final String? error;

  /// 触发中止或失败的原始异常对象（例如 Cloudflare 异常），便于界面据此给出"去验证"等快捷操作。
  final Object? errorObject;
}

class UpdateController extends Notifier<UpdateProgress> {
  UpdateController({this.offline = isOffline});

  final Future<bool> Function() offline;
  void refreshDisplay() => ref.notifyListeners();

  static const _maxConsecutiveErrors = 3;

  CancelToken? _cancelToken;
  bool _cancelled = false;

  @override
  UpdateProgress build() {
    ref.onDispose(() {
      _cancelled = true;
      _cancelToken?.cancel('disposed');
    });
    return const UpdateProgress();
  }

  /// 手动取消正在进行的批量更新检查，并立即取消在途请求。
  void cancel() {
    if (!state.running) return;
    _cancelled = true;
    _cancelToken?.cancel('已取消检查更新');
  }

  /// 自动检查是否该跑了：设了"不自动"、没到间隔、不在 Wi-Fi / 没充电（设置里勾了限制时）都不跑。手动检查不受这些限制。
  Future<bool> _autoAllowed() async {
    final hours = AppPrefs.read(P.updInterval, 1);
    if (hours == 0) return false;
    if (UpdateStore.lastCheck != 0 && DateTime.now().millisecondsSinceEpoch - UpdateStore.lastCheck < hours * 3600 * 1000) return false;
    if (kIsWeb) return true;
    try {
      if (AppPrefs.read(P.updWifi, false) && !await onWifi()) return false;
      if (AppPrefs.read(P.updCharging, false)) {
        final b = await Battery().batteryState;
        if (b != BatteryState.charging && b != BatteryState.full) return false;
      }
    } catch (_) {} // 查不出来就当满足，别让更新一直不跑
    return true;
  }

  /// 同步筛选时复用本轮设置和章数基准。逐本请求前仍会重读最新基准。
  Map<String, LibBook> _booksToCheck(Set<String>? only) {
    final all = ref.read(libraryProvider).books.values;
    final skipDone = AppPrefs.read(P.updSkipDone, false);
    final skipNotStarted = AppPrefs.read(P.updSkipNotStarted, false);
    final skipUnread = AppPrefs.read(P.updSkipUnread, false);
    final firstRun = only == null && UpdateStore.lastCheck == 0;
    late final known = UpdateStore._known.cast<String, int>();
    late final include = AppPrefs.readList(P.updInclude).toSet();
    late final exclude = AppPrefs.readList(P.updExclude).toSet();

    bool wanted(LibBook b) {
      if (skipDone && b.done) return false;
      if (only != null) {
        if (!only.contains(b.aid)) return false;
      } else {
        if (firstRun && known.containsKey(b.aid)) return false;
        if (include.isNotEmpty && !b.cats.any(include.contains)) return false;
        if (exclude.isNotEmpty && b.cats.any(exclude.contains)) return false;
      }

      late final read = ReadState.readView(b.aid);
      if (skipNotStarted && ReadingProgress.of(b.aid) == null && read.isEmpty) return false;
      if (!skipUnread) return true;
      final total = known[b.aid] ?? 0;
      if (total <= 0) return true;
      final vols = Volumes.of(b.aid);
      return vols.isEmpty ? read.length >= total : vols.every((v) => v.textCids.every(read.contains));
    }

    return {for (final b in all) if (wanted(b)) b.aid: b};
  }

  static bool _shouldAbortImmediately(Object err) => isCloudflare(err) || accessDenied(err) || (err is Wenku8HttpException && err.status == 429);

  /// 检查本地书架里的书。第一次只记录当前章节数作为基准，不产生更新。
  /// [force] 为 false 是自动检查（要看间隔和网络限制）；[only] 只检查这几本（检查某个分类）。
  /// 遇 Cloudflare 拦截或 HTTP 429 立即中止并上抛至错误状态；连续 3 次网络错误自动熔断；支持 [cancel] 手动取消。
  Future<void> refresh({bool force = true, Set<String>? only}) async {
    if (state.running) return;
    final cancelToken = _cancelToken = CancelToken();
    _cancelled = false;
    var done = 0;
    var total = 0;
    state = const UpdateProgress(running: true);
    try {
      if (!force && !await _autoAllowed()) return;
      if (!ref.mounted || cancelToken.isCancelled) return;
      if (!kIsWeb && await offline()) {
        if (ref.mounted && force) state = const UpdateProgress(error: '当前处于离线状态，无法检查更新');
        return;
      }
      if (!ref.mounted || cancelToken.isCancelled) return;
      final books = _booksToCheck(only);
      var succeeded = 0;
      var consecutiveErrors = 0;
      var circuitBroken = false;
      Object? lastErr;
      total = books.length;
      state = UpdateProgress(running: true, total: total);
      // 逐本检查并提交。遇 CF/429 立即中止，连续 3 次网络错误自动熔断。
      for (final e in books.entries) {
        if (!ref.mounted) return;
        if (_cancelled || cancelToken.isCancelled) break;
        try {
          if (!LibraryStore.contains(e.key)) {
            done++;
            continue;
          }
          final before = UpdateStore._known[e.key] as int?;
          final oldCids = {for (final v in Volumes.of(e.key)) ...v.cids};
          final api = ref.read(apiProvider);
          final cat = await runInBackground(() => api.catalogue(e.key, fresh: true, cancelToken: cancelToken));
          if (!ref.mounted) return;
          if (cancelToken.isCancelled) break;
          if (!LibraryStore.contains(e.key)) {
            done++;
            continue;
          }
          Volumes.validateCatalogue(e.key, cat);
          final chapters = cat.expand((v) => v.chapters).toList();
          final fresh = <Map>[];
          if (before != null) {
            final now = DateTime.now().millisecondsSinceEpoch;
            final additions = oldCids.isEmpty ? chapters.skip(before) : chapters.where((c) => !oldCids.contains(c.cid));
            late final recorded = {for (final row in UpdateStore._rows) if (row['aid'] == e.key) row['cid']};
            for (final c in additions) {
              if (!recorded.add(c.cid)) continue;
              fresh.add({'aid': e.key, 'title': e.value.title, 'img': e.value.img, 'chapter': c.title, 'cid': c.cid, 'time': now});
            }
          }
          await Volumes.saveCatalogue(e.key, cat, commit: (rows) => UpdateStore._commitBook(e.key, before, chapters.length, fresh, rows));
          if (!ref.mounted) return;
          consecutiveErrors = 0;
          succeeded++;
        } catch (err) {
          if (!ref.mounted) return;
          if (_cancelled || (err is DioException && err.type == DioExceptionType.cancel)) break;
          if (_shouldAbortImmediately(err)) rethrow;
          lastErr = err;
          consecutiveErrors++;
          if (consecutiveErrors >= _maxConsecutiveErrors) {
            done++;
            circuitBroken = true;
            break;
          }
        }
        done++;
        state = UpdateProgress(running: true, done: done, total: total);
      }

      if (!ref.mounted) return;
      if (_cancelled || cancelToken.isCancelled) {
        state = UpdateProgress(done: done, total: total);
        return;
      }
      if (circuitBroken) {
        state = UpdateProgress(done: done, total: total, error: '连续多次网络错误，已中止检查：${friendlyError(lastErr!)}', errorObject: lastErr);
        return;
      }
      if (books.isNotEmpty && succeeded == 0 && lastErr != null) {
        state = UpdateProgress(done: done, total: total, error: '检查更新失败：${friendlyError(lastErr)}', errorObject: lastErr);
        return;
      }
      final latest = UpdateStore.knownCounts()..removeWhere((aid, _) => !LibraryStore.contains(aid));
      await UpdateStore.save(latest, UpdateStore._rows.toList(), at: {});
      if (!ref.mounted) return;
      state = UpdateProgress(done: done, total: total);
    } catch (e) {
      if (!ref.mounted) return;
      state = UpdateProgress(done: done, total: total, error: friendlyError(e), errorObject: e);
    } finally {
      if (identical(_cancelToken, cancelToken)) {
        _cancelToken = null;
        if (ref.mounted && state.running) state = UpdateProgress(done: done, total: total);
      }
    }
  }
}

final updateProvider = NotifierProvider<UpdateController, UpdateProgress>(UpdateController.new);

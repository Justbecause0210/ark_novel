import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

import '../data/wenku8/wenku8_client.dart';
import '../models/content.dart';
import 'app_prefs.dart';
import 'bangumi.dart';
import 'cache.dart';
import 'cover_trim.dart';
import 'data.dart';
import 'image_cache.dart';
import 'library.dart';
import 'sync_validation.dart';
import 'unlock.dart';
import 'volumes.dart';

/// 书架上一叠书露出后面几卷的边：卷数越多露得越多（0~3 条）
int stackEdges(int count) => count <= 1 ? 0 : (count <= 4 ? 1 : (count <= 9 ? 2 : 3));

/// 取卷封面：一次只取一卷，新请求的先取（刚滑到眼前的），从网上取的之间隔一会儿，免得被限流。
/// 插图章节缓存过就直接用缓存，不联网；从网上取到的正文也顺手存进缓存。网络出问题就先停下，下次再说。
class VolumeCoverQueue {
  VolumeCoverQueue(this._ref);

  final Ref _ref;
  final _queue = <(String, String)>{};
  final _bg = <(String, String)>{}; // 后台慢慢取的，排在眼前要看的后面
  Future<void>? _pumping;
  static const _maxFailures = 3;
  static const _failureGap = Duration(milliseconds: 1500);
  static const _maxBgmConcurrent = 2;
  static const _sessionCap = 512;
  final _bgmTried = <(String, String)>{}; // 这次运行里已经按 Bangumi 补过（或者对不上）的卷
  final _bgmRequested = <(String, String, String?)>{}; // 只记排队或补图中的显式请求，按请求顺序去重
  final _bgmFilling = <String>{};
  final _bgmQueue = <String>{};
  var _bgmRunning = 0;
  final _bgmFailed = <String>{}; // 连不上 Bangumi、图下不下来的书，这次运行不再试
  final _emptyTried = <(String, String, String?)>{}; // 之前记成 '' 但现在有插图章的卷，每个插图 cid 重抓一次
  final _tempCovers = <(String, String), String>{}; // 文库图床/章节拉取失败时临时用 Bangumi 兜底（不落库，恢复后换回原站）
  final _tempRequested = <(String, String)>{}; // 需要临时兜底的卷（(aid, '') 表示整本书缺目录时的兜底）
  final _tempTried = <(String, String)>{};
  final _tempFilling = <String>{};
  final _tempQueue = <String>[];
  var _tempRunning = 0;
  final _officialTried = <(String, String, String?)>{}; // 原站按书、卷名与插图 cid 去重，换章后仍可入队
  final _failedUrls = <String>{}; // 本轮实际下载失败的封面地址（如旧缓存没命中或站点小封面被拦），刷新或重启后清空重试
  bool _netBlocked = false; // 连着几本失败时先熔断，本轮直接走 Bangumi 兜底；刷新或下次启动再试原站
  int _bgPauseCount = 0;

  static bool _addBounded<T>(Set<T> set, T value) {
    final added = set.add(value);
    while (set.length > _sessionCap) {
      set.remove(set.first);
    }
    return added;
  }

  static void _putBounded<K, V>(Map<K, V> map, K key, V value) {
    map.remove(key);
    map[key] = value;
    while (map.length > _sessionCap) {
      map.remove(map.keys.first);
    }
  }

  /// 清理长会话积累的辅助去重集合（保留活跃临时兜底封面），防止内存无限增长。
  void evictSessionCaches() {
    _bgmTried.clear();
    _bgmRequested.clear();
    _bgmFailed.clear();
    _emptyTried.clear();
    _tempRequested.clear();
    _tempTried.clear();
    _officialTried.clear();
    _failedUrls.clear();
  }

  bool get isBackgroundPaused => _bgPauseCount > 0;

  void pauseBackground() {
    _bgPauseCount++;
  }

  void resumeBackground() {
    if (_bgPauseCount > 0 && --_bgPauseCount == 0) {
      if (_bg.isNotEmpty || _queue.isNotEmpty) Future.microtask(_pump);
      if (_bgmQueue.isNotEmpty) Future.microtask(_pumpBangumi);
      if (_tempQueue.isNotEmpty) Future.microtask(_pumpTemp);
    }
  }

  /// 后台把这些书在书架上显示的封面（第一卷的）取下来（打开 App、同步完书架后调用）。其他卷不常看，打开卷册页时再取。
  /// 若之前有书因文库失败临时用了 Bangumi 兜底，重新调用时会再尝试恢复原站封面（恢复前继续显示临时封面不闪烁）。
  Future<void> prefetchAll(Iterable<String> aids) {
    final hadFailed = _failedUrls.isNotEmpty;
    _netBlocked = false;
    _officialTried.clear();
    _tempTried.clear();
    _tempQueue.clear();
    _bgmFailed.clear();
    _failedUrls.clear();
    // 沿用 Volumes.of 的校验，只读首个有效卷，避免整架扫描时复制所有章节并挤掉常用卷缓存。
    late final box = Hive.box('session');
    for (final aid in aids) {
      final first = validRows(box.get('vols:$aid'), validVolume).firstOrNull;
      if (first == null) continue;
      final title = first['t'] as String;
      final covers = box.get('vcover2:$aid') as Map?;
      if (covers?[title] != null) continue; // 空串也表示已经尝试过。
      _addBounded(_officialTried, (aid, title, first['i'] as String?));
      final key = (aid, title);
      if (!_queue.contains(key)) _bg.add(key);
    }
    if (hadFailed) Volumes.changes.value++;
    return Future.microtask(_pump);
  }

  /// 图片控件加载某张书架封面失败时通知：临时改用 Bangumi 兜底，直到下次刷新或重启再试原站。
  void reportCoverFailed(String aid, String url, {String? volumeTitle}) {
    final clean = splitCrop(url).url;
    if (clean.isEmpty || clean.contains('bgm.tv') || !LibraryStore.contains(aid)) return;
    final title = volumeTitle ?? Volumes.of(aid).firstOrNull?.title ?? '';
    final added = _addBounded(_failedUrls, clean);
    if (!added && _tempCovers.containsKey((aid, title))) return;
    _requestTemp(aid, title);
  }

  /// 没加入书架的书退出详情页时：不再取它的封面，删掉挑封面时下载的图（插图章节的前几张）和封面记录，下次打开再取。
  Future<void> forget(String aid) async {
    _queue.removeWhere((e) => e.$1 == aid);
    _bg.removeWhere((e) => e.$1 == aid);
    _tempQueue.remove(aid);
    _bgmQueue.remove(aid);
    _bgmFailed.remove(aid);
    _bgmTried.removeWhere((k) => k.$1 == aid);
    _bgmRequested.removeWhere((k) => k.$1 == aid);
    _emptyTried.removeWhere((k) => k.$1 == aid);
    _tempCovers.removeWhere((k, _) => k.$1 == aid);
    _tempRequested.removeWhere((k) => k.$1 == aid);
    _tempTried.removeWhere((k) => k.$1 == aid);
    _officialTried.removeWhere((k) => k.$1 == aid);
    final store = _ref.read(imageStoreProvider);
    for (final v in Volumes.of(aid)) {
      if (v.illus == null || Volumes.cover(aid, v.title) == null) continue;
      final content = await ChapterCache.get(aid, v.illus!);
      if (content != null) await store.remove(content.images.take(_checked));
    }
    await Volumes.forgetCovers(aid);
  }

  /// 一卷的封面；这卷没有插图（比如短篇集）或者还没取到时用书的高清封面（第一卷的）。
  String volCover(String aid, Vol v, String fallback) {
    final url = get(aid, v);
    if (url != null) return url;
    // 受限书可能由首卷兜底触发整书补图。只在这里记目标，避免 bookCover 抢占顺序。
    if (_pendingCover(aid, v.title)) _addBounded(_bgmRequested, (aid, v.title, v.illus));
    return bookCover(aid, fallback);
  }

  bool _pendingCover(String aid, String title) => _queue.contains((aid, title)) || _bgmQueue.contains(aid) || _bgmFilling.contains(aid);

  /// 这卷的封面，还没取过就排队去取（返回 null，若文库失败则返回临时 Bangumi 兜底）；没有插图、不在书架上的书也返回 null（只用网站的封面）。
  String? get(String aid, Vol v) {
    if (!LibraryStore.contains(aid)) return null;
    final url = Volumes.cover(aid, v.title);
    if (url != null) {
      if (url.isNotEmpty) {
        if (_failedUrls.contains(splitCrop(url).url)) {
          final temp = _tempCovers[(aid, v.title)];
          if (temp == null) _requestTemp(aid, v.title);
          if (temp != null) _ref.read(imageStoreProvider).allowAutoSr(temp);
          return temp;
        }
        _tempCovers.remove((aid, v.title));
        _ref.read(imageStoreProvider).allowAutoSr(url);
        return url;
      }
      if (v.illus != null && !_netBlocked && _addBounded(_emptyTried, (aid, v.title, v.illus)) && !_queue.contains((aid, v.title))) {
        _queue.add((aid, v.title));
        Future.microtask(_pump);
      }
      if (!_bgmTried.contains((aid, v.title))) _enqueueBangumi(aid);
      return null;
    }
    final temp = _tempCovers[(aid, v.title)];
    if (_netBlocked) {
      if (temp == null) _requestTemp(aid, v.title);
    } else if ((_bg.remove((aid, v.title)) || _addBounded(_officialTried, (aid, v.title, v.illus))) && !_queue.contains((aid, v.title))) {
      _queue.add((aid, v.title));
      Future.microtask(_pump);
    }
    if (temp != null) {
      _ref.read(imageStoreProvider).allowAutoSr(temp);
      return temp;
    }
    return null;
  }

  /// 本地记着的某卷封面（失败过的换成临时兜底），没有就返回 null。只读，不排队补图。
  String? _cachedVol(String aid, String? title, Object? covers) {
    final url = covers is Map ? covers[title] : null;
    if (url is String && url.isNotEmpty && !_failedUrls.contains(splitCrop(url).url)) return url;
    return _tempCovers[(aid, title ?? '')];
  }

  /// 缩略图预热只需第一卷的名字，无需复制章节列表或启动补图任务。
  String cachedBookCover(String aid, String fallback) {
    if (!LibraryStore.contains(aid)) return fallback;
    final box = Hive.box('session');
    final rows = box.get('vols:$aid');
    final first = rows is List ? rows.firstOrNull : null;
    final title = first is Map ? first['t'] : null;
    return _cachedVol(aid, title is String ? title : null, box.get('vcover2:$aid')) ?? fallback;
  }

  /// [volCover] 的只读版：不排队补图也不联网，缺的卷和 [volCover] 一样用书的封面代替。
  /// 书架上不在当前页的一叠书用它，翻过去变成当前页时两边取到的是同一张图，不会先显示别的再换。
  String cachedVolCover(String aid, String volTitle, String fallback) {
    if (!LibraryStore.contains(aid)) return fallback;
    return _cachedVol(aid, volTitle, Hive.box('session').get('vcover2:$aid')) ?? cachedBookCover(aid, fallback);
  }

  /// 卷册模式一叠书后面露边的几卷（条数同 [stackEdges]）的本地封面，用来提前解码。只读，不排队补图。
  List<String> cachedStackBehindCovers(String aid, String fallback) {
    if (!LibraryStore.contains(aid)) return const [];
    final rows = Hive.box('session').get('vols:$aid');
    if (rows is! List) return const [];
    final titles = [
      for (final r in rows)
        if (r is Map && r['t'] is String) r['t'] as String,
    ];
    return [for (final t in titles.skip(1).take(stackEdges(titles.length))) cachedVolCover(aid, t, fallback)];
  }

  /// 书的封面：第一卷的卷封面（高清）；没有卷信息、还没取到、没插图时用 [fallback]（网站的小封面），文库被拦时临时用 Bangumi 兜底。
  String bookCover(String aid, String fallback) {
    final vols = Volumes.of(aid);
    final url = vols.isEmpty ? null : get(aid, vols.first);
    if (url != null) return url;
    if (vols.isEmpty && LibraryStore.contains(aid)) {
      final temp = _tempCovers[(aid, '')];
      if (temp != null) {
        _ref.read(imageStoreProvider).allowAutoSr(temp);
        return temp;
      }
      if (_netBlocked) _requestTemp(aid, '');
    }
    if (LibraryStore.contains(aid)) _ref.read(imageStoreProvider).allowAutoSr(fallback);
    return fallback;
  }

  Future<void> _pump() => _pumping ??= _runPump().whenComplete(() {
    _pumping = null;
    _bgmRequested.removeWhere((k) => !_pendingCover(k.$1, k.$2));
  });

  bool _unchanged(String aid, Vol original, String? url) {
    if (!LibraryStore.contains(aid) || Volumes.cover(aid, original.title) != url || Volumes.isManualCover(aid, original.title)) return false;
    final latest = Volumes.of(aid).where((v) => v.title == original.title).firstOrNull;
    return latest != null && latest.illus == original.illus;
  }

  Future<void> _runPump() async {
    var failures = 0;
    // 单本出错就跳过并尝试临时用 Bangumi 兜底；连着几本都出错多半是网络问题或被限流，先停并把队列里剩余的排入受控 Bangumi 兜底队列
    Future<void> skip(String aid, String title) async {
      _requestTemp(aid, title);
      if (++failures >= _maxFailures) {
        _netBlocked = true;
        final rest = [..._queue, ..._bg];
        _queue.clear();
        _bg.clear();
        for (final (qAid, qTitle) in rest) {
          _requestTemp(qAid, qTitle);
        }
        Volumes.changes.value++;
      } else {
        await Future<void>.delayed(_failureGap);
      }
    }

    while (_queue.isNotEmpty || _bg.isNotEmpty) {
      if (_queue.isEmpty && _bgPauseCount > 0) break;
      final pending = _queue.isNotEmpty ? _queue : _bg;
      final key = _queue.isNotEmpty ? pending.last : pending.first;
      pending.remove(key);
      final (aid, title) = key;
      final v = Volumes.of(aid).where((v) => v.title == title).firstOrNull;
      final existing = Volumes.cover(aid, title);
      if (v == null || (existing != null && (existing.isNotEmpty || v.illus == null)) || Volumes.isManualCover(aid, title)) continue;
      if (v.illus == null) {
        await Volumes.setCover(aid, title, '');
        _enqueueBangumi(aid);
        continue;
      }
      var content = await ChapterCache.get(aid, v.illus!);
      if (content != null && content.images.isEmpty) content = null;
      if (content == null) {
        final ticket = ChapterCache.ticket(aid, v.illus!);
        try {
          content = await runInBackground<Future<Content>>(() => _ref.read(apiProvider).chapter(aid, v.illus!));
        } on ChapterLockedException {
          // 受限书：哪一卷的插图都取不到，不用一卷一卷去试；没取过的都记成没插图，再一次按卷号从 Bangumi 补上
          if (!_unchanged(aid, v, existing)) continue;
          await Volumes.setCovers(aid, {
            for (final x in Volumes.of(aid)) if (Volumes.cover(aid, x.title) == null && !Volumes.isManualCover(aid, x.title)) x.title: '',
          });
          _queue.removeWhere((e) => e.$1 == aid);
          _bg.removeWhere((e) => e.$1 == aid);
          _enqueueBangumi(aid);
          continue;
        } catch (_) {
          await skip(aid, title);
          continue;
        }
        if (content.images.isNotEmpty) await ChapterCache.put(aid, v.illus!, content, ticket: ticket);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
      }
      final String url;
      try {
        url = await _trimmed(await chooseCover(content.images, _size));
      } catch (_) {
        await skip(aid, title);
        continue;
      }
      failures = 0;
      if (!_unchanged(aid, v, existing)) continue;
      _tempCovers.remove((aid, title));
      _tempCovers.remove((aid, ''));
      await Volumes.setCover(aid, title, url);
      if (url.isEmpty) _enqueueBangumi(aid);
      await _dropSkipped(aid, v, content.images);
    }
  }

  /// 挑封面时下载了又没选上的图（插图章节开头的横版跨页，一张几百 KB）删掉，只留封面；以后打开插图章节再下。
  /// 下载过离线缓存的书不删，离线时还要看。
  Future<void> _dropSkipped(String aid, Vol v, List<String> images) async {
    if (ChapterCache.offline(aid)) return;
    final cover = splitCrop(Volumes.cover(aid, v.title) ?? '').url;
    await _ref.read(imageStoreProvider).remove(images.take(_checked).where((u) => u != cover));
  }

  /// 以前挑封面时留下的这种图删一遍（只做一次）
  Future<void> dropSkippedOnce(Iterable<String> aids) async {
    final box = Hive.box('session');
    if (box.get('coverSkipDropped') == true) return;
    for (final aid in aids) {
      for (final v in Volumes.of(aid)) {
        if (v.illus == null || Volumes.cover(aid, v.title) == null) continue;
        final content = await ChapterCache.get(aid, v.illus!);
        if (content != null) await _dropSkipped(aid, v, content.images);
      }
    }
    await box.put('coverSkipDropped', true);
  }

  void _requestTemp(String aid, String title) {
    if (!LibraryStore.contains(aid)) return;
    _addBounded(_tempRequested, (aid, title));
    if (_tempTried.contains((aid, title)) || _bgmFailed.contains(aid)) return;
    if (_tempFilling.contains(aid) || _tempQueue.contains(aid)) return;
    _tempQueue.add(aid);
    Future.microtask(_pumpTemp);
  }

  void _pumpTemp() {
    if (_bgPauseCount > 0) return;
    while (_tempRunning < _maxBgmConcurrent && _tempQueue.isNotEmpty) {
      final aid = _tempQueue.removeAt(0);
      if (_bgmFailed.contains(aid) || _tempFilling.contains(aid)) continue;
      _tempRunning++;
      _fillTempFromBangumi(aid).whenComplete(() {
        _tempRunning--;
        if (_tempQueue.isNotEmpty) Future.microtask(_pumpTemp);
      });
    }
  }

  /// 有插图但文库暂时被拦/取图失败时，用 Bangumi 封面临时兜底：只放内存里，不写入 `vcover2`，网络恢复后会自动换回原站高清封面。
  Future<void> _fillTempFromBangumi(String aid) async {
    if (_bgmFailed.contains(aid) || !_tempFilling.add(aid)) return;
    if (BangumiCovers.bookTitle(aid) == null) {
      _tempFilling.remove(aid);
      return;
    }
    var changed = false;
    try {
      final s = await _ref.read(bangumiProvider).series(aid);
      while (true) {
        final vols = Volumes.of(aid);
        final targets = {
          for (final (a, t) in _tempRequested)
            if (a == aid && _addBounded(_tempTried, (a, t))) t,
        };
        if (targets.isEmpty || s == null) break;
        final titles = [for (final v in vols) v.title];
        final matched = titles.isEmpty ? const <String, String>{} : {...matchExtraCovers(titles, s), ...matchVolumeCovers(titles, s.vols)};
        for (final title in targets) {
          final saved = title.isEmpty ? null : Volumes.cover(aid, title);
          if (saved != null && !_failedUrls.contains(splitCrop(saved).url)) continue;
          final img = title.isEmpty ? s.vols.firstOrNull?.img : matched[title];
          if (img == null || img.isEmpty) continue;
          final url = await _trimmed(img);
          final latest = title.isEmpty ? null : Volumes.cover(aid, title);
          if (latest != null && !_failedUrls.contains(splitCrop(latest).url)) continue;
          if (_tempCovers[(aid, title)] != url) {
            _putBounded(_tempCovers, (aid, title), url);
            changed = true;
          }
        }
      }
    } catch (_) {
      _addBounded(_bgmFailed, aid);
    } finally {
      _tempFilling.remove(aid);
      if (changed) Volumes.notifyAid(aid);
    }
  }

  void _enqueueBangumi(String aid) {
    if (_bgmFailed.contains(aid) || _bgmFilling.contains(aid) || !_bgmQueue.add(aid)) return;
    Future.microtask(_pumpBangumi);
  }

  void _pumpBangumi() {
    if (_bgPauseCount > 0) return;
    while (_bgmRunning < _maxBgmConcurrent && _bgmQueue.isNotEmpty) {
      final aid = _bgmQueue.first;
      _bgmQueue.remove(aid);
      _bgmRunning++;
      _fillFromBangumi(aid).whenComplete(() {
        _bgmRequested.removeWhere((k) => k.$1 == aid && !_pendingCover(aid, k.$2));
        _bgmRunning--;
        if (_bgmQueue.isNotEmpty) Future.microtask(_pumpBangumi);
      });
    }
  }

  // 加载期间界面还会反复请求缺图的卷。每批每卷只查一次本地缓存，未命中不提前联网。
  Future<void> _fillRequestedFromCache(String aid, Map<String, Vol> empty, Map<String, String> matched, Set<String> checked) async {
    for (final request in _bgmRequested.where((r) => r.$1 == aid).toList()) {
      final (_, title, illus) = request;
      final v = empty[title];
      if (v == null || v.illus != illus || !_bgmRequested.remove(request) || !checked.add(title)) continue;
      final img = matched[title];
      if (img == null || img.isEmpty || !_unchanged(aid, v, '')) continue;
      // cached 只读当前显示版本。超分索引还没就绪时，交给 load 选择正确的版本并安排超分。
      if (ImageStore.srSupported && (ImageStore.srAutoEnabled || wantsSr(img))) continue;
      try {
        final store = _ref.read(imageStoreProvider);
        final current = store.decodeGuard(img);
        final bytes = await store.cached(img);
        if (bytes == null || !isValidImageBytes(bytes)) continue;
        final url = await _trimBytes(img, bytes);
        if (!current()) continue;
        if (_unchanged(aid, v, '')) await Volumes.setCover(aid, title, url);
        empty.remove(title);
      } catch (_) {
        // 本地缓存不可读或解码失败时仍按原顺序处理，不触发整书失败冷却。
      }
    }
  }

  /// 没插图的卷（受限书、没有插图章节的卷）去 Bangumi 找封面补上：正卷按卷号，8.5 卷、外传按 [matchExtraCovers]，对不上的不补，有封面的不动。
  /// 哪一卷变成没插图了就来补一次；Bangumi 的结果存在本机，不会每次联网。
  Future<void> _fillFromBangumi(String aid) async {
    if (_bgmFailed.contains(aid) || !_bgmFilling.add(aid)) return;
    if (BangumiCovers.bookTitle(aid) == null) {
      _bgmFilling.remove(aid);
      return;
    }
    try {
      final s = await _ref.read(bangumiProvider).series(aid);
      // 任务内去重不能受 512 项会话缓存淘汰影响，否则超长目录会一直重复扫描。
      final visited = <String>{};
      while (LibraryStore.contains(aid)) {
        final vols = Volumes.of(aid);
        final empty = {
          for (final v in vols)
            if (Volumes.cover(aid, v.title) == '' && visited.add(v.title) && _addBounded(_bgmTried, (aid, v.title))) v.title: v,
        };
        if (empty.isEmpty || s == null) break;
        // 拿所有卷去对（Bangumi 认不出卷号时要按全部正卷的顺序对），只用没插图的那些；正卷之外的（8.5 卷、外传）再按外传对
        final titles = [for (final v in vols) v.title];
        final matched = {...matchExtraCovers(titles, s), ...matchVolumeCovers(titles, s.vols)};
        final checked = <String>{};
        for (final MapEntry(key: title, value: img) in matched.entries) {
          final volume = empty.remove(title);
          if (volume == null || !_unchanged(aid, volume, '')) continue;
          final url = await _trimmed(img);
          if (_unchanged(aid, volume, '')) await Volumes.setCover(aid, title, url);
          // 保留首图和所有联网请求的原顺序，只在两张图之间提前发布已缓存的请求卷。
          if (empty.length > 1 && _bgmRequested.isNotEmpty) await _fillRequestedFromCache(aid, empty, matched, checked);
        }
      }
    } catch (_) {
      if (LibraryStore.contains(aid)) _addBounded(_bgmFailed, aid);
    } finally {
      _bgmFilling.remove(aid);
    }
  }

  /// 有去白边以前挑好的卷封面补做一次（只做一次）：只收白边，不动框的位置；只用本机已有的图，不联网。
  /// 手动框的仍记成手动框的（`#crop=`），关了「自动去白边」就不动它们。
  Future<void> retrimOnce(Iterable<String> aids) async {
    final box = Hive.box('session');
    if (box.get('coverRetrimmed') == true) return;
    final store = _ref.read(imageStoreProvider);
    final manualOn = AppPrefs.read(P.coverTrim, false);
    for (final aid in aids) {
      for (final MapEntry(key: title, value: saved) in Volumes.covers(aid).entries) {
        final manual = Volumes.isManualCover(aid, title);
        if (saved.isEmpty || (manual && !manualOn)) continue;
        final original = Volumes.of(aid).where((v) => v.title == title).firstOrNull;
        final (:url, :crop) = splitCrop(saved);
        final bytes = await store.cached(url);
        if (bytes == null) continue;
        try {
          final from = crop ?? const ui.Rect.fromLTWH(0, 0, 1, 1);
          final px = await CoverPixels.decode(bytes, maxSide: manual ? 1600 : 800);
          final r = await px.trimAsync(from, maxTrim: manual ? 0.15 : 0.1);
          if (r == from || Volumes.cover(aid, title) != saved || Volumes.isManualCover(aid, title) != manual) continue;
          final current = Volumes.of(aid).where((v) => v.title == title).firstOrNull;
          if (current?.illus == original?.illus) await Volumes.setCover(aid, title, withCrop(url, r, auto: !manual));
        } catch (_) {} // 解码不了就保持原样
      }
    }
    await box.put('coverRetrimmed', true);
  }

  /// 自动挑的封面四周有白边（扫描图常有）就记一个裁剪框去掉（`#trim=`，见 [splitCrop]）。只收很窄的一圈，
  /// 白底的封面不会被削掉多少；解码不了就用整张。
  Future<String> _trimmed(String url) async {
    if (url.isEmpty) return url;
    final bytes = await _ref.read(imageStoreProvider).load(url);
    try {
      return await _trimBytes(url, bytes);
    } catch (_) {
      return url;
    }
  }

  static Future<String> _trimBytes(String url, Uint8List bytes) async {
    const full = ui.Rect.fromLTWH(0, 0, 1, 1);
    final px = await CoverPixels.decode(bytes, maxSide: 800);
    final r = await px.trimAsync(full, maxTrim: 0.1);
    return r == full ? url : withCrop(url, r, auto: true);
  }

  /// 图片本来就要显示，下载后存在本机。
  Future<ui.Size> _size(String url) async => imageSize(await _ref.read(imageStoreProvider).load(url));
}

/// 挑封面时最多看插图章节的前几张
const _checked = 4;

/// 从插图章节的图里挑封面：第一张竖着的（宽不超过高）。第一张常常是连书脊、封底一起的横版展开图，就往后找；
/// 前几张都是横的就还用第一张。没有图返回 ''。
Future<String> chooseCover(List<String> images, Future<ui.Size> Function(String url) sizeOf) async {
  for (final url in images.take(_checked)) {
    final s = await sizeOf(url);
    if (s.width <= s.height) return url;
  }
  return images.firstOrNull ?? '';
}

final volumeCoverQueueProvider = Provider<VolumeCoverQueue>(VolumeCoverQueue.new);

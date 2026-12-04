import 'dart:math' as math;

import 'package:dio/dio.dart' show CancelToken, DioException, DioExceptionType;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

import 'data.dart';
import 'library.dart';
import 'session.dart';
import 'stats.dart';
import 'updates.dart';
import 'volumes.dart';

/// 详情与目录本地缓存的短保鲜时间（45s）：刚刷新或书架预取后直接复用，避免短时间内重复拉取 2 次网络请求。
const novelCacheTtl = Duration(seconds: 45);

@visibleForTesting
bool isNovelCacheFresh(String base, String aid, {Duration ttl = novelCacheTtl, DateTime? now}) {
  if (!Hive.isBoxOpen('chapter_index')) return false;
  final box = Hive.box('chapter_index');
  final dTs = (box.get('pt|$base/modules/article/articleinfo.php?id=$aid') as int?) ?? 0;
  final cTs = (box.get('pt|$base/modules/article/reader.php?aid=$aid') as int?) ?? 0;
  if (dTs <= 0 || cTs <= 0) return false;
  final oldest = math.min(dTs, cTs);
  final elapsed = (now ?? DateTime.now()).millisecondsSinceEpoch - oldest;
  return elapsed >= 0 && elapsed < ttl.inMilliseconds;
}

/// 详情 + 目录：存过的先给（不等网络，挂 VPN 时也秒开），缓存过期后再联网取最新的；联网失败而本地有就不报错。
final novelProvider = StreamProvider.autoDispose.family<NovelPage, String>((ref, aid) async* {
  final api = ref.watch(apiProvider);
  final base = siteBase(ref.watch(nodeProvider));
  final cancelToken = CancelToken();
  ref.onDispose(() {
    if (!cancelToken.isCancelled) cancelToken.cancel('disposed');
  });
  final saved = await api.saved(aid);
  if (cancelToken.isCancelled) return;
  if (saved != null) {
    await Volumes.saveCatalogue(aid, saved.catalogue);
    await UpdateStore.noteKnownCount(aid, saved.catalogue.expand((v) => v.chapters).length);
    yield saved;
    if (isNovelCacheFresh(base, aid)) return;
  }
  try {
    final fresh = await api.novel(aid, cancelToken: cancelToken);
    if (cancelToken.isCancelled) return;
    final d = fresh.detail;
    // 请求期间退出了详情页：这个 provider 已经销毁，不能再用 ref（书架那边的书名、封面等下次再记）
    if (ref.mounted) await ref.read(libraryProvider.notifier).noteDetail(aid, title: d.title, img: d.imgUrl, status: d.status);
    await Volumes.saveCatalogue(aid, fresh.catalogue);
    await UpdateStore.noteKnownCount(aid, fresh.catalogue.expand((v) => v.chapters).length);
    // 读过的书补记书名（离线时读的统计里没有书名，会显示成"书号"）
    if (ReadingStats.perBook().containsKey(aid)) await ReadingStats.setMeta(aid, d.title, d.author, d.imgUrl);
    yield fresh;
  } on DioException catch (e) {
    if (e.type == DioExceptionType.cancel || cancelToken.isCancelled) return;
    if (saved == null) rethrow;
  } catch (_) {
    if (cancelToken.isCancelled) return;
    if (saved == null) rethrow;
  }
});

/// 阅读器专用的详情与目录：本地已有 `PageStore` 缓存时直接返回，不在每次进入阅读页时发起网络刷新（避免额外 HTML 解析与潜在无头过盾）；
/// 本地无缓存时拉取一次最新详情与目录；最小化单测环境仅覆盖 [novelProvider] 时同步委托回退。
final readerNovelProvider = FutureProvider.autoDispose.family<NovelPage, String>((ref, aid) async {
  if (ref.exists(novelProvider(aid))) {
    final existing = ref.watch(novelProvider(aid)).value;
    if (existing != null) return existing;
  }
  final Api api;
  try {
    api = ref.watch(apiProvider);
  } catch (_) {
    return ref.watch(novelProvider(aid).future);
  }
  final cancelToken = CancelToken();
  ref.onDispose(() {
    if (!cancelToken.isCancelled) cancelToken.cancel('disposed');
  });
  final saved = await api.saved(aid);
  if (saved != null) {
    await Volumes.saveCatalogue(aid, saved.catalogue);
    await UpdateStore.noteKnownCount(aid, saved.catalogue.expand((v) => v.chapters).length);
    return saved;
  }
  final fresh = await api.novel(aid, cancelToken: cancelToken);
  final d = fresh.detail;
  if (ref.mounted) await ref.read(libraryProvider.notifier).noteDetail(aid, title: d.title, img: d.imgUrl, status: d.status);
  await Volumes.saveCatalogue(aid, fresh.catalogue);
  await UpdateStore.noteKnownCount(aid, fresh.catalogue.expand((v) => v.chapters).length);
  if (ReadingStats.perBook().containsKey(aid)) await ReadingStats.setMeta(aid, d.title, d.author, d.imgUrl);
  return fresh;
});

import 'dart:io';

import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;

import 'library.dart' show LibraryStore;

/// 1.6.0 导入的本地 EPUB/TXT 用的书号前缀。1.7.0 移除了导入功能，但没清理已经导入的书。
const localImportPrefix = 'local:';

/// 本机已经清理过旧的本地导入书（不进备份：恢复旧备份带回这些书时要再清一次）。
const localImportsPurgedKey = 'localImportsPurged';

/// 清理 1.6.0 导入、1.7.0 起已打不开的本地书：移出书架，删掉它们的进度、阅读记录、书签、划线等，
/// 并删除 `ApplicationSupport/local_books/` 里的书文件。返回移出书架的本数。
///
/// 每次启动都会调用：已经清理过且书架上没有这种书时直接返回，不扫描整个数据库。
Future<int> purgeRemovedLocalImports({Directory? supportDir}) async {
  if (!Hive.isBoxOpen('session')) return 0;
  final box = Hive.box('session');
  final localAids = {for (final aid in LibraryStore.aids()) if (aid.startsWith(localImportPrefix)) aid};
  if (localAids.isEmpty && box.get(localImportsPurgedKey) == true) return 0;

  if (localAids.isNotEmpty) {
    await LibraryStore.putMerged({
      'lib:books': {for (final aid in LibraryStore.aids()) if (!localAids.contains(aid)) aid: LibraryStore.get(aid)!},
    });
  }
  // 按书号存的记录：progress:local:xxx、read:local:xxx、lib:bookPatch:local:xxx 等
  final keys = [
    for (final k in box.keys.whereType<String>())
      if (k.startsWith(localImportPrefix) || k.contains(':$localImportPrefix')) k,
  ];
  if (keys.isNotEmpty) await box.deleteAll(keys);
  final puts = <String, Object?>{};
  bool isLocalEntry(Object? e) => e is Map && e['aid'] is String && (e['aid'] as String).startsWith(localImportPrefix);
  for (final listKey in const ['history2', 'bookmarks', 'highlights']) {
    final list = box.get(listKey);
    if (list is List && list.any(isLocalEntry)) puts[listKey] = [for (final e in list) if (!isLocalEntry(e)) e];
  }
  final ops = box.get('lib:ops');
  if (ops is Map && ops.keys.any((k) => '$k'.startsWith(localImportPrefix))) {
    puts['lib:ops'] = {for (final e in ops.entries) if (!'${e.key}'.startsWith(localImportPrefix)) e.key: e.value};
  }
  if (puts.isNotEmpty) await box.putAll(puts);

  if (supportDir != null) {
    final dir = Directory(p.join(supportDir.path, 'local_books'));
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {
      return localAids.length; // 删不掉（被占用等）就下次启动再试，不记完成
    }
  }
  await box.put(localImportsPurgedKey, true);
  return localAids.length;
}

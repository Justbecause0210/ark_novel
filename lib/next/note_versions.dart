import 'dart:math';

import 'package:hive_ce_flutter/hive_flutter.dart';

/// 备注版本和 WebDAV 快照共用同一份本机标识。
String persistentSyncDeviceId() {
  final box = Hive.box('session');
  final existing = box.get('sync:device') as String?;
  if (existing != null) return existing;
  final id = 'd${Random.secure().nextInt(1 << 32).toRadixString(36)}${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
  box.put('sync:device', id);
  return id;
}

class NoteVersion implements Comparable<NoteVersion> {
  const NoteVersion({required this.counter, required this.writer, required this.deleted});

  // 所有支持的平台和 JSON 快照都可精确表示的最大整数。
  static const maxCounter = 9007199254740991;

  final int counter;
  final String writer;
  final bool deleted;

  static NoteVersion? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final counter = raw['counter'];
    final writer = raw['writer'];
    final deleted = raw['deleted'];
    if (counter is! int || counter < 1 || counter > maxCounter || writer is! String || writer.trim().isEmpty || deleted is! bool) return null;
    return NoteVersion(counter: counter, writer: writer, deleted: deleted);
  }

  Map<String, Object> toMap() => {'counter': counter, 'writer': writer, 'deleted': deleted};

  @override
  int compareTo(NoteVersion other) {
    final order = counter.compareTo(other.counter);
    if (order != 0) return order;
    if (deleted != other.deleted) return deleted ? 1 : -1;
    return writer.compareTo(other.writer);
  }
}

class NoteVersions {
  NoteVersions._();

  /// 返回可随角色、规则等其他改动一起 putAll 的正文、版本和本机计数器。
  /// [deletedKeys] 还允许用户明确删除尚未从其他设备收到的备注。
  /// 同一事务跨书写入时，[counterFloor] 接收前一本书待写入的计数器。
  static Map<String, Object?> localWrites(String aid, Map<String, String> next, {Iterable<String> deletedKeys = const [], int? counterFloor}) {
    final box = Hive.box('session');
    final previous = (box.get('notes:$aid') as Map?) ?? const {};
    final metadata = Map<String, dynamic>.from((box.get('noteMeta:$aid') as Map?) ?? const {});
    final changed = <String>{
      for (final entry in next.entries)
        if (previous[entry.key] != entry.value) entry.key,
      for (final key in previous.keys.cast<String>())
        if (!next.containsKey(key)) key,
      for (final key in deletedKeys)
        if (!next.containsKey(key) && NoteVersion.fromMap(metadata[key])?.deleted != true) key,
    };
    if (changed.isEmpty) return {};
    var counter = max(box.get('sync:noteClock') as int? ?? 0, counterFloor ?? 0);
    for (final key in changed) {
      counter = max(counter, NoteVersion.fromMap(metadata[key])?.counter ?? 0);
    }
    if (counter >= NoteVersion.maxCounter) throw StateError('备注版本计数已达上限');
    counter++;
    final writer = persistentSyncDeviceId();
    for (final key in changed) {
      metadata[key] = NoteVersion(counter: counter, writer: writer, deleted: !next.containsKey(key)).toMap();
    }
    return {'notes:$aid': Map<String, String>.of(next), 'noteMeta:$aid': metadata, 'sync:noteClock': counter};
  }
}

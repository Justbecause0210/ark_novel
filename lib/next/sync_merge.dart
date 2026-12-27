import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:flutter/material.dart' show ThemeMode;
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app_prefs.dart';
import 'avatar.dart';
import 'bookmarks.dart';
import 'cache.dart';
import 'characters.dart';
import 'files.dart';
import 'highlights.dart';
import 'legacy_cleanup.dart' show localImportPrefix;
import 'library.dart';
import 'note_versions.dart';
import 'progress.dart';
import 'rules.dart';
import 'stats.dart';
import 'sync_validation.dart';
import 'theme.dart';
import 'volumes.dart';

/// 本机长期离线时，不把旧数据重新标成最新后上传；继续保留本机和云端原文件。
class LocalSyncExpiredException implements Exception {
  const LocalSyncExpiredException();

  @override
  String toString() => '本机超过 90 天没和其他设备同步（或恢复了较旧的备份）。已拉取并合并其他设备的数据，但没有上传本机，避免让其他设备删过的书、书签重新出现。确认本机内容没问题后，可以点「仍然上传本机」。';
}

/// 快照超过 90 天没更新：那之前的墓碑已经清掉，合并会让删掉的东西复活，所以不合并。
class StaleSnapshotException implements Exception {
  const StaleSnapshotException();

  @override
  String toString() => '这份数据超过 90 天没有更新，合并会把那之后删掉的书、书签加回来，所以没有合并';
}

typedef _AvatarChange = ({Map<String, Object?> puts, Set<String> dels, Future<void> Function()? cleanup});

/// 纯数据快照构建与幂等合并引擎（与 WebDAV 传输和 Riverpod 解耦）。
class SyncMerge {
  SyncMerge._();

  static Box get _box => Hive.box('session');

  static const tombDays = 90;
  static const maxAvatarBytes = avatarMaxBytes;

  static bool _isLocalBook(Object? aid) => aid is String && aid.startsWith(localImportPrefix);

  static int get tombCutoff => DateTime.now().millisecondsSinceEpoch - const Duration(days: tombDays).inMilliseconds;

  static Map<String, int> tombs() => Map<String, int>.from((_box.get('sync:tomb') as Map?) ?? const {});

  /// [time] 时的 [key] 是否已被删除（有不早于它的墓碑）。
  static bool isDeleted(String key, int time) {
    final at = deletedAt(key);
    return at != null && at >= time;
  }

  /// 重建书签也要越过所有能影响当前位置的删除记录，包括同章的偏移变化。
  static int? deletedAt(String key, {int? textLength}) {
    final tomb = _box.get('sync:tomb');
    if (tomb is! Map) return null;
    if (key.startsWith('b:')) {
      final split = key.lastIndexOf(':');
      final offset = int.tryParse(key.substring(split + 1));
      if (offset != null && offset >= 0) {
        final prefix = key.substring(0, split + 1);
        final bookEnd = key.indexOf(':', 2);
        if (bookEnd <= 2 || bookEnd >= split) return null;
        final chapter = (key.substring(2, bookEnd), key.substring(bookEnd + 1, split));
        final limit = textLength ?? _textLengths(Bookmarks.storedRecords(_box.get('bookmarks')))[chapter];
        return _latestDeletion(offset, (i) {
          final at = tomb['$prefix$i'];
          if (at is! int) return null;
          if (i != offset && (tomb['i:$prefix$i'] == at || limit != null && (offset > limit || i > limit))) return null;
          return at;
        });
      }
    }
    final t = tomb[key];
    return t is int ? t : null;
  }

  static final _illustration = RegExp(r'^插[图圖] ([1-9]\d*)$');

  // 阅读器以正文长度 + 页号编码插图位置，旧书签只有摘录可用于恢复这条边界。
  static int? _textLength(Map mark) {
    final page = _illustration.firstMatch(mark['excerpt'] as String)?.group(1);
    final n = page == null ? null : int.tryParse(page);
    final offset = mark['offset'] as int;
    return n == null || n > offset ? null : offset - n;
  }

  static Map<(String, String), int> _textLengths(Iterable<Map> marks) {
    final textLengths = <(String, String), int>{};
    for (final mark in marks) {
      final length = _textLength(mark);
      if (length == null) continue;
      final key = (mark['aid'] as String, mark['cid'] as String);
      textLengths[key] = min(textLengths[key] ?? length, length);
    }
    return textLengths;
  }

  static int? _latestDeletion(int offset, int? Function(int) lookup) {
    // 旧快照的章首墓碑只有偏移 0，没有摘录。章首和正文的墓碑不能相互覆盖。
    if (offset == 0) return lookup(0);
    int? latest;
    for (var delta = max(1 - offset, -Bookmarks.textTolerance); delta <= Bookmarks.textTolerance; delta++) {
      final at = lookup(offset + delta);
      if (at != null && (latest == null || at > latest)) latest = at;
    }
    return latest;
  }

  /// 记下被删掉的东西（`b:书:章:偏移`、`r:规则编号`），同步时告诉其他设备也删掉。
  static Future<void> tombstone(Iterable<String> keys) => writeWithTombstones(keys, const {});

  /// 删除时间先于列表写入。同一批次在首个 await 前发布到 Hive 内存，其他变更会读到最新的表。
  static Future<Map<String, int>> writeWithTombstones(Iterable<String> keys, Map<String, Object?> writes, {Map<String, int> minimumTimes = const {}}) async {
    if (keys.isEmpty) {
      if (writes.isNotEmpty) await _box.putAll(writes);
      return const {};
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final tomb = tombs();
    final removed = <String>{};
    for (final key in keys) {
      tomb[key] = max(max(now, tomb[key] ?? 0), minimumTimes[key] ?? 0);
      if (key.startsWith('b:')) removed.add(key);
    }
    if (removed.isNotEmpty) {
      // 曾在同一份列表里共存的相邻书签是两个位置。沿用章首、插图的精确删除标记，避免误删另一枚。
      for (final mark in Bookmarks.storedRecords(_box.get('bookmarks'))) {
        final key = bookmarkKey(mark);
        if (!removed.contains(key)) continue;
        final offset = mark['offset'] as int;
        final exact = offset == 0 || _textLength(mark) != null || Bookmarks.storedRecords(writes['bookmarks']).any((other) {
          final pos = other['offset'] as int;
          return other['aid'] == mark['aid'] && other['cid'] == mark['cid'] && pos != 0 && pos != offset &&
              (pos - offset).abs() <= Bookmarks.textTolerance && _textLength(other) == null;
        });
        if (exact) tomb['i:$key'] = tomb[key]!;
      }
    }
    await _box.putAll({'sync:tomb': tomb, ...writes});
    return tomb;
  }

  static String bookmarkKey(Map b) => 'b:${b['aid']}:${b['cid']}:${b['offset']}';

  // 旧版会把远端整行原样落库。非零 ts 仍是本机编辑版本，只有占位的 0 才从 profileTs 恢复。
  static int _characterTs(Map row) {
    final ts = row['ts'] as int? ?? 0;
    final profile = row['profileTs'];
    return ts == 0 && validMillis(profile) ? profile as int : ts;
  }

  static Map _normalizedCharacter(Map row) => row.containsKey('profileTs') ? ({...row, 'ts': _characterTs(row)}..remove('profileTs')) : row;

  static Iterable<String> _keys(String prefix) => _box.keys.whereType<String>().where((k) => k.startsWith(prefix));

  /// 书架和更新偏好里跨设备同步的：列数、上次停在的标签各设备自己的。
  static bool isShelfPref(String k) => (k.startsWith('p.shelf.') || k.startsWith('p.upd.') || k.startsWith('p.stats.')) && !{P.colsPortrait, P.colsLandscape, P.lastTab}.any((x) => k == 'p.$x');

  // 已发布的文件名也可能来自旧设备；新头像只能写入新的版本，不能覆盖已发布快照引用的文件。
  static String avatarFileName(String deviceId, int ts) => '$deviceId.$ts.avatar';

  static Map<String, dynamic> _avatarReference(String deviceId, String path, int ts, int size) {
    final file = _box.get('sync:avatarUp') == ts ? attachmentName(_box.get('sync:avatarFile')) ?? '$deviceId.avatar' : avatarFileName(deviceId, ts);
    // 兼容转码只改变上传内容，本机仍可能是原来的大照片或 BMP。
    final ext = p.extension(path).toLowerCase();
    final uploadExt = size > maxAvatarBytes ? '.png' : switch (ext) {
      '.jpg' || '.jpeg' => '.jpg',
      '.gif' || '.webp' => ext,
      _ => '.png',
    };
    return {'ts': ts, 'ext': uploadExt, 'file': file};
  }

  /// 头像图片不进快照，快照里只记时间和文件名。
  static Map<String, dynamic>? avatarSnapshot(String deviceId) {
    if (kIsWeb || !AppPrefs.read(P.syncAvatar, true)) return null;
    final path = _box.get('avatar') as String?;
    final ts = _box.get('avatar:ts') as int?;
    if (path != null && path.isNotEmpty) {
      final stat = File(path).statSync();
      if (stat.type == FileSystemEntityType.file) {
        return _avatarReference(deviceId, path, ts ?? stat.modified.millisecondsSinceEpoch, stat.size);
      }
      return null; // 文件丢失不等于用户主动删除。
    }
    return ts == null ? null : {'ts': ts};
  }

  /// 异步版 [avatarSnapshot]：一次 stat 读取文件类型、大小和修改时间。
  static Future<Map<String, dynamic>?> avatarSnapshotAsync(String deviceId) async {
    if (kIsWeb || !AppPrefs.read(P.syncAvatar, true)) return null;
    final path = _box.get('avatar') as String?;
    final ts = _box.get('avatar:ts') as int?;
    if (path != null && path.isNotEmpty) {
      final stat = await File(path).stat();
      if (stat.type == FileSystemEntityType.file) {
        return _avatarReference(deviceId, path, ts ?? stat.modified.millisecondsSinceEpoch, stat.size);
      }
      return null; // 文件丢失不等于用户主动删除。
    }
    return ts == null ? null : {'ts': ts};
  }

  /// 与 _buildSnapshot 的 Hive 输入一致；账号 cookie、同步诊断、缓存等更新不需要重新构建快照。
  static bool isSnapshotKey(Object? key) {
    if (key is! String) return false;
    const exact = {
      'history2', 'bookmarks', 'highlights', 'rules', 'sync:tomb', 'lib:books', 'lib:cats', 'shelfTabOrder', 'shelfOpts',
      'updates', 'updates:known', 'updates:seen', 'avatar', 'avatar:ts', 'sync:avatarUp', 'sync:avatarFile',
      'sync:prefsTs', 'sync:readerTs', 'sync:appearanceTs', 'themeMode', 'palette',
      'stats:day', 'stats:book', 'stats:chapters', 'stats:meta', 'stats:last',
    };
    const prefixes = [
      'progress:', 'read:', 'readchars:', 'rating:', 'ratingTs:', 'vrate:', 'vrateTs:', 'notes:', 'noteMeta:', 'chars:', 'shelfOrder:',
      'vcover2:', 'vpick:', 'vpickTs:', 'vols:', 'updates:at:', 'p.', 'r.', 'stats:days:', 'stats:ch:',
    ];
    return exact.contains(key) || LibraryStore.isBookPatch(key) || prefixes.any(key.startsWith);
  }

  /// 本机要同步的数据（不含从别的设备并入的统计）。
  static Map<String, dynamic> snapshot(String deviceId) => _buildSnapshot(deviceId, avatarSnapshot(deviceId));

  /// 异步版 [snapshot]：使用异步头像文件检测，避免主线程同步磁盘 I/O。
  /// 先把还在内存里没落盘的阅读进度写进数据库，免得上传的快照缺最近几秒的进度。
  static Future<Map<String, dynamic>> snapshotAsync(String deviceId) async => snapshotForUpload(deviceId, await avatarSnapshotAsync(deviceId));

  static Future<Map<String, dynamic>> snapshotForUpload(String deviceId, Map<String, dynamic>? avatar) async {
    try {
      await ReadingProgress.flush();
    } catch (_) {} // 写不进去也照常生成快照，进度留着下次再写
    return _buildSnapshot(deviceId, avatar);
  }

  static Map<String, dynamic> _buildSnapshot(String deviceId, Map<String, dynamic>? avatar) {
    Map<String, dynamic> byAid(String prefix) => {
      for (final k in _keys(prefix))
        if (!k.startsWith(localImportPrefix, prefix.length)) k.substring(prefix.length): _box.get(k),
    };
    final ratings = byAid('rating:'), ratingTimes = byAid('ratingTs:');
    for (final e in ratingTimes.entries) {
      if (e.value is int && e.value > 0) ratings.putIfAbsent(e.key, () => 0);
    }
    final characters = byAid('chars:');
    for (final aid in characters.keys) {
      characters[aid] = [
        // 旧客户端按 ts 整行替换，缺少 localAvatar 也会删除旧图。旧端只补新人物，新端按 profileTs 合并资料。
        for (final row in validRows(characters[aid], (row) => validCharacter(row, aid)))
          {...row, 'ts': 0, 'profileTs': _characterTs(row)}..remove('localAvatar'),
      ];
    }
    final notes = byAid('notes:');
    final noteMeta = byAid('noteMeta:');
    for (final aid in noteMeta.keys.toList()) {
      final fixed = repairBookNoteMetadata(notes[aid], noteMeta[aid]);
      if (fixed == null) continue;
      noteMeta[aid] = fixed;
      _box.put('noteMeta:$aid', fixed).ignore();
    }
    validateSnapshotNotes(notes, noteMeta);
    return {
      'v': 3,
      'device': deviceId,
      'at': DateTime.now().millisecondsSinceEpoch,
      'progress': byAid('progress:'),
      'history': validRows(_box.get('history2'), validHistory).where((row) => !_isLocalBook(row['aid'])).toList(),
      'bookmarks': Bookmarks.storedRecords(_box.get('bookmarks')).where((row) => !_isLocalBook(row['aid'])).toList(),
      'highlights': _box.get('highlights') ?? const [],
      'read': byAid('read:'),
      'readchars': byAid('readchars:'),
      'rating': ratings,
      'ratingTs': ratingTimes,
      'vrate': byAid('vrate:'),
      'vrateTs': byAid('vrateTs:'),
      'rules': _box.get('rules') ?? const [],
      'notes': notes,
      'noteMeta': noteMeta,
      'chars': characters,
      'tomb': tombs(),
      'books': LibraryStore.snapshot(),
      'cats': _box.get('lib:cats') ?? const [],
      'shelfTabOrder': _box.get('shelfTabOrder'),
      'shelfOrder': byAid('shelfOrder:'),
      'vcover': byAid('vcover2:'),
      'vpick': byAid('vpick:'),
      'vpickTs': byAid('vpickTs:'),
      'vols': byAid('vols:'),
      'updates': {
        'feed': _box.get('updates') ?? const [],
        'known': _box.get('updates:known') ?? const {},
        'seen': _box.get('updates:seen') ?? 0,
        'at': byAid('updates:at:'),
      },
      'avatar': ?avatar,
      'shelfPrefs': {
        'ts': (_box.get('sync:prefsTs') as int?) ?? 0,
        'shelfOpts': _box.get('shelfOpts'),
        'p': {
          for (final k in _keys('p.'))
            if (isShelfPref(k)) k: _box.get(k),
        },
      },
      'readerPrefs': {
        'ts': (_box.get('sync:readerTs') as int?) ?? 0,
        'r': {for (final k in _keys('r.')) k: _box.get(k)},
        'volumeDone': _box.get('p.${P.volumeDone}'),
      },
      'appearance': {
        'ts': (_box.get('sync:appearanceTs') as int?) ?? 0,
        'themeMode': _box.get('themeMode'),
        'palette': _box.get('palette'),
        'p': {for (final k in _keys('p.ui.')) k: _box.get(k)},
      },
      'stats': localStats(),
    };
  }

  static Map<String, dynamic> localStats() => {
    'day': _box.get('stats:day') ?? const {},
    'book': _box.get('stats:book') ?? const {},
    'chapters': _box.get('stats:chapters') ?? 0,
    'meta': _box.get('stats:meta') ?? const {},
    'days': {for (final k in _keys('stats:days:')) k.substring(11): _box.get(k)},
    'ch': {for (final k in _keys('stats:ch:')) k.substring(9): _box.get(k)},
    'last': _box.get('stats:last') ?? const {},
  };

  /// 从别的设备（[device]）的备份恢复后：恢复来的阅读统计是那台设备的，改记到它名下（和同步来的统计放一起）。
  /// 那台设备还在用的话，下次同步它的快照会覆盖这份，不会重复计算；本机自己的统计从零开始累加。
  static Future<void> adoptLocalStatsAs(String device, {int? snapshotAt}) async {
    final stats = localStats();
    await _box.putAll({'sync:stats:$device': jsonEncode(stats), 'sync:statsAt:$device': snapshotAt});
    await _box.deleteAll([
      'stats:day',
      'stats:book',
      'stats:chapters',
      'stats:meta',
      'stats:last',
      'stats:seen',
      ..._keys('stats:days:'),
      ..._keys('stats:ch:'),
    ]);
    ReadingStats.changes.value++;
  }

  /// 跨设备恢复备份回原设备 [own] 时：若备份里带有原设备之前同步出去的 `sync:stats:$own`，还原回本机 `stats:*`。
  static Future<void> restoreOwnStatsFromSynced(String own) async {
    final raw = _box.get('sync:stats:$own');
    if (raw is! String || raw.isEmpty) return;
    final Map<String, Object?>? puts;
    try {
      final decoded = jsonDecode(raw);
      validateSyncStats(decoded);
      puts = _ownStatsPuts(decoded);
    } catch (e, st) {
      // 统计格式不对只跳过这一步，不能让整份备份恢复失败；原记录留着，仍按「其他设备」计入
      debugPrint('还原本机统计失败：$e\n$st');
      return;
    }
    if (puts == null) return;
    await _box.putAll(puts);
    await _box.deleteAll(['sync:stats:$own', 'sync:statsAt:$own']);
    _statsCache.remove('sync:stats:$own');
    ReadingStats.changes.value++;
  }

  static Map<String, Object?>? _ownStatsPuts(Object? m) {
    if (m is! Map) return null;
    final puts = <String, Object?>{
      if (m['day'] is Map) 'stats:day': Map<String, int>.from((m['day'] as Map).map((k, v) => MapEntry('$k', (v as num).toInt()))),
      if (m['book'] is Map) 'stats:book': Map<String, int>.from((m['book'] as Map).map((k, v) => MapEntry('$k', (v as num).toInt()))),
      if (m['chapters'] is int) 'stats:chapters': m['chapters'] as int,
      if (m['meta'] is Map) 'stats:meta': Map<String, dynamic>.from(m['meta'] as Map),
      if (m['last'] is Map) 'stats:last': Map<String, int>.from((m['last'] as Map).map((k, v) => MapEntry('$k', (v as num).toInt()))),
    };
    if (m['days'] is Map) {
      for (final e in (m['days'] as Map).entries) {
        if (e.value is List) puts['stats:days:${e.key}'] = (e.value as List).map((d) => '$d').toList();
      }
    }
    if (m['ch'] is Map) {
      for (final e in (m['ch'] as Map).entries) {
        if (e.value is Map) puts['stats:ch:${e.key}'] = Map<String, dynamic>.from(e.value as Map);
      }
    }
    return puts;
  }

  static bool _deepEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final e in a.entries) {
        if (!b.containsKey(e.key) || !_deepEquals(e.value, b[e.key])) return false;
      }
      return true;
    }
    return a == b;
  }

  static List<Map> _maps(Object? v) => [for (final e in (v as List?) ?? const []) Map<String, dynamic>.from(e as Map)];

  /// 把 [remote]（别的设备的快照，已解码的 JSON）按规则并入本机；无任何实质变更时返回 false。
  ///
  /// 超过 90 天没更新的快照抛 [StaleSnapshotException]：那之前的墓碑已经清掉了，并进来会把删过的东西加回来。
  static Future<bool> merge(Map<String, dynamic> remote, {required String deviceId, bool fromBackup = false, Set<String>? changedDomains}) async {
    validateSyncSnapshot(remote);
    if (remote['device'] == deviceId) return false;
    if (remote['at'] case final num at when at < tombCutoff) throw const StaleSnapshotException();
    // 要读写文件的头像先做完：从下面读本机数据到最后一起写入之间不能有 await，
    // 否则这段时间里本机的改动（阅读器记历史、加书签）会被这里读到的旧值盖掉
    final previousAvatar = (_box.get('avatar:ts'), _box.get('avatar'));
    final avatar = await _mergeAvatar(remote);
    try {
      final acceptAvatar = previousAvatar == (_box.get('avatar:ts'), _box.get('avatar'));
      return await _mergeData(remote, fromBackup, changedDomains, avatar, acceptAvatar);
    } finally {
      // 包含合并中途失败、写入失败或本机已另选头像的路径，只清理数据库未引用的文件。
      await avatar.cleanup?.call();
    }
  }

  static Future<bool> _mergeData(Map<String, dynamic> remote, bool fromBackup, Set<String>? changedDomains, _AvatarChange avatar, bool acceptAvatar) async {
    final puts = <String, Object?>{if (acceptAvatar) ...avatar.puts};
    final dels = <String>{if (acceptAvatar) ...avatar.dels};

    // 墓碑：取较新的删除时间，超过 90 天的丢掉；比删除时间旧的东西视为已删
    final localTombRaw = _box.get('sync:tomb');
    final tomb = tombs();
    for (final e in ((remote['tomb'] as Map?) ?? const {}).entries) {
      if (validMillis(e.value) && (e.value as int) > (tomb[e.key] ?? 0)) tomb['${e.key}'] = e.value as int;
    }
    final cutoff = tombCutoff;
    tomb.removeWhere((_, t) => t < cutoff);
    if (!_deepEquals(localTombRaw ?? const {}, tomb)) {
      puts['sync:tomb'] = tomb;
    }
    bool dead(String key, int time) => tomb.containsKey(key) && tomb[key]! >= time;

    // 进度：[章, 偏移, 时间]，旧版本机数据可能只有前两项（当作时间 0）；对方格式不对的单条跳过
    for (final e in ((remote['progress'] as Map?) ?? const {}).entries) {
      final r = e.value;
      if (_isLocalBook(e.key) || r is! List || r.length < 3 || r[0] is! String || r[1] is! int || !validMillis(r[2])) continue;
      final l = _box.get('progress:${e.key}');
      final lTime = l is List && l.length >= 3 && l[2] is int ? l[2] as int : 0;
      if ((r[2] as int) > lTime) puts['progress:${e.key}'] = r;
    }

    // 历史：每本书取较新的；删除、清空过的（`h:书`、`h:*` 墓碑）不再带回来
    final localHistRaw = _box.get('history2');
    final hist = <String, Map>{};
    for (final h in validRows(localHistRaw, validHistory).followedBy(validRows(remote['history'], validHistory))) {
      if (_isLocalBook(h['aid'])) continue;
      final time = h['time'] as int;
      if (dead('h:${h['aid']}', time) || dead('h:*', time)) continue;
      final old = hist[h['aid']];
      if (old == null || time > (old['time'] as int)) hist[h['aid'] as String] = h;
    }
    final mergedHist = (hist.values.toList()..sort((a, b) => (b['time'] as int).compareTo(a['time'] as int))).take(300).toList();
    if (!_deepEquals(localHistRaw ?? const [], mergedHist)) {
      puts['history2'] = mergedHist;
    }

    // 插图只按页号精确匹配。旧墓碑可能还没有插图标记，用同章任一插图推回正文边界。
    final localMarksRaw = _box.get('bookmarks');
    final localMarks = Bookmarks.storedRecords(localMarksRaw).toList();
    final remoteMarks = Bookmarks.storedRecords(remote['bookmarks']).toList();
    final textLengths = _textLengths(localMarks.followedBy(remoteMarks));
    final markTombs = <(String, String), Map<int, int>>{};
    final imageTombs = <String, int>{};
    for (final e in tomb.entries) {
      if (!e.key.startsWith('b:')) continue;
      final bookEnd = e.key.indexOf(':', 2), split = e.key.lastIndexOf(':');
      if (bookEnd <= 2 || split <= bookEnd + 1) continue;
      final offset = int.tryParse(e.key.substring(split + 1));
      if (offset == null || offset < 0) continue;
      final key = (e.key.substring(2, bookEnd), e.key.substring(bookEnd + 1, split));
      if (tomb['i:${e.key}'] == e.value) continue;
      if (offset > (textLengths[key] ?? offset)) {
        imageTombs['i:${e.key}'] = e.value;
        continue;
      }
      (markTombs[key] ??= {})[offset] = e.value;
    }
    if (imageTombs.isNotEmpty) puts['sync:tomb'] = tomb..addAll(imageTombs);

    bool imageMark(Map mark) {
      final length = textLengths[(mark['aid'], mark['cid'])];
      return length != null && (mark['offset'] as int) > length;
    }

    bool deletedMark(Map mark) {
      if (_isLocalBook(mark['aid'])) return true;
      final time = mark['time'] as int;
      if (dead(bookmarkKey(mark), time)) return true;
      if (imageMark(mark)) return false;
      final bucket = markTombs[(mark['aid'], mark['cid'])];
      if (bucket == null) return false;
      final at = _latestDeletion(mark['offset'] as int, (i) => bucket[i]);
      return at != null && at >= time;
    }

    final marks = <Map>[];
    final available = <(String, String), Map<int, int>>{};
    for (final l in localMarks) {
      if (deletedMark(l)) continue;
      (available[(l['aid'] as String, l['cid'] as String)] ??= {})[l['offset'] as int] = marks.length;
      marks.add(l);
    }
    // 先配对所有原位记录，再处理偏移变化。候选只来自合并前的本机列表，每枚最多用一次。
    final unmatched = <Map>[];
    for (final r in remoteMarks) {
      if (deletedMark(r)) continue;
      final idx = available[(r['aid'], r['cid'])]?.remove(r['offset']);
      if (idx == null) {
        unmatched.add(r);
      } else if ((r['time'] as int) > (marks[idx]['time'] as int)) {
        marks[idx] = r;
      }
    }
    for (final r in unmatched) {
      final key = (r['aid'] as String, r['cid'] as String);
      final bucket = available[key];
      final offset = bucket == null ? null : Bookmarks.nearestOffset(bucket.keys, r['offset'] as int, textLength: textLengths[key]);
      final idx = bucket?.remove(offset);
      if (idx == null) {
        marks.add(r);
      } else if ((r['time'] as int) > (marks[idx]['time'] as int)) {
        marks[idx] = r;
      }
    }
    marks.sort((a, b) => (b['time'] as int).compareTo(a['time'] as int));
    if (!_deepEquals(localMarksRaw ?? const [], marks)) {
      puts['bookmarks'] = marks;
    }

    // 正文划线 / 摘录：按 id 建 Map 索引 O(1) 合并，取时间戳 at 较新的；删除通过 `hl:$id` 墓碑同步
    var highlightsChanged = false;
    final localHighlights = _maps(_box.get('highlights'));
    final mergedHighlights = <Map>[];
    final hlIndex = <String, int>{};
    for (final h in localHighlights) {
      final id = h['id'];
      final at = h['at'];
      if (id is! String || id.isEmpty || at is! int) continue;
      if (dead('hl:$id', at)) {
        highlightsChanged = true;
        continue;
      }
      hlIndex[id] = mergedHighlights.length;
      mergedHighlights.add(h);
    }
    for (final r in _maps(remote['highlights'])) {
      final entry = HighlightEntry.fromMap(r);
      if (entry == null || _isLocalBook(entry.aid) || dead('hl:${entry.id}', entry.at)) continue;
      final i = hlIndex[entry.id];
      if (i == null) {
        hlIndex[entry.id] = mergedHighlights.length;
        mergedHighlights.add(entry.toMap());
        highlightsChanged = true;
      } else if (entry.at > ((mergedHighlights[i]['at'] as int?) ?? 0)) {
        mergedHighlights[i] = entry.toMap();
        highlightsChanged = true;
      }
    }
    if (highlightsChanged) {
      mergedHighlights.sort((a, b) => ((b['at'] as int?) ?? 0).compareTo((a['at'] as int?) ?? 0));
      puts['highlights'] = mergedHighlights;
    }

    // 已读章节、字数、评分
    final changedReadAids = <String>{};
    for (final e in ((remote['read'] as Map?) ?? const {}).entries) {
      if (_isLocalBook(e.key) || e.value is! List || !(e.value as List).every((v) => v is String)) continue;
      final localList = ((_box.get('read:${e.key}') as List?) ?? const []).cast<String>();
      final localSet = localList.toSet();
      final mergedSet = {...localSet, ...(e.value as List).cast<String>()};
      if (mergedSet.length != localSet.length) {
        puts['read:${e.key}'] = mergedSet.toList();
        changedReadAids.add('${e.key}');
      }
    }
    for (final e in ((remote['readchars'] as Map?) ?? const {}).entries) {
      if (_isLocalBook(e.key) || e.value is! int) continue;
      final localVal = (_box.get('readchars:${e.key}') as int?) ?? 0;
      final remoteVal = e.value as int;
      if (remoteVal > localVal) puts['readchars:${e.key}'] = remoteVal;
    }
    // 评分的时间戳来自其他设备，格式不对的当作没有时间（只填补本机空着的评分），不让整份合并失败
    int ts0(Object? v) => v is int && v > 0 ? v : 0;
    Map mapOf(Object? v) => v is Map ? v : const {};
    final remoteRatingTs = mapOf(remote['ratingTs']);
    final remoteRatings = Map.of(mapOf(remote['rating']));
    // 旧版中继设备可能仅存有清空时间，补上明确的零值供后续设备继续转发。
    for (final e in remoteRatingTs.entries) {
      if (ts0(e.value) > 0) remoteRatings.putIfAbsent(e.key, () => 0);
    }
    for (final e in remoteRatings.entries) {
      if (_isLocalBook(e.key) || e.value is! int) continue;
      final rTs = ts0(remoteRatingTs[e.key]);
      final lTs = _box.get('ratingTs:${e.key}') as int?;
      final lVal = (_box.get('rating:${e.key}') as int?) ?? 0;
      if (rTs > 0 && rTs > (lTs ?? 0)) {
        puts['rating:${e.key}'] = e.value;
        puts['ratingTs:${e.key}'] = rTs;
      } else if (rTs == 0 && lTs == null && lVal == 0 && (e.value as int) > 0) {
        puts['rating:${e.key}'] = e.value;
      }
    }
    final remoteVrateTs = mapOf(remote['vrateTs']);
    for (final e in mapOf(remote['vrate']).entries) {
      if (_isLocalBook(e.key) || e.value is! Map) continue;
      final local = Map<String, int>.from(((_box.get('vrate:${e.key}') as Map?) ?? const {}).map((k, v) => MapEntry('$k', v as int)));
      final localTs = Map<String, int>.from(((_box.get('vrateTs:${e.key}') as Map?) ?? const {}).map((k, v) => MapEntry('$k', v as int)));
      final rVolTs = mapOf(remoteVrateTs[e.key]);
      var vrateChanged = false;
      var tsChanged = false;
      for (final vr in (e.value as Map).entries) {
        if (vr.value is! int) continue;
        final vol = '${vr.key}';
        final stars = vr.value as int;
        final rTs = ts0(rVolTs[vol]);
        final lTs = localTs[vol];
        if (rTs > 0 && rTs > (lTs ?? 0)) {
          if (local[vol] != stars) {
            local[vol] = stars;
            vrateChanged = true;
          }
          localTs[vol] = rTs;
          tsChanged = true;
        } else if (rTs == 0 && lTs == null && (local[vol] ?? 0) == 0 && stars > 0) {
          local[vol] = stars;
          vrateChanged = true;
        }
      }
      if (vrateChanged) puts['vrate:${e.key}'] = local;
      if (tsChanged) puts['vrateTs:${e.key}'] = localTs;
    }

    // 规则：按编号建索引 O(1) 合并，同一条取修改时间较新的
    int ts(Map r) => (r['ts'] as int?) ?? 0;
    final localRules = validRows(_box.get('rules'), validRule);
    final rules = <Map>[];
    final ruleIndex = <Object?, int>{};
    var rulesChanged = false;
    for (final r in localRules) {
      if (dead('r:${r['id']}', ts(r))) {
        rulesChanged = true;
        continue;
      }
      ruleIndex[r['id']] = rules.length;
      rules.add(r);
    }
    for (final r in validRows(remote['rules'], validRule)) {
      final id = r['id'];
      if (id == null || dead('r:$id', ts(r))) continue;
      final i = ruleIndex[id];
      if (i == null) {
        ruleIndex[id] = rules.length;
        rules.add(r);
        rulesChanged = true;
      } else if (ts(r) > ts(rules[i])) {
        rules[i] = r;
        rulesChanged = true;
      }
    }
    if (rulesChanged) puts['rules'] = rules;
    _mergeNotes(remote, puts);

    // 人物/设定词典：按书籍与 id 建索引 O(1) 合并，取修改时间 ts 较新的；删除用 `ch:$aid:$id` 墓碑同步
    var charsChanged = false;
    final removedCharAvatars = <String>{};
    final remoteChars = remote['chars'] is Map ? remote['chars'] as Map : const {};
    final charAids = <String>{
      for (final k in remoteChars.keys) '$k',
      for (final tk in tomb.keys)
        if (tk.startsWith('ch:') && tk.split(':').length >= 3) tk.split(':')[1],
    };
    for (final aid in charAids) {
      if (_isLocalBook(aid)) continue;
      final localRaw = _box.get('chars:$aid');
      if (localRaw == null && !remoteChars.containsKey(aid)) continue;
      final localList = validRows(localRaw, (row) => validCharacter(row, aid));
      final merged = <Map>[];
      final charIndex = <String, int>{};
      var bookCharsChanged = false;
      for (final row in localList) {
        final c = _normalizedCharacter(row);
        if (!identical(c, row)) bookCharsChanged = true;
        final id = c['id'];
        if (id is! String || id.isEmpty) continue;
        if (dead('ch:$aid:$id', ts(c))) {
          final av = attachmentName(c['localAvatar']);
          if (av != null) removedCharAvatars.add(av);
          bookCharsChanged = true;
          continue;
        }
        charIndex[id] = merged.length;
        merged.add(c);
      }
      for (final row in validRows(remoteChars[aid], (row) => validCharacter(row, aid))) {
        final r = _normalizedCharacter(row);
        final id = r['id'] as String;
        if (dead('ch:$aid:$id', ts(r))) continue;
        final i = charIndex[id];
        // WebDAV 只同步人物资料，不传裁剪文件。文件名仅在创建它的设备上有意义。
        if (i == null) {
          charIndex[id] = merged.length;
          merged.add({...r, 'localAvatar': ''});
          bookCharsChanged = true;
        } else if (ts(r) > ts(merged[i])) {
          merged[i] = {...r, 'localAvatar': merged[i]['localAvatar'] ?? ''};
          bookCharsChanged = true;
        }
      }
      if (bookCharsChanged) {
        puts['chars:$aid'] = merged;
        charsChanged = true;
      }
    }

    // 书架分类（例如"在追"）与书架书籍（含重命名 name、所属分类 cats）
    final catIdMap = <String, String>{};
    final readAfter = <LibBook>[]; // 被墓碑删掉、但本机在删除之后读过的书
    final localCatMap = <String, String>{}; // 本机分类换了 id：旧 → 新
    if (remote['cats'] != null || remote['books'] != null) {
      final localCatsRaw = _box.get('lib:cats');
      final cats = <Map>[];
      final catById = <String, int>{};
      final catByName = <String, int>{};
      for (final c in _maps(localCatsRaw)) {
        if (dead('cat:${c['id']}', ts(c))) continue;
        final idx = cats.length;
        cats.add(c);
        catById['${c['id']}'] = idx;
        catByName.putIfAbsent('${c['name']}', () => idx);
      }
      for (final r in validRows(remote['cats'], validShelfCategory)) {
        final rId = r['id'] as String;
        final rName = r['name'] as String;
        final rTs = ts(r);
        if (dead('cat:$rId', rTs)) continue;
        final byId = catById[rId];
        if (byId != null) {
          if (rTs > ts(cats[byId])) {
            final oldName = '${cats[byId]['name']}';
            cats[byId] = {'id': rId, 'name': rName, 'ts': rTs};
            if (oldName != rName) {
              if (catByName[oldName] == byId) catByName.remove(oldName);
              catByName.putIfAbsent(rName, () => byId);
            }
          }
        } else {
          final byName = catByName[rName];
          if (byName != null) {
            // 同名分类两边统一成同一个 id（取较小的），之后改名、删除才能跨设备对上
            final lId = '${cats[byName]['id']}';
            if (rId.compareTo(lId) < 0) {
              cats[byName] = {...cats[byName], 'id': rId};
              catById.remove(lId);
              catById[rId] = byName;
              localCatMap[lId] = rId;
            } else {
              catIdMap[rId] = lId;
            }
          } else {
            final idx = cats.length;
            cats.add({'id': rId, 'name': rName, 'ts': rTs});
            catById[rId] = idx;
            catByName.putIfAbsent(rName, () => idx);
          }
        }
      }
      if (!_deepEquals(localCatsRaw ?? const [], cats)) {
        puts['lib:cats'] = cats;
      }

      final validCatIds = {for (final c in cats) '${c['id']}'};
      // 书的删除只看加入时间：删除之后改名、改分类、阅读都不让它回来，重新加入才算（[LibraryController.restore]）
      final localBooksRaw = LibraryStore.snapshot();
      final localBooks = <String, Map<String, dynamic>>{};
      final gone = <String, Map<String, dynamic>>{};
      for (final e in localBooksRaw.entries) {
        final aid = e.key;
        final b = Map<String, dynamic>.from(e.value);
        b['cats'] = {for (final c in ((b['cats'] as List?) ?? const []).cast<String>()) localCatMap[c] ?? c}.toList();
        (dead('lib:$aid', (b['added'] as int?) ?? 0) ? gone : localBooks)[aid] = b;
      }
      for (final e in ((remote['books'] as Map?) ?? const {}).entries) {
        final aid = e.key;
        if (aid is! String || !validShelfBook(aid, e.value)) continue;
        // 1.6.0 导入的本地书（书号 local:）在别的设备上也打不开，旧版本设备同步过来的不再加进书架
        if (_isLocalBook(aid)) continue;
        final r = Map<String, dynamic>.from(e.value as Map);
        final rAdded = (r['added'] as int?) ?? 0;
        final rTs = (r['ts'] as int?) ?? 0;
        if (dead('lib:$aid', rAdded)) continue;
        final rCats = {
          for (final c in ((r['cats'] as List?) ?? const []).cast<String>())
            if (validCatIds.contains(catIdMap[c] ?? c)) catIdMap[c] ?? c,
        }.toList();
        final l = localBooks[aid];
        if (l == null) {
          localBooks[aid] = {
            'aid': aid,
            'title': r['title'] ?? '',
            'img': r['img'] ?? '',
            'added': rAdded,
            'cats': rCats,
            'bid': null,
            'done': r['done'] == true,
            'name': r['name'],
            'ts': rTs,
          };
        } else {
          final lAdded = (l['added'] as int?) ?? 0;
          final lTs = (l['ts'] as int?) ?? 0;
          final lCats = [
            for (final c in ((l['cats'] as List?) ?? const []).cast<String>())
              if (validCatIds.contains(c)) c,
          ];
          final mergedName = rTs > lTs ? r['name'] : (lTs > rTs ? l['name'] : (l['name'] ?? r['name']));
          final mergedCats = rTs > lTs ? rCats : (lTs > rTs ? lCats : (lCats.isNotEmpty ? lCats : rCats));
          localBooks[aid] = {
            'aid': aid,
            'title': (l['title'] as String?)?.isNotEmpty == true ? l['title'] : (r['title'] ?? ''),
            'img': (l['img'] as String?)?.isNotEmpty == true ? l['img'] : (r['img'] ?? ''),
            'added': lAdded > 0 && rAdded > 0 ? min(lAdded, rAdded) : max(lAdded, rAdded),
            'cats': mergedCats,
            'bid': l['bid'],
            'done': (l['done'] == true) || (r['done'] == true),
            'name': mergedName,
            'ts': max(lTs, rTs),
          };
        }
      }
      if (!_deepEquals(localBooksRaw, localBooks)) {
        puts['lib:books'] = localBooks;
      }
      final opsRaw = _box.get('lib:ops');
      final ops = Map<String, Object?>.from((opsRaw as Map?) ?? const {});
      var opsChanged = false;
      for (final MapEntry(key: aid, value: b) in gone.entries) {
        if (localBooks.containsKey(aid)) continue; // 对方删了之后又重新加过
        // 本机推到过网站书架的也从网站移出，不然下次对网站书架时又被加回来
        if (b['bid'] != null) {
          ops[aid] = {'op': 'remove', 'bid': b['bid']};
          opsChanged = true;
        } else if (ops[aid] case {'op': 'add'}) {
          // 只有未发送的加入能直接抵消。结果未知时先核对网站，不能沿用别处的编号。
          if ((ops[aid] as Map)['phase'] == 'queued') {
            ops.remove(aid);
          } else {
            ops[aid] = {'op': 'remove', 'phase': 'verify'};
          }
          opsChanged = true;
        }
        if (ReadingProgress.lastRead(aid) > tomb['lib:$aid']!) {
          try {
            readAfter.add(LibBook.fromMap(b));
          } catch (_) {}
        }
      }
      if (opsChanged) puts['lib:ops'] = ops;
      _renameCatRefs(localCatMap, puts, dels);
    }

    if (remote['shelfTabOrder'] is List && _box.get('shelfTabOrder') == null) {
      puts['shelfTabOrder'] = [for (final c in (remote['shelfTabOrder'] as List).cast<String>()) catIdMap[c] ?? c];
    }
    for (final e in ((remote['shelfOrder'] as Map?) ?? const {}).entries) {
      final key = '${e.key}'; // lib:<分类 id>
      final catKey = key.startsWith('lib:') ? 'lib:${catIdMap[key.substring(4)] ?? key.substring(4)}' : key;
      if (_box.get('shelfOrder:$catKey') == null && !puts.containsKey('shelfOrder:$catKey') && e.value is List) {
        puts['shelfOrder:$catKey'] = (e.value as List).whereType<String>().where((aid) => !_isLocalBook(aid)).toList();
      }
    }

    // 分卷目录与卷封面（含手动挑过 / 裁剪过的 #crop= 封面，手动挑的优先于自动挑的）
    for (final e in ((remote['vols'] as Map?) ?? const {}).entries) {
      if (_isLocalBook(e.key)) continue;
      final l = _box.get('vols:${e.key}') as List?;
      final r = e.value;
      // 格式不对的整本跳过，免得写进本机后 [Volumes.of] 每次读都出错
      if (r is! List || !r.every(validVolume)) continue;
      if (l == null || r.length > l.length) puts['vols:${e.key}'] = r;
    }
    var coverChanged = false;
    final rVcover = (remote['vcover'] as Map?) ?? const {};
    final rVpick = (remote['vpick'] as Map?) ?? const {};
    for (final aid in {...rVcover.keys.map((k) => '$k'), ...rVpick.keys.map((k) => '$k')}) {
      if (_isLocalBook(aid)) continue;
      final lPickOrig = ((_box.get('vpick:$aid') as List?) ?? const []).cast<String>().toSet();
      final lPick = Set<String>.of(lPickOrig);
      final rPick = ((rVpick[aid] as List?) ?? const []).cast<String>().toSet();
      final lCover = Map<String, String>.from(((_box.get('vcover2:$aid') as Map?) ?? const {}).map((k, v) => MapEntry('$k', '$v')));
      final rCover = Map<String, String>.from(((rVcover[aid] as Map?) ?? const {}).map((k, v) => MapEntry('$k', '$v')));
      final lTime = Map<String, int>.from(((_box.get('vpickTs:$aid') as Map?) ?? const {}).map((k, v) => MapEntry('$k', v as int)));
      final rTime = Map<String, int>.from((((remote['vpickTs'] as Map?)?[aid] as Map?) ?? const {}).map((k, v) => MapEntry('$k', v as int)));
      bool manual(Set<String> picks, String title, String? url) => picks.contains(title) || (url?.contains('#crop=') ?? false);
      // 有一台设备恢复了自动封面：比那次恢复早的手动封面作废，两边都去掉
      bool reset(Map<String, int> time, String title) => dead('vcover:$aid:$title', time[title] ?? 0);
      var aidCoverChanged = false;
      var aidTimeChanged = false;
      for (final title in lCover.keys.toList()) {
        if (manual(lPick, title, lCover[title]) && reset(lTime, title)) {
          lCover.remove(title);
          lPick.remove(title);
          if (lTime.remove(title) != null) aidTimeChanged = true;
          aidCoverChanged = true;
          coverChanged = true;
        }
      }
      for (final e in rCover.entries) {
        final title = e.key, rUrl = e.value;
        final lUrl = lCover[title];
        if (manual(rPick, title, rUrl) && reset(rTime, title)) continue; // 已作废的手动封面
        final rManual = manual(rPick, title, rUrl);
        final lManual = manual(lPick, title, lUrl);
        final take = rManual
            ? !lManual || lUrl == null || lUrl.isEmpty || (rTime[title] ?? 0) > (lTime[title] ?? 0)
            : !lManual && (lUrl == null || lUrl.isEmpty) && rUrl.isNotEmpty;
        if (take && lUrl != rUrl) {
          lCover[title] = rUrl;
          aidCoverChanged = true;
          coverChanged = true;
        }
        if (rManual && (rTime[title] ?? 0) > (lTime[title] ?? 0)) {
          lTime[title] = rTime[title]!;
          aidTimeChanged = true;
        }
      }
      rPick.removeWhere((title) => reset(rTime, title));
      final mergedPick = {...lPick, ...rPick};
      if (aidCoverChanged) puts['vcover2:$aid'] = lCover;
      if (mergedPick.length != lPickOrig.length || !mergedPick.containsAll(lPickOrig)) {
        puts['vpick:$aid'] = mergedPick.toList();
      }
      if (aidTimeChanged && lTime.isNotEmpty) puts['vpickTs:$aid'] = lTime;
    }

    // 更新列表与章节基准（让手机和电脑看到的更新一致）
    if (remote['updates'] is Map) {
      final ru = remote['updates'] as Map;
      final localFeedRaw = _box.get('updates');
      final feedMap = <String, Map>{};
      for (final f in [...validRows(localFeedRaw, validUpdate), ...validRows(ru['feed'], validUpdate)]) {
        if (_isLocalBook(f['aid'])) continue;
        final key = '${f['aid']}:${f['cid']}';
        final old = feedMap[key];
        if (old == null || (f['time'] as int) > (old['time'] as int)) feedMap[key] = f;
      }
      final mergedFeed = (feedMap.values.toList()..sort((a, b) => (b['time'] as int).compareTo(a['time'] as int))).take(300).toList();
      if (!_deepEquals(localFeedRaw ?? const [], mergedFeed)) {
        puts['updates'] = mergedFeed;
      }
      final known = Map<String, int>.from(((_box.get('updates:known') as Map?) ?? const {}).map((k, v) => MapEntry('$k', v as int)));
      var knownChanged = false;
      for (final e in ((ru['known'] as Map?) ?? const {}).entries) {
        if (_isLocalBook(e.key) || e.value is! int) continue;
        final k = '${e.key}';
        final rVal = e.value as int;
        if (rVal > (known[k] ?? 0)) {
          known[k] = rVal;
          knownChanged = true;
        }
      }
      if (knownChanged) puts['updates:known'] = known;
      final rSeen = (ru['seen'] as int?) ?? 0;
      final lSeen = (_box.get('updates:seen') as int?) ?? 0;
      if (rSeen > lSeen) puts['updates:seen'] = rSeen;
      for (final e in ((ru['at'] as Map?) ?? const {}).entries) {
        if (_isLocalBook(e.key) || !validMillis(e.value)) continue;
        final k = 'updates:at:${e.key}';
        final rAt = e.value as int;
        final lAt = (_box.get(k) as int?) ?? 0;
        if (rAt > lAt) puts[k] = rAt;
      }
    }

    // 可选同步项：按本机的开关决定是否并入。键名只认这一组自己的前缀、值的类型和本机一致，
    // 别人发来的文件改不了同步地址、登录信息这类键
    if (AppPrefs.read(P.syncShelfPrefs, false) && remote['shelfPrefs'] is Map) {
      final sp = remote['shelfPrefs'] as Map;
      final rTs = (sp['ts'] as int?) ?? 0;
      final lTs = (_box.get('sync:prefsTs') as int?) ?? 0;
      if (rTs > lTs) {
        if (sp['shelfOpts'] is Map) {
          final options = syncShelfOptions(sp['shelfOpts'] as Map);
          if (options.isNotEmpty) puts['shelfOpts'] = {...((_box.get('shelfOpts') as Map?) ?? const {}), ...options};
        }
        _putPrefs(sp['p'], isShelfPref, puts);
        puts['sync:prefsTs'] = rTs;
      }
    }

    if (AppPrefs.read(P.syncReaderPrefs, false) && remote['readerPrefs'] is Map) {
      final rp = remote['readerPrefs'] as Map;
      final rTs = (rp['ts'] as int?) ?? 0;
      final lTs = (_box.get('sync:readerTs') as int?) ?? 0;
      if (rTs > lTs) {
        _putPrefs(rp['r'], (k) => k.startsWith('r.'), puts);
        _putPrefs({'p.${P.volumeDone}': rp['volumeDone']}, (_) => true, puts);
        puts['sync:readerTs'] = rTs;
      }
    }

    if (AppPrefs.read(P.syncAppearance, false) && remote['appearance'] is Map) {
      final ap = remote['appearance'] as Map;
      final rTs = (ap['ts'] as int?) ?? 0;
      final lTs = (_box.get('sync:appearanceTs') as int?) ?? 0;
      if (rTs > lTs) {
        if (ap['themeMode'] case final int m when m >= 0 && m < ThemeMode.values.length) puts['themeMode'] = m;
        if (ap['palette'] case final int i when paletteIndexForId(i) >= 0) puts['palette'] = i;
        _putPrefs(ap['p'], (k) => k.startsWith('p.ui.'), puts);
        puts['sync:appearanceTs'] = rTs;
      }
    }

    // 统计：单独存放；删掉的书从对方的统计里去掉（删除之后又读过的留下，见 ReadingStats.stripBook），本机的也删一次
    final statsKey = 'sync:stats:${remote['device']}';
    final statsAtKey = 'sync:statsAt:${remote['device']}';
    final at = remote['at'] as int?;
    final previousAt = _box.get(statsAtKey);
    final storedStats = _box.get(statsKey);
    // 手动导入时，升级前未记时间的已有记录无法证明比备份旧，保留至下一次直接从来源设备拉取。
    final acceptStats = remote['stats'] is Map &&
        (previousAt is! int ? !fromBackup || storedStats == null || storedStats == '{}' : at != null && at >= previousAt);
    // 即使忽略较旧的统计正文，新的删除墓碑仍应作用于已保存的统计。
    final source = acceptStats ? remote['stats'] as Map : (storedStats is String ? _decodeStats(statsKey, storedStats) : const {});
    final purged = Map<String, int>.from((_box.get('stats:purged') as Map?) ?? const {});
    final cutoffs = {for (final e in tomb.entries) if (e.key.startsWith('stats:')) e.key.substring(6): e.value};
    final purge = {for (final e in cutoffs.entries) if (e.value > (purged[e.key] ?? 0)) e.key: e.value};
    var statsChanged = false;
    if (source != null) {
      final stats = Map<String, dynamic>.from(source);
      ReadingStats.stripBooks(stats, cutoffs);
      if (acceptStats && at != null && at != previousAt) puts[statsAtKey] = at;
      final encodedStats = jsonEncode(stats);
      statsChanged = storedStats != encodedStats;
      if (statsChanged) puts[statsKey] = encodedStats;
    }

    // 删除和写入放在最后一起做：前面出错时本机什么都没改
    dels.removeAll(puts.keys);
    puts.removeWhere((key, value) => key != 'lib:books' && _deepEquals(_box.get(key), value));
    dels.removeWhere((k) => !_box.containsKey(k));
    if (puts.isEmpty && dels.isEmpty && purge.isEmpty && removedCharAvatars.isEmpty && readAfter.isEmpty) {
      return false;
    }

    // 两个调用都先更新 Hive 内存，再一起等落盘；删除和写入之间不能让出事件循环。
    final domains = {for (final key in [...puts.keys, ...dels]) key.split(RegExp(r'[:.]')).first};
    if (purge.isNotEmpty || statsChanged) domains.add('stats');
    await Future.wait([if (dels.isNotEmpty) _box.deleteAll(dels), if (puts.isNotEmpty) LibraryStore.putMerged(puts)]);
    if (rulesChanged) ReplaceRules.notifyChanged();
    if (highlightsChanged) HighlightStore.notifyChanged();
    if (puts.containsKey('lib:books')) PageStore.invalidateLooseCount();
    if (removedCharAvatars.isNotEmpty) {
      final keptAvatars = <String>{
        for (final k in _keys('chars:'))
          for (final item in validRows(_box.get(k), (_) => true)) ?attachmentName(item['localAvatar']),
      };
      for (final fileName in removedCharAvatars) {
        if (!keptAvatars.contains(fileName)) {
          await BookCharacters.deleteLocalAvatar(fileName);
        }
      }
    }
    // 先删本机的再记「删过了」：中途被打断的话下次合并会再删一次（按日期删，重复删没有副作用）
    if (purge.isNotEmpty) await purgeBookStats(purge, alreadyStripped: statsKey);
    for (final aid in changedReadAids) {
      await Volumes.refreshDone(aid);
    }
    final rateChanged = puts.keys.any((k) => k.startsWith('vrate:'));
    if (rateChanged) Volumes.metaChanges.value++;
    if (coverChanged || rateChanged) Volumes.changes.value++;
    if (charsChanged || domains.contains('notes')) BookCharacters.changes.value++;
    if (statsChanged || purge.isNotEmpty) ReadingStats.changes.value++;
    changedDomains?.addAll(domains);
    LibraryStore.noteRemovedElsewhere(readAfter);
    return true;
  }

  /// 同一备注各自比较版本；旧版正文只填补本机从未记录过的键。
  static void _mergeNotes(Map<String, dynamic> remote, Map<String, Object?> puts) {
    final notes = remote['notes'] as Map? ?? const {};
    final metadata = remote['noteMeta'] as Map? ?? const {};
    for (final aid in {...notes.keys, ...metadata.keys}) {
      if (_isLocalBook(aid)) continue;
      final texts = notes[aid] as Map? ?? const {};
      final versions = metadata[aid] as Map? ?? const {};
      final localTexts = _box.get('notes:$aid');
      final localVersions = _box.get('noteMeta:$aid');
      final repaired = repairBookNoteMetadata(localTexts, localVersions);
      validateBookNoteMetadata(localTexts, repaired ?? localVersions ?? const {});
      final mergedTexts = {for (final e in (localTexts as Map? ?? const {}).entries) '${e.key}': '${e.value}'};
      final mergedVersions = Map<String, dynamic>.from(repaired ?? localVersions ?? const {});
      for (final key in {...texts.keys, ...versions.keys}) {
        final id = '$key';
        final incoming = NoteVersion.fromMap(versions[key]);
        if (incoming == null) {
          if (!mergedVersions.containsKey(id)) mergedTexts.putIfAbsent(id, () => '${texts[key]}');
          continue;
        }
        final current = NoteVersion.fromMap(mergedVersions[id]);
        final order = current == null ? 1 : incoming.compareTo(current);
        if (order < 0) continue;
        if (order == 0) {
          // 同一设备从备份分叉时可能产生相同版本的不同正文，固定比较顺序以便收敛。
          if (incoming.deleted || (texts[key] as String).compareTo(mergedTexts[id]!) <= 0) continue;
        }
        mergedVersions[id] = incoming.toMap();
        if (incoming.deleted) {
          mergedTexts.remove(id);
        } else {
          mergedTexts[id] = texts[key] as String;
        }
      }
      if (!_deepEquals(mergedTexts, localTexts ?? const {})) puts['notes:$aid'] = mergedTexts;
      if (!_deepEquals(mergedVersions, localVersions ?? const {})) puts['noteMeta:$aid'] = mergedVersions;
    }
  }

  /// 本机分类换了 id：书架顺序、标签顺序和存着分类 id 的设置跟着改。
  static void _renameCatRefs(Map<String, String> ids, Map<String, Object?> puts, Set<String> dels) {
    if (ids.isEmpty) return;
    for (final MapEntry(key: from, value: to) in ids.entries) {
      final order = _box.get('shelfOrder:lib:$from');
      if (order != null) puts['shelfOrder:lib:$to'] = order;
      dels.add('shelfOrder:lib:$from');
    }
    List<String> mapped(Object? v) => [for (final c in ((v as List?) ?? const []).cast<String>()) ids[c] ?? c];
    if (_box.get('shelfTabOrder') != null) puts['shelfTabOrder'] = mapped(_box.get('shelfTabOrder'));
    for (final k in [P.hiddenTabs, P.updInclude, P.updExclude]) {
      if (_box.get('p.$k') != null) puts['p.$k'] = mapped(_box.get('p.$k'));
    }
    final def = _box.get('p.${P.defaultCat}');
    if (ids[def] != null) puts['p.${P.defaultCat}'] = ids[def];
  }

  /// 可选设置并入 [puts]：只收本组已知的键，并按固定字段定义检查类型和范围。
  static void _putPrefs(Object? remote, bool Function(String key) allowed, Map<String, Object?> puts) {
    if (remote is! Map) return;
    for (final e in remote.entries) {
      final k = '${e.key}';
      final v = e.value;
      if (!allowed(k) || v == null) continue;
      final typed = syncPreference(k, v);
      if (typed != null) puts[k] = typed;
    }
  }

  static Future<bool> validAvatar(Uint8List bytes) async => await resizeAvatarBytes(bytes, resize: false) != null;

  static Future<Directory> _avatarDirectory() async {
    try {
      return Directory(p.join((await getApplicationSupportDirectory()).path, 'avatar'));
    } catch (_) {
      return Directory(p.join(Directory.systemTemp.path, 'ark_avatar'));
    }
  }

  /// 仅无文件且无内嵌数据的记录表示明确删除。下载缺失、解码或写盘失败均不推进版本。
  static Future<_AvatarChange> _mergeAvatar(Map<String, dynamic> remote) async {
    const none = (puts: <String, Object?>{}, dels: <String>{}, cleanup: null);
    if (kIsWeb || !AppPrefs.read(P.syncAvatar, true) || remote['avatar'] is! Map) return none;
    final ra = remote['avatar'] as Map;
    final previousPath = _box.get('avatar') as String?;
    final rTs = ra['ts'];
    final lTs = (_box.get('avatar:ts') as int?) ?? 0;
    if (rTs is! int || !validMillis(rTs) || rTs <= lTs) return none;
    final remoteFile = attachmentName(ra['file']);
    if (ra.containsKey('file') && remoteFile == null) return none;
    if (!ra.containsKey('data')) {
      if (remoteFile != null) return none; // JSON 备份不带图片。
      Future<void> cleanup() async {
        if (previousPath == null) return;
        try {
          final dir = await _avatarDirectory();
          if (_box.get('avatar:ts') == rTs && _box.get('avatar') == null && p.equals(p.dirname(previousPath), dir.path)) {
            await File(previousPath).delete();
          }
        } catch (e) {
          debugPrint('清理旧头像失败：$e');
        }
      }
      return (puts: <String, Object?>{'avatar:ts': rTs}, dels: {'avatar', 'sync:avatarUp', 'sync:avatarFile'}, cleanup: cleanup);
    }
    try {
      final data = ra['data'];
      final Uint8List bytes;
      if (data is Uint8List) {
        bytes = data; // WebDAV 取得的原始字节，不再来回转 Base64。
      } else if (data is String && data.length <= ((avatarSourceMaxBytes + 2) ~/ 3) * 4) {
        bytes = base64Decode(data);
      } else {
        return none;
      }
      final checked = await resizeAvatarBytes(bytes, resize: false);
      if (checked == null) return none;
      final reusable = remoteFile != null && identical(checked.bytes, bytes);
      final dir = await _avatarDirectory();
      await dir.create(recursive: true);
      final dest = File(p.join(dir.path, 'remote_${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(1 << 30)}${checked.ext}'));
      await writeFileAtomic(dest, checked.bytes);
      Future<void> cleanup() async {
        try {
          final active = _box.get('avatar');
          if (active != dest.path) {
            await dest.delete();
          } else if (previousPath != null && previousPath != active && p.equals(p.dirname(previousPath), dir.path)) {
            await File(previousPath).delete();
          }
        } catch (e) {
          debugPrint('清理旧头像失败：$e');
        }
      }

      return (
        puts: <String, Object?>{
          'avatar': dest.path,
          'avatar:ts': rTs,
          if (reusable) ...{'sync:avatarUp': rTs, 'sync:avatarFile': remoteFile},
        },
        // 内嵌或已转码的旧文件需要重新发布，不能继续引用不兼容的远端原图。
        dels: reusable ? <String>{} : {'sync:avatarUp', 'sync:avatarFile'},
        cleanup: cleanup,
      );
    } catch (e, st) {
      debugPrint('合并头像失败：$e\n$st');
      return none;
    }
  }

  /// 删掉一本书的统计：记下墓碑（本机已删过，下次合并不用再删），已经同步来的其他设备的统计也去掉。
  static Future<void> forgetBookStats(String aid, int at) async {
    final tomb = tombs();
    final cutoff = max(at, tomb['stats:$aid'] ?? 0);
    tomb['stats:$aid'] = cutoff;
    // 先持久化删除意图，再按原时间清理各来源。写到一半退出时完成标记仍落后。
    if ((_box.get('sync:tomb') as Map?)?['stats:$aid'] != cutoff) await _box.put('sync:tomb', tomb);
    await _purgeSources({aid: cutoff});
  }

  /// 合并和启动恢复共用。先回放可重试的本机清理日志，再按来源清理，全部成功才推进完成标记。
  static Future<void> purgeBookStats(Map<String, int> cutoffs, {String? alreadyStripped}) async {
    for (final e in cutoffs.entries) {
      await ReadingStats.purgeLocal(e.key, before: e.value);
    }
    await _purgeSources(cutoffs, alreadyStripped: alreadyStripped);
  }

  static Future<void> _purgeSources(Map<String, int> cutoffs, {String? alreadyStripped}) async {
    final writes = <String, Object?>{};
    for (final key in _keys('sync:stats:')) {
      if (key == alreadyStripped) continue;
      final raw = _box.get(key);
      if (raw is! String) continue;
      final source = _decodeStats(key, raw);
      if (source == null) continue;
      final stats = Map<String, dynamic>.of(source);
      ReadingStats.stripBooks(stats, cutoffs);
      final next = jsonEncode(stats);
      if (next != raw) writes[key] = next;
    }
    final purged = Map<String, int>.from((_box.get('stats:purged') as Map?) ?? const {});
    for (final e in cutoffs.entries) {
      if (e.value > (purged[e.key] ?? 0)) {
        purged[e.key] = e.value;
        writes['stats:purged'] = purged;
      }
    }
    if (writes.isNotEmpty) await _box.putAll(writes);
  }

  /// 其他设备的统计（设备 → 内容），统计页把它们加到本机数据上。
  /// 统计页一次构建要调用几百次：原文没变就复用解码结果（只读，调用方不要改）。
  static Iterable<Map<String, dynamic>> otherStats() => [
    for (final k in _keys('sync:stats:'))
      if (_box.get(k) case final String raw) ?_decodeStats(k, raw),
  ];

  static final _statsCache = <String, (String, Map<String, dynamic>?)>{};

  /// 释放其他设备阅读统计的内存解码缓存。
  static void evictMemory() => _statsCache.clear();

  static Map<String, dynamic>? _decodeStats(String key, String raw) {
    final hit = _statsCache[key];
    if (hit != null && hit.$1 == raw) return hit.$2;
    try {
      final m = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      validateSyncStats(m);
      _statsCache[key] = (raw, m);
      return m;
    } catch (_) {
      // 旧备份可含损坏的其他设备统计。保留原文供下次同步修复，避免统计页崩溃。
      _statsCache[key] = (raw, null);
      return null;
    }
  }
}

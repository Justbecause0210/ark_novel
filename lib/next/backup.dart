import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart' show compute, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart' show ThemeMode;
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app_prefs.dart';
import 'avatar.dart';
import 'bookmarks.dart';
import 'chapter_list.dart';
import 'files.dart';
import 'highlights.dart';
import 'legacy_cleanup.dart' show localImportPrefix;
import 'library.dart';
import 'meta_cache.dart';
import 'stats.dart';
import 'swipe.dart' show SwipeAct;
import 'sync.dart';
import 'sync_merge.dart';
import 'sync_validation.dart';
import 'theme.dart';

/// 完整备份：一个 zip，里面是本地数据库里除登录信息外的全部键（`data.json`），加上自选的头像和字体（`files/`）。
/// 封面、缓存的正文能重新下载，不进备份，恢复时也不动。
/// 恢复是整份覆盖：导入时先解压到 [_pending]，重新打开 App 时在打开数据库之前换上，所以不用管运行中的各种状态。
class Backup {
  Backup._();

  static Box get _box => Hive.box('session');

  static const _pending = 'restore_pending';
  static const _dirs = ['avatar', 'font', 'reader_bg', 'char_avatar'];
  static const _fileKeys = [('avatar', 'avatar'), ('font:path', 'font'), ('reader_bg:path', 'reader_bg')];
  // 旧版本已经发布 ready 时，暂存库也可能带着备份里的这些偏好。
  static const _localPrefs = {'p.sec.lock', 'p.sec.lockAfter', 'p.sec.secure', 'p.${P.appUpdateAuto}'};

  /// 登录信息、代理、WebDAV 账号和这台设备的同步身份留在本机：不进备份，恢复时也不动。
  /// `sync:device` 跟着备份走的话，恢复到另一台设备后两台用同一个 ID，同步时互相覆盖、也不再合并对方。
  static const _localKeys = {
    'cookie',
    'ua',
    'savedUser',
    'savedPass',
    'savedPassMoved',
    'userHtml',
    'proxy',
    'nativeNet',
    'sync:viaProxy',
    'keepSeconds',
    'orientation',
    ..._localPrefs,
    'sync:url',
    'sync:user',
    'sync:pass',
    'sync:folder',
    'sync:device',
    'sync:noteClock',
    'sync:avatarUp',
    'sync:avatarFile',
    'sync:last',
    'sync:restoreGeneration',
    'sync:passMoved',
    'lib:imported',
    'lib:ops',
    'lib:opsFor',
    'lib:shelves',
    'imgShrunk2',
    'imgHq',
    'coverSkipDropped',
    'coverRetrimmed',
    'localImportsPurged',
    'unlock:addon',
  };

  /// 不随备份迁移的键；恢复书架时单独重置账号绑定与操作队列。
  /// `shelf3d:` 是立体/书脊书架停在哪本，只是这台设备的界面状态，恢复到别的设备不该改那边的位置。
  static bool _isLocal(String k) => _localKeys.contains(k) || k.startsWith('cf:') || k.startsWith('unlock:txt:') || k.startsWith('shelf3d:');

  /// 可再生缓存键：新导出排除出备份（缩小体积），旧备份里若带有则仍兼容恢复（下次启动自动迁入 `meta_cache`）。
  static bool _isCache(String k) => MetaCache.isCacheKey(k);

  @visibleForTesting
  static bool isLocalKey(String k) => _isLocal(k);

  @visibleForTesting
  static bool isCacheKey(String k) => _isCache(k);

  static Map<String, dynamic> makeData() => {
    'backup': 3,
    'at': DateTime.now().millisecondsSinceEpoch,
    'device': Sync.deviceId,
    'box': {for (final k in _box.keys.whereType<String>().where((k) => !_isLocal(k) && !_isCache(k) && !LibraryStore.isBookPatch(k))) k: k == 'lib:books' ? LibraryStore.snapshot() : _box.get(k)},
  };

  static String make() => jsonEncode(makeData());

  static Future<String> _supportDir() async => (await getApplicationSupportDirectory()).path;

  static Future<void> _packMap(({String out, Map<String, dynamic> data, String supportDir}) a) =>
      _pack(a.out, jsonEncode(a.data), a.supportDir, a.data['box']['avatar']);

  static dynamic _decodeJson(String json) => jsonDecode(json);

  /// 打包成临时目录里的 zip，返回文件路径（大 Map 的 `jsonEncode` 放到后台 Isolate 执行）。
  static Future<String> export() async {
    final dir = await (await getTemporaryDirectory()).createTemp('ark_backup_');
    try {
      final out = p.join(dir.path, 'ark_novel_backup.zip');
      await compute(_packMap, (out: out, data: makeData(), supportDir: await _supportDir()));
      return out;
    } catch (_) {
      await dir.delete(recursive: true);
      rethrow;
    }
  }

  /// 检查并解压 zip，下次打开 App 时生效。
  static Future<void> importZip(String zip) async {
    final dir = await _supportDir();
    await compute((a) => unpack(a.zip, a.dir), (zip: zip, dir: dir));
    await Hive.close();
  }

  static Future<bool> hasPending(String supportDir) => Directory(p.join(supportDir, _pending)).exists();

  static Future<void> applyPending() async => apply(await _supportDir());

  static Future<void> pack(String out, String data, String supportDir) async {
    final decoded = jsonDecode(data);
    final box = decoded is Map ? decoded['box'] : null;
    await _pack(out, data, supportDir, box is Map ? box['avatar'] : null);
  }

  static Future<void> _pack(String out, String data, String supportDir, Object? avatarPath) async {
    var total = utf8.encode(data).length;
    // 只读取快照指定的那一份，先固定字节，避免扫描其他附件期间后台同步换图、删图。
    final avatar = attachmentName(avatarPath);
    Uint8List? avatarBytes;
    if (avatarPath != null && avatarPath != '') {
      if (avatar == null) throw const FormatException('头像文件名无效，请重新选择头像后再备份');
      final file = File(p.join(supportDir, 'avatar', avatar));
      if (await FileSystemEntity.type(file.path, followLinks: false) == FileSystemEntityType.file) avatarBytes = await readAvatarSource(file);
      if (avatarBytes == null) throw const FormatException('备份所需的头像文件缺失、为空或过大，请重新选择头像后再备份');
      total += avatarBytes.length;
    }
    final attachments = <String, File>{};
    for (final d in _dirs) {
      if (d == 'avatar') continue;
      final dir = Directory(p.join(supportDir, d));
      if (!await dir.exists()) continue;
      await for (final f in dir.list(followLinks: false).where((e) => e is File).cast<File>()) {
        final name = p.basename(f.path);
        attachments['files/$d/$name'] = f;
        total += await f.length();
      }
    }
    // 和 [unpack] 同一个上限：超了导出也恢复不了
    if (total > _maxUnpackedBytes) throw const FormatException('备份超过 256 MB（多半是字体太多），删掉一些字体再导出');
    try {
      final zip = ZipFileEncoder()..create(out);
      try {
        zip.addArchiveFile(ArchiveFile.string('data.json', data));
        if (avatarBytes != null) zip.addArchiveFile(ArchiveFile.noCompress('files/avatar/$avatar', avatarBytes.length, avatarBytes));
        for (final entry in attachments.entries) {
          await zip.addFile(entry.value, entry.key);
        }
      } finally {
        await zip.close();
      }
    } catch (_) {
      final file = File(out);
      if (await file.exists()) await file.delete();
      rethrow;
    }
  }

  static const _maxUnpackedBytes = 256 << 20;

  /// 先解压到临时目录，全部成功才改名成 [_pending]，中途出错不会留下半份。文件来自外部：只认约定好的路径。
  static Future<void> unpack(String zip, String supportDir) async {
    final tmp = Directory(p.join(supportDir, '$_pending.tmp'));
    if (await tmp.exists()) await tmp.delete(recursive: true);
    try {
      final input = InputFileStream(zip);
      try {
        var totalBytes = 0;
        for (final f in ZipDecoder().decodeStream(input).files) {
          if (!f.isFile) continue;
          final parts = f.name.split('/');
          final validSub = parts.length == 3 &&
              parts[0] == 'files' &&
              _dirs.contains(parts[1]) &&
              attachmentName(parts[2]) == parts[2];
          final ok = f.name == 'data.json' || validSub;
          if (!ok) throw const FormatException('不是 Ark Novel 的备份文件');
          totalBytes += f.size;
          if (f.size < 0 || totalBytes > _maxUnpackedBytes) throw const FormatException('备份文件超出大小限制');
          final dest = File(p.join(tmp.path, f.name));
          await dest.parent.create(recursive: true);
          final output = OutputFileStream(dest.path);
          try {
            f.writeContent(output);
          } finally {
            await output.close();
          }
          final crc = await dest.openRead().fold<int>(0, (sum, bytes) => getCrc32(bytes, sum));
          if (await dest.length() != f.size || crc != f.crc32) throw const FormatException('备份文件内容损坏');
        }
      } finally {
        await input.close();
      }
      final data = File(p.join(tmp.path, 'data.json'));
      if (!await data.exists()) throw const FormatException('不是 Ark Novel 的备份文件');
      final m = jsonDecode(await data.readAsString());
      if (m is! Map || m['backup'] != 3 || m['box'] is! Map) throw const FormatException('不是 Ark Novel 的备份文件');
      // 备份时没有的目录也建出来，恢复时才会把本机多出来的清掉
      for (final d in _dirs) {
        await Directory(p.join(tmp.path, 'files', d)).create(recursive: true);
      }
      final pending = Directory(p.join(supportDir, _pending));
      if (await pending.exists()) throw StateError('上一次备份恢复尚未结束，请重启后再导入');
      await tmp.rename(pending.path);
    } catch (_) {
      if (await tmp.exists()) await tmp.delete(recursive: true);
      rethrow;
    }
  }

  // ready 只在新数据库已关闭并读回后发布。附件先换，最后一次同卷文件改名提交数据库。
  // ready 存在且 staged/session.hive 已消失表示提交成功，即使进程还没来得及清理现场。
  static Future<void> apply(String supportDir) async {
    final pending = Directory(p.join(supportDir, _pending));
    final retired = Directory(p.join(supportDir, '${_pending}_finished'));
    if (await retired.exists()) await retired.delete(recursive: true);
    if (!await pending.exists()) return;
    final ready = File(p.join(pending.path, 'ready'));
    final prepared = await ready.exists();
    final live = await Hive.openBox('session');
    final database = File(live.path!);
    final stage = Directory(p.join(database.parent.path, 'ark_restore_staging'));
    final staged = File(p.join(stage.path, p.basename(database.path)));
    final Map<dynamic, dynamic> local;
    try {
      local = {
        for (final k in prepared ? _localPrefs : live.keys)
          if ((k is! String || _isLocal(k)) && live.containsKey(k)) k: live.get(k),
      };
    } finally {
      await live.close();
    }

    late final ({List<String> paths, File? originalAvatar}) attachments;
    if (!prepared) {
      try {
        await _prepareDatabase(pending, stage, supportDir, local);
        attachments = await _checkDatabase(stage, supportDir);
      } catch (_) {
        // 未发布 ready，正式库与附件尚未变动。
        if (await stage.exists()) await stage.delete(recursive: true);
        rethrow;
      }
      final dirs = <String>[];
      for (final d in _dirs) {
        // 兼容旧版本恢复中断时已经移走的目录。
        if (await Directory(p.join(pending.path, 'files', d)).exists()) dirs.add(d);
      }
      final temp = await File('${ready.path}.tmp').writeAsString(jsonEncode(dirs), flush: true);
      await temp.rename(ready.path);
    }
    if (await staged.exists()) {
      final dirs = _attachmentDirs(await ready.readAsString());
      try {
        // 上一版本可能在发布 ready 后退出。重试也要按当前规则复核，并沿用正式库的本机偏好。
        if (prepared) attachments = await _checkDatabase(stage, supportDir, localPrefs: local);
        // ready 已指向转码文件，重试不再依赖原件。只清理暂存目录里被转码替换的那一份。
        await attachments.originalAvatar?.delete();
        await Directory(p.join(pending.path, 'previous')).create(recursive: true);
        for (final d in dirs) {
          final src = Directory(p.join(pending.path, 'files', d));
          if (!await src.exists()) continue;
          final dest = Directory(p.join(supportDir, d));
          if (await dest.exists()) await dest.rename(p.join(pending.path, 'previous', d));
          await src.rename(dest.path);
        }
        for (final path in attachments.paths) {
          if (!await File(path).exists()) throw const FormatException('恢复附件不完整');
        }
        await staged.rename(database.path);
      } catch (_) {
        await _rollbackAttachments(pending, supportDir, dirs);
        rethrow;
      }
    }
    // 先把整个日志移出启动路径，再递归删除。清理被打断也不会重复应用。
    if (await stage.exists()) await stage.delete(recursive: true);
    await pending.rename(retired.path);
    await retired.delete(recursive: true);
  }

  static List<String> _attachmentDirs(String json) {
    final dirs = jsonDecode(json);
    if (dirs is! List || dirs.any((d) => !_dirs.contains(d))) throw const FormatException('恢复日志损坏');
    return dirs.cast<String>();
  }

  static Future<void> _prepareDatabase(Directory pending, Directory stage, String supportDir, Map<dynamic, dynamic> local) async {
    final data = jsonDecode(await File(p.join(pending.path, 'data.json')).readAsString());
    if (data is! Map || data['backup'] != 3 || data['box'] is! Map) throw const FormatException('不是有效的备份文件');
    final saved = Map<String, dynamic>.from(data['box'] as Map);
    final from = data['device'] ?? saved['sync:device'];
    saved.removeWhere((k, _) => _isLocal(k) || LibraryStore.isBookPatch(k));
    // bid 和待推送操作属于网站账号，恢复后首次拉取按 aid 重新绑定。
    if (saved['lib:books'] case final Map books) {
      for (final book in books.values.whereType<Map>()) {
        book.remove('bid');
      }
    }
    local.removeWhere((k, _) => const {'lib:imported', 'lib:ops', 'lib:opsFor', 'lib:shelves'}.contains(k));
    saved.remove('lib:sync');
    final timestamp = data['at'];
    if (timestamp != null && (timestamp is! int || timestamp <= 0 || !validMillis(timestamp))) throw const FormatException('备份时间无效');
    // 未标时间的早期 ZIP 同样无法证明其中的数据仍受云端墓碑保护。
    final at = timestamp as int? ?? 1;
    final last = local['sync:last'] as int? ?? 0;
    if ((last > 0 && at < last) || (last == 0 && at < SyncMerge.tombCutoff)) local['sync:last'] = at;
    for (final k in saved.keys) {
      if (utf8.encode(k).length > 255) throw const FormatException('备份中的数据键过长');
    }
    await _restoreAttachmentPaths(saved, pending, supportDir);
    if (await stage.exists()) await stage.delete(recursive: true);
    final box = await Hive.openBox('session', path: stage.path);
    try {
      await box.putAll({...saved, ...local, 'sync:restoreGeneration': ((local['sync:restoreGeneration'] as int?) ?? 0) + 1});
      await ReadingStats.recoverPendingPurge();
      final own = local['sync:device'];
      if (from is String && from != own) {
        validateSyncStats(SyncMerge.localStats());
        await Sync.adoptLocalStatsAs(from, snapshotAt: data['at'] as int?);
        if (own is String) await Sync.restoreOwnStatsFromSynced(own);
      }
      await box.flush();
    } finally {
      await box.close();
    }
  }

  static Future<({List<String> paths, File? originalAvatar})> _checkDatabase(Directory stage, String supportDir, {Map<dynamic, dynamic>? localPrefs}) async {
    final checked = await Hive.openBox('session', path: stage.path, crashRecovery: false);
    try {
      if (localPrefs != null) {
        await checked.deleteAll(_localPrefs.where((key) => !localPrefs.containsKey(key)));
        await checked.putAll(localPrefs);
      }
      for (final key in checked.keys.whereType<String>()) {
        if (key.startsWith('noteMeta:')) {
          final aid = key.substring('noteMeta:'.length);
          validateBookNoteMetadata(checked.get('notes:$aid'), checked.get(key));
        }
        if (!_validStoredValue(key, checked.get(key))) throw FormatException('备份中的 $key 数据无效');
      }
      validateSyncStats(SyncMerge.localStats());
      for (final entry in ((checked.get('lib:books') as Map?) ?? const {}).entries) {
        final book = LibBook.fromMap(entry.value as Map);
        if (book.aid != entry.key || !validMillis(book.added) || (entry.value['cats'] as List?)?.any((c) => c is! String) == true) {
          throw const FormatException('备份中的书架数据无效');
        }
      }
      for (final cat in (checked.get('lib:cats') as List?) ?? const []) {
        if (cat is! Map || cat['id'] is! String || cat['name'] is! String || (cat['ts'] != null && cat['ts'] is! int)) {
          throw const FormatException('备份中的书架分类无效');
        }
      }
      final paths = <String>[];
      File? originalAvatar;
      for (final (key, dir) in _fileKeys) {
        final path = checked.get(key);
        if (path == null || path == '') continue;
        final name = attachmentName(path);
        if (name == null) throw FormatException('备份中的 $key 附件名无效');
        var target = p.join(supportDir, dir, name);
        if (key == 'avatar') {
          // 首次恢复和已发布 ready 后的重试都要验证即将安装的那一份，不能借用本机同名文件。
          final source = Directory(p.join(supportDir, _pending, 'files', dir));
          final file = File(await source.exists() ? p.join(source.path, name) : target);
          final raw = await readAvatarSource(file);
          final image = raw == null ? null : await resizeAvatarBytes(raw, resize: false);
          if (image == null) throw const FormatException('备份中的头像文件无效');
          if (!identical(raw, image.bytes)) {
            // ready 之前中断仍要能按 data.json 的原名重试，不能先删除原附件。
            final converted = p.extension(name).toLowerCase() == image.ext ? name : 'restored_${getCrc32(image.bytes)}${image.ext}';
            await writeFileAtomic(File(p.join(file.parent.path, converted)), image.bytes);
            if (converted != name && file.parent.path == source.path) originalAvatar = file;
            target = p.join(supportDir, dir, converted);
          }
        }
        if (path != target) await checked.put(key, target);
        paths.add(target);
      }
      return (paths: paths, originalAvatar: originalAvatar);
    } finally {
      await checked.close();
    }
  }

  /// 先检查将要安装的目录，不能用本机尚未替换的同名文件补齐残缺备份。
  static Future<void> _restoreAttachmentPaths(Map<String, dynamic> saved, Directory pending, String supportDir) async {
    Future<Directory> source(String dir) async {
      final staged = Directory(p.join(pending.path, 'files', dir));
      return await staged.exists() ? staged : Directory(p.join(supportDir, dir)); // 旧版本可能已移走目录
    }

    for (final (key, dir) in _fileKeys) {
      final path = saved[key];
      if (path == null || path == '') continue;
      final name = attachmentName(path);
      if (name == null || !await File(p.join((await source(dir)).path, name)).exists()) throw FormatException('备份中缺少 $key 对应的附件');
      saved[key] = p.join(supportDir, dir, name);
    }
    // 早期 WebDAV 会带入其他设备的人物头像文件名。没有相应文件时仅去掉悬空引用，保留词条。
    Set<String>? portraits;
    for (final key in saved.keys.where((key) => key.startsWith('chars:'))) {
      final rows = saved[key];
      if (rows is! List) continue;
      for (final row in rows.whereType<Map>()) {
        final path = row['localAvatar'];
        if (path is! String || path.isEmpty) continue;
        if (portraits == null) {
          final dir = await source('char_avatar');
          portraits = await dir.exists() ? await dir.list(followLinks: false).where((f) => f is File).map((f) => p.basename(f.path)).toSet() : <String>{};
        }
        final name = attachmentName(path);
        row['localAvatar'] = portraits.contains(name) ? name : '';
      }
    }
  }

  static bool _validStoredValue(String key, Object? v) {
    if (!validStoredPreference(key, v)) return false;
    if (key.startsWith('chl:')) return ChapterListOptions.validMap(v);
    if (key.startsWith('chars:')) return v is List && v.every((row) => validCharacter(row, key.substring(6)));
    if (key.startsWith('vols:')) return v is List && v.every(validVolume);
    if (key.startsWith('progress:')) {
      return v is List && v.length >= 2 && v[0] is String && v[1] is int && (v.length < 3 || validMillis(v[2]));
    }
    if (key.startsWith('vcover2:') || key.startsWith('notes:')) return v is Map && v.values.every((e) => e is String);
    if (const ['read:', 'vpick:', 'shelfOrder:'].any(key.startsWith) ||
        const {'shelfTabOrder', 'shelfFilter', 'stats:seen', 'searchHistory'}.contains(key)) {
      return v is List && v.every((e) => e is String);
    }
    if (const ['vdone:', 'vpickTs:', 'vrate:', 'vrateTs:'].any(key.startsWith) ||
        const {'sync:tomb', 'stats:purged', 'updates:known'}.contains(key)) {
      return v is Map && v.values.every(validMillis);
    }
    if (const ['updates:at:', 'ratingTs:', 'readchars:', 'rating:'].any(key.startsWith)) return validMillis(v);
    return switch (key) {
      'themeMode' => v is int && v >= 0 && v < ThemeMode.values.length,
      'palette' => v is int && paletteIndexForId(v) >= 0,
      'history2' => v is List && v.every(validHistory),
      'rules' => v is List && v.every(validRule),
      'updates' => v is List && v.every(validUpdate),
      'highlights' => v is List && v.every((row) => row is Map && HighlightEntry.fromMap(row) != null && validMillis(row['at'])),
      'bookmarks' => v is List && Bookmarks.storedRecords(v).length == v.length &&
          v.every((row) => const ['book', 'chapter', 'excerpt'].every((k) => row[k] == null || row[k] is String)),
      'swipeLeft' || 'swipeRight' => v is int && v >= 0 && v < SwipeAct.values.length,
      'font:family' => v is String,
      'node' || 'shelfSort' || 'shelfDisplay' => v is int,
      'incognito' || 'catReverse' => v is bool,
      'avatar:ts' || 'updates:check' || 'updates:seen' || 'sync:prefsTs' || 'sync:readerTs' || 'sync:appearanceTs' => validMillis(v),
      _ => true,
    };
  }

  static Future<void> _rollbackAttachments(Directory pending, String supportDir, List<String> dirs) async {
    for (final d in dirs.reversed) {
      final src = Directory(p.join(pending.path, 'files', d));
      final dest = Directory(p.join(supportDir, d));
      final old = Directory(p.join(pending.path, 'previous', d));
      if (!await src.exists()) await dest.rename(src.path);
      if (await old.exists()) await old.rename(dest.path);
    }
  }

  /// 用户主动放弃恢复。未提交时先还原附件；已提交时保留新的整套数据。
  static Future<void> discardPending(String supportDir) async {
    final pending = Directory(p.join(supportDir, _pending));
    if (!await pending.exists()) return;
    final live = await Hive.openBox('session');
    final database = File(live.path!);
    await live.close();
    final stage = Directory(p.join(database.parent.path, 'ark_restore_staging'));
    final ready = File(p.join(pending.path, 'ready'));
    if (await ready.exists() && await File(p.join(stage.path, p.basename(database.path))).exists()) {
      await _rollbackAttachments(pending, supportDir, _attachmentDirs(await ready.readAsString()));
    }
    final retired = Directory(p.join(supportDir, '${_pending}_finished'));
    if (await retired.exists()) await retired.delete(recursive: true);
    if (await stage.exists()) await stage.delete(recursive: true);
    await pending.rename(retired.path);
    await retired.delete(recursive: true);
  }

  // ---- 旧版的 JSON 备份（backup: 2）----

  static const _exact = {'lib:books', 'lib:cats', 'shelfTabOrder', 'shelfOpts', 'catReverse', 'incognito'};
  static const _prefixes = ['shelfOrder:', 'vcover2:', 'vpick:', 'vrate:', 'r.', 'p.', 'swipe', 'chl:'];

  static bool _wanted(String k) => _exact.contains(k) || _prefixes.any(k.startsWith);

  /// 导入旧版的 JSON 备份：只合并，不覆盖现有的。同步快照按同步规则并入（本机自己导出的跳过）；书架里没有的书、没有的分类补上；
  /// 其余设置只补本机还没有的；删除过（有墓碑）的书和分类不补回来。返回恢复了多少本书。
  static Future<int> restore(String json) async {
    final decoded = !kIsWeb && json.length > 64 * 1024 ? await compute(_decodeJson, json) : jsonDecode(json);
    if (decoded is! Map<String, dynamic>) throw const FormatException('不是有效的备份文件');
    final m = decoded;
    try {
      await Sync.importDecodedBackup(m);
    } on StaleSnapshotException {
      // 太旧的快照不按同步规则合并，下面只补书架上还没有、也没删过的书
    }
    final extra = m['extra'];
    if (extra is! Map) return 0;
    var books = 0;
    for (final e in extra.entries) {
      final k = e.key as String;
      if (!_wanted(k) || _isLocal(k) || !_validStoredValue(k, e.value)) continue;
      if (k == 'lib:books') {
        if (e.value is! Map) continue;
        final mine = LibraryStore.snapshot();
        for (final b in (e.value as Map).entries) {
          final aid = b.key as String;
          if (mine.containsKey(aid) || aid.startsWith(localImportPrefix) || !validShelfBook(aid, b.value)) continue;
          final row = b.value as Map;
          if (Sync.isDeleted('lib:$aid', (row['added'] as int?) ?? 0)) continue;
          // 与 ZIP 恢复一致，网站编号等当前账号下次对账时重新绑定。
          mine[aid] = LibBook.fromMap({...row, 'aid': aid, 'title': row['title'] ?? '', 'bid': null}).toMap();
          books++;
        }
        if (books > 0) await LibraryStore.putMerged({k: mine});
      } else if (k == 'lib:cats') {
        final mine = ((_box.get(k) as List?) ?? const []).cast<Map>().toList();
        final ids = mine.map((c) => c['id']).toSet();
        await _box.put(k, [
          ...mine,
          for (final c in validRows(e.value, validShelfCategory))
            if (!Sync.isDeleted('cat:${c['id']}', (c['ts'] as int?) ?? 0) && ids.add(c['id'])) c,
        ]);
      } else if (!_box.containsKey(k)) {
        await _box.put(k, e.value);
      }
    }
    return books;
  }
}

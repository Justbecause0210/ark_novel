import 'app_prefs.dart';
import 'note_versions.dart';

bool validVolume(Object? v) => v is Map && v['t'] is String && v['c'] is List && (v['c'] as List).every((c) => c is String) && (v['i'] == null || v['i'] is String);

bool validRule(Object? v) => v is Map && v['p'] is String && v['r'] is String && v['e'] is bool &&
    const ['n', 'id', 'a'].every((k) => v[k] == null || v[k] is String) &&
    const ['k', 'c', 'ts'].every((k) => v[k] == null || v[k] is int);

bool validMillis(Object? v) => v is int && v >= -8640000000000000 && v <= 8640000000000000;

/// 本机时钟落后时也让新操作排在已见版本之后，不越过 DateTime 的上限。
int nextSyncTime(int now, int previous) {
  if (now > previous) return now;
  return previous >= 8640000000000000 ? 8640000000000000 : previous + 1;
}

bool validHistory(Object? v) => v is Map && const ['aid', 'cid', 'title', 'img', 'chapter'].every((k) => v[k] is String) && validMillis(v['time']);

bool validUpdate(Object? v) => validHistory(v);

/// 旧快照可省略书号和可选字段。网站操作编号属于当前账号，导入时单独忽略。
bool validShelfBook(String aid, Object? v) {
  if (aid.isEmpty || v is! Map || (v['aid'] != null && v['aid'] != aid)) return false;
  final cats = v['cats'];
  return const ['title', 'img', 'name'].every((k) => v[k] == null || v[k] is String) &&
      const ['added', 'ts'].every((k) => v[k] == null || validMillis(v[k])) &&
      (v['done'] == null || v['done'] is bool) &&
      (cats == null || cats is List && cats.every((c) => c is String));
}

bool validShelfCategory(Object? v) =>
    v is Map && v['id'] is String && (v['id'] as String).isNotEmpty && v['name'] is String && (v['ts'] == null || validMillis(v['ts']));

/// 旧词条可省略书号和可选字段，名称、别名等不能把错误类型带进人物词典。
bool validCharacter(Object? v, String aid) {
  if (v is! Map || v['id'] is! String || (v['id'] as String).isEmpty || v['name'] is! String || (v['name'] as String).trim().isEmpty) return false;
  final aliases = v['aliases'];
  const textFields = ['orig', 'originalName', 'role', 'avatar', 'avatarUrl', 'localAvatar', 'summary', 'cnSummary', 'ruleId'];
  return (v['aid'] == null || v['aid'] == aid) &&
      (aliases == null || aliases is List && aliases.every((a) => a is String)) &&
      textFields.every((k) => v[k] == null || v[k] is String) &&
      const ['bgmId', 'spoilerVol', 'color'].every((k) => v[k] == null || v[k] is int) &&
      (v['ts'] == null || validMillis(v['ts']));
}

/// 路径来自另一台设备，不能按当前系统的分隔符解释，也不接受盘符、父目录或流名称。
String? attachmentName(Object? path) {
  if (path is! String) return null;
  final name = path.replaceAll(r'\', '/').split('/').last;
  if (name.isEmpty || name == '.' || name == '..' || name.contains(':') || name.contains('\x00')) return null;
  return name;
}

Iterable<Map> validRows(Object? raw, bool Function(Object?) valid) =>
    raw is List ? raw.whereType<Map>().where(valid) : const <Map>[];

/// 校验一本书的版本与正文。旧版的正文可以没有版本，墓碑可以单独存在。
void validateBookNoteMetadata(Object? notes, Object? metadata) {
  if ((notes != null && notes is! Map) || metadata is! Map) throw const FormatException('备注数据格式无效');
  final texts = notes as Map? ?? const {};
  for (final entry in metadata.entries) {
    final version = NoteVersion.fromMap(entry.value);
    if (entry.key is! String || version == null) throw const FormatException('备注版本无效');
    if (version.deleted ? texts.containsKey(entry.key) : texts[entry.key] is! String) {
      throw const FormatException('备注版本与正文不一致');
    }
  }
}

/// 本机一本书的备注版本和正文对不上时（例如写入途中 App 被杀）给出修好的版本表，对得上返回 null。
/// 只丢掉对不上的版本记录、保留正文：这条备注随后按没有版本的旧备注处理，其他设备的版本会补回来，
/// 不会把本机并没删除的备注同步成删除，也不会让一次坏数据挡住之后所有同步。
Map<String, dynamic>? repairBookNoteMetadata(Object? notes, Object? metadata) {
  if (metadata == null) return null;
  if (metadata is! Map) return <String, dynamic>{};
  final texts = notes is Map ? notes : const {};
  Map<String, dynamic>? fixed;
  for (final entry in metadata.entries) {
    final version = NoteVersion.fromMap(entry.value);
    final ok = entry.key is String && version != null && (version.deleted ? !texts.containsKey(entry.key) : texts[entry.key] is String);
    if (!ok) (fixed ??= {for (final e in metadata.entries) '${e.key}': e.value}).remove('${entry.key}');
  }
  return fixed;
}

void validateSnapshotNotes(Object? notes, Object? metadata) {
  if (notes != null && (notes is! Map || notes.entries.any((e) => e.key is! String || e.value is! Map))) {
    throw const FormatException('同步文件的备注格式无效');
  }
  if (metadata is! Map) throw const FormatException('同步文件的备注版本格式无效');
  for (final entry in metadata.entries) {
    if (entry.key is! String) throw const FormatException('备注的书籍编号无效');
    validateBookNoteMetadata((notes as Map?)?[entry.key], entry.value);
  }
}

/// 同步文件是外部输入。先检查整份快照的身份和统计，错误时不写任何本机数据。
/// v1/v2 的旧快照允许没有 at；新快照必须有时间，不能绕过过期判断。
void validateSyncSnapshot(Map<String, dynamic> remote) {
  final version = remote['v'];
  final device = remote['device'];
  if (version is! int || version < 1 || version > 3 || device is! String || !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(device)) {
    throw const FormatException('同步文件的版本或设备编号无效');
  }
  final at = remote['at'];
  if ((at != null || version == 3) && (at is! int || at <= 0 || !validMillis(at))) throw const FormatException('同步文件的时间无效');
  validateSnapshotNotes(remote['notes'], remote.containsKey('noteMeta') ? remote['noteMeta'] : const {});
  validateSyncStats(remote['stats']);
}

void validateSyncStats(Object? stats) {
  if (stats == null) return; // 旧快照可能没有统计
  bool ints(Object? v) => v is Map && v.keys.every((k) => k is String) && v.values.every((n) => n is int && n >= 0);
  bool dates(Object? v) => v is List && v.every((d) => d is String && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(d));
  bool valid = stats is Map;
  if (stats is Map) {
    for (final key in ['day', 'book', 'last']) {
      if (stats[key] != null && !ints(stats[key])) valid = false;
    }
    if (stats['chapters'] != null && (stats['chapters'] is! int || (stats['chapters'] as int) < 0)) valid = false;
    final meta = stats['meta'];
    if (meta != null &&
        (meta is! Map ||
            !meta.values.every((m) => m is Map && m['t'] is String && (m['a'] == null || m['a'] is String) && (m['i'] == null || m['i'] is String)))) {
      valid = false;
    }
    final days = stats['days'];
    if (days != null && (days is! Map || !days.values.every(dates))) valid = false;
    final ch = stats['ch'];
    if (ch != null && (ch is! Map || !ch.values.every((book) => book is Map && book.values.every(ints)))) valid = false;
  }
  if (!valid) throw const FormatException('同步文件的阅读统计格式无效');
}

/// 类型由已知字段定义，而不是取决于本机是否碰巧保存过这个设置。
const _preferences = <String, Object>{
  'r.fontSize': 17.0,
  'r.lineHeight': 1.6,
  'r.letterSpacing': 0.0,
  'r.paragraphSpacing': 8.0,
  'r.theme': 5,
  'r.mode': 3,
  'r.ttsRate': 1.0,
  'r.margin': 20.0,
  'r.font': 1,
  'r.ttsPitch': 1.0,
  'r.ttsVoice': '',
  'r.ttsHighlight': true,
  'r.ttsAutoNext': true,
  'r.dual': true,
  'r.wideSidebar': false,
  'r.dim': 0.0,
  'r.volumeKeys': true,
  'r.tapZone': 2,
  'r.tapInvert': 0,
  'r.keepScreenOn': true,
  'r.fullscreen': true,
  'r.showStatus': true,
  'r.skipRead': false,
  'r.chapterToast': false,
  'r.warm': 0.0,
  'r.grayscale': false,
  'r.invert': false,
  'r.customBrightness': false,
  'r.brightness': 0.5,
  'r.volumeInvert': false,
  'r.pageAnim': true,
  'r.prefetch': 2,
  'r.prefetchWifi': false,
  'r.prefetchBook': true,
  'r.hant': false,
  'r.autoScrollSpeed': 60.0,
  'r.autoTurnSeconds': 8,
  'r.bgTexture': 0,
  'r.bgImageOpacity': 0.35,
  'r.headerLeft': 1,
  'r.headerRight': 0,
  'r.footerLeft': 8,
  'r.footerRight': 9,
  'r.dayTheme': 5,
  'r.nightImageDim': 0.2,
  'r.headerCenter': 0,
  'r.footerCenter': 0,
  'r.frameStyle': 0,
  'r.frameOpacity': 0.35,
  'r.ruleStyle': 0,
  'r.ruleOpacity': 0.3,
  'r.justify': true,
  'r.indent': 2,
  'r.marginV': 0.0,
  'r.titleStyle': 0,
  'r.titleAlign': 0,
  'r.titleTop': 0,
  'r.titleBottom': 1.2,
  'p.${P.resumeButton}': true,
  'p.${P.unreadBadge}': true,
  'p.${P.cacheBadge}': true,
  'p.${P.tabCounts}': true,
  'p.${P.perCat}': false,
  'p.${P.defaultCat}': '',
  'p.${P.hiddenTabs}': <String>[],
  'p.${P.resumeBar}': true,
  'p.${P.coverTrim}': true,
  'p.${P.coverSr}': 0,
  'p.${P.updInterval}': 1,
  'p.${P.updWifi}': false,
  'p.${P.updCharging}': false,
  'p.${P.updSkipDone}': false,
  'p.${P.updSkipNotStarted}': false,
  'p.${P.updSkipUnread}': false,
  'p.${P.updInclude}': <String>[],
  'p.${P.updExclude}': <String>[],
  'p.${P.volumeDone}': true,
  'p.${P.pureBlack}': false,
  'p.${P.sceneMotion}': true,
  'p.${P.uiHant}': false,
  'p.${P.statsDailyGoal}': 0,
  'p.${P.statsYearlyVolGoal}': 0,
};

const _ranges = <String, (num, num)>{
  'r.fontSize': (14, 32),
  'r.lineHeight': (1.3, 2.4),
  'r.letterSpacing': (-0.5, 4.0),
  'r.paragraphSpacing': (0.0, 24.0),
  'r.margin': (8, 48),
  'r.theme': (0, 5),
  'r.mode': (0, 3),
  'r.font': (0, 4),
  'r.ttsRate': (0.1, 1.5),
  'r.ttsPitch': (0.5, 2),
  'r.dim': (0, 0.7),
  'r.warm': (0, 0.5),
  'r.brightness': (0.02, 1),
  'r.tapZone': (0, 4),
  'r.tapInvert': (0, 3),
  'r.prefetch': (0, 10),
  'r.autoScrollSpeed': (20, 220),
  'r.autoTurnSeconds': (3, 30),
  'r.bgTexture': (0, 3),
  'r.bgImageOpacity': (0.05, 0.85),
  'r.headerLeft': (0, 9),
  'r.headerRight': (0, 9),
  'r.footerLeft': (0, 9),
  'r.footerRight': (0, 9),
  'r.dayTheme': (0, 5),
  'r.nightImageDim': (0, 0.6),
  'r.headerCenter': (0, 9),
  'r.footerCenter': (0, 9),
  'r.frameStyle': (0, 3),
  'r.frameOpacity': (0.1, 1),
  'r.ruleStyle': (0, 3),
  'r.ruleOpacity': (0.1, 1),
  'r.indent': (0, 2),
  'r.marginV': (0, 48),
  'r.titleStyle': (0, 8),
  'r.titleAlign': (0, 2),
  'r.titleTop': (0, 3),
  'r.titleBottom': (0.0, 3.0),
  'p.${P.coverSr}': (0, 1),
  'p.${P.updInterval}': (0, 168),
  'p.${P.statsDailyGoal}': (0, 1440),
  'p.${P.statsYearlyVolGoal}': (0, 9999),
};

Object? _typed(Object? value, Object? expected) => switch (expected) {
  int() => value is int ? value : null,
  double() => value is num && value.isFinite ? value.toDouble() : null,
  bool() => value is bool ? value : null,
  String() => value is String ? value : null,
  List() => value is List && value.every((x) => x is String) ? value.cast<String>().toList() : null,
  _ => null,
};

Object? syncPreference(String key, Object? value) {
  if (key.startsWith('p.shelf.tab.') && key.length > 12 && value is Map) {
    final opts = syncShelfOptions(value);
    return opts.isEmpty ? null : opts;
  }
  final typed = _typed(value, _preferences[key]);
  final range = _ranges[key];
  if (range != null && typed is num && (typed < range.$1 || typed > range.$2)) return null;
  return typed;
}

/// 恢复时只校验已知设置，保留历史版本及当前版本不认识的键。
bool validStoredPreference(String key, Object? value) {
  if (key == 'p.${P.colsPortrait}' || key == 'p.${P.colsLandscape}') {
    final max = key == 'p.${P.colsPortrait}' ? 8 : 10;
    return value is int && (value == 0 || value >= 2 && value <= max);
  }
  if (key == 'shelfOpts' || key.startsWith('p.shelf.tab.')) {
    if (value is! Map) return false;
    final options = syncShelfOptions(value);
    return _shelfFields.keys.every((k) => !value.containsKey(k) || options.containsKey(k));
  }
  return !_preferences.containsKey(key) || syncPreference(key, value) != null;
}

/// 本机旧设置中本来支持钳位的数值保留原行为。同步和备份仍严格拒绝越界值。
Object? readerPreference(String key, Object? value, {bool clamp = false}) {
  if (!clamp) return syncPreference(key, value);
  final typed = _typed(value, _preferences[key]);
  final range = _ranges[key];
  if (typed is! num || range == null) return typed;
  final bounded = typed.clamp(range.$1, range.$2);
  return typed is double ? bounded.toDouble() : bounded;
}

const _shelfFields = {'sort': 0, 'reverse': false, 'display': 3, 'unread': 0, 'started': 0, 'cached': 0, 'bookmarked': 0, 'completed': 0};

Map<String, Object> syncShelfOptions(Map remote) {
  return {
    for (final e in _shelfFields.entries)
      if (_typed(remote[e.key], e.value) case final Object v)
        if (v is! int || (v >= 0 && v <= (e.key == 'sort' ? 7 : (e.key == 'display' ? 5 : 2)))) e.key: v,
  };
}

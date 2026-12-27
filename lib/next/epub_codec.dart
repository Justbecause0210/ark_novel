import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// 同目录临时文件保留短文件名便于排查；长书名不能再拼时间戳，否则可能越过 255 字节上限。
Future<File> _temporaryOutput(File target) {
  final name = p.basename(target.path);
  final prefix = utf8.encode(name).length <= 48 ? name : '.ark-export';
  final nonce = '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 30)}';
  return File(p.join(target.parent.path, '$prefix.$nonce.tmp')).create(exclusive: true);
}

Stream<EpubChapterData> _checkedChapters(ExportVolumeSource volume) async* {
  var actual = 0;
  await for (final chapter in volume.readChapters()) {
    actual++;
    yield chapter;
  }
  if (actual != volume.chapterCount) {
    throw FormatException('「${volume.title}」章节不完整，预计 ${volume.chapterCount} 章，实际读取 $actual 章');
  }
}

/// 流式导出用的本地图片引用（原生端优先传磁盘路径以避免把整书图片读入内存，内存回退时可传 [bytes]）。
class EpubImageFile {
  const EpubImageFile({required this.name, this.path, this.bytes});

  final String name;
  final String? path;
  final Uint8List? bytes;
}

/// 单章导出数据（供 EPUB / TXT 生成共用）。
class EpubChapterData {
  const EpubChapterData({required this.title, required this.text, this.images = const [], this.imageFiles = const []});

  final String title;
  final String text;
  final List<({String name, Uint8List bytes})> images;
  final List<EpubImageFile> imageFiles;

  Iterable<EpubImageFile> get _sources sync* {
    for (final img in images) {
      yield EpubImageFile(name: img.name, bytes: img.bytes);
    }
    yield* imageFiles;
  }
}

/// 文件编码器按消费速度取章，调用方只需提供目录条数和逐章数据流。
abstract interface class ExportVolumeSource {
  String get title;
  int get chapterCount;
  Stream<EpubChapterData> readChapters();
}

/// 单卷导出数据（卷标题 + 章节列表）。
class EpubVolumeData implements ExportVolumeSource {
  const EpubVolumeData({required this.title, required this.chapters});

  @override
  final String title;
  final List<EpubChapterData> chapters;

  @override
  int get chapterCount => chapters.length;

  @override
  Stream<EpubChapterData> readChapters() => Stream.fromIterable(chapters);
}

typedef EpubImageFormat = ({String mime, String ext});

final _svgRoot = RegExp(r'^\s*(?:<\?xml\b[^>]*>\s*)?(?:<!DOCTYPE\s+svg\b[^>]*>\s*)?<svg(?=[\s/>])');
final _svgComment = RegExp(r'<!--.*?-->', dotAll: true);
final _svgEnd = RegExp(r'(?:</svg\s*>|/>)\s*$');

EpubImageFormat? _signature(Uint8List bytes) {
  if (bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
    return (mime: 'image/jpeg', ext: '.jpg');
  }
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    return (mime: 'image/png', ext: '.png');
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38 &&
      (bytes[4] == 0x37 || bytes[4] == 0x39) &&
      bytes[5] == 0x61) {
    return (mime: 'image/gif', ext: '.gif');
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return (mime: 'image/webp', ext: '.webp');
  }
  if (bytes.length >= 4) {
    final head = utf8.decode(bytes.length <= 512 ? bytes : Uint8List.sublistView(bytes, 0, 512), allowMalformed: true);
    if (_svgRoot.hasMatch(head.replaceAll(_svgComment, ''))) return (mime: 'image/svg+xml', ext: '.svg');
  }
  return null;
}

/// 供阅读背景等只需推测文件名的调用方使用。EPUB 写入只认文件内容。
EpubImageFormat detectImageFormat(Uint8List bytes, [String? name]) {
  final signature = _signature(bytes);
  if (signature != null) return signature;
  final ext = name == null ? '' : p.posix.extension(name).toLowerCase();
  return switch (ext) {
    '.png' => (mime: 'image/png', ext: '.png'),
    '.gif' => (mime: 'image/gif', ext: '.gif'),
    '.webp' => (mime: 'image/webp', ext: '.webp'),
    '.svg' => (mime: 'image/svg+xml', ext: '.svg'),
    _ => (mime: 'image/jpeg', ext: '.jpg'),
  };
}

/// 磁盘和内存图片共用同一组头尾检查，拒绝伪装后缀、登录页和只剩格式头的缓存。
EpubImageFormat? _epubFormat(Uint8List head, Uint8List tail, int size, bool illustrationOnly) {
  final format = _signature(head);
  if (format == null) return null;
  final data = ByteData.sublistView(head);
  final end = ByteData.sublistView(tail);
  final n = tail.length;
  bool validJpeg() {
    if (size < 12 || head[3] < 0xc0 || end.getUint16(n - 2) != 0xffd9) return false;
    // SOI、首段标记及 EOI 共 6 字节。纯插图章还必须在首段之后有图片数据。
    final firstSegment = data.getUint16(4);
    final remaining = size - 6 - firstSegment;
    return firstSegment >= 2 && remaining >= 0 && (!illustrationOnly || remaining > 0);
  }

  final valid = switch (format.ext) {
    '.jpg' => validJpeg(),
    '.png' => size >= 57 && data.getUint32(8) == 13 && data.getUint32(12) == 0x49484452 &&
        data.getUint32(16) > 0 && data.getUint32(20) > 0 && end.getUint32(n - 8) == 0x49454e44 && end.getUint32(n - 4) == 0xae426082,
    '.gif' => size >= 24 && data.getUint16(6, Endian.little) > 0 && data.getUint16(8, Endian.little) > 0 && tail.last == 0x3b,
    '.webp' => size >= 26 && data.getUint32(4, Endian.little) + 8 == size && const {0x56503820, 0x5650384c, 0x56503858}.contains(data.getUint32(12)) &&
        data.getUint32(16, Endian.little) + 20 <= size,
    '.svg' => _svgEnd.hasMatch(utf8.decode(tail.length <= 512 ? tail : Uint8List.sublistView(tail, n - 512), allowMalformed: true)),
    _ => false,
  };
  return valid ? format : null;
}

EpubImageFormat? epubImageFormat(Uint8List bytes, {bool illustrationOnly = false}) => _epubFormat(bytes, bytes, bytes.length, illustrationOnly);

/// 只读取文件头尾，避免在打包线程加载整张图。文件在收集后被清理时也视为缺图。
EpubImageFormat? detectImageFormatFromFile(File file, [String? name]) => _fileFormat(file, false);

EpubImageFormat? _fileFormat(File file, bool illustrationOnly) {
  RandomAccessFile? raf;
  try {
    raf = file.openSync();
    final size = raf.lengthSync();
    final head = raf.readSync(512);
    if (size <= 512) return head.length == size ? epubImageFormat(head, illustrationOnly: illustrationOnly) : null;
    if (head.length != 512) return null;
    raf.setPositionSync(size - 512);
    final tail = raf.readSync(512);
    return tail.length == 512 ? _epubFormat(head, tail, size, illustrationOnly) : null;
  } on FileSystemException {
    return null;
  } finally {
    raf?.closeSync();
  }
}

final _leadingSpaceRe = RegExp(r'^[\s\u3000]+');
final _xmlIllegalControlRe = RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]');

/// 剥离 XML 1.0 非法控制字符并转义特殊实体。
String _xmlEscape(String input) {
  final cleaned = input.replaceAll(_xmlIllegalControlRe, '');
  return cleaned
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');
}

String _isoUtcNow() {
  final now = DateTime.now().toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${now.year.toString().padLeft(4, '0')}-${two(now.month)}-${two(now.day)}T${two(now.hour)}:${two(now.minute)}:${two(now.second)}Z';
}

/// 标准 EPUB 3（向下兼容 EPUB 2 NCX）生成器。
class EpubBuilder {
  EpubBuilder._();

  static const _styleCss = '''
body {
  margin: 1em;
  line-height: 1.8;
  font-family: "Noto Serif SC", "Songti SC", "STSong", serif;
}
h1, h2 {
  text-align: center;
  font-weight: bold;
  margin: 1.2em 0 1em;
  line-height: 1.4;
}
p {
  text-indent: 2em;
  margin: 0.45em 0;
}
.illus {
  text-align: center;
  text-indent: 0;
  margin: 1em 0;
}
img {
  max-width: 100%;
  height: auto;
  display: block;
  margin: 0.5em auto;
}
.cover {
  text-align: center;
  margin: 0;
  padding: 0;
}
.cover img {
  max-width: 100%;
  max-height: 100%;
}
''';

  static const _containerXml = '''<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>
''';

  static String _coverXhtml(String language, String safeTitle, String coverHref) => '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="${_xmlEscape(language)}">
<head>
  <meta charset="UTF-8"/>
  <title>${_xmlEscape(safeTitle)}</title>
  <link rel="stylesheet" type="text/css" href="style.css"/>
</head>
<body class="cover">
  <div class="cover"><img src="$coverHref" alt="${_xmlEscape(safeTitle)}"/></div>
</body>
</html>
''';

  static String _chapterXhtml(String language, String chTitle, String bodyHtml) => '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="${_xmlEscape(language)}">
<head>
  <meta charset="UTF-8"/>
  <title>${_xmlEscape(chTitle)}</title>
  <link rel="stylesheet" type="text/css" href="style.css"/>
</head>
<body>
$bodyHtml</body>
</html>
''';

  static String _navXhtml(String language, List<({String title, List<({String title, String href})> chapters})> tocVolumes) {
    final navBuf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln('<!DOCTYPE html>')
      ..writeln('<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="${_xmlEscape(language)}">')
      ..writeln('<head>')
      ..writeln('  <meta charset="UTF-8"/>')
      ..writeln('  <title>目录</title>')
      ..writeln('  <link rel="stylesheet" type="text/css" href="style.css"/>')
      ..writeln('</head>')
      ..writeln('<body>')
      ..writeln('  <nav epub:type="toc" id="toc">')
      ..writeln('    <h1>目录</h1>')
      ..writeln('    <ol>');
    for (final v in tocVolumes) {
      final firstHref = v.chapters.first.href;
      navBuf.writeln('      <li>');
      navBuf.writeln('        <a href="$firstHref">${_xmlEscape(v.title)}</a>');
      navBuf.writeln('        <ol>');
      for (final c in v.chapters) {
        navBuf.writeln('          <li><a href="${c.href}">${_xmlEscape(c.title)}</a></li>');
      }
      navBuf.writeln('        </ol>');
      navBuf.writeln('      </li>');
    }
    navBuf
      ..writeln('    </ol>')
      ..writeln('  </nav>')
      ..writeln('</body>')
      ..writeln('</html>');
    return navBuf.toString();
  }

  static String _tocNcx(String bookId, String safeTitle, List<({String title, List<({String title, String href})> chapters})> tocVolumes) {
    final ncxBuf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln('<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">')
      ..writeln('  <head>')
      ..writeln('    <meta name="dtb:uid" content="${_xmlEscape(bookId)}"/>')
      ..writeln('    <meta name="dtb:depth" content="2"/>')
      ..writeln('    <meta name="dtb:totalPageCount" content="0"/>')
      ..writeln('    <meta name="dtb:maxPageNumber" content="0"/>')
      ..writeln('  </head>')
      ..writeln('  <docTitle><text>${_xmlEscape(safeTitle)}</text></docTitle>')
      ..writeln('  <navMap>');
    var playOrder = 0;
    for (var vi = 0; vi < tocVolumes.length; vi++) {
      final v = tocVolumes[vi];
      playOrder++;
      ncxBuf
        ..writeln('    <navPoint id="vol_${vi + 1}" playOrder="$playOrder">')
        ..writeln('      <navLabel><text>${_xmlEscape(v.title)}</text></navLabel>')
        ..writeln('      <content src="${v.chapters.first.href}"/>');
      for (var ci = 0; ci < v.chapters.length; ci++) {
        final c = v.chapters[ci];
        playOrder++;
        ncxBuf
          ..writeln('      <navPoint id="ch_${vi + 1}_${ci + 1}" playOrder="$playOrder">')
          ..writeln('        <navLabel><text>${_xmlEscape(c.title)}</text></navLabel>')
          ..writeln('        <content src="${c.href}"/>')
          ..writeln('      </navPoint>');
      }
      ncxBuf.writeln('    </navPoint>');
    }
    ncxBuf
      ..writeln('  </navMap>')
      ..writeln('</ncx>');
    return ncxBuf.toString();
  }

  static String _contentOpf({
    required String bookId,
    required String safeTitle,
    required String safeAuthor,
    required String safeDesc,
    required String language,
    required bool hasCover,
    required List<String> manifestItems,
    required List<String> spineItems,
  }) {
    final opfBuf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln('<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">')
      ..writeln('  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">')
      ..writeln('    <dc:identifier id="bookid">${_xmlEscape(bookId)}</dc:identifier>')
      ..writeln('    <dc:title>${_xmlEscape(safeTitle)}</dc:title>');
    if (safeAuthor.isNotEmpty) {
      opfBuf.writeln('    <dc:creator>${_xmlEscape(safeAuthor)}</dc:creator>');
    }
    opfBuf.writeln('    <dc:language>${_xmlEscape(language)}</dc:language>');
    if (safeDesc.isNotEmpty) {
      opfBuf.writeln('    <dc:description>${_xmlEscape(safeDesc)}</dc:description>');
    }
    opfBuf.writeln('    <meta property="dcterms:modified">${_isoUtcNow()}</meta>');
    if (hasCover) {
      opfBuf.writeln('    <meta name="cover" content="cover-image"/>');
    }
    opfBuf
      ..writeln('  </metadata>')
      ..writeln('  <manifest>');
    for (final item in manifestItems) {
      opfBuf.writeln(item);
    }
    opfBuf
      ..writeln('  </manifest>')
      ..writeln('  <spine toc="ncx">');
    for (final item in spineItems) {
      opfBuf.writeln(item);
    }
    opfBuf.writeln('  </spine>');
    if (hasCover) {
      opfBuf
        ..writeln('  <guide>')
        ..writeln('    <reference type="cover" title="封面" href="cover.xhtml"/>')
        ..writeln('  </guide>');
    }
    opfBuf.writeln('</package>');
    return opfBuf.toString();
  }

  // 插图从收集到写入之间可能已消失，只有实际加入 EPUB 的图片才算有效内容。
  static void _checkContent(String volume, String chapter, String text, int images) {
    if (images == 0 && text.trim().isEmpty) throw FormatException('缺少章节内容，请重新缓存后再导出：$volume · $chapter');
  }

  static StringBuffer _chapterBodyBuffer(String chTitle, String text) {
    final bodyBuf = StringBuffer()..writeln('  <h2>${_xmlEscape(chTitle)}</h2>');
    for (final rawLine in text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n')) {
      final line = rawLine.replaceFirst(_leadingSpaceRe, '').trimRight();
      if (line.isEmpty) continue;
      bodyBuf.writeln('  <p>${_xmlEscape(line)}</p>');
    }
    return bodyBuf;
  }

  static Uint8List build({
    required String title,
    String author = '',
    String description = '',
    Uint8List? coverBytes,
    required List<EpubVolumeData> volumes,
    String language = 'zh-CN',
    String? identifier,
    void Function(int done, int total)? onProgress,
  }) {
    final safeTitle = title.trim().isEmpty ? '未命名书籍' : title.trim();
    final safeAuthor = author.trim();
    final safeDesc = description.trim();
    final bookId = identifier ?? 'urn:uuid:ark-novel-${DateTime.now().millisecondsSinceEpoch}';

    final archive = Archive();

    // 1. mimetype 必须放在 zip 第一个条目且绝不压缩（EPUB OCF 规范要求）
    final mimetypeBytes = ascii.encode('application/epub+zip');
    archive.addFile(ArchiveFile.noCompress('mimetype', mimetypeBytes.length, mimetypeBytes));

    // 2. META-INF/container.xml
    archive.addFile(ArchiveFile.string('META-INF/container.xml', _containerXml));

    // 3. OEBPS/style.css
    archive.addFile(ArchiveFile.string('OEBPS/style.css', _styleCss));

    final manifestItems = <String>[
      '    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
      '    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>',
      '    <item id="style" href="style.css" media-type="text/css"/>',
    ];
    final spineItems = <String>[];

    // 4. 封面（若有）
    final fmt = coverBytes == null ? null : epubImageFormat(coverBytes);
    final hasCover = fmt != null && coverBytes != null;
    if (hasCover) {
      final coverHref = 'images/cover${fmt.ext}';
      archive.addFile(ArchiveFile.bytes('OEBPS/$coverHref', coverBytes));
      manifestItems.add('    <item id="cover-image" href="$coverHref" media-type="${fmt.mime}" properties="cover-image"/>');
      manifestItems.add('    <item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>');
      spineItems.add('    <itemref idref="cover"/>');
      archive.addFile(ArchiveFile.string('OEBPS/cover.xhtml', _coverXhtml(language, safeTitle, coverHref)));
    }

    // 5. 章节 XHTML 与插图
    final nonEmptyVols = [
      for (final v in volumes)
        if (v.chapters.isNotEmpty) v,
    ];
    final totalChapters = nonEmptyVols.fold<int>(0, (s, v) => s + v.chapters.length);
    final tocVolumes = <({String title, List<({String title, String href})> chapters})>[];

    var chIndex = 0;
    for (final vol in nonEmptyVols) {
      final volTitle = vol.title.trim().isEmpty ? '正文' : vol.title.trim();
      final volChapters = <({String title, String href})>[];
      for (final ch in vol.chapters) {
        chIndex++;
        final chNum = chIndex.toString().padLeft(4, '0');
        final chId = 'ch_$chNum';
        final chHref = '$chId.xhtml';
        final chTitle = ch.title.trim().isEmpty ? '第 $chIndex 章' : ch.title.trim();

        final bodyBuf = _chapterBodyBuffer(chTitle, ch.text);

        var imgIndex = 0;
        final illustrationOnly = ch.text.trim().isEmpty;
        for (final img in ch._sources) {
          var bytes = img.bytes;
          if (bytes == null && img.path != null) {
            try {
              bytes = File(img.path!).readAsBytesSync();
            } on FileSystemException {
              continue;
            }
          }
          if (bytes == null) continue;
          final fmt = epubImageFormat(bytes, illustrationOnly: illustrationOnly);
          if (fmt == null) continue;
          imgIndex++;
          final imgId = 'img_${chNum}_${imgIndex.toString().padLeft(3, '0')}';
          final imgHref = 'images/$imgId${fmt.ext}';
          archive.addFile(ArchiveFile.bytes('OEBPS/$imgHref', bytes));
          manifestItems.add('    <item id="$imgId" href="$imgHref" media-type="${fmt.mime}"/>');
          bodyBuf.writeln('  <div class="illus"><img src="$imgHref" alt=""/></div>');
        }

        _checkContent(volTitle, chTitle, ch.text, imgIndex);
        archive.addFile(ArchiveFile.string('OEBPS/$chHref', _chapterXhtml(language, chTitle, bodyBuf.toString())));
        manifestItems.add('    <item id="$chId" href="$chHref" media-type="application/xhtml+xml"/>');
        spineItems.add('    <itemref idref="$chId"/>');
        volChapters.add((title: chTitle, href: chHref));
        onProgress?.call(chIndex, totalChapters);
      }
      tocVolumes.add((title: volTitle, chapters: volChapters));
    }

    // 6. OEBPS/nav.xhtml（EPUB 3 两级目录：卷 → 章）
    archive.addFile(ArchiveFile.string('OEBPS/nav.xhtml', _navXhtml(language, tocVolumes)));

    // 7. OEBPS/toc.ncx（EPUB 2 兼容两级目录）
    archive.addFile(ArchiveFile.string('OEBPS/toc.ncx', _tocNcx(bookId, safeTitle, tocVolumes)));

    // 8. OEBPS/content.opf
    archive.addFile(
      ArchiveFile.string(
        'OEBPS/content.opf',
        _contentOpf(
          bookId: bookId,
          safeTitle: safeTitle,
          safeAuthor: safeAuthor,
          safeDesc: safeDesc,
          language: language,
          hasCover: hasCover,
          manifestItems: manifestItems,
          spineItems: spineItems,
        ),
      ),
    );

    return ZipEncoder().encodeBytes(archive);
  }

  /// 流式生成标准 EPUB 3 文件到 [outputPath]（先写同目录临时文件再原子改名），
  /// 使用 [ZipFileEncoder] 逐章写入 XHTML、逐张流式拷贝磁盘插图，返回实际写入的插图数量。
  static Future<int> buildToFile(
    String outputPath, {
    required String title,
    String author = '',
    String description = '',
    String? coverPath,
    Uint8List? coverBytes,
    required List<ExportVolumeSource> volumes,
    String language = 'zh-CN',
    String? identifier,
    void Function(int done, int total)? onProgress,
  }) async {
    final safeTitle = title.trim().isEmpty ? '未命名书籍' : title.trim();
    final safeAuthor = author.trim();
    final safeDesc = description.trim();
    final bookId = identifier ?? 'urn:uuid:ark-novel-${DateTime.now().millisecondsSinceEpoch}';

    final outFile = File(outputPath);
    await outFile.parent.create(recursive: true);
    final tmpFile = await _temporaryOutput(outFile);
    var imageCount = 0;

    try {
      final zip = ZipFileEncoder()..create(tmpFile.path);
      var closed = false;
      try {
        // 1. mimetype 必须为首项且以 STORE（压缩方法 0、无 data descriptor）写入
        final mimetypeBytes = ascii.encode('application/epub+zip');
        zip.addArchiveFile(ArchiveFile.noCompress('mimetype', mimetypeBytes.length, mimetypeBytes));

        // 2. META-INF/container.xml
        zip.addArchiveFile(ArchiveFile.string('META-INF/container.xml', _containerXml));

        // 3. OEBPS/style.css
        zip.addArchiveFile(ArchiveFile.string('OEBPS/style.css', _styleCss));

        final manifestItems = <String>[
          '    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>',
          '    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>',
          '    <item id="style" href="style.css" media-type="text/css"/>',
        ];
        final spineItems = <String>[];

        // 4. 封面（优先从磁盘流式写入，回退内存字节）
        var hasCover = false;
        String? coverHref;
        ({String mime, String ext})? coverFmt;
        if (coverPath != null && coverPath.isNotEmpty) {
          final file = File(coverPath);
          final fmt = detectImageFormatFromFile(file);
          if (fmt != null) {
            coverFmt = fmt;
            coverHref = 'images/cover${fmt.ext}';
            await zip.addFile(file, 'OEBPS/$coverHref', fmt.mime == 'image/svg+xml' ? ZipFileEncoder.gzip : ZipFileEncoder.store);
            hasCover = true;
          }
        }
        final fmt = !hasCover && coverBytes != null ? epubImageFormat(coverBytes) : null;
        if (fmt != null && coverBytes != null) {
          coverFmt = fmt;
          coverHref = 'images/cover${fmt.ext}';
          zip.addArchiveFile(ArchiveFile.bytes('OEBPS/$coverHref', coverBytes));
          hasCover = true;
        }
        if (hasCover && coverHref != null && coverFmt != null) {
          manifestItems.add('    <item id="cover-image" href="$coverHref" media-type="${coverFmt.mime}" properties="cover-image"/>');
          manifestItems.add('    <item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>');
          spineItems.add('    <itemref idref="cover"/>');
          zip.addArchiveFile(ArchiveFile.string('OEBPS/cover.xhtml', _coverXhtml(language, safeTitle, coverHref)));
        }

        // 5. 章节 XHTML 与插图流式写入
        final nonEmptyVols = [
          for (final v in volumes)
            if (v.chapterCount > 0) v,
        ];
        final totalChapters = nonEmptyVols.fold<int>(0, (s, v) => s + v.chapterCount);
        final tocVolumes = <({String title, List<({String title, String href})> chapters})>[];

        var chIndex = 0;
        for (final vol in nonEmptyVols) {
          final volTitle = vol.title.trim().isEmpty ? '正文' : vol.title.trim();
          final volChapters = <({String title, String href})>[];
          await for (final ch in _checkedChapters(vol)) {
            chIndex++;
            final chNum = chIndex.toString().padLeft(4, '0');
            final chId = 'ch_$chNum';
            final chHref = '$chId.xhtml';
            final chTitle = ch.title.trim().isEmpty ? '第 $chIndex 章' : ch.title.trim();

            final bodyBuf = _chapterBodyBuffer(chTitle, ch.text);

            var imgIndex = 0;
            final illustrationOnly = ch.text.trim().isEmpty;
            for (final img in ch._sources) {
              final file = img.path == null || img.path!.isEmpty ? null : File(img.path!);
              final bytes = img.bytes;
              if (file == null && bytes == null) continue;
              final fmt = file != null ? _fileFormat(file, illustrationOnly) : epubImageFormat(bytes!, illustrationOnly: illustrationOnly);
              if (fmt == null) continue;
              final imgId = 'img_${chNum}_${(imgIndex + 1).toString().padLeft(3, '0')}';
              final imgHref = 'images/$imgId${fmt.ext}';
              if (file != null) {
                await zip.addFile(file, 'OEBPS/$imgHref', fmt.mime == 'image/svg+xml' ? ZipFileEncoder.gzip : ZipFileEncoder.store);
              } else {
                zip.addArchiveFile(ArchiveFile.bytes('OEBPS/$imgHref', bytes!));
              }
              imgIndex++;
              manifestItems.add('    <item id="$imgId" href="$imgHref" media-type="${fmt.mime}"/>');
              bodyBuf.writeln('  <div class="illus"><img src="$imgHref" alt=""/></div>');
            }

            _checkContent(volTitle, chTitle, ch.text, imgIndex);
            imageCount += imgIndex;
            zip.addArchiveFile(ArchiveFile.string('OEBPS/$chHref', _chapterXhtml(language, chTitle, bodyBuf.toString())));
            manifestItems.add('    <item id="$chId" href="$chHref" media-type="application/xhtml+xml"/>');
            spineItems.add('    <itemref idref="$chId"/>');
            volChapters.add((title: chTitle, href: chHref));
            onProgress?.call(chIndex, totalChapters);
          }
          if (volChapters.isNotEmpty) tocVolumes.add((title: volTitle, chapters: volChapters));
        }

        // 6. OEBPS/nav.xhtml
        zip.addArchiveFile(ArchiveFile.string('OEBPS/nav.xhtml', _navXhtml(language, tocVolumes)));

        // 7. OEBPS/toc.ncx
        zip.addArchiveFile(ArchiveFile.string('OEBPS/toc.ncx', _tocNcx(bookId, safeTitle, tocVolumes)));

        // 8. OEBPS/content.opf
        zip.addArchiveFile(
          ArchiveFile.string(
            'OEBPS/content.opf',
            _contentOpf(
              bookId: bookId,
              safeTitle: safeTitle,
              safeAuthor: safeAuthor,
              safeDesc: safeDesc,
              language: language,
              hasCover: hasCover,
              manifestItems: manifestItems,
              spineItems: spineItems,
            ),
          ),
        );

        await zip.close();
        closed = true;
      } finally {
        if (!closed) {
          try {
            await zip.close();
          } catch (_) {}
        }
      }

      await tmpFile.rename(outFile.path);
      return imageCount;
    } catch (_) {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
      rethrow;
    }
  }
}

/// 排版干净的 UTF-8 TXT 生成器。
class TxtBuilder {
  TxtBuilder._();

  static Uint8List build({
    required String title,
    String author = '',
    String description = '',
    required List<EpubVolumeData> volumes,
    void Function(int done, int total)? onProgress,
  }) {
    final safeTitle = title.trim().isEmpty ? '未命名书籍' : title.trim();
    final safeAuthor = author.trim();
    final safeDesc = description.trim();
    final buf = StringBuffer()..writeln(safeTitle);
    if (safeAuthor.isNotEmpty) buf.writeln('作者：$safeAuthor');
    if (safeDesc.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('简介：')
        ..writeln(safeDesc);
    }

    final nonEmptyVols = [
      for (final v in volumes)
        if (v.chapters.isNotEmpty) v,
    ];
    final totalChapters = nonEmptyVols.fold<int>(0, (s, v) => s + v.chapters.length);
    var done = 0;

    for (final vol in nonEmptyVols) {
      final volTitle = vol.title.trim();
      if (volTitle.isNotEmpty && (nonEmptyVols.length > 1 || volTitle != '正文')) {
        buf
          ..writeln()
          ..writeln(volTitle);
      }
      for (final ch in vol.chapters) {
        done++;
        final chTitle = ch.title.trim();
        buf
          ..writeln()
          ..writeln(chTitle.isEmpty ? '第 $done 章' : chTitle)
          ..writeln();
        for (final rawLine in ch.text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n')) {
          final line = rawLine.replaceFirst(_leadingSpaceRe, '').trimRight();
          if (line.isEmpty) continue;
          buf.writeln('　　$line');
        }
        onProgress?.call(done, totalChapters);
      }
    }
    return Uint8List.fromList(utf8.encode(buf.toString()));
  }

  /// 流式生成 UTF-8 TXT 文件并原子落盘到 [outputPath]，避免超大文本整份常驻内存。
  static Future<void> buildToFile(
    String outputPath, {
    required String title,
    String author = '',
    String description = '',
    required List<ExportVolumeSource> volumes,
    void Function(int done, int total)? onProgress,
  }) async {
    final safeTitle = title.trim().isEmpty ? '未命名书籍' : title.trim();
    final safeAuthor = author.trim();
    final safeDesc = description.trim();

    final outFile = File(outputPath);
    await outFile.parent.create(recursive: true);
    final tmpFile = await _temporaryOutput(outFile);

    try {
      final sink = tmpFile.openWrite(encoding: utf8);
      try {
        // 合并短段，写满一批就等文件接收，避免大章在 IOSink 中排队堆积。
        const batchSize = 16 * 1024;
        final buf = StringBuffer()..writeln(safeTitle);
        Future<void> flush() async {
          if (buf.isEmpty) return;
          sink.write(buf);
          buf.clear();
          await sink.flush();
        }

        if (safeAuthor.isNotEmpty) buf.writeln('作者：$safeAuthor');
        if (safeDesc.isNotEmpty) {
          buf
            ..writeln()
            ..writeln('简介：')
            ..writeln(safeDesc);
        }
        // openWrite 异步打开文件，先写入书头并等待结果，避免等首章时打开错误无人接收。
        await flush();

        final nonEmptyVols = [
          for (final v in volumes)
            if (v.chapterCount > 0) v,
        ];
        final totalChapters = nonEmptyVols.fold<int>(0, (s, v) => s + v.chapterCount);
        var done = 0;

        for (final vol in nonEmptyVols) {
          final volTitle = vol.title.trim();
          var first = true;
          await for (final ch in _checkedChapters(vol)) {
            if (first && volTitle.isNotEmpty && (nonEmptyVols.length > 1 || volTitle != '正文')) {
              buf
                ..writeln()
                ..writeln(volTitle);
            }
            first = false;
            done++;
            final chTitle = ch.title.trim();
            buf
              ..writeln()
              ..writeln(chTitle.isEmpty ? '第 $done 章' : chTitle)
              ..writeln();
            for (final rawLine in LineSplitter.split(ch.text)) {
              final line = rawLine.replaceFirst(_leadingSpaceRe, '').trimRight();
              if (line.isEmpty) continue;
              if (buf.length + line.length + 3 > batchSize) await flush();
              buf.write('　　');
              var start = 0;
              while (line.length - start > batchSize) {
                var end = start + batchSize;
                // 超长段分批编码时不要拆开 UTF-16 代理对。
                if ((line.codeUnitAt(end - 1) & 0xfc00) == 0xd800) end--;
                buf.write(line.substring(start, end));
                await flush();
                start = end;
              }
              buf.writeln(line.substring(start));
            }
            await flush();
            onProgress?.call(done, totalChapters);
          }
        }
      } catch (_) {
        // 写入失败时底层可能已经关闭，保留最初的异常和堆栈。
        try {
          await sink.close();
        } catch (_) {}
        rethrow;
      }
      await sink.close();
      await tmpFile.rename(outFile.path);
    } catch (_) {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
      rethrow;
    }
  }
}

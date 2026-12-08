import 'dart:io';

import 'package:ark_novel/models/content.dart';
import 'package:ark_novel/next/cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  test('离线章节库后台打开失败时记下原因，重建后清掉对应索引并恢复读写', () async {
    final tmp = Directory.systemTemp.createTempSync('ark_cache_rebuild');
    addTearDown(() async {
      await Hive.close();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    Hive.init(tmp.path);
    final session = await Hive.openBox('session');
    await session.putAll({'unlock:txt:5': {'m': []}, 'progress:5': ['1', 0, 1]});
    final index = await Hive.openBox('chapter_index');
    await index.putAll({'migrated': true, '5:1': 3, 'meta:5': {'title': '书'}, 'pt|https://www.wenku8.net/a': 1});
    // 让 chapters 库打不开：同名位置是个目录
    final blocker = Directory('${tmp.path}/chapters.hive')..createSync();

    await ChapterCache.open();
    await expectLater(ChapterCache.ensureTextReady(), throwsA(anything));
    expect(ChapterCache.openErrors.value, contains('chapters'));

    blocker.deleteSync();
    await ChapterCache.rebuildBroken();
    expect(ChapterCache.openErrors.value, isEmpty);
    expect(Hive.box('chapter_index').keys.toSet(), {'migrated', 'pt|https://www.wenku8.net/a'});
    expect(ChapterCache.count('5'), 0);
    expect(session.containsKey('unlock:txt:5'), isFalse);
    expect(session.get('progress:5'), ['1', 0, 1]);
    expect(await ChapterCache.put('5', '2', Content(text: '新的一章', images: [])), isTrue);
    expect((await ChapterCache.get('5', '2'))?.text, '新的一章');
  });
}

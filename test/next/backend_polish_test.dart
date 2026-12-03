import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ark_novel/next/cover_color.dart';
import 'package:ark_novel/next/image_cache.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Images extends Fake implements ImageStore {
  final reads = <String>[];
  final release = Completer<void>();

  @override
  Future<Uint8List> loadThumbnail(String rawUrl, {bool lowPriority = false, bool forceRetry = false, bool skipSr = false}) async {
    reads.add(rawUrl);
    await release.future;
    return base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==');
  }

  @override
  bool isThumbBaked(String rawUrl) => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('取消排队取色不读图，相同 URL 保留订阅时只读一次', () async {
    final store = _Images();
    final c = ProviderContainer(overrides: [imageStoreProvider.overrideWithValue(store)]);
    addTearDown(c.dispose);
    for (final key in ['a', 'b', 'c']) {
      c.listen(coverColorProvider(key), (_, _) {});
    }
    final abandoned = c.listen(coverColorProvider('gone'), (_, _) {});
    final first = c.listen(coverColorProvider('shared'), (_, _) {});
    c.listen(coverColorProvider('shared'), (_, _) {});
    abandoned.close();
    first.close();
    await c.pump();
    expect(store.reads, ['a', 'b', 'c']);
    store.release.complete();
    await c.read(coverColorProvider('shared').future);
    expect(store.reads, ['a', 'b', 'c', 'shared']);
    await flushCoverColors();
  });
}

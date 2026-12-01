import 'dart:io' as io;
import 'dart:typed_data';

import 'package:file/file.dart' as pf;
import 'package:file/local.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/services/article_image_retention.dart';
import 'package:fourier/services/article_image_cache_service.dart';
import 'package:fourier/services/image_cache_files.dart';
import 'package:fourier/services/image_network_cache.dart';
import 'package:fourier/utils/storage.dart';

import 'support/hive_test_helper.dart';

class _Files implements FileSystem {
  _Files(this.dir);
  final io.Directory dir;
  @override
  Future<pf.File> createFile(String name) async =>
      const LocalFileSystem().file('${dir.path}/$name');
}

void main() {
  late io.Directory dir;
  setUp(() async {
    await HiveTestHelper.setUp();
    dir = await io.Directory.systemTemp.createTemp('article-images-');
  });
  tearDown(() async {
    await HiveTestHelper.tearDown();
    await dir.delete(recursive: true);
  });
  ImageNetworkCache manager() => ImageNetworkCache.withConfig(
    Config(
      'test',
      fileSystem: ImageCacheFiles(_Files(dir)),
      repo: JsonCacheInfoRepository.withFile(io.File('${dir.path}/index.json')),
      fileService: BoundedImageFileService(
        readTimeout: const Duration(milliseconds: 150),
      ),
    ),
  );
  test('expired unread original survives reopening with an unavailable origin, then follows read/undo', () async {
    const url = 'http://127.0.0.1:1/expired.jpg', id = 'a:b';
    final key = ArticleImageCacheService.cacheKey(id, url);
    await GStorage.articleDb.put(id, {'isRead': false});
    var m = manager();
    await m.putFile(
      url,
      Uint8List.fromList([1, 2, 3]),
      key: key,
      maxAge: const Duration(days: -1),
    );
    await m.dispose();
    m = manager();
    addTearDown(m.dispose);
    expect(await (await m.getSingleFile(url, key: key)).readAsBytes(), [
      1,
      2,
      3,
    ]);
    expect(await m.getFileStream(url, key: key).toList(), hasLength(1));
    await GStorage.articleDb.put(id, {'isRead': true});
    await GStorage.readHistory.put(id, DateTime.now().millisecondsSinceEpoch);
    expect(ImageNetworkCache.retainsOriginal(key), true);
    await GStorage.readHistory.put(id, 0);
    expect(ImageNetworkCache.retainsOriginal(key), false);
    await GStorage.readStatus.put(id, false);
    expect(ImageNetworkCache.retainsOriginal(key), true);
    expect(ImageNetworkCache.retainsOriginal('resized_w20_$key'), false);
    await GStorage.articleDb.delete(id);
    expect(ImageNetworkCache.retainsOriginal(key), false);
  });
  test('eviction preserves retained originals within budget while evicting eligible old entries', () {
    final rows = [
      for (final (i, key) in ['p1', 'thumb', 'p2', 'avatar', 'old'].indexed)
        {'_id': i, 'key': key, 'length': 10, 'touched': 100 - i},
    ];
    expect(
      ArticleImageRetention.evictionCandidates(
        rows,
        retain: (k) => k.startsWith('p'),
        capacity: 1,
        touchedBefore: 150,
        budget: 10,
      ),
      [2, 3, 4],
    );
    expect(
      ArticleImageRetention.evictionCandidates(
        rows,
        retain: (k) => k.startsWith('p'),
        capacity: 0,
        touchedBefore: 99,
        budget: 20,
      ),
      [3, 4],
    );
  });
  test('body stall leaves no partial file or index row', () async {
    final server = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      r.response.done.catchError((Object _) {});
      r.response.bufferOutput = false;
      r.response.add(Uint8List(512));
      await r.response.flush();
    });
    final m = manager();
    try {
      await expectLater(
        m.getSingleFile('http://127.0.0.1:${server.port}/stall'),
        throwsA(isA<Exception>()),
      );
      expect(await m.config.repo.getAllObjects(), isEmpty);
      expect(
        dir.listSync().where((f) => !f.path.endsWith('index.json')),
        isEmpty,
      );
    } finally {
      await m.dispose();
      await server.close(force: true);
    }
  });
  test(
    'orphan sweep preserves indexed, recent, unrelated and symlink entries',
    () async {
      final old = DateTime.now().subtract(const Duration(days: 10));
      String name(int i) =>
          'aaaaaaaa-aaaa-aaaa-aaaa-${i.toString().padLeft(12, '0')}.png';
      for (final n in [name(1), name(2), name(3), 'other.png']) {
        final f = io.File('${dir.path}/$n');
        await f.writeAsBytes([1]);
        if (n != name(3)) await f.setLastModified(old);
      }
      await io.Link('${dir.path}/${name(4)}').create('${dir.path}/other.png');
      expect(
        await sweepOrphanImages(dir, {
          name(2),
        }, DateTime.now().subtract(const Duration(days: 7))),
        1,
      );
      expect(
        dir.listSync().map((f) => f.uri.pathSegments.last),
        unorderedEquals([name(2), name(3), name(4), 'other.png']),
      );
    },
  );
}

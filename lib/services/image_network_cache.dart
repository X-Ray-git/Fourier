import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/storage.dart';
import 'article_image_retention.dart';
import 'image_cache_files.dart';

/// One cache for foreground images and article prefetch, retaining existing keys.
class ImageNetworkCache extends CacheManager with ImageCacheManager {
  @visibleForTesting
  ImageNetworkCache.withConfig(super.config);
  static final activeArticles = <String>{};
  static const readGrace = Duration(minutes: 5);
  static final _articleKey = RegExp(r'^article_body_v2:(\d+):');
  static bool retainsOriginal(String key) {
    final match = _articleKey.firstMatch(key);
    if (match == null) return false;
    final length = int.tryParse(match[1]!);
    if (length == null || length <= 0 || length >= key.length) return false;
    final end = match.end + length;
    if (end >= key.length || key[end] != ':') return false;
    final id = key.substring(match.end, end);
    return retainsArticle(id);
  }

  static bool retainsArticle(String id) {
    if (activeArticles.contains(id)) return true;
    final row = GStorage.articleDb.get(id);
    if (row is! Map) return false;
    if ((GStorage.readStatus.get(id) ?? row['isRead']) != true) return true;
    final readAt = GStorage.readHistory.get(id);
    return readAt is int &&
        DateTime.now().millisecondsSinceEpoch - readAt <
            readGrace.inMilliseconds;
  }

  static final _repository = ArticleImageRetention(retainsOriginal);
  static final instance = ImageNetworkCache.withConfig(
    Config(
      DefaultCacheManager.key,
      repo: _repository,
      fileSystem: ImageCacheFiles(IOFileSystem(DefaultCacheManager.key)),
      fileService: BoundedImageFileService(),
    ),
  );
  static void initialize() {
    CachedNetworkImageProvider.defaultCacheManager = instance;
  }

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    final cached = await super.getFileFromCache(
      key,
      ignoreMemCache: ignoreMemCache,
    );
    if (cached == null ||
        !retainsOriginal(key) ||
        cached.validTill.isAfter(DateTime.now())) {
      return cached;
    }
    // The retained file is readable even after its source URL expires. This
    // freshness applies only to this lookup, not the stored HTTP metadata.
    return FileInfo(
      cached.file,
      cached.source,
      DateTime.now().add(const Duration(minutes: 1)),
      cached.originalUrl,
    );
  }

  static bool _sweeping = false;
  static Future<void> maintainFiles() async {
    if (_sweeping) return;
    _sweeping = true;
    try {
      const stamp = 'imageOrphanScanV1';
      final now = DateTime.now();
      final last = GStorage.setting.get(stamp);
      if (last is int &&
          now.millisecondsSinceEpoch - last >= 0 &&
          now.millisecondsSinceEpoch - last <
              const Duration(days: 1).inMilliseconds) {
        return;
      }
      // CacheStore opens this shared repository once on construction.
      await _repository.openCompleter!.future;
      final rows = await _repository.db!.query(
        'cacheObject',
        columns: ['relativePath'],
      );
      final paths = {for (final row in rows) row['relativePath'] as String};
      final root = (await getTemporaryDirectory()).path;
      await Isolate.run(
        () => sweepOrphanImages(
          Directory('$root/${DefaultCacheManager.key}'),
          paths,
          now.subtract(const Duration(days: 7)),
        ),
      );
      await GStorage.setting.put(stamp, now.millisecondsSinceEpoch);
    } catch (e) {
      debugPrint('Image cache inventory skipped: ${e.runtimeType}');
    } finally {
      _sweeping = false;
    }
  }
}

/// Each download owns its client, so cancelling a stalled transfer does not
/// terminate another image's connection. Both headers and streamed bodies are
/// bounded; a total deadline also handles servers that trickle bytes forever.
class BoundedImageFileService extends FileService {
  BoundedImageFileService({
    this.headerTimeout = const Duration(seconds: 20),
    this.readTimeout = const Duration(seconds: 20),
    this.totalTimeout = const Duration(seconds: 90),
  });

  final Duration headerTimeout;
  final Duration readTimeout;
  final Duration totalTimeout;

  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) async {
    final client = IOClient();
    Duration? expiredTimeout;
    final deadline = Timer(totalTimeout, () {
      expiredTimeout = totalTimeout;
      client.close();
    });
    void close() {
      deadline.cancel();
      client.close();
    }

    try {
      final request = http.Request('GET', Uri.parse(url));
      if (headers != null) request.headers.addAll(headers);
      final response = await client
          .send(request)
          .timeout(
            headerTimeout,
            onTimeout: () {
              close();
              throw TimeoutException(
                'Image response headers timed out',
                headerTimeout,
              );
            },
          );
      // CacheManager never consumes bodies for 304 or error responses.
      if (response.statusCode != 200 && response.statusCode != 202) {
        close();
        return HttpGetResponse(response);
      }
      Stream<List<int>> content() async* {
        try {
          await for (final chunk in response.stream.timeout(
            readTimeout,
            onTimeout: (sink) {
              expiredTimeout = readTimeout;
              sink.addError(
                TimeoutException('Image body stalled', readTimeout),
              );
              sink.close();
              close();
            },
          )) {
            yield chunk;
          }
        } catch (_) {
          if (expiredTimeout != null) {
            throw TimeoutException('Image transfer timed out', expiredTimeout);
          }
          rethrow;
        } finally {
          close();
        }
      }

      return HttpGetResponse(
        http.StreamedResponse(
          content(),
          response.statusCode,
          contentLength: response.contentLength,
          headers: response.headers,
        ),
      );
    } catch (_) {
      close();
      if (expiredTimeout != null) {
        throw TimeoutException('Image transfer timed out', expiredTimeout);
      }
      rethrow;
    }
  }
}

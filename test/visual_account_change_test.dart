import 'dart:async';

import 'package:file/file.dart' as pf;
import 'package:file/local.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/models/article.dart';
import 'package:fourier/services/account_service.dart';
import 'package:fourier/services/article_filter_service.dart';
import 'package:fourier/services/article_image_cache_service.dart';
import 'package:fourier/services/article_video_cache_service.dart';
import 'package:fourier/services/article_visual_context_service.dart';
import 'package:fourier/services/llm_operation.dart';
import 'package:fourier/utils/storage.dart';

import 'support/hive_test_helper.dart';
import 'support/llm_response.dart';
import 'support/visual_image_test_helper.dart';

class _DelayedCache extends Fake implements BaseCacheManager {
  final release = Completer<void>();
  final removed = <String>[];
  var calls = 0;

  @override
  Future<void> emptyCache() async {}

  @override
  Future<void> removeFile(String key) async => removed.add(key);

  @override
  Future<pf.File> getSingleFile(
    String url, {
    String? key,
    Map<String, String>? headers,
  }) async {
    if (++calls == 1) await release.future;
    return const LocalFileSystem().file(VisualImageTestHelper.image.path);
  }
}

void main() {
  late _DelayedCache cache;
  late AccountService account;
  setUp(() async {
    await HiveTestHelper.setUp();
    await VisualImageTestHelper.setUp();
    cache = _DelayedCache();
    ArticleImageCacheService.setEnabledForTesting(true);
    ArticleImageCacheService.cacheManagerForTesting = cache;
    ArticleVideoCacheService.setCacheManagerForTesting(cache);
    account = AccountService();
  });

  tearDown(() async {
    ArticleFilterService.debugPostOverride = null;
    await ArticleImageCacheService.resetForAccountChange();
    ArticleVideoCacheService.setCacheManagerForTesting(null);
    ArticleImageCacheService.cacheManagerForTesting = null;
    ArticleImageCacheService.setEnabledForTesting(null);
    await VisualImageTestHelper.tearDown();
    await HiveTestHelper.tearDown();
  });

  test('换号后旧过滤任务不再登记第二张图片或发起视觉请求', () async {
    final article = ArticleModel(
      entryId: 'old-article',
      feedId: 'feed',
      feedTitle: '图片源',
      title: '图片',
      url: 'https://example.org',
      content: '<img src="https://example.org/1.png"><img src="https://example.org/2.png">',
    );
    await GStorage.setting.put('deepseek_api_key', 'test-key');
    var requests = 0;
    var images = 0;
    ArticleFilterService.debugPostOverride = (_, {data, options}) async {
      requests++;
      return llmSuccess('{"needs_visual_context":true,"should_reject":false}');
    };
    ArticleVisualContextService.debugImageFileLoader = (id, url) async {
      ArticleImageCacheService.registerImage(id, url);
      if (++images == 1) await account.switchSessionToken('next');
      return VisualImageTestHelper.image;
    };
    await expectLater(
      ArticleFilterService.filterArticle(article, automatic: true),
      throwsA(isA<StaleLlmOperation>()),
    );
    expect(account.sessionToken, 'next');
    expect(requests, 1);
    expect(images, 1);
    expect(
      GStorage.localCache.containsKey('articleImageKeys:old-article'),
      isFalse,
    );
  });

  for (final reused in [false, true]) {
    test('旧账号图片延迟完成，只清理未被新账号使用的键，复用 $reused', () async {
      const id = 'shared-id';
      const url = 'https://example.org/image.png';
      final key = ArticleImageCacheService.cacheKey(id, url);
      final old = ArticleImageCacheService.getImageFile(id, url);
      await account.switchSessionToken('next');
      if (reused) await ArticleImageCacheService.getImageFile(id, url);
      cache.release.complete();
      await expectLater(old, throwsStateError);
      expect(cache.removed, reused ? isEmpty : equals([key]));
      expect(
        GStorage.localCache.get('articleImageKeys:$id'),
        reused ? [key] : null,
      );
    });
  }
}

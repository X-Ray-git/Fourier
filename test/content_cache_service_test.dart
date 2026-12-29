import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/models/article.dart';
import 'package:fourier/models/feed.dart';
import 'package:fourier/services/content_cache_service.dart';
import 'package:fourier/utils/storage.dart';

import 'support/hive_test_helper.dart';

void main() {
  setUp(HiveTestHelper.setUp);
  tearDown(HiveTestHelper.tearDown);

  ArticleModel article(String id, {String? title}) => ArticleModel(
    entryId: id,
    feedId: 'feed',
    feedTitle: 'Feed',
    title: title ?? 'Article $id',
    url: 'https://example.com/$id',
  );

  test('detail scopes skip empty IDs and replace duplicates in place', () {
    ContentCacheService.saveFeedDetailArticles('feed', [
      article('a'),
      article(''),
      article('b'),
      article('a', title: 'Updated'),
    ]);
    ContentCacheService.saveFeedDetailArticles('category:News', [article('a')]);

    final feed = ContentCacheService.readFeedDetailArticles('feed');
    expect(feed.map((item) => (item.entryId, item.title)), [
      ('a', 'Updated'),
      ('b', 'Article b'),
    ]);
    final news = ContentCacheService.readFeedDetailArticles('category:News');
    expect(news.single.title, 'Article a');
    expect(ContentCacheService.readFeedDetailArticles('other'), isEmpty);
    expect(
      GStorage.localCache.containsKey('cache.feed-detail.feed.at'),
      isFalse,
    );
  });

  test('detail keeps the first 200 unique IDs including late updates', () {
    ContentCacheService.saveFeedDetailArticles('feed', [
      article(''),
      for (var i = 0; i < 201; i++) article('$i'),
      article('0', title: 'Updated after limit'),
    ]);

    final items = ContentCacheService.readFeedDetailArticles('feed');
    expect(items.map((item) => item.entryId), List.generate(200, (i) => '$i'));
    expect(items.first.title, 'Updated after limit');
  });

  test(
    'legacy detail remains readable and old cache keys stay intact',
    () async {
      const timeline = [
        {'entryId': 'historic'},
      ];
      final cache = GStorage.localCache;
      await cache.putAll({
        'cache.timeline.articles.v1': timeline,
        'cache.timeline.articles.at': 123,
        'cache.feed-detail.feed.at': 456,
        'cache.feed-detail.feed.articles.v1': [
          {'entryId': 'old', 'title': 'A &amp; B', 'isRead': true},
          null,
        ],
      });

      final old = ContentCacheService.readFeedDetailArticles('feed').single;
      expect(old.entryId, 'old');
      expect(old.title, 'A & B');
      expect(old.isRead, isTrue);

      ContentCacheService.saveFeedDetailArticles('feed', [article('new')]);
      expect(cache.get('cache.feed-detail.feed.at'), 456);
      expect(cache.get('cache.timeline.articles.v1'), timeline);
      expect(cache.get('cache.timeline.articles.at'), 123);
    },
  );

  test(
    'subscription freshness expires after 30 minutes without hiding data',
    () async {
      final cache = GStorage.localCache;
      await cache.put('cache.subscriptions.v2', [
        {'feedId': 'old', 'title': 'Old feed'},
      ]);
      expect(ContentCacheService.isSubscriptionsFresh(), isFalse);
      expect(ContentCacheService.readSubscriptions().single.feedId, 'old');

      ContentCacheService.saveSubscriptions([
        FeedModel(feedId: 'new', title: 'New feed'),
      ]);
      expect(ContentCacheService.isSubscriptionsFresh(), isTrue);

      final now = DateTime.now();
      for (final minutes in [29, 31]) {
        await cache.put(
          'cache.subscriptions.at',
          now.subtract(Duration(minutes: minutes)).millisecondsSinceEpoch,
        );
        expect(ContentCacheService.isSubscriptionsFresh(), minutes == 29);
        expect(ContentCacheService.readSubscriptions().single.feedId, 'new');
      }
    },
  );
}

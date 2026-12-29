import '../models/article.dart';
import '../models/feed.dart';
import '../utils/storage.dart';

abstract final class ContentCacheService {
  static const Duration _subscriptionsTtl = Duration(minutes: 30);

  static const int _maxFeedDetailItems = 200;

  static const String _subscriptionsKey = 'cache.subscriptions.v2';
  static const String _subscriptionsAtKey = 'cache.subscriptions.at';

  static List<FeedModel> readSubscriptions() {
    final raw = GStorage.localCache.get(_subscriptionsKey);
    if (raw is! List) return const [];

    return raw
        .whereType<Map>()
        .map((e) => FeedModel.fromCache(Map<String, dynamic>.from(e)))
        .toList();
  }

  static void saveSubscriptions(List<FeedModel> items) {
    GStorage.localCache.put(
      _subscriptionsKey,
      items.map((e) => e.toJson()).toList(),
    );
    GStorage.localCache.put(
      _subscriptionsAtKey,
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  static bool isSubscriptionsFresh() {
    final ts = GStorage.localCache.get(_subscriptionsAtKey);
    if (ts is! int || ts <= 0) return false;
    final cachedAt = DateTime.fromMillisecondsSinceEpoch(ts);
    return DateTime.now().difference(cachedAt) <= _subscriptionsTtl;
  }

  static String _detailKey(String scope) =>
      'cache.feed-detail.$scope.articles.v1';

  static List<ArticleModel> readFeedDetailArticles(String cacheScope) {
    final raw = GStorage.localCache.get(_detailKey(cacheScope));
    if (raw is! List) return const [];

    return raw
        .whereType<Map>()
        .map((e) => ArticleModel.fromCache(Map<String, dynamic>.from(e)))
        .toList();
  }

  static void saveFeedDetailArticles(
    String cacheScope,
    List<ArticleModel> source,
  ) {
    final byId = <String, ArticleModel>{};
    for (final article in source) {
      if (article.entryId.isEmpty) continue;
      byId[article.entryId] = article;
    }
    GStorage.localCache.put(
      _detailKey(cacheScope),
      byId.values
          .take(_maxFeedDetailItems)
          .map((item) => item.toJson())
          .toList(),
    );
  }
}

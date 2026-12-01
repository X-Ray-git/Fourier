import 'dart:async';

import 'package:flutter/foundation.dart';

import '../common/constants/constants.dart';
import '../models/article.dart';
import '../utils/storage.dart';
import 'analysis_event_ledger.dart';
import 'article_image_cache_service.dart';
import 'read_sync_service.dart';

/// 本地文章库（已读/未读统一持久化）
abstract final class LocalArticleDbService {
  static const String _metaPrefix = '__meta__';
  static const int _maxArticles = 5000;

  static List<ArticleModel>? _cachedAllArticles;

  static void invalidateCache() {
    _cachedAllArticles = null;
  }

  static Iterable<String> get _articleKeys {
    return GStorage.articleDb.keys.whereType<String>().where(
      (k) => !k.startsWith(_metaPrefix),
    );
  }

  static List<ArticleModel> readAllArticles() {
    if (_cachedAllArticles != null) {
      return _cachedAllArticles!;
    }

    final items = <ArticleModel>[];
    for (final key in _articleKeys) {
      final raw = GStorage.articleDb.get(key);
      if (raw is! Map) continue;
      items.add(ArticleModel.fromCache(Map<String, dynamic>.from(raw)));
    }
    items.sort(_compareArticleByTimeDesc);
    _cachedAllArticles = items;
    return items;
  }

  /// Reads one article directly from the persisted store.
  ///
  /// This intentionally bypasses the all-article cache so small reactive
  /// consumers can refresh one article without rebuilding a whole collection.
  static ArticleModel? readArticle(String entryId) {
    final raw = GStorage.articleDb.get(entryId);
    if (raw is! Map) return null;
    final article = ArticleModel.fromCache(Map<String, dynamic>.from(raw));
    final override = readOverrideOf(entryId);
    if (override == null || override == article.isRead) return article;
    return article.copyWith(isRead: override);
  }

  static bool? readOverrideOf(String entryId) {
    final raw = GStorage.readStatus.get(entryId);
    if (raw is bool) return raw;
    return null;
  }

  /// Returns the article with a clearly more complete persisted body.
  ///
  /// Refresh responses can still carry an RSS excerpt after readability has
  /// already stored the full article. Readers and downstream AI workers share
  /// this preference so a stale list/queue snapshot cannot hide that content.
  static ArticleModel preferPersistedContent(ArticleModel article) {
    final raw = GStorage.articleDb.get(article.entryId);
    if (raw is! Map) return article;

    final persisted = ArticleModel.fromCache(Map<String, dynamic>.from(raw));
    final queuedContent = article.content?.trim() ?? '';
    final persistedContent = persisted.content?.trim() ?? '';
    final isClearlyMoreComplete = queuedContent.isEmpty
        ? persistedContent.isNotEmpty
        : persistedContent.length > queuedContent.length + 100;
    if (!isClearlyMoreComplete) return article;

    return article.copyWith(content: persisted.content);
  }

  /// Reconciles a local read-state override with one successful unread
  /// snapshot. Returns whether the caller should infer the article as read.
  static bool reconcileUnreadSnapshotEntry(
    String entryId, {
    required bool appearsUnread,
  }) {
    final override = readOverrideOf(entryId);
    if (appearsUnread) {
      if (override == false) GStorage.readStatus.delete(entryId);
      return false;
    }
    if (override == false) return false;
    if (override == true) GStorage.readStatus.delete(entryId);
    return true;
  }

  /// Applies pending local read/unread choices over a server or cache snapshot.
  static List<ArticleModel> mergeReadOverrides(Iterable<ArticleModel> source) {
    return source
        .map((article) {
          final override = readOverrideOf(article.entryId);
          if (override == null || override == article.isRead) return article;
          return article.copyWith(isRead: override);
        })
        .toList(growable: false);
  }

  @visibleForTesting
  static Future<void> removeArticleTransientState(
    Iterable<String> entryIds,
  ) async {
    final keys = <String>[];
    for (final entryId in entryIds) {
      await ArticleImageCacheService.releaseDeletedArticle(entryId);
      keys.addAll([
        StorageKeys.readabilityFetched(entryId),
        StorageKeys.readabilityFetchState(entryId),
        StorageKeys.inboxDetailFetched(entryId),
      ]);
    }
    if (keys.isNotEmpty) await GStorage.setting.deleteAll(keys);
  }

  static void upsertMany(
    List<ArticleModel> source, {
    bool? defaultReadState,
    bool forceReplace = false,
  }) {
    if (source.isEmpty) return;
    final updates = <String, dynamic>{};

    for (final item in source) {
      if (item.entryId.isEmpty) continue;

      if (forceReplace) {
        updates[item.entryId] = item.toJson();
        continue;
      }

      final existingRaw = GStorage.articleDb.get(item.entryId);
      final existing = existingRaw is Map
          ? ArticleModel.fromCache(Map<String, dynamic>.from(existingRaw))
          : null;

      final localOverride = readOverrideOf(item.entryId);
      final mergedRead =
          localOverride ??
          defaultReadState ??
          item.isRead || (existing?.isRead ?? false);
      final mergedRejected =
          item.isRejectedByAi || (existing?.isRejectedByAi ?? false);
      final mergedReviewed =
          item.filterReviewed || (existing?.filterReviewed ?? false);

      final merged = ArticleModel(
        entryId: item.entryId,
        feedId: item.feedId.isNotEmpty ? item.feedId : (existing?.feedId ?? ''),
        feedTitle: item.feedTitle != '?'
            ? item.feedTitle
            : (existing?.feedTitle ?? '?'),
        feedImage: (item.feedImage != null && item.feedImage!.isNotEmpty)
            ? item.feedImage
            : existing?.feedImage,
        title: item.title != '?' ? item.title : (existing?.title ?? '?'),
        url: item.url.isNotEmpty ? item.url : (existing?.url ?? ''),
        content: () {
          final newItemContent = item.content ?? '';
          final existingContent = existing?.content ?? '';
          if (newItemContent.isNotEmpty && existingContent.isNotEmpty) {
            if (existingContent.length > newItemContent.length + 100) {
              return existingContent;
            }
          }
          return newItemContent.isNotEmpty ? newItemContent : existingContent;
        }(),
        publishedAt: item.publishedAt.isNotEmpty
            ? item.publishedAt
            : (existing?.publishedAt ?? ''),
        isRead: mergedRead,
        category: item.category,
        subscriptionCategory: item.subscriptionCategory.isNotEmpty
            ? item.subscriptionCategory
            : (existing?.subscriptionCategory ?? ''),
        author: (item.author != null && item.author!.isNotEmpty)
            ? item.author
            : existing?.author,
        imageUrl: (item.imageUrl != null && item.imageUrl!.isNotEmpty)
            ? item.imageUrl
            : existing?.imageUrl,
        isRejectedByAi: mergedRejected,
        filterReason:
            (item.filterReason != null && item.filterReason!.isNotEmpty)
            ? item.filterReason
            : existing?.filterReason,
        filterReviewed: mergedReviewed,
        filteredAt: mergedRejected
            ? (item.filteredAt ?? existing?.filteredAt)
            : null,
        userAction: item.userAction ?? existing?.userAction,
      );

      updates[item.entryId] = merged.toJson();
    }

    if (updates.isNotEmpty) {
      GStorage.articleDb.putAll(updates);
      invalidateCache();
    }

    _trimOverflow();
  }

  static void upsertOne(ArticleModel article, {bool forceReplace = false}) {
    upsertMany([article], forceReplace: forceReplace);
  }

  static void recordReadHistory(String entryId) {
    if (entryId.trim().isEmpty) return;
    GStorage.readHistory.put(entryId, DateTime.now().millisecondsSinceEpoch);
    ArticleImageCacheService.onReadHistoryChanged(entryId, isRead: true);
  }

  static void setReadState(
    String entryId,
    bool isRead, {
    bool recordHistory = false,
    ReadStateChangeSource source = ReadStateChangeSource.user,
    int? snapshotSequence,
  }) {
    if (!isRead && source == ReadStateChangeSource.user) {
      ReadSyncService.removeMany([entryId]);
    }
    if (isRead) {
      if (recordHistory) recordReadHistory(entryId);
    } else {
      GStorage.readHistory.delete(entryId);
      ArticleImageCacheService.onReadHistoryChanged(entryId, isRead: false);
    }

    final raw = GStorage.articleDb.get(entryId);
    if (raw is! Map) return;

    final old = ArticleModel.fromCache(Map<String, dynamic>.from(raw));
    if (old.isRead == isRead) return;
    AnalysisEventLedger.recordReadStateChange(
      entryId: entryId,
      isRead: isRead,
      before: old,
      source: source,
      snapshotSequence: snapshotSequence,
    );
    final updated = old.copyWith(isRead: isRead);
    GStorage.articleDb.put(entryId, updated.toJson());
    invalidateCache();
    if (!isRead) {
      unawaited(ArticleImageCacheService.prefetchUnreadArticle(updated));
    }
  }

  static void clearFilterState(String entryId, {String? userAction}) {
    final raw = GStorage.articleDb.get(entryId);
    if (raw is! Map) return;
    raw['isRejectedByAi'] = false;
    // 保留 filterReason/filteredAt，供事后统计 AI 原判理由
    raw['filterReviewed'] = true;
    if (userAction != null) raw['userAction'] = userAction;
    GStorage.articleDb.put(entryId, raw);
    invalidateCache();
  }

  static int _compareArticleByTimeDesc(ArticleModel a, ArticleModel b) {
    final ta = _timeScore(a);
    final tb = _timeScore(b);
    return tb.compareTo(ta);
  }

  static int _timeScore(ArticleModel article) {
    final raw = article.publishedAt.trim();
    if (raw.isEmpty) return 0;
    return DateTime.tryParse(raw)?.millisecondsSinceEpoch ?? 0;
  }

  static void _trimOverflow() {
    final keys = _articleKeys.toList();
    if (keys.length <= _maxArticles) return;

    final sorted = readAllArticles();

    // 按优先级排序以决定保留哪些文章
    // 优先级 1: 所有未读文章 (在 5000 限制内优先保留未读，避免重复拉取)
    // 优先级 0: 已读文章
    sorted.sort((a, b) {
      int score(ArticleModel m) {
        if (!m.isRead) return 1;
        return 0;
      }

      final sa = score(a);
      final sb = score(b);
      if (sa != sb) return sb.compareTo(sa); // 优先级高的排在前面

      return _compareArticleByTimeDesc(a, b); // 优先级相同则按时间倒序
    });

    final keepIds = sorted.take(_maxArticles).map((e) => e.entryId).toSet();

    final toDelete = <String>[];
    for (final key in keys) {
      if (!keepIds.contains(key)) {
        toDelete.add(key);
      }
    }

    if (toDelete.isNotEmpty) {
      GStorage.articleDb.deleteAll(toDelete);
      unawaited(removeArticleTransientState(toDelete));
      invalidateCache();
    }
  }
}

import '../models/article.dart';

typedef BatchMarkRead = Future<bool> Function(
  List<ArticleModel> articles, {
  required bool isInbox,
});
typedef BatchMarkUnread = Future<bool> Function(ArticleModel article);

class BatchReadSyncResult {
  const BatchReadSyncResult({
    required this.requestedArticles,
    required this.operationSucceededIds,
    required this.compensationSucceededIds,
    required this.compensationAttempted,
  });

  final List<ArticleModel> requestedArticles;
  final Set<String> operationSucceededIds;
  final Set<String> compensationSucceededIds;
  final bool compensationAttempted;

  bool get allApplied =>
      operationSucceededIds.length == requestedArticles.length &&
      !compensationAttempted;

  List<ArticleModel> get changedArticles => requestedArticles
      .where(
        (article) =>
            operationSucceededIds.contains(article.entryId) &&
            !compensationSucceededIds.contains(article.entryId),
      )
      .toList(growable: false);

  List<ArticleModel> get unchangedArticles => requestedArticles
      .where(
        (article) =>
            !operationSucceededIds.contains(article.entryId) ||
            compensationSucceededIds.contains(article.entryId),
      )
      .toList(growable: false);

  List<ArticleModel> get compensationFailedArticles =>
      compensationAttempted ? changedArticles : const <ArticleModel>[];
}

abstract final class BatchReadSyncService {
  static Future<BatchReadSyncResult> transition(
    Iterable<ArticleModel> source, {
    required bool targetIsRead,
    required BatchMarkRead markRead,
    required BatchMarkUnread markUnread,
    int markReadBatchSize = 50,
    int markUnreadConcurrency = 4,
  }) async {
    assert(markReadBatchSize > 0);
    assert(markUnreadConcurrency > 0);

    final byId = <String, ArticleModel>{};
    for (final article in source) {
      if (article.entryId.trim().isEmpty) continue;
      byId[article.entryId] = article;
    }
    final articles = byId.values.toList(growable: false);
    // 正向操作遇到失败即停。回滚时尽可能恢复每一条已成功的记录。
    Future<Set<String>> apply(
      List<ArticleModel> items, {
      required bool rollback,
    }) {
      final read = rollback ? !targetIsRead : targetIsRead;
      return read
          ? _markRead(
              items,
              markRead: markRead,
              batchSize: markReadBatchSize,
              stopOnFailure: !rollback,
            )
          : _markUnread(
              items,
              markUnread: markUnread,
              concurrency: markUnreadConcurrency,
              stopOnFailure: !rollback,
            );
    }

    final succeeded = await apply(articles, rollback: false);
    final partial = succeeded.isNotEmpty && succeeded.length < articles.length;
    final restored = partial
        ? await apply(
            articles.where((a) => succeeded.contains(a.entryId)).toList(),
            rollback: true,
          )
        : const <String>{};
    return BatchReadSyncResult(
      requestedArticles: articles,
      operationSucceededIds: Set.unmodifiable(succeeded),
      compensationSucceededIds: Set.unmodifiable(restored),
      compensationAttempted: partial,
    );
  }

  static Future<Set<String>> _markRead(
    List<ArticleModel> articles, {
    required BatchMarkRead markRead,
    required int batchSize,
    required bool stopOnFailure,
  }) async {
    final succeededIds = <String>{};
    for (final group in _groupByInbox(articles).entries) {
      for (var start = 0; start < group.value.length; start += batchSize) {
        final end = (start + batchSize).clamp(0, group.value.length);
        final chunk = group.value.sublist(start, end);
        if (await _tryMarkRead(markRead, chunk, isInbox: group.key)) {
          succeededIds.addAll(chunk.map((article) => article.entryId));
        } else if (stopOnFailure) {
          return succeededIds;
        }
      }
    }
    return succeededIds;
  }

  static Future<Set<String>> _markUnread(
    List<ArticleModel> articles, {
    required BatchMarkUnread markUnread,
    required int concurrency,
    required bool stopOnFailure,
  }) async {
    final succeededIds = <String>{};
    for (var start = 0; start < articles.length; start += concurrency) {
      final end = (start + concurrency).clamp(0, articles.length);
      final chunk = articles.sublist(start, end);
      final results = await Future.wait(
        chunk.map((article) => _tryMarkUnread(markUnread, article)),
      );
      for (var index = 0; index < results.length; index++) {
        if (results[index]) succeededIds.add(chunk[index].entryId);
      }
      if (stopOnFailure && results.contains(false)) break;
    }
    return succeededIds;
  }

  static Map<bool, List<ArticleModel>> _groupByInbox(
    List<ArticleModel> articles,
  ) {
    final grouped = <bool, List<ArticleModel>>{};
    for (final article in articles) {
      grouped
          .putIfAbsent(article.category == 'inbox', () => <ArticleModel>[])
          .add(article);
    }
    return grouped;
  }

  static Future<bool> _tryMarkRead(
    BatchMarkRead markRead,
    List<ArticleModel> articles, {
    required bool isInbox,
  }) async {
    try {
      return await markRead(articles, isInbox: isInbox);
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _tryMarkUnread(
    BatchMarkUnread markUnread,
    ArticleModel article,
  ) async {
    try {
      return await markUnread(article);
    } catch (_) {
      return false;
    }
  }
}

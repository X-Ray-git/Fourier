import 'package:intl/intl.dart';

import '../../common/constants/constants.dart';
import '../../common/widgets/feedback_toast.dart';
import '../../http/feed_http.dart';
import '../../http/init.dart';
import '../../models/article.dart';
import '../../models/feed.dart';
import '../../services/analysis_event_ledger.dart';
import '../../services/auto_readability_worker.dart';
import '../../services/entry_snapshot_collector.dart';
import '../../services/local_article_db_service.dart';
import '../../utils/storage.dart';

typedef _Entries = LoadingState<List<ArticleModel>>;

class UnreadSnapshot {
  final Map<String, _Entries> _sources;
  final Set<String> _complete;
  final List<ArticleModel> articles;

  UnreadSnapshot._(this._sources)
    : _complete = {
        for (final source in _sources.entries)
          if (EntrySnapshotCollector.isComplete(source.value)) source.key,
      },
      articles = [
        for (final result
            in _sources.values.whereType<Success<List<ArticleModel>>>())
          ...result.response,
      ];

  bool get complete => _complete.length == _sources.length;
  bool get failed => _sources.values.every((item) => item is LoadError);
  LoadError<List<ArticleModel>> get error => errorFor(_sources.keys);

  /// An empty scope means the catalog could not identify the source (or the
  /// caller wants all sources). In either case an unrelated empty page cannot
  /// certify that the selected feed has no unread items.
  Set<String> incompleteSourcesFor(Set<String> scope) {
    final unknown = scope.isEmpty || scope.any((s) => !_sources.containsKey(s));
    return {
      for (final source in _sources.keys)
        if ((unknown || scope.contains(source)) && !_complete.contains(source))
          source,
    };
  }

  LoadError<List<ArticleModel>> errorFor(Iterable<String> sources) {
    for (final source in sources) {
      final result = _sources[source];
      if (result is LoadError<List<ArticleModel>>) return result;
    }
    // An interrupted page or an individual inbox failure can still yield a
    // successful, incomplete snapshot with no usable rows in this scope.
    return const LoadError('未读数据拉取不完整，请稍后重试');
  }

  static Future<UnreadSnapshot> fetch(Map<String, FeedModel> feedMap) async {
    final results = await Future.wait([
      FeedHttp.collectEntries(view: 0, withContent: true, feedMap: feedMap),
      FeedHttp.collectEntries(view: 1, withContent: true, feedMap: feedMap),
      FeedHttp.collectAllInboxEntries(limit: 100),
    ]);
    return UnreadSnapshot._({
      'feeds': results[0],
      'social': results[1],
      'inbox': results[2],
    });
  }

  /// Call only after validating the account and request generation. Missing
  /// rows imply a read only within the same scope and a complete source.
  void apply({
    bool Function(ArticleModel)? matchesScope,
    void Function(String)? onLocalReadConfirmed,
  }) {
    final unread = matchesScope == null
        ? articles
        : articles.where(matchesScope).toList();
    final unreadIds = unread.map((row) => row.entryId).toSet();
    for (final local in LocalArticleDbService.readAllArticles()) {
      if (matchesScope != null && !matchesScope(local)) continue;
      if (unreadIds.contains(local.entryId)) continue;
      final source = switch (local.category) {
        'inbox' || 'social' => local.category,
        _ => 'feeds',
      };
      if (!_complete.contains(source)) continue;
      final confirmRead =
          onLocalReadConfirmed != null &&
          LocalArticleDbService.readOverrideOf(local.entryId) == true;
      if (!LocalArticleDbService.reconcileUnreadSnapshotEntry(
        local.entryId,
        appearsUnread: false,
      )) {
        continue;
      }
      if (confirmRead) onLocalReadConfirmed(local.entryId);
      LocalArticleDbService.setReadState(
        local.entryId,
        true,
        source: ReadStateChangeSource.syncInference,
        snapshotSequence: EntrySnapshotCollector.sequenceOf(_sources[source]!),
      );
    }

    // Local read overrides survive stale responses. An item appearing in an
    // unread snapshot can confirm only an explicit restore-to-unread.
    for (final article in unread) {
      LocalArticleDbService.reconcileUnreadSnapshotEntry(
        article.entryId,
        appearsUnread: true,
      );
    }
    LocalArticleDbService.upsertMany(unread, defaultReadState: false);
    AutoReadabilityWorker.enqueueMany(unread);
  }
}

class RecentReadWindow {
  final int days;
  final int successfulViews;
  final List<ArticleModel> articles;
  final DateTime? earliest;

  const RecentReadWindow._(
    this.days,
    this.successfulViews,
    this.articles,
    this.earliest,
  );

  static int get _windowDays {
    final raw = GStorage.setting.get(StorageKeys.readSyncWindowDays);
    final days = raw is int
        ? raw
        : raw is String
        ? int.tryParse(raw)
        : null;
    return days != null && days > 0
        ? days
        : AppConstants.defaultReadSyncWindowDays;
  }

  static Future<RecentReadWindow> fetch(
    Map<String, FeedModel> feedMap, {
    bool Function(ArticleModel)? matchesScope,
  }) async {
    final days = _windowDays;
    final start = DateTime.now().subtract(Duration(days: days));
    final results = await Future.wait([
      for (final view in [0, 1])
        FeedHttp.getEntries(
          view: view,
          read: true,
          limit: 200,
          withContent: true,
          feedMap: feedMap,
        ),
    ]);
    final articles = <ArticleModel>[];
    var successfulViews = 0;
    DateTime? earliest;
    for (final result in results.whereType<Success<List<ArticleModel>>>()) {
      successfulViews++;
      for (final article in result.response) {
        if (matchesScope != null && !matchesScope(article)) continue;
        final date = DateTime.tryParse(article.publishedAt);
        if (date == null || !date.isAfter(start)) continue;
        articles.add(article);
        if (earliest == null || date.isBefore(earliest)) earliest = date;
      }
    }
    return RecentReadWindow._(days, successfulViews, articles, earliest);
  }

  void showFeedback() {
    final first = earliest;
    if (successfulViews < 2) {
      AppFeedback.error(
        '已读同步未完成',
        successfulViews == 0 ? '已读文章拉取失败，请稍后重试' : '部分已读文章拉取失败，请稍后重试',
      );
    } else if (first == null) {
      AppFeedback.info('已同步已读', '最近$days天没有新增已读文章');
    } else if (first.millisecondsSinceEpoch > 0) {
      final timeText = DateFormat('MM-dd HH:mm').format(first.toLocal());
      AppFeedback.success('已同步已读', '最早文章：$timeText');
    } else {
      AppFeedback.success('已同步已读', '最近$days天已同步完成');
    }
  }
}

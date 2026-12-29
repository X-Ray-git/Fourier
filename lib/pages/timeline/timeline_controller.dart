import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:get/get.dart';

import '../../common/widgets/app_badger.dart';

import '../../common/constants/constants.dart';
import '../../http/init.dart';
import '../../models/article.dart';
import '../../models/feed.dart';
import '../../common/widgets/feedback_toast.dart';
import '../../services/account_session_guard.dart';
import '../../services/account_service.dart';
import '../../services/article_image_cache_service.dart';
import '../../services/feed_silent_settings_service.dart';
import '../../services/local_article_db_service.dart';
import '../../services/article_state_notifier.dart';
import '../../services/classification_updates.dart';
import '../../services/ui_diagnostic_service.dart';
import '../../services/read_sync_service.dart';
import '../../services/subscription_catalog_service.dart';
import '../../utils/storage.dart';
import '../../utils/article_length_estimator.dart';
import '../subscriptions/subscriptions_controller.dart';
import 'article_snapshots.dart';

enum TimelineViewMode { unread, all, read }

enum TimelineSortMode { newest, longest, shortest }

/// 时间线控制器 — 本地文章库（未读/全部/已读）
class TimelineController extends GetxController {
  static const Duration deferredCardExitDuration = Duration(milliseconds: 180);
  static const bool _animationProbeRequested = bool.fromEnvironment(
    'FOURIER_ANIMATION_PROBE',
  );

  final loadingState = Rx<LoadingState<List<ArticleModel>>>(const Loading());
  final articles = <ArticleModel>[].obs;
  final allArticles = <ArticleModel>[].obs;
  final selectedMode = TimelineViewMode.unread.obs;
  final selectedSortMode = TimelineSortMode.newest.obs;
  final selectedArticle = Rxn<ArticleModel>();
  final selectedFeedId = RxnString();
  final selectedCategory = RxnString();
  final localSnapshotRevision = 0.obs;
  final filterCount = 0.obs;
  final isSyncing = false.obs;
  final isSilentSelected = false.obs;
  final selectedSilentGroupId = RxnString();
  final silentBatchProcessing = false.obs;

  int? _refreshingReadRevision;
  bool _isBatchingScopeChange = false;
  bool _reloadAfterAccountChange = false;
  int _timelineListResetVersion = 0;
  String _timelineScopeKey = 'normal:::';
  final Map<String, Object> _deferredReadVisualUpdates = {};
  final Map<String, Object> _deferredArticleStateNotifications = {};
  final Map<String, Timer> _deferredArticleStateNotificationFallbacks = {};
  final Set<String> _probeLocallyReadIds = {};
  final Set<String> _probeReportedReappearedIds = {};

  final Map<String, FeedModel> _feedMap = {};
  Future<void> Function()? _scrollToTopHandler;
  StreamSubscription<ClassificationBatch>? _classificationSubscription;
  StreamSubscription<Object?>? _badgeStrategySubscription;
  Worker? _accountWorker;
  Worker? _silentSettingsWorker;
  Worker? _articleStateWorker;

  @override
  void onInit() {
    super.onInit();
    ever(allArticles, (_) => _updateAppBadge());
    if (Platform.isAndroid) {
      _badgeStrategySubscription = GStorage.setting
          .watch(key: StorageKeys.badgeStrategy)
          .listen((_) => _updateAppBadge());
    }
    ever(selectedFeedId, (_) => _handleScopeFieldChanged());
    ever(selectedCategory, (_) => _handleScopeFieldChanged());
    ever(isSilentSelected, (_) => _handleScopeFieldChanged());
    ever(selectedSilentGroupId, (_) => _handleScopeFieldChanged());
    _accountWorker = ever(
      AccountService.instance.accountRevision,
      (_) => _handleAccountChanged(),
    );
    _silentSettingsWorker = ever(FeedSilentSettingsService.version, (_) {
      final normalized = isSilentSelected.value && selectedFeedId.value == null
          ? _normalizeSilentGroupId(selectedSilentGroupId.value)
          : null;
      if (normalized != selectedSilentGroupId.value) {
        _isBatchingScopeChange = true;
        try {
          selectedSilentGroupId.value = normalized;
        } finally {
          _isBatchingScopeChange = false;
        }
        _updateTimelineScopeKey();
      }
      resetTimelineListAnimation(reason: 'silent.settings');
      _applyFilter();
      _updateAppBadge();
    });

    // 监听全局文章状态变更，精准更新内存数据，保持 UI 同步（如 AI 过滤拦截数）
    _articleStateWorker = ever(ArticleStateNotifier.version, (_) {
      final entryId = ArticleStateNotifier.lastEntryId;
      if (entryId != null) {
        _syncSingleArticleFromDb(entryId);
      }
    });

    _classificationSubscription = ClassificationUpdates.batches.listen((batch) {
      if (!batch.patch(allArticles)) return;
      batch.patch(articles);
      _updateFilterCount();
    });
    loadFeedsThenArticles(showToast: false);
  }

  void _handleAccountChanged() {
    _feedMap.clear();
    _cancelDeferredUpdates();
    _probeLocallyReadIds.clear();
    _probeReportedReappearedIds.clear();
    articles.value = [];
    allArticles.value = [];
    selectedArticle.value = null;
    selectedFeedId.value = null;
    selectedCategory.value = null;
    isSilentSelected.value = false;
    selectedSilentGroupId.value = null;
    filterCount.value = 0;
    localSnapshotRevision.value++;
    if (!AccountService.instance.isLoggedIn.value) {
      _reloadAfterAccountChange = false;
      loadingState.value = const LoadError('请先在“设置”页登录 Folo');
      return;
    }
    loadingState.value = const Loading();
    if (isSyncing.value) {
      _reloadAfterAccountChange = true;
    } else {
      unawaited(loadFeedsThenArticles(showToast: false));
    }
  }

  /// 先加载订阅源映射，再加载文章
  Future<void> loadFeedsThenArticles({bool showToast = true}) async {
    if (isSyncing.value) {
      if (showToast) AppFeedback.info('请稍后', '同步正在进行中');
      return;
    }

    if (!AccountService.instance.isLoggedIn.value) {
      articles.clear();
      loadingState.value = const LoadError('请先在"设置"页配置 Folo Token');
      return;
    }

    final accountRevision = AccountSessionGuard.revision;
    isSyncing.value = true;
    UiDiagnosticService.action(UiDiagnosticAction.refreshStart);
    try {
      final catalogResult = await SubscriptionCatalogService.sync();
      if (isClosed || !AccountSessionGuard.isCurrent(accountRevision)) return;
      _feedMap
        ..clear()
        ..addEntries(
          catalogResult.feeds.map((feed) => MapEntry(feed.feedId, feed)),
        );

      final (complete, _) = await (
        loadData(),
        Future<void>.delayed(const Duration(milliseconds: 450)),
      ).wait;
      if (isClosed || !AccountSessionGuard.isCurrent(accountRevision)) return;
      if (showToast && complete) {
        if (catalogResult.subscriptionsSucceeded &&
            catalogResult.inboxesSucceeded) {
          AppFeedback.success('已刷新', '$unreadCount 篇未读');
        } else {
          AppFeedback.error('同步未完成', '部分订阅源拉取失败，请稍后重试');
        }
      }
    } finally {
      UiDiagnosticService.action(UiDiagnosticAction.refreshEnd);
      isSyncing.value = false;
      if (_reloadAfterAccountChange && !isClosed) {
        _reloadAfterAccountChange = false;
        unawaited(loadFeedsThenArticles(showToast: false));
      }
    }
  }

  Future<bool> loadData() async {
    final accountRevision = AccountSessionGuard.revision;
    unawaited(ReadSyncService.syncPendingReads());
    _loadFromLocalDatabase(resetReason: 'loadData.localCache');
    if (allArticles.isEmpty) {
      loadingState.value = const Loading();
    }

    final snapshot = await UnreadSnapshot.fetch(_feedMap);
    if (isClosed || !AccountSessionGuard.isCurrent(accountRevision)) {
      return false;
    }
    if (snapshot.failed) {
      if (allArticles.isEmpty) {
        loadingState.value = snapshot.error;
      } else {
        AppFeedback.error('同步未完成', '未读数据拉取失败，已保留本地文章');
      }
      return false;
    }
    if (!snapshot.complete) {
      AppFeedback.error('同步未完成', '部分未读数据拉取失败，请稍后重试');
    }
    final probe = _animationProbeRequested && kDebugMode && Platform.isMacOS;
    snapshot.apply(onLocalReadConfirmed: probe ? _confirmLocalRead : null);
    if (probe) {
      for (final article in snapshot.articles) {
        if (_probeLocallyReadIds.contains(article.entryId) &&
            GStorage.readStatus.get(article.entryId) != true) {
          _logReadStateProbe(
            article.entryId,
            'snapshot.missing-local-read-override',
          );
        }
      }
    }
    _loadFromLocalDatabase(resetReason: 'loadData.unreadSnapshot');

    loadingState.value = Success(articles.toList());
    unawaited(
      _refreshArticleImageCache(LocalArticleDbService.readAllArticles()),
    );
    unawaited(_refreshRecentReadWindow(accountRevision));
    return snapshot.complete;
  }

  Future<void> _refreshArticleImageCache(List<ArticleModel> articles) async {
    try {
      // refresh also reconciles expired read-image cleanup. Finish it before
      // re-enqueuing persisted failures so cleanup and retries cannot race.
      await ArticleImageCacheService.refresh(articles);
      await ArticleImageCacheService.retryFailedPrefetches();
    } catch (_) {
      // Image prefetch is best-effort and must not fail the timeline refresh.
    }
  }

  void _confirmLocalRead(String entryId) {
    _logReadStateProbe(entryId, 'snapshot.confirms-local-read');
    _probeLocallyReadIds.remove(entryId);
    _probeReportedReappearedIds.remove(entryId);
  }

  Future<void> _refreshRecentReadWindow(int accountRevision) async {
    if (_refreshingReadRevision == accountRevision ||
        !AccountService.instance.isLoggedIn.value) {
      return;
    }
    _refreshingReadRevision = accountRevision;
    try {
      final read = await RecentReadWindow.fetch(_feedMap);
      if (isClosed || !AccountSessionGuard.isCurrent(accountRevision)) return;
      if (read.articles.isNotEmpty) {
        LocalArticleDbService.upsertMany(read.articles, defaultReadState: true);
        _loadFromLocalDatabase(resetReason: 'recentRead.backfill');
      }
      read.showFeedback();
    } finally {
      if (_refreshingReadRevision == accountRevision) {
        _refreshingReadRevision = null;
      }
    }
  }

  int? _timeScore(ArticleModel article) {
    final raw = article.publishedAt.trim();
    if (raw.isEmpty) return null;
    return DateTime.tryParse(raw)?.millisecondsSinceEpoch;
  }

  void setViewMode(TimelineViewMode mode) {
    if (selectedMode.value == mode) return;
    resetTimelineListAnimation(reason: 'viewMode.change');
    selectedMode.value = mode;
    _applyFilter();
    loadingState.value = Success(articles.toList());
  }

  void setSortMode(TimelineSortMode mode) {
    if (selectedSortMode.value == mode) return;
    resetTimelineListAnimation(reason: 'sortMode.change');
    selectedSortMode.value = mode;
    _applyFilter();
    loadingState.value = Success(articles.toList());
  }

  /// 标记文章为已读（仅本地）
  void markAsReadLocal(
    String entryId, {
    bool recordHistory = true,
    bool deferVisualUpdateToFrameBoundary = false,
    bool deferArticleStateNotification = false,
  }) {
    if (entryId.trim().isEmpty) return;
    GStorage.readStatus.put(entryId, true);
    LocalArticleDbService.setReadState(
      entryId,
      true,
      recordHistory: recordHistory,
    );
    if (_animationProbeRequested && kDebugMode && Platform.isMacOS) {
      _probeLocallyReadIds.add(entryId);
      _probeReportedReappearedIds.remove(entryId);
      _logReadStateProbe(entryId, 'local.mark-read');
    }

    void updateVisualState() {
      final timing = Stopwatch()..start();
      final stopwatch = _animationProbeRequested
          ? (Stopwatch()..start())
          : null;
      _updateReadStateInMemory(
        entryId,
        true,
        updateSelectedArticle: !deferArticleStateNotification,
        useIncrementalUnreadRemoval: deferArticleStateNotification,
      );
      UiDiagnosticService.recordReaderTiming(
        'read_local_update',
        timing.elapsedMicroseconds,
      );
      if (stopwatch != null) {
        _logReadStateProbe(
          entryId,
          'visual.update-complete-${stopwatch.elapsedMicroseconds}us',
        );
      }
      if (deferArticleStateNotification) {
        _deferArticleStateNotification(entryId);
      } else {
        _cancelDeferredArticleStateNotification(entryId);
        ArticleStateNotifier.tick(entryId);
      }
    }

    if (deferVisualUpdateToFrameBoundary) {
      final token = Object();
      _deferredReadVisualUpdates[entryId] = token;
      unawaited(
        Future<void>.delayed(deferredCardExitDuration).then((_) async {
          if (!identical(_deferredReadVisualUpdates[entryId], token)) return;
          await SchedulerBinding.instance.endOfFrame;
          if (!identical(_deferredReadVisualUpdates[entryId], token)) return;
          _deferredReadVisualUpdates.remove(entryId);
          updateVisualState();
        }),
      );
      return;
    }
    _deferredReadVisualUpdates.remove(entryId);
    updateVisualState();
  }

  void markAsUnreadLocal(String entryId) {
    if (entryId.trim().isEmpty) return;
    _probeLocallyReadIds.remove(entryId);
    _probeReportedReappearedIds.remove(entryId);
    _deferredReadVisualUpdates.remove(entryId);
    _cancelDeferredArticleStateNotification(entryId);
    GStorage.readStatus.put(entryId, false);
    LocalArticleDbService.setReadState(entryId, false);
    _updateReadStateInMemory(entryId, false);
    ArticleStateNotifier.tick(entryId);
  }

  void setManyReadStatesLocal(
    Iterable<ArticleModel> source, {
    required bool isRead,
  }) {
    final byId = <String, ArticleModel>{
      for (final article in source)
        if (article.entryId.trim().isNotEmpty) article.entryId: article,
    };
    if (byId.isEmpty) return;

    for (final entryId in byId.keys) {
      GStorage.readStatus.put(entryId, isRead);
      LocalArticleDbService.setReadState(
        entryId,
        isRead,
        recordHistory: isRead,
      );
      _deferredReadVisualUpdates.remove(entryId);
      _cancelDeferredArticleStateNotification(entryId);
    }

    allArticles.value = allArticles
        .map(
          (article) => byId.containsKey(article.entryId)
              ? article.copyWith(isRead: isRead)
              : article,
        )
        .toList(growable: false);
    resetTimelineListAnimation(
      reason: isRead ? 'batch.markRead' : 'batch.markUnread',
    );
    _applyFilter();
    _updateFilterCount();
    ArticleStateNotifier.tickAll();
  }

  /// Broadcast the read-state change after the list removal has painted.
  ///
  /// Other pages subscribe to [ArticleStateNotifier] and may synchronously
  /// rebuild large local lists. Keeping that fan-out outside the removal
  /// window prevents it from consuming nearly every exit-animation frame.
  void completeDeferredReadTransition(String entryId) {
    final token = _deferredArticleStateNotifications[entryId];
    if (token == null) return;
    _deferredArticleStateNotificationFallbacks.remove(entryId)?.cancel();
    unawaited(
      SchedulerBinding.instance.endOfFrame.then((_) {
        if (!identical(_deferredArticleStateNotifications[entryId], token)) {
          return;
        }
        _deferredArticleStateNotifications.remove(entryId);
        ArticleStateNotifier.tick(entryId);
      }),
    );
  }

  void _deferArticleStateNotification(String entryId) {
    _cancelDeferredArticleStateNotification(entryId);
    final token = Object();
    _deferredArticleStateNotifications[entryId] = token;
    _deferredArticleStateNotificationFallbacks[entryId] = Timer(
      const Duration(seconds: 1),
      () {
        if (!identical(_deferredArticleStateNotifications[entryId], token)) {
          return;
        }
        _deferredArticleStateNotificationFallbacks.remove(entryId);
        _deferredArticleStateNotifications.remove(entryId);
        ArticleStateNotifier.tick(entryId);
      },
    );
  }

  void _cancelDeferredArticleStateNotification(String entryId) {
    _deferredArticleStateNotifications.remove(entryId);
    _deferredArticleStateNotificationFallbacks.remove(entryId)?.cancel();
  }

  @override
  void onClose() {
    _classificationSubscription?.cancel();
    _accountWorker?.dispose();
    _silentSettingsWorker?.dispose();
    _articleStateWorker?.dispose();
    _badgeStrategySubscription?.cancel();
    _cancelDeferredUpdates();
    super.onClose();
  }

  void _cancelDeferredUpdates() {
    for (final timer in _deferredArticleStateNotificationFallbacks.values) {
      timer.cancel();
    }
    _deferredArticleStateNotificationFallbacks.clear();
    _deferredArticleStateNotifications.clear();
    _deferredReadVisualUpdates.clear();
  }

  int get timelineListResetVersion => _timelineListResetVersion;
  String get timelineScopeKey => _timelineScopeKey;

  String? _normalizeSilentGroupId(String? groupId) {
    if (groupId == null || groupId == FeedSilentSettingsService.ungroupedId) {
      return FeedSilentSettingsService.ungroupedId;
    }
    return FeedSilentSettingsService.groupById(groupId) != null
        ? groupId
        : FeedSilentSettingsService.ungroupedId;
  }

  void setTimelineScope({
    bool silent = false,
    String? silentGroupId,
    String? feedId,
    String? category,
  }) {
    assert(feedId == null || category == null);
    assert(silent || silentGroupId == null);
    // A specific feed is its own scope; an omitted group must not turn it
    // into an intersection with the ungrouped feeds.
    silentGroupId = silent && feedId == null
        ? _normalizeSilentGroupId(silentGroupId)
        : null;
    if (isSilentSelected.value == silent &&
        selectedSilentGroupId.value == silentGroupId &&
        selectedFeedId.value == feedId &&
        selectedCategory.value == category) {
      return;
    }
    if (silentBatchProcessing.value) return;

    resetTimelineListAnimation(reason: 'scope.change');
    _isBatchingScopeChange = true;
    try {
      isSilentSelected.value = silent;
      selectedSilentGroupId.value = silentGroupId;
      selectedFeedId.value = feedId;
      selectedCategory.value = category;
    } finally {
      _isBatchingScopeChange = false;
    }
    _handleScopeChanged();
  }

  void resetTimelineListAnimation({required String reason}) {
    _timelineListResetVersion++;
    if (_animationProbeRequested && kDebugMode && Platform.isMacOS) {
      debugPrintSynchronously(
        '[TimelineListResetProbe] version=$_timelineListResetVersion '
        'reason=$reason count=${articles.length} '
        'mode=${selectedMode.value.name} scope=$_timelineScopeKey',
        wrapWidth: 2000,
      );
    }
  }

  void _handleScopeFieldChanged() {
    if (_isBatchingScopeChange) return;
    _handleScopeChanged();
  }

  void _handleScopeChanged() {
    _updateTimelineScopeKey();
    _applyFilter();
    selectedArticle.value = null;
  }

  void _updateTimelineScopeKey() {
    final silent = isSilentSelected.value ? 'silent' : 'normal';
    _timelineScopeKey =
        '$silent:${selectedSilentGroupId.value ?? ''}:'
        '${selectedCategory.value ?? ''}:${selectedFeedId.value ?? ''}';
  }

  int get unreadCount => allArticles
      .where((a) => !a.isRead && !FeedSilentSettingsService.isSilent(a.feedId))
      .length;

  void _updateAppBadge() {
    final strategy = Platform.isMacOS
        ? 'unread_count'
        : GStorage.setting.get(
            StorageKeys.badgeStrategy,
            defaultValue: 'unread_count',
          );
    final unread = strategy == 'off' ? 0 : unreadCount;
    if (unread == 0) {
      AppBadger.removeBadge();
    } else {
      AppBadger.updateBadgeCount(strategy == 'dot_only' ? 1 : unread);
    }
  }

  List<ArticleModel> get searchSourceArticles => allArticles;
  String get emptyMessage => switch (selectedMode.value) {
    TimelineViewMode.unread => '没有未读文章',
    TimelineViewMode.all => '本地文章库为空',
    TimelineViewMode.read => '暂无已读文章',
  };

  void bindScrollToTopHandler(Future<void> Function()? handler) {
    _scrollToTopHandler = handler;
  }

  Future<void> scrollToTop() async {
    await _scrollToTopHandler?.call();
  }

  void _loadFromLocalDatabase({required String resetReason}) {
    final local = LocalArticleDbService.readAllArticles();
    allArticles.value = LocalArticleDbService.mergeReadOverrides(local);
    resetTimelineListAnimation(reason: resetReason);
    _applyFilter();
    _updateFilterCount();
    localSnapshotRevision.value++;
    // Every local snapshot replacement (including the later recent-read
    // backfill) must update sidebar counts along with the visible timeline.
    if (Get.isRegistered<SubscriptionsController>()) {
      Get.find<SubscriptionsController>().refreshUnreadCounts();
    }
    if (allArticles.isNotEmpty ||
        selectedMode.value != TimelineViewMode.unread) {
      loadingState.value = Success(articles.toList());
    }
  }

  void _applyFilter() {
    final mode = selectedMode.value;
    final feedId = selectedFeedId.value;
    final category = selectedCategory.value;
    final silentMode = isSilentSelected.value;
    final silentGroupId = selectedSilentGroupId.value;

    final source = allArticles.where((a) {
      final isSilent = FeedSilentSettingsService.isSilent(a.feedId);

      if (silentMode) {
        if (!isSilent) return false;
        if (silentGroupId != null) {
          final assigned = FeedSilentSettingsService.groupIdFor(a.feedId);
          if (silentGroupId == FeedSilentSettingsService.ungroupedId) {
            if (assigned != null) return false;
          } else if (assigned != silentGroupId) {
            return false;
          }
        }
      } else {
        if (feedId == null && isSilent) return false;
      }

      if (feedId != null && a.feedId != feedId) return false;
      if (category != null && a.displayCategory != category) return false;
      return true;
    });

    final filtered = switch (mode) {
      TimelineViewMode.unread => source.where((a) => !a.isRead).toList(),
      TimelineViewMode.read => source.where((a) => a.isRead).toList(),
      TimelineViewMode.all => source.toList(),
    };
    filtered.sort(_compareArticlesForCurrentSort);
    articles.value = filtered;
    if (_animationProbeRequested &&
        kDebugMode &&
        Platform.isMacOS &&
        mode == TimelineViewMode.unread) {
      for (final article in filtered) {
        if (!_probeLocallyReadIds.contains(article.entryId) || article.isRead) {
          continue;
        }
        if (_probeReportedReappearedIds.add(article.entryId)) {
          _logReadStateProbe(article.entryId, 'unread-list.reappeared');
        }
      }
    }
  }

  void _logReadStateProbe(String entryId, String event) {
    if (!_animationProbeRequested || !kDebugMode || !Platform.isMacOS) return;
    final shortId = entryId.length <= 8
        ? entryId
        : entryId.substring(entryId.length - 8);
    debugPrint(
      '[TimelineReadStateProbe] id=$shortId event=$event '
      'pending=${ReadSyncService.pendingReadItems.any((item) => item.entryId == entryId)} '
      'override=${GStorage.readStatus.get(entryId)}',
      wrapWidth: 2000,
    );
  }

  int _compareArticlesForCurrentSort(ArticleModel a, ArticleModel b) {
    final mode = selectedSortMode.value;
    if (mode == TimelineSortMode.newest) {
      return _compareArticleByTimeDesc(a, b);
    }

    final lengthA = ArticleLengthEstimator.estimateReadingHeight(a);
    final lengthB = ArticleLengthEstimator.estimateReadingHeight(b);
    final lengthCompare = mode == TimelineSortMode.longest
        ? lengthB.compareTo(lengthA)
        : lengthA.compareTo(lengthB);
    if (lengthCompare != 0) return lengthCompare;
    return _compareArticleByTimeDesc(a, b);
  }

  int _compareArticleByTimeDesc(ArticleModel a, ArticleModel b) {
    final ta = _timeScore(a) ?? 0;
    final tb = _timeScore(b) ?? 0;
    return tb.compareTo(ta);
  }

  void _updateFilterCount() {
    int count = 0;
    for (final a in allArticles) {
      if (a.isRejectedByAi && !a.isRead) count++;
    }
    filterCount.value = count;
  }

  void _syncSingleArticleFromDb(String entryId) {
    final article = LocalArticleDbService.readArticle(entryId);
    if (article != null) replaceArticleSnapshot(article);
  }

  /// Apply an authoritative snapshot together with its derived list/count state.
  /// Undo must use this instead of writing allArticles directly: otherwise the
  /// next identical DB notification would skip the still-stale derived state.
  void replaceArticleSnapshot(ArticleModel article) {
    final idx = allArticles.indexWhere((a) => a.entryId == article.entryId);
    if (idx < 0) return;
    // Local read updates already changed the timeline. Keep global notifications
    // for other consumers, but do not sort/count the same state again.
    if (mapEquals(allArticles[idx].toJson(), article.toJson())) return;
    final previousTimelineOrder = articles
        .map((article) => article.entryId)
        .toList(growable: false);

    allArticles[idx] = article;
    _applyFilter();
    final currentTimelineOrder = articles
        .map((article) => article.entryId)
        .toList(growable: false);
    if (!listEquals(previousTimelineOrder, currentTimelineOrder)) {
      resetTimelineListAnimation(reason: 'article.structureChange');
    }
    _updateFilterCount();
  }

  void _updateReadStateInMemory(
    String entryId,
    bool isRead, {
    bool updateSelectedArticle = true,
    bool useIncrementalUnreadRemoval = false,
  }) {
    final idx = allArticles.indexWhere((a) => a.entryId == entryId);
    if (idx < 0) return;

    final a = allArticles[idx];
    if (a.isRead == isRead) return;

    final updated = a.copyWith(isRead: isRead);
    if (useIncrementalUnreadRemoval &&
        isRead &&
        selectedMode.value == TimelineViewMode.unread) {
      // A normal allArticles write would synchronously recalculate the app
      // badge, while _applyFilter would rescan and sort the entire article
      // database. The persisted state is already current; the deferred global
      // notification updates the full in-memory model after the card leaves.
      final visibleIndex = articles.indexWhere(
        (article) => article.entryId == entryId,
      );
      if (visibleIndex >= 0) {
        articles.removeAt(visibleIndex);
      }
      return;
    }

    allArticles[idx] = updated;
    _applyFilter();
    _updateFilterCount();

    // Update selectedArticle if it was modified
    if (updateSelectedArticle && selectedArticle.value?.entryId == entryId) {
      selectedArticle.value = updated;
    }
  }
}

import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:synchronized/synchronized.dart';

import '../../http/feed_http.dart';
import '../../http/init.dart';
import '../../models/article.dart';
import '../../models/feed.dart';
import '../timeline/article_snapshots.dart';
import '../widgets/article_list_chrome.dart';
import '../widgets/article_navigation.dart';
import '../../services/external_link_service.dart';
import '../../utils/source_taxonomy.dart';
import '../../common/widgets/feedback_toast.dart';
import '../../common/widgets/app_glass.dart';
import '../../common/widgets/app_glass_selection_button.dart';
import '../../common/widgets/article_card_chrome.dart';
import '../../common/widgets/mobile_article_range_button.dart';
import '../../common/widgets/mobile_blur_app_bar.dart';
import '../../common/widgets/mobile_edge_fade.dart';
import '../../common/widgets/no_overscroll_indicator_behavior.dart';
import '../../common/widgets/refresh_indicator.dart' as custom_refresh;
import '../../common/widgets/shimmer_card.dart';
import '../../common/widgets/mac_empty_placeholder.dart';
import '../../common/widgets/mac_header_pane.dart';
import '../../common/widgets/macos_window_drag_area.dart';
import '../../common/widgets/silent_group_dialog.dart';
import '../../services/account_service.dart';
import '../../services/account_session_guard.dart';
import '../../services/article_image_service.dart';
import '../../services/content_cache_service.dart';
import '../../services/local_article_db_service.dart';
import '../../services/article_state_notifier.dart';
import '../../services/classification_updates.dart';
import '../../services/read_sync_service.dart';
import '../../services/feed_silent_settings_service.dart';
import '../../services/feed_automation.dart';
import '../../services/undo_service.dart';
import '../widgets/article_card.dart';
import '../timeline/timeline_controller.dart';
import '../subscriptions/subscriptions_controller.dart';
import '../article/article_page.dart';
import '../../utils/scroll_utils.dart';

const _mobileFeedToolbarHeight = 68.0;

Future<void> _chooseFeedSilentGroup(
  BuildContext context,
  FeedDetailController controller,
) async {
  final feedId = controller.filterFeedId;
  if (feedId == null) return;
  final selection = await showSilentGroupAssignmentDialog(
    context,
    feedId: feedId,
  );
  if (selection == null) return;
  await selection.applyTo(feedId);
  controller.refreshSilentStatus();
}

/// Feed 详情控制器 — 按订阅源或分类或 view 筛选文章
class FeedDetailController extends GetxController {
  final loadingState = Rx<LoadingState<List<ArticleModel>>>(const Loading());

  late final String feedTitle;
  late final String? filterFeedId;
  late final String? filterCategory;
  late final int? filterView;
  late final String? feedImage;
  late final String _cacheScope;
  final Map<String, FeedModel> _feedMap = {};
  bool _feedsLoaded = false;
  final _readWindowLock = Lock();
  int _loadGeneration = 0;
  late final StreamSubscription<ClassificationBatch>
  _classificationSubscription;
  late final Worker _articleStateWorker;

  final articles = <ArticleModel>[].obs;
  final isSilentEnabled = false.obs;
  final readFilter = 0.obs; // 0=未读, 1=全部, 2=已读
  final allArticles = <ArticleModel>[].obs; // 全量（含已读）
  final selectedArticle = Rxn<ArticleModel>();
  final Map<String, GlobalKey> itemKeys = {};
  String? _lastArticleTapEntryId;
  DateTime? _lastArticleTapAt;

  @override
  void onInit() {
    super.onInit();
    final args = Get.arguments as Map<String, dynamic>;
    filterFeedId = args['feedId'] as String?;
    filterCategory = args['category'] as String?;
    filterView = args['view'] as int?;
    feedImage = args['feedImage'] as String?;
    feedTitle =
        (args['feedTitle'] as String?) ??
        (args['categoryName'] as String?) ??
        (args['viewName'] as String?) ??
        '';
    _cacheScope =
        filterFeedId ??
        'category:${filterCategory ?? 'view:${filterView ?? 'all'}'}';
    refreshSilentStatus();
    _classificationSubscription = ClassificationUpdates.batches.listen((batch) {
      if (batch.patch(allArticles, includeMissing: _matchesScope)) {
        _applyFilter();
      }
    });
    _articleStateWorker = ever(
      ArticleStateNotifier.version,
      (_) => _refreshFromLocal(),
    );
    loadData();
  }

  @override
  void onClose() {
    _loadGeneration++;
    _classificationSubscription.cancel();
    _articleStateWorker.dispose();
    super.onClose();
  }

  bool _isLoadCurrent(int generation, int accountRevision) {
    return !isClosed &&
        generation == _loadGeneration &&
        AccountSessionGuard.isCurrent(accountRevision);
  }

  void _applyFilter() {
    switch (readFilter.value) {
      case 0:
        articles.value = allArticles
            .where((a) => !a.isRead && !a.isRejectedByAi)
            .toList();
      case 1:
        articles.value = allArticles.where((a) => !a.isRejectedByAi).toList();
      case 2:
        articles.value = allArticles
            .where((a) => a.isRead && !a.isRejectedByAi)
            .toList();
    }
  }

  void setReadFilter(int value) {
    readFilter.value = value;
    _applyFilter();
    selectedArticle.value = null;
  }

  void selectRelativeArticle(int delta) {
    if (articles.isEmpty) return;

    final selected = selectedArticle.value;
    final currentIndex = selected == null
        ? -1
        : articles.indexWhere((a) => a.entryId == selected.entryId);
    final nextIndex = (currentIndex + delta).clamp(0, articles.length - 1);
    selectedArticle.value = articles[nextIndex];
    scrollToArticle(articles[nextIndex].entryId);
  }

  void scrollToArticle(String entryId) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final key = itemKeys[entryId];
      if (key != null && key.currentContext != null) {
        ScrollUtils.ensureVisible(key.currentContext!);
      }
    });
  }

  Future<void> openOriginalArticle(ArticleModel article) async {
    if (article.url.isEmpty) return;
    await ExternalLinkService.openUrlWithFeedback(article.url);
  }

  void handleMacArticleTap(ArticleModel article) {
    final now = DateTime.now();
    final isDoubleTap =
        _lastArticleTapEntryId == article.entryId &&
        _lastArticleTapAt != null &&
        now.difference(_lastArticleTapAt!).inMilliseconds < 300;

    selectedArticle.value = article;
    _lastArticleTapEntryId = article.entryId;
    _lastArticleTapAt = now;

    if (isDoubleTap) {
      _lastArticleTapEntryId = null;
      _lastArticleTapAt = null;
      selectRelativeArticle(1);
      openOriginalArticle(article);

      if (!article.isRead) {
        unawaited(UndoService.markAsRead(article, showSuccess: false));
      }
    }
  }

  void _refreshFromLocal() {
    final eid = ArticleStateNotifier.lastEntryId;
    if (eid == null) return;
    final article = LocalArticleDbService.readArticle(eid);
    if (article == null || !_matchesScope(article)) return;
    final index = allArticles.indexWhere((row) => row.entryId == eid);
    if (index >= 0) {
      allArticles[index] = article;
    } else {
      // Merged read overrides can yield a fixed-length list.
      allArticles.value = [...allArticles, article];
    }
    _applyFilter();
  }

  bool automationEnabled(FeedAutomation automation) {
    automation.version.value;
    return automation.isEnabled(filterFeedId ?? '');
  }

  Future<void> toggleAutomation(FeedAutomation automation) =>
      automation.toggle(filterFeedId ?? '');

  void refreshSilentStatus() {
    final feedId = filterFeedId;
    if (feedId == null || feedId.isEmpty) {
      isSilentEnabled.value = false;
      return;
    }
    isSilentEnabled.value = FeedSilentSettingsService.isSilent(feedId);
  }

  Future<void> loadData() async {
    final generation = ++_loadGeneration;
    final accountRevision = AccountSessionGuard.revision;
    if (!AccountService.instance.isLoggedIn.value) {
      loadingState.value = const LoadError('请先在“设置”页配置 Folo Token');
      articles.clear();
      return;
    }

    unawaited(ReadSyncService.syncPendingReads());

    var initial = LocalArticleDbService.readAllArticles().where(_matchesScope);
    if (initial.isEmpty && Get.isRegistered<TimelineController>()) {
      final timeline = Get.find<TimelineController>();
      if (timeline.loadingState.value is Success<List<ArticleModel>>) {
        initial = timeline.allArticles.where(_matchesScope);
      }
    }
    if (initial.isEmpty) {
      initial = ContentCacheService.readFeedDetailArticles(_cacheScope);
    }
    final hasInitialContent = initial.isNotEmpty;
    if (hasInitialContent) {
      _showArticles(initial);
    } else {
      loadingState.value = const Loading();
    }

    if (!_feedsLoaded) {
      final cachedFeeds = ContentCacheService.readSubscriptions();
      final cachedInboxFeeds = cachedFeeds
          .where((feed) => feed.isInbox)
          .toList();
      for (final feed in cachedFeeds) {
        _feedMap[feed.feedId] = feed;
      }

      final needRefresh =
          _feedMap.isEmpty || !ContentCacheService.isSubscriptionsFresh();
      if (needRefresh) {
        final feedResult = await FeedHttp.getSubscriptions();
        if (!_isLoadCurrent(generation, accountRevision)) return;
        if (feedResult is Success<List<FeedModel>>) {
          final merged = <FeedModel>[
            ...feedResult.response,
            ...cachedInboxFeeds,
          ];
          for (final f in merged) {
            _feedMap[f.feedId] = f;
          }
          ContentCacheService.saveSubscriptions(merged);
        }
      }
      _feedsLoaded = true;
    }

    final snapshot = await UnreadSnapshot.fetch(_feedMap);
    if (!_isLoadCurrent(generation, accountRevision)) return;
    final incomplete = snapshot.complete
        ? const <String>{}
        : snapshot.incompleteSourcesFor(_scopeSources(initial));
    if (incomplete.isNotEmpty && !snapshot.articles.any(_matchesScope)) {
      if (!hasInitialContent) {
        loadingState.value = snapshot.errorFor(incomplete);
      } else {
        AppFeedback.error('同步未完成', '未读数据拉取失败，已保留本地文章');
      }
      return;
    }
    if (incomplete.isNotEmpty) {
      AppFeedback.error('同步未完成', '部分未读数据拉取失败，请稍后重试');
    }
    snapshot.apply(matchesScope: _matchesScope);
    _reloadScope(incomplete);
    // 全量同步完成后，强制通知订阅列表做全量重新计数，保证数字一致
    if (Get.isRegistered<SubscriptionsController>()) {
      Get.find<SubscriptionsController>().refreshUnreadCounts();
    }
    unawaited(
      _refreshRecentReadWindow(generation, accountRevision, incomplete),
    );
  }

  Set<String> _scopeSources(Iterable<ArticleModel> initial) {
    final feedId = filterFeedId;
    if (feedId != null) {
      final view = _feedMap[feedId]?.view;
      if (view != null) return {SourceTaxonomy.viewKeyFromInt(view)};
    } else if (filterCategory == null) {
      return {
        if (filterView != null) SourceTaxonomy.viewKeyFromInt(filterView),
      };
    }
    // Category names can span views. Cached articles also tell us the source
    // when the subscription catalog is missing or temporarily unavailable.
    return {
      if (feedId == null)
        for (final feed in _feedMap.values)
          if (feed.displayCategory == filterCategory && feed.view != null)
            SourceTaxonomy.viewKeyFromInt(feed.view),
      for (final row in initial) row.category,
    };
  }

  void _showArticles(Iterable<ArticleModel> rows) {
    allArticles.value = LocalArticleDbService.mergeReadOverrides(rows);
    _applyFilter();
    loadingState.value = Success(articles.toList());
  }

  void _reloadScope(Set<String> incomplete) {
    final local = LocalArticleDbService.readAllArticles().where(_matchesScope);
    if (incomplete.isEmpty) {
      _showArticles(local);
    } else {
      // Keep cache-only rows when other views (or earlier pages) succeeded.
      // A later read-window refresh must not discard those rows either.
      final seen = local.map((row) => row.entryId).toSet();
      _showArticles([
        ...local,
        for (final row in allArticles.followedBy(
          ContentCacheService.readFeedDetailArticles(_cacheScope),
        ))
          if (incomplete.contains(row.category) && seen.add(row.entryId)) row,
      ]);
    }
    final unread = allArticles.where((a) => !a.isRead).toList();
    ContentCacheService.saveFeedDetailArticles(_cacheScope, unread);
  }

  bool _matchesScope(ArticleModel article) {
    if (filterFeedId != null) {
      return article.feedId == filterFeedId;
    }
    if (filterCategory != null) {
      return article.displayCategory == filterCategory;
    }
    if (filterView != null) {
      return article.category == SourceTaxonomy.viewKeyFromInt(filterView);
    }
    return true;
  }

  Future<void> _refreshRecentReadWindow(
    int generation,
    int accountRevision,
    Set<String> incomplete,
  ) => _readWindowLock.synchronized(() async {
    // Only the latest refresh still needs a backfill when the lock opens.
    if (!_isLoadCurrent(generation, accountRevision) ||
        !AccountService.instance.isLoggedIn.value) {
      return;
    }
    final read = await RecentReadWindow.fetch(
      _feedMap,
      matchesScope: _matchesScope,
    );
    if (!_isLoadCurrent(generation, accountRevision)) return;
    if (read.articles.isNotEmpty) {
      LocalArticleDbService.upsertMany(read.articles, defaultReadState: true);
      _reloadScope(incomplete);
    }
    read.showFeedback();
  });
}

/// Feed 详情页 (沉浸式重构版)
class FeedDetailPage extends StatelessWidget {
  const FeedDetailPage({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = Get.put(FeedDetailController());
    final cs = Theme.of(context).colorScheme;

    // 解析安全的头像链接
    final safeImageUrl =
        controller.feedImage != null && controller.feedImage!.isNotEmpty
        ? (ArticleImageService.toProxiedUrl(controller.feedImage) ??
              controller.feedImage)
        : null;

    if (Theme.of(context).platform == TargetPlatform.macOS) {
      return _buildMacOSLayout(context, controller, cs, safeImageUrl);
    }

    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: MobileBlurAppBar(
        toolbarHeight: _mobileFeedToolbarHeight,
        blurBackground: false,
        clipBehavior: Clip.none,
        centerTitle: false,
        titleSpacing: 0,
        title: Row(
          children: [
            _MobileFeedAvatar(imageUrl: safeImageUrl),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    controller.feedTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Obx(() {
                    return Text(
                      articleListSubtitle(controller.articles),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: cs.onSurfaceVariant,
                      ),
                    );
                  }),
                ],
              ),
            ),
          ],
        ),
        actions: [
          Obx(
            () => MobileArticleRangeButton(
              unreadOnly: controller.readFilter.value == 0,
              onChanged: (unreadOnly) =>
                  controller.setReadFilter(unreadOnly ? 0 : 1),
            ),
          ),
          if (controller.filterFeedId != null) ...[
            const SizedBox(width: 6),
            AppGlassIconButton(
              icon: Icons.tune_rounded,
              tooltip: '订阅源设置',
              size: 36,
              iconSize: 19,
              nativeBackdrop: true,
              onPressed: () => _showMobileFeedSettings(context, controller),
            ),
          ],
          const SizedBox(width: 10),
        ],
      ),
      body: Builder(
        builder: (bodyContext) {
          final topInset =
              MediaQuery.paddingOf(bodyContext).top + mobileEdgeListTopPadding;
          return MobileEdgeFadeStack(
            topBarHeight: _mobileFeedToolbarHeight,
            child: custom_refresh.RefreshIndicator(
              displacement: topInset + 10,
              onRefresh: controller.loadData,
              color: cs.primary,
              backgroundColor: cs.surfaceContainerHighest,
              child: CustomScrollView(
                physics: NoOverscrollIndicatorBehavior.applyMacosFlingCap(
                  const AlwaysScrollableScrollPhysics(),
                ),
                slivers: [
                  SliverToBoxAdapter(child: SizedBox(height: topInset)),
                  Obx(() {
                    final state = controller.loadingState.value;
                    return switch (state) {
                      Loading() => const SliverFillRemaining(
                        hasScrollBody: false,
                        child: _FeedDetailSkeleton(),
                      ),
                      LoadError(:final errMsg) => SliverFillRemaining(
                        hasScrollBody: false,
                        child: _ErrorView(
                          message: errMsg,
                          onRetry: controller.loadData,
                        ),
                      ),
                      Success() => Obx(() {
                        final list = controller.articles;
                        if (list.isEmpty) {
                          return SliverFillRemaining(
                            hasScrollBody: false,
                            child: _EmptyView(
                              onRetry: controller.loadData,
                              readFilter: controller.readFilter.value,
                            ),
                          );
                        }
                        return SliverPadding(
                          padding: EdgeInsets.only(
                            bottom:
                                16 +
                                MediaQuery.paddingOf(bodyContext).bottom +
                                mobileEdgeBottomTransitionExtent,
                          ),
                          sliver: SliverList.builder(
                            itemCount: list.length,
                            itemBuilder: (context, index) {
                              final article = list[index];
                              return ArticleCard(
                                article: article,
                                onTap: () => openArticleFromList(
                                  article,
                                  controller.articles,
                                ),
                              );
                            },
                          ),
                        );
                      }),
                    };
                  }),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _showMobileFeedSettings(
    BuildContext context,
    FeedDetailController controller,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.30),
      builder: (sheetContext) =>
          _MobileFeedSettingsSheet(controller: controller),
    );
  }

  Widget _buildMacOSLayout(
    BuildContext context,
    FeedDetailController controller,
    ColorScheme cs,
    String? safeImageUrl,
  ) {
    return ColoredBox(
      color: cs.surface,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 380,
            child: MacHeaderPane(
              headerHeight: 68,
              header: _MacFeedHeader(
                controller: controller,
                colorScheme: cs,
                imageUrl: safeImageUrl,
              ),
              body: _MacFeedArticleList(controller: controller),
            ),
          ),
          VerticalDivider(
            width: 1,
            thickness: 1,
            color: cs.outlineVariant.withValues(alpha: 0.35),
          ),
          Expanded(
            child: Obx(() {
              final selected = controller.selectedArticle.value;
              if (selected == null) {
                return const MacSplitDetailEmptyPlaceholder(topInset: 69);
              }
              return MacArticleDetailStack(
                key: ValueKey(selected.entryId),
                rootBuilder: (_, openRelatedArticle) => ArticlePageView(
                  article: selected,
                  isSplitView: true,
                  isSelectedArticle: (entryId) =>
                      controller.selectedArticle.value?.entryId == entryId,
                  onClose: () => controller.selectedArticle.value = null,
                  onPrevious: () => controller.selectRelativeArticle(-1),
                  onNext: () => controller.selectRelativeArticle(1),
                  onOpenRelatedArticle: openRelatedArticle,
                ),
              );
            }),
          ),
        ],
      ),
    );
  }
}

class _MacFeedHeader extends StatelessWidget {
  final FeedDetailController controller;
  final ColorScheme colorScheme;
  final String? imageUrl;

  const _MacFeedHeader({
    required this.controller,
    required this.colorScheme,
    required this.imageUrl,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 68,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(74, 8, 8, 8),
        child: Row(
          children: [
            AppGlassIconButton(
              icon: Icons.arrow_back_ios_new_rounded,
              tooltip: '返回',
              onPressed: Get.back,
              useOwnLayer: false,
            ),
            const SizedBox(width: 4),
            _MacFeedAvatar(imageUrl: imageUrl, colorScheme: colorScheme),
            const SizedBox(width: 10),
            Expanded(
              child: MacOSWindowDragArea(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      controller.feedTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                        color: colorScheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Obx(() {
                      return Text(
                        articleListSubtitle(controller.articles),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      );
                    }),
                  ],
                ),
              ),
            ),
            _MacFeedReadFilterToggle(controller: controller),
            AppGlassIconButton(
              icon: Icons.sync,
              tooltip: '同步',
              onPressed: controller.loadData,
              useOwnLayer: false,
            ),
            if (controller.filterFeedId != null)
              Obx(() {
                final isEnabled = controller.automationEnabled(
                  FeedAutomation.readability,
                );
                return AppGlassIconButton(
                  icon: isEnabled ? Icons.article : Icons.article_outlined,
                  tooltip: isEnabled ? '自动拉取全文已开启' : '自动拉取全文',
                  selected: isEnabled,
                  useOwnLayer: false,
                  onPressed: () =>
                      controller.toggleAutomation(FeedAutomation.readability),
                );
              }),
            if (controller.filterFeedId != null)
              Obx(() {
                final isEnabled = controller.automationEnabled(
                  FeedAutomation.translation,
                );
                return AppGlassIconButton(
                  icon: isEnabled ? Icons.translate : Icons.translate_outlined,
                  tooltip: isEnabled ? '自动翻译已开启' : '自动翻译',
                  selected: isEnabled,
                  useOwnLayer: false,
                  onPressed: () =>
                      controller.toggleAutomation(FeedAutomation.translation),
                );
              }),
            if (controller.filterFeedId != null)
              Obx(() {
                final isEnabled = controller.isSilentEnabled.value;
                return AppGlassIconButton(
                  icon: isEnabled
                      ? Icons.notifications_off
                      : Icons.notifications_off_outlined,
                  tooltip: isEnabled ? '已开启静默' : '设为静默',
                  selected: isEnabled,
                  useOwnLayer: false,
                  onPressed: () => _chooseFeedSilentGroup(context, controller),
                );
              }),
          ],
        ),
      ),
    );
  }
}

class _MacFeedReadFilterToggle extends StatefulWidget {
  final FeedDetailController controller;

  const _MacFeedReadFilterToggle({required this.controller});

  @override
  State<_MacFeedReadFilterToggle> createState() =>
      _MacFeedReadFilterToggleState();
}

class _MacFeedReadFilterToggleState extends State<_MacFeedReadFilterToggle> {
  static const _options = [
    AppGlassSelectionOption(
      value: 0,
      label: '未读',
      icon: Icons.filter_alt_rounded,
    ),
    AppGlassSelectionOption(
      value: 1,
      label: '全部',
      icon: Icons.filter_alt_off_rounded,
    ),
  ];

  int? _visualFilter;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final filter = _visualFilter ?? widget.controller.readFilter.value;
      final isUnread = filter == 0;
      final theme = Theme.of(context);

      return AppGlassMorphSelectionButton<int>(
        value: isUnread ? 0 : 1,
        options: _options,
        title: '文章范围',
        titleIcon: Icons.filter_alt_rounded,
        tooltip: isUnread ? '范围：未读' : '范围：全部',
        active: isUnread,
        useOwnLayer: false,
        triggerForegroundColor: theme.brightness == Brightness.dark
            ? Colors.white
            : theme.colorScheme.onSurface,
        onChanged: _setFilter,
      );
    });
  }

  void _setFilter(int filter) {
    _visualFilter = filter;
    widget.controller.setReadFilter(filter);
    Future.delayed(const Duration(milliseconds: 260), () {
      if (!mounted) return;
      setState(() => _visualFilter = null);
    });
  }
}

class _MobileFeedAvatar extends StatelessWidget {
  final String? imageUrl;

  const _MobileFeedAvatar({required this.imageUrl});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ClipOval(
      child: Container(
        width: 36,
        height: 36,
        color: cs.primaryContainer.withValues(alpha: 0.45),
        child: imageUrl == null
            ? Icon(Icons.rss_feed_rounded, size: 19, color: cs.primary)
            : CachedNetworkImage(
                imageUrl: imageUrl!,
                fit: BoxFit.cover,
                errorWidget: (_, _, _) =>
                    Icon(Icons.rss_feed_rounded, size: 19, color: cs.primary),
              ),
      ),
    );
  }
}

class _MobileFeedSettingsSheet extends StatelessWidget {
  final FeedDetailController controller;

  const _MobileFeedSettingsSheet({required this.controller});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AppMobileGlassSheet(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 36,
            height: 4,
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: cs.onSurfaceVariant.withValues(alpha: 0.28),
              borderRadius: BorderRadius.circular(999),
            ),
          ),
          Row(
            children: [
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '订阅源设置',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                  ),
                ),
              ),
              IconButton(
                tooltip: '关闭',
                onPressed: Navigator.of(context).pop,
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          Obx(
            () => _MobileFeedSettingTile(
              icon: Icons.chrome_reader_mode_outlined,
              title: '自动拉取全文',
              subtitle: '下次同步时对当前订阅源应用',
              value: controller.automationEnabled(FeedAutomation.readability),
              onChanged: () =>
                  controller.toggleAutomation(FeedAutomation.readability),
            ),
          ),
          Obx(
            () => _MobileFeedSettingTile(
              icon: Icons.translate_rounded,
              title: '自动翻译',
              subtitle: '仅对当前订阅源生效',
              value: controller.automationEnabled(FeedAutomation.translation),
              onChanged: () =>
                  controller.toggleAutomation(FeedAutomation.translation),
            ),
          ),
          Obx(() {
            final _ = FeedSilentSettingsService.version.value;
            final group = FeedSilentSettingsService.groupById(
              FeedSilentSettingsService.groupIdFor(
                controller.filterFeedId ?? '',
              ),
            );
            return _MobileFeedActionTile(
              icon: Icons.notifications_off_outlined,
              title: '静默订阅源',
              subtitle: controller.isSilentEnabled.value
                  ? '当前分组：${group?.name ?? '未分组'}'
                  : '从原分类列表中隔离',
              active: controller.isSilentEnabled.value,
              onTap: () => _chooseFeedSilentGroup(context, controller),
            );
          }),
        ],
      ),
    );
  }
}

class _MobileFeedActionTile extends StatelessWidget {
  const _MobileFeedActionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListTile(
      minTileHeight: 60,
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      leading: Icon(icon, color: active ? cs.primary : cs.onSurfaceVariant),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: onTap,
    );
  }
}

class _MobileFeedSettingTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final Future<void> Function() onChanged;

  const _MobileFeedSettingTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final activeColor = cs.primary;
    return ListTile(
      minTileHeight: 60,
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      leading: Icon(icon, color: value ? activeColor : cs.onSurfaceVariant),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle),
      trailing: Switch.adaptive(
        value: value,
        activeTrackColor: activeColor,
        onChanged: (_) => onChanged(),
      ),
      onTap: onChanged,
    );
  }
}

class _MacFeedAvatar extends StatelessWidget {
  final String? imageUrl;
  final ColorScheme colorScheme;

  const _MacFeedAvatar({required this.imageUrl, required this.colorScheme});

  @override
  Widget build(BuildContext context) {
    return ClipOval(
      child: Container(
        width: 38,
        height: 38,
        color: colorScheme.primaryContainer.withValues(alpha: 0.45),
        child: imageUrl == null
            ? Icon(Icons.rss_feed, size: 20, color: colorScheme.primary)
            : CachedNetworkImage(
                imageUrl: imageUrl!,
                fit: BoxFit.cover,
                errorWidget: (_, _, _) =>
                    Icon(Icons.rss_feed, size: 20, color: colorScheme.primary),
              ),
      ),
    );
  }
}

class _MacFeedArticleList extends StatelessWidget {
  final FeedDetailController controller;

  const _MacFeedArticleList({required this.controller});

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final state = controller.loadingState.value;
      return switch (state) {
        Loading() => const _FeedDetailSkeleton(),
        LoadError(:final errMsg) => _ErrorView(
          message: errMsg,
          onRetry: controller.loadData,
        ),
        Success() => Obx(() {
          final list = controller.articles;
          if (list.isEmpty) {
            return _EmptyView(
              onRetry: controller.loadData,
              readFilter: controller.readFilter.value,
            );
          }

          return ListView.builder(
            padding: const EdgeInsets.fromLTRB(0, 8, 0, 18),
            itemCount: list.length,
            itemBuilder: (context, index) {
              final article = list[index];
              return Obx(() {
                return ArticleCard(
                  key: controller.itemKeys.putIfAbsent(
                    article.entryId,
                    () => GlobalKey(),
                  ),
                  article: article,
                  isSelected:
                      controller.selectedArticle.value?.entryId ==
                      article.entryId,
                  onTap: () => controller.handleMacArticleTap(article),
                );
              });
            },
          );
        }),
      };
    });
  }
}

class _FeedDetailSkeleton extends StatelessWidget {
  const _FeedDetailSkeleton();

  @override
  Widget build(BuildContext context) {
    return ShimmerFadeList(
      itemCount: 4,
      itemBuilder: (context, index) => Padding(
        padding: ArticleCardChrome.outerPadding,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: ArticleCardChrome.fillColor(context, selected: false),
            borderRadius: BorderRadius.circular(ArticleCardChrome.radius),
            border: Border.fromBorderSide(
              ArticleCardChrome.borderSide(context, selected: false),
            ),
          ),
          child: Padding(
            padding: ArticleCardChrome.contentPadding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const ArticleSkeletonBlock(width: double.infinity, height: 18),
                const SizedBox(height: 10),
                ArticleSkeletonBlock(
                  width: MediaQuery.sizeOf(context).width * 0.6,
                  height: 18,
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    const ArticleSkeletonBlock(
                      width: 48,
                      height: 20,
                      borderRadius: 10,
                    ),
                    const Spacer(),
                    const ArticleSkeletonBlock(width: 64, height: 14),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  final String? message;
  final VoidCallback? onRetry;

  const _ErrorView({this.message, this.onRetry});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.cloud_off_rounded,
              size: 44,
              color: colorScheme.error.withValues(alpha: 0.72),
            ),
            const SizedBox(height: 16),
            Text(
              '数据加载异常',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: colorScheme.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              message ?? '请检查网络连接后重试',
              style: TextStyle(
                fontSize: 14,
                color: colorScheme.onSurfaceVariant,
                height: 1.5,
              ),
              textAlign: TextAlign.center,
            ),
            if (onRetry != null) ...[
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重新加载'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 12,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _EmptyView extends StatelessWidget {
  final VoidCallback? onRetry;
  final int readFilter;

  const _EmptyView({this.onRetry, required this.readFilter});

  @override
  Widget build(BuildContext context) {
    if (Theme.of(context).platform == TargetPlatform.macOS) {
      final isUnread = readFilter == 0;
      return MacEmptyPlaceholder(
        icon: isUnread ? Icons.done_all_rounded : Icons.inbox_outlined,
      );
    }

    final colorScheme = Theme.of(context).colorScheme;
    final isUnread = readFilter == 0;

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isUnread ? Icons.done_all_rounded : Icons.inbox_outlined,
              size: 44,
              color: colorScheme.onSurfaceVariant.withValues(alpha: 0.58),
            ),
            const SizedBox(height: 16),
            Text(
              isUnread ? '全部读完啦' : '暂无文章',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: colorScheme.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              isUnread ? '该订阅源暂无最新的未读文章\n你可以尝试下拉刷新获取最新内容' : '该分类下暂时没有符合条件的文章',
              style: TextStyle(
                fontSize: 14,
                color: colorScheme.onSurfaceVariant,
                height: 1.6,
              ),
              textAlign: TextAlign.center,
            ),
            if (onRetry != null) ...[
              const SizedBox(height: 20),
              TextButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('刷新'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

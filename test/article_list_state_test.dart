import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import 'package:fourier/common/constants/constants.dart';
import 'package:fourier/common/widgets/mobile_edge_fade.dart';
import 'package:fourier/http/init.dart';
import 'package:fourier/models/article.dart';
import 'package:fourier/models/feed.dart';
import 'package:fourier/pages/article/article_page.dart';
import 'package:fourier/pages/feed_detail/feed_detail_page.dart';
import 'package:fourier/pages/main/main_controller.dart';
import 'package:fourier/pages/main/main_page.dart';
import 'package:fourier/pages/recent_read/recent_read_controller.dart';
import 'package:fourier/pages/recent_read/recent_read_page.dart';
import 'package:fourier/pages/subscriptions/subscriptions_controller.dart';
import 'package:fourier/pages/subscriptions/subscriptions_page.dart';
import 'package:fourier/pages/timeline/timeline_controller.dart';
import 'package:fourier/pages/timeline/timeline_page.dart';
import 'package:fourier/pages/widgets/article_card.dart';
import 'package:fourier/pages/widgets/article_navigation.dart';
import 'package:fourier/services/account_service.dart';
import 'package:fourier/services/article_image_cache_service.dart';
import 'package:fourier/services/article_state_notifier.dart';
import 'package:fourier/services/feed_automation.dart';
import 'package:fourier/services/local_article_db_service.dart';
import 'package:fourier/services/summary_service.dart';
import 'package:fourier/utils/storage.dart';

import 'support/hive_test_helper.dart';

ArticleModel _article(String id, {bool read = false}) => ArticleModel(
  entryId: id,
  feedId: 'feed',
  feedTitle: 'Feed',
  title: 'Article $id',
  url: '',
  isRead: read,
);

void main() {
  final badges = <MethodCall>[];
  setUp(() async {
    await HiveTestHelper.setUp();
    Get.testMode = true;
    badges.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('io.github.xraygit.fourier/badge'),
          (call) async => badges.add(call),
        );
    LocalArticleDbService.invalidateCache();
    ArticleImageCacheService.setEnabledForTesting(false);
    Get.put(AccountService());
  });

  tearDown(() async {
    await Get.deleteAll(force: true);
    Get.reset();
    ArticleImageCacheService.setEnabledForTesting(null);
    await HiveTestHelper.tearDown();
  });

  test('account changes reset even fixed-length batch results', () {
    final timeline = Get.put(TimelineController());
    final item = _article('old');
    LocalArticleDbService.upsertOne(item);
    timeline.allArticles.value = [item];
    timeline.setViewMode(TimelineViewMode.all);
    timeline.setTimelineScope(feedId: item.feedId);
    timeline.setManyReadStatesLocal([item], isRead: true);
    timeline.selectedArticle.value = timeline.articles.single;
    final version = timeline.localSnapshotRevision.value;

    AccountService.instance.accountRevision.value++;

    expect(timeline.allArticles, isEmpty);
    expect(timeline.articles, isEmpty);
    expect(timeline.selectedFeedId.value, isNull);
    expect(timeline.selectedArticle.value, isNull);
    expect(timeline.localSnapshotRevision.value, version + 1);
    expect(timeline.loadingState.value, isA<LoadError>());
  });

  test('single-row refresh respects a local restore-to-unread', () async {
    final timeline = Get.put(TimelineController());
    final item = _article('restored', read: true);
    LocalArticleDbService.upsertOne(item);
    timeline.allArticles.value = [item];
    await GStorage.readStatus.put(item.entryId, false);

    ArticleStateNotifier.tick(item.entryId);

    expect(timeline.allArticles.single.isRead, isFalse);
    expect(timeline.articles.single.entryId, item.entryId);
  });

  test('macOS always reports numeric badges and clears zero', () async {
    await GStorage.setting.put(StorageKeys.badgeStrategy, 'off');
    final timeline = Get.put(TimelineController());
    timeline.allArticles.value = [_article('a'), _article('b')];
    expect(badges.last.method, 'updateBadge');
    expect(badges.last.arguments, {'count': 2});
    timeline.allArticles.value = [];
    expect(badges.last.method, 'removeBadge');
  }, skip: !Platform.isMacOS);

  test(
    'automatic translation and full-text retrieval remain independent',
    () async {
      Get.routing.args = {'feedId': 'feed'};
      final detail = Get.put(FeedDetailController());
      await detail.toggleAutomation(FeedAutomation.translation);
      expect(detail.automationEnabled(FeedAutomation.translation), isTrue);
      expect(detail.automationEnabled(FeedAutomation.readability), isFalse);
      await FeedAutomation.readability.setEnabled('feed', true);
      await detail.toggleAutomation(FeedAutomation.translation);
      expect(detail.automationEnabled(FeedAutomation.translation), isFalse);
      expect(detail.automationEnabled(FeedAutomation.readability), isTrue);
    },
  );

  test('detail can append uncategorized rows to a fixed-length snapshot', () {
    final feed = FeedModel(feedId: 'feed', title: 'Feed');
    expect(feed.copyWith(category: '').displayCategory, feed.displayCategory);
    Get.routing.args = {'category': feed.displayCategory};
    final detail = Get.put(FeedDetailController());
    final read = _article('read', read: true);
    detail.allArticles.value = LocalArticleDbService.mergeReadOverrides([read]);
    detail.loadingState.value = const Success([]);
    detail.setReadFilter(1);
    expect(detail.articles.single, read);
    detail.selectedArticle.value = read;
    detail.setReadFilter(1);
    expect(detail.selectedArticle.value, isNull);
    detail.setReadFilter(0);
    expect(detail.articles, isEmpty);

    final fresh = _article('fresh');
    final other = _article('other').copyWith(subscriptionCategory: 'Other');
    LocalArticleDbService.upsertMany([fresh, other]);
    ArticleStateNotifier.tick(other.entryId);
    ArticleStateNotifier.tick(fresh.entryId);

    expect(detail.allArticles.map((row) => row.entryId), ['read', 'fresh']);
    expect(detail.articles.single.entryId, 'fresh');
    LocalArticleDbService.setReadState('fresh', true);
    ArticleStateNotifier.tick('fresh');
    expect(detail.articles, isEmpty);
    expect(detail.allArticles, hasLength(2));
  });

  test('a stale tap resolves by ID and freezes the current pager order', () {
    final tapped = _article('second');
    final updated = tapped.copyWith(title: 'Updated');
    final source = [_article('first'), updated].obs;
    final args = articleRouteArguments(tapped, source);
    source.removeAt(1);

    expect(args['article'], same(updated));
    expect(args['index'], 1);
    expect(args['sequence'], hasLength(2));
    expect(articleRouteArguments(tapped, source), {'article': tapped});
    expect(articleRouteArguments(tapped, []), {'article': tapped});
  });

  testWidgets('the mobile detail switches from empty unread to all articles', (
    tester,
  ) async {
    Get.routing.args = {'feedId': 'feed'};
    final detail = Get.put(FeedDetailController());
    detail.allArticles.value = [_article('read', read: true)];
    detail.loadingState.value = const Success([]);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: const FeedDetailPage(),
      ),
    );
    expect(find.text('全部读完啦'), findsOneWidget);
    detail.setReadFilter(1);
    await tester.pump();
    expect(find.text('全部读完啦'), findsNothing);
    expect(
      tester.widget<ArticleCard>(find.byType(ArticleCard)).article.entryId,
      'read',
    );
  });

  testWidgets('mobile navigation preserves scroll and input across sections', (
    tester,
  ) async {
    Future<void> navigate(int index) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MobileMainPageStack(
              index: index,
              children: [
                ListView(children: const [SizedBox(height: 2200)]),
                const SizedBox.shrink(),
                const TextField(),
                const SizedBox.shrink(),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final fade = tester.widget<MobileEdgeFadeStack>(
        find.byType(MobileEdgeFadeStack),
      );
      expect(fade.showTop, index < 2);
      expect(fade.showBottom, index < 2);
    }

    ScrollPosition position() => tester
        .state<ScrollableState>(
          find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ),
        )
        .position;
    await navigate(0);
    position().jumpTo(320);
    await navigate(2);
    await tester.enterText(find.byType(TextField), 'article search');
    await navigate(0);
    expect(position().pixels, 320);
    await navigate(2);
    expect(find.text('article search'), findsOneWidget);
  });

  testWidgets('double-tapping timeline before the list is attached is safe', (
    tester,
  ) async {
    final main = Get.put(MainController());
    await tester.pumpWidget(const MaterialApp(home: TimelinePage()));
    expect(Get.find<TimelineController>().loadingState.value, isA<LoadError>());
    main.changeIndex(0);
    main.changeIndex(0);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('search temporarily expands views and matching categories', (
    tester,
  ) async {
    final subscriptions = Get.put(SubscriptionsController());
    final view = SourceViewNode(
      view: 0,
      name: 'Articles',
      categories: [
        for (final name in ['Alpha', 'Beta'])
          SourceCategoryNode(
            name: name,
            feeds: [FeedModel(feedId: name, title: '$name feed')],
          ),
      ],
    );
    subscriptions.viewNodes.value = [view];
    subscriptions.loadingState.value = Success([view]);
    subscriptions.setExpanded('view:Articles', false);
    subscriptions.setExpanded('cat:Articles:Alpha', true);
    subscriptions.setExpanded('cat:Articles:Beta', false);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SubscriptionsPage())),
    );
    await tester.pumpAndSettle();
    expect(find.text('Alpha feed').hitTestable(), findsNothing);
    await tester.enterText(find.byType(TextField), 'beta');
    await tester.pumpAndSettle();
    expect(find.text('Beta feed').hitTestable(), findsOneWidget);
    await tester.tap(find.byIcon(Icons.keyboard_arrow_right_rounded));
    await tester.pumpAndSettle();
    expect(find.text('Beta feed').hitTestable(), findsNothing);
    await tester.enterText(find.byType(TextField), 'alpha');
    await tester.pumpAndSettle();
    expect(find.text('Alpha feed').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('清空'));
    await tester.pumpAndSettle();
    expect(find.text('Alpha feed').hitTestable(), findsNothing);
    await tester.tap(find.byIcon(Icons.chevron_right));
    await tester.pumpAndSettle();
    expect(find.text('Alpha feed').hitTestable(), findsOneWidget);
    expect(find.text('Beta feed').hitTestable(), findsNothing);
  });

  testWidgets('ordinary cards ignore summary-only notifications', (
    tester,
  ) async {
    final item = _article('summary');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ArticleCard(article: item)),
      ),
    );
    final before = tester.widget<Card>(find.byType(Card));
    SummaryService.versionFor(item.entryId).value++;
    await tester.pump();
    expect(tester.widget<Card>(find.byType(Card)), same(before));
  });

  testWidgets(
    'recent reads update on both navigation paths and release the old detail',
    (tester) async {
      await tester.runAsync(HiveTestHelper.useInMemoryReaderStores);
      await tester.binding.setSurfaceSize(const Size(1200, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final main = Get.put(MainController());
      await tester.pumpWidget(const MaterialApp(home: RecentReadPage()));
      final recent = Get.find<RecentReadController>();
      final first = _article('first', read: true);
      final second = _article('second', read: true);
      await tester.runAsync(() async {
        LocalArticleDbService.upsertMany([first, second]);
        await GStorage.readHistory.putAll({'first': 1, 'second': 2});
      });
      expect(recent.articles, isEmpty);
      main.changeIndex(2);
      await tester.pump();
      expect(recent.articles.first.entryId, 'second');
      await tester.runAsync(() => GStorage.readHistory.put('first', 3));
      expect(recent.articles.first.entryId, 'second');
      main.selectIndex(0);
      main.selectIndex(2);
      await tester.pump();
      expect(recent.articles.first.entryId, 'first');

      recent.selectedArticle.value = first;
      await tester.pump();
      expect(find.byType(ArticlePageView), findsOneWidget);
      expect(Get.isRegistered<ArticleController>(tag: 'first'), isTrue);
      main.changeIndex(3);
      await tester.runAsync(() async {
        await GStorage.articleDb.clear();
        LocalArticleDbService.invalidateCache();
      });
      AccountService.instance.accountRevision.value++;
      await tester.pump();
      expect(recent.articles, isEmpty);
      expect(recent.selectedArticle.value, isNull);
      expect(find.byType(ArticlePageView), findsNothing);
      expect(Get.isRegistered<ArticleController>(tag: 'first'), isFalse);
    },
    skip: !Platform.isMacOS,
  );
}

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:fourier/common/constants/constants.dart';
import 'package:fourier/http/feed_http.dart';
import 'package:fourier/http/init.dart';
import 'package:fourier/models/article.dart';
import 'package:fourier/models/feed.dart';
import 'package:fourier/pages/feed_detail/feed_detail_page.dart';
import 'package:fourier/pages/timeline/article_snapshots.dart';
import 'package:fourier/pages/timeline/timeline_controller.dart';
import 'package:fourier/pages/subscriptions/subscriptions_controller.dart';
import 'package:fourier/services/feed_silent_settings_service.dart';
import 'package:fourier/services/account_service.dart';
import 'package:fourier/services/account_session_guard.dart';
import 'package:fourier/services/article_image_cache_service.dart';
import 'package:fourier/services/auto_readability_worker.dart';
import 'package:fourier/services/content_cache_service.dart';
import 'package:fourier/services/entry_snapshot_collector.dart';
import 'package:fourier/services/folo_request_metadata.dart';
import 'package:fourier/services/local_article_db_service.dart';
import 'package:fourier/services/subscription_catalog_service.dart';
import 'package:fourier/services/subscription_management_service.dart';
import 'package:fourier/services/undo_service.dart';
import 'package:fourier/utils/storage.dart';

import 'support/feedback_test_helper.dart';
import 'support/hive_test_helper.dart';

class _CountSubscriptions extends SubscriptionsController {
  @override
  // ignore: must_call_super
  void onInit() {} // Test drives local refresh; no subscription API startup.
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handle);
  final FutureOr<ResponseBody> Function(RequestOptions) handle;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => handle(options);
  @override
  void close({bool force = false}) {}
}

ResponseBody _reply(Object? data, {int status = 200}) =>
    ResponseBody.fromString(
      jsonEncode({'code': 0, 'data': data}),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
ArticleModel _article(String id, {String date = '2026-10-01T00:00:00Z'}) =>
    ArticleModel(
      entryId: id,
      feedId: 'feed',
      feedTitle: 'Test',
      title: 'Article $id',
      url: '',
      publishedAt: date,
    );
Map<String, Object?> _row(
  String id, {
  String date = '2026-10-01T00:00:00Z',
}) => {
  'entries': {'id': id, 'title': 'Article $id', 'url': '', 'publishedAt': date},
  'feeds': {'id': 'feed'},
};

Future<void> _pumpFeedback(WidgetTester tester) => tester.pumpWidget(
  MaterialApp(
    builder: FlutterSmartDialog.init(),
    navigatorObservers: [FlutterSmartDialog.observer],
    home: const Scaffold(),
  ),
);

void main() {
  var initialized = false;
  setUp(() async {
    await HiveTestHelper.setUp();
    LocalArticleDbService.invalidateCache();
    ArticleImageCacheService.setEnabledForTesting(false);
    if (!initialized) {
      await FoloRequestMetadata.init();
      initialized = true;
    }
    Request.dio.interceptors.clear();
    // Any unexpected endpoint fails locally; there is no live HTTP adapter.
    Request.dio.httpClientAdapter = _Adapter((_) => _reply([], status: 503));
  });
  tearDown(() async {
    AutoReadabilityWorker.cancelProcessing();
    await Get.delete<AccountService>(force: true);
    ArticleImageCacheService.setEnabledForTesting(null);
    await HiveTestHelper.tearDown();
  });
  Future<LoadingState<List<ArticleModel>>> collect(
    List<LoadingState<List<ArticleModel>>> pages, {
    int? maxPages,
  }) {
    var index = 0;
    return EntrySnapshotCollector.collect(
      source: 'feeds',
      read: false,
      limit: 2,
      maxPages: maxPages,
      loadPage: (_) async => pages[index++],
    );
  }

  Map audit(LoadingState<List<ArticleModel>> result) =>
      GStorage.analysisEvents.get(
        EntrySnapshotCollector.sequenceOf(result)!.toString().padLeft(12, '0'),
      ) as Map;
  test('an account change during catalog refresh cannot register an old unsubscribe undo', () async {
    UndoService.clear();
    SubscriptionCatalogService.reset();
    addTearDown(UndoService.clear);
    addTearDown(SubscriptionCatalogService.reset);
    var deleted = false;
    var switched = false;
    Request.dio.httpClientAdapter = _Adapter((options) {
      if (options.method == 'DELETE') {
        deleted = true;
      } else if (deleted && !switched) {
        AccountSessionGuard.invalidate();
        switched = true;
      }
      return _reply([]);
    });
    final result = await SubscriptionManagementService.unsubscribe(
      FeedModel(feedId: 'old', title: 'Old'),
    );
    expect(switched, isTrue);
    expect(result, isA<LoadError<void>>());
    expect(UndoService.canUndo, isFalse);
  });

  test('refresh retains the original review time after manual keep', () {
    final article = _article('kept');
    LocalArticleDbService.upsertOne(
      article.copyWith(
        isRejectedByAi: true,
        filteredAt: 42,
        filterReason: 'reason',
      ),
    );
    LocalArticleDbService.clearFilterState(
      article.entryId,
      userAction: ArticleModel.userActionKeep,
    );
    LocalArticleDbService.upsertOne(article);
    final kept = LocalArticleDbService.readArticle(article.entryId)!;
    expect(kept.filteredAt, 42);
    expect(kept.isRejectedByAi, isFalse);
    expect(kept.filterReason, 'reason');
  });

  test('invalid subscription data is distinct from an empty catalog', () async {
    for (final malformed in [null, <String, dynamic>{}]) {
      Request.dio.httpClientAdapter = _Adapter((_) => _reply(malformed));
      expect(await FeedHttp.getSubscriptions(), isA<LoadError>());
    }
    Request.dio.httpClientAdapter = _Adapter((_) => _reply([]));
    expect(await FeedHttp.getSubscriptions(), isA<Success>());
  });

  test(
    'the timeline distinguishes all failures from an empty snapshot',
    () async {
      Get.put(AccountService());
      final timeline = TimelineController();
      expect(await timeline.loadData(), isFalse);
      expect(timeline.loadingState.value, isA<LoadError>());

      Request.dio.httpClientAdapter = _Adapter((_) => _reply([]));
      expect(await timeline.loadData(), isTrue);
      expect(timeline.loadingState.value, isA<Success>());
      expect(timeline.articles, isEmpty);
    },
  );

  test(
    'detail reconciliation requires both scope and source completeness',
    () async {
      LocalArticleDbService.upsertMany([
        _article('missing'),
        _article('other').copyWith(feedId: 'other'),
        _article('social').copyWith(category: 'social'),
        _article('restored').copyWith(isRead: true),
      ]);
      await GStorage.readStatus.put('restored', false);
      Request.dio.httpClientAdapter = _Adapter((options) {
        if (options.path == ApiConstants.inboxesList) return _reply([]);
        if ((options.data as Map)['view'] == 1) {
          return _reply(null, status: 503);
        }
        return _reply([_row('new')]);
      });
      final snapshot = await UnreadSnapshot.fetch({});
      expect(snapshot.complete, isFalse);
      expect(snapshot.failed, isFalse);
      snapshot.apply(matchesScope: (article) => article.feedId == 'feed');
      expect(LocalArticleDbService.readArticle('missing')!.isRead, isTrue);
      for (final id in ['other', 'social', 'restored', 'new']) {
        expect(
          LocalArticleDbService.readArticle(id)!.isRead,
          isFalse,
          reason: id,
        );
      }
    },
  );

  void testDetail(
    String name,
    Map<String, dynamic> args,
    Future<void> Function(FeedDetailController detail) exercise,
  ) {
    testWidgets(name, (tester) async {
      await _pumpFeedback(tester);
      await tester.runAsync(() async {
        final account = Get.put(AccountService());
        Get.routing.args = args;
        // Keep onInit offline until the test has installed its adapter.
        final detail = Get.put(FeedDetailController());
        account.isLoggedIn.value = true;
        try {
          await exercise(detail);
        } finally {
          await Get.delete<FeedDetailController>(force: true);
        }
      });
      await dismissFeedback(tester);
    });
  }

  for (final cached in [false, true]) {
    testDetail(
      'a failed RSS refresh preserves detail state (cache=$cached)',
      {'feedId': 'feed'},
      (detail) async {
        if (cached) {
          ContentCacheService.saveFeedDetailArticles('feed', [
            _article('saved'),
          ]);
        }
        var readRequests = 0;
        Request.dio.httpClientAdapter = _Adapter((options) {
          final data = options.data;
          if (data is Map) {
            if (data['read'] == true) readRequests++;
            if (data['view'] == 0) return _reply([], status: 503);
          }
          return _reply([]);
        });
        await detail.loadData();
        expect(readRequests, 0);
        if (cached) {
          expect(detail.loadingState.value, isA<Success>());
          expect(detail.articles.single.entryId, 'saved');
          expect(
            ContentCacheService.readFeedDetailArticles('feed').single.entryId,
            'saved',
          );
        } else {
          expect(detail.loadingState.value, isA<LoadError>());
        }
      },
    );
  }

  testDetail(
    'an unknown catalog view cannot turn a failed feed into an empty one',
    {'feedId': 'feed'},
    (detail) async {
      ContentCacheService.saveSubscriptions([
        FeedModel(feedId: 'feed', title: 'Test', view: 99),
      ]);
      Request.dio.httpClientAdapter = _Adapter((options) {
        final data = options.data;
        if (data is Map && data['view'] == 0) return _reply([], status: 503);
        return _reply([]);
      });
      await detail.loadData();
      expect(detail.loadingState.value, isA<LoadError>());
    },
  );

  testDetail(
    'a social detail distinguishes its own empty page from a failed one',
    {'feedId': 'feed'},
    (detail) async {
      ContentCacheService.saveSubscriptions([
        FeedModel(feedId: 'feed', title: 'Test', view: 1),
      ]);
      var failedView = 1;
      Request.dio.httpClientAdapter = _Adapter((options) {
        final data = options.data;
        if (data is Map && data['view'] == failedView && data['read'] != true) {
          return _reply([], status: 503);
        }
        return _reply([]);
      });
      await detail.loadData();
      expect(detail.loadingState.value, isA<LoadError>());
      failedView = 0;
      await detail.loadData();
      expect(detail.loadingState.value, isA<Success>());
      expect(detail.articles, isEmpty);
    },
  );

  testDetail(
    'an incomplete inbox snapshot cannot certify an empty inbox',
    {'view': 2},
    (detail) async {
      Request.dio.httpClientAdapter = _Adapter((options) {
        if (options.path == ApiConstants.inboxesList) {
          return _reply([
            {'id': 'inbox'},
          ]);
        }
        if (options.path == ApiConstants.entriesInbox) {
          return _reply([], status: 503);
        }
        return _reply([]);
      });
      await detail.loadData();
      expect(detail.loadingState.value, isA<LoadError>());
    },
  );

  testDetail(
    'a failed second page keeps cache-only rows alongside the first page',
    {'feedId': 'feed'},
    (detail) async {
      ContentCacheService.saveFeedDetailArticles('feed', [_article('saved')]);
      Request.dio.httpClientAdapter = _Adapter((options) {
        final data = options.data;
        if (data is! Map || data['view'] != 0 || data['read'] == true) {
          return _reply([]);
        }
        if (data['publishedAfter'] != null) return _reply([], status: 503);
        return _reply(
          List.generate(AppConstants.defaultPageSize, (i) => _row('new-$i')),
        );
      });
      await detail.loadData();
      expect(detail.articles.length, AppConstants.defaultPageSize + 1);
      expect(detail.articles.map((row) => row.entryId), contains('saved'));
    },
  );

  testDetail(
    'a mixed category keeps cache-only rows through a partial refresh and read backfill',
    {'category': 'mixed'},
    (detail) async {
      ContentCacheService.saveSubscriptions([
        FeedModel(feedId: 'feed', title: 'Test', view: 1, category: 'mixed'),
        FeedModel(feedId: 'rss', title: 'RSS', view: 0, category: 'mixed'),
      ]);
      ContentCacheService.saveFeedDetailArticles('category:mixed', [
        _article('saved')
            .copyWith(feedId: 'rss', subscriptionCategory: 'mixed'),
      ]);
      Request.dio.httpClientAdapter = _Adapter((options) {
        final data = options.data;
        if (data is! Map) return _reply([]);
        if (data['view'] == 0) return _reply([], status: 503);
        if (data['read'] != true) return _reply([_row('new')]);
        return _reply([
          _row('read', date: DateTime.now().toUtc().toIso8601String()),
        ]);
      });
      final ready = Completer<void>();
      final worker = ever(detail.allArticles, (rows) {
        if (!ready.isCompleted && rows.any((row) => row.entryId == 'read')) {
          ready.complete();
        }
      });
      try {
        await detail.loadData();
        await ready.future.timeout(const Duration(seconds: 3));
        expect(
          detail.articles.map((row) => row.entryId),
          unorderedEquals(['new', 'saved']),
        );
        expect(
          ContentCacheService.readFeedDetailArticles('category:mixed')
              .map((row) => row.entryId),
          unorderedEquals(['new', 'saved']),
        );
      } finally {
        worker.dispose();
      }
    },
  );

  testWidgets('rapid detail refreshes only commit the last read window', (
    tester,
  ) async {
    await _pumpFeedback(tester);
    await tester.runAsync(() async {
      final account = Get.put(AccountService());
      Get.routing.args = {'feedId': 'feed'};
      final detail = Get.put(FeedDetailController());
      account.isLoggedIn.value = true;
      final started = Completer<void>();
      final release = Completer<void>();
      final committed = Completer<void>();
      var requests = 0;
      Request.dio.httpClientAdapter = _Adapter((options) async {
        final data = options.data;
        if (data is! Map || data['read'] != true) return _reply([]);
        final first = ++requests <= 2;
        if (requests == 2) started.complete();
        if (first) await release.future;
        if (data['view'] == 1) return _reply([]);
        return _reply([
          _row(
            first ? 'old' : 'latest',
            date: DateTime.now().toUtc().toIso8601String(),
          ),
        ]);
      });
      final worker = ever(detail.allArticles, (rows) {
        if (rows.any((row) => row.entryId == 'latest') &&
            !committed.isCompleted) {
          committed.complete();
        }
      });
      try {
        await detail.loadData();
        await started.future.timeout(const Duration(seconds: 3));
        await detail.loadData();
        await detail.loadData();
        expect(requests, 2);
        release.complete();
        await committed.future.timeout(const Duration(seconds: 3));
        expect(requests, 4);
        expect(detail.allArticles.single.entryId, 'latest');
        expect(LocalArticleDbService.readArticle('old'), isNull);
      } finally {
        if (!release.isCompleted) release.complete();
        worker.dispose();
        await Get.delete<FeedDetailController>(force: true);
      }
    });
    await dismissFeedback(tester);
  });

  testWidgets('failed read windows report failure and retain partial results', (
    tester,
  ) async {
    await _pumpFeedback(tester);
    await tester.runAsync(() async {
      await GStorage.setting.put(StorageKeys.readSyncWindowDays, '4');
      final failed = await RecentReadWindow.fetch({});
      expect(failed.days, 4);
      expect(failed.successfulViews, 0);
      failed.showFeedback();
    });
    await tester.pumpAndSettle();
    expect(find.text('已读同步未完成'), findsOneWidget);
    expect(find.text('已同步已读'), findsNothing);
    await dismissFeedback(tester);

    await tester.runAsync(() async {
      final now = DateTime.now().toUtc();
      Request.dio.httpClientAdapter = _Adapter((options) {
        if ((options.data as Map)['view'] == 0) {
          return _reply(null, status: 503);
        }
        return _reply([
          _row('recent', date: now.toIso8601String()),
          _row(
            'old',
            date: now.subtract(const Duration(days: 5)).toIso8601String(),
          ),
          _row('invalid', date: 'invalid'),
        ]);
      });
      final partial = await RecentReadWindow.fetch({});
      expect(partial.successfulViews, 1);
      expect(partial.articles.single.entryId, 'recent');
      partial.showFeedback();
    });
    await tester.pumpAndSettle();
    expect(find.text('部分已读文章拉取失败，请稍后重试'), findsOneWidget);
    await dismissFeedback(tester);
  });

  test(
    'a change of account between read responses discards both results',
    () async {
      Get.put(AccountService()).isLoggedIn.value = true;
      final bothReturned = Completer<void>();
      var readResponses = 0;
      Request.dio.interceptors.add(
        InterceptorsWrapper(
          onResponse: (response, handler) {
            final data = response.requestOptions.data;
            if (data is Map && data['read'] == true && ++readResponses == 2) {
              AccountSessionGuard.invalidate();
              bothReturned.complete();
            }
            handler.next(response);
          },
        ),
      );
      Request.dio.httpClientAdapter = _Adapter((options) {
        if (options.path == ApiConstants.inboxesList) return _reply([]);
        final data = options.data as Map;
        if (data['read'] != true) return _reply([]);
        return _reply([
          _row(
            'old-${data['view']}',
            date: DateTime.now().toUtc().toIso8601String(),
          ),
        ]);
      });
      final timeline = TimelineController();
      await timeline.loadData();
      await bothReturned.future.timeout(const Duration(seconds: 3));
      // The background window commits synchronously once both requests resolve.
      await Future<void>.delayed(Duration.zero);
      expect(LocalArticleDbService.readAllArticles(), isEmpty);
      expect(timeline.allArticles, isEmpty);
    },
  );

  test(
    'a successful catalog sync is applied once with or without a worker',
    () async {
      final account = Get.put(AccountService());
      var feedId = 'feed';
      Request.dio.httpClientAdapter = _Adapter((options) {
        if (options.path == ApiConstants.inboxesList) return _reply([]);
        return _reply([
          {
            'feedId': feedId,
            'feeds': {'title': 'Feed'},
          },
        ]);
      });
      final controller = Get.put(SubscriptionsController());
      var updates = 0;
      final worker = ever(controller.viewNodes, (_) => updates++);
      try {
        account.isLoggedIn.value = true;
        await controller.loadData();
        expect(updates, 1);
        expect(controller.allFeeds.single.feedId, 'feed');
        await Get.delete<SubscriptionsController>(force: true);
        feedId = 'new';
        final detached = SubscriptionsController();
        await detached.loadData();
        expect(detached.allFeeds.single.feedId, 'new');
      } finally {
        worker.dispose();
        await Get.delete<SubscriptionsController>(force: true);
        SubscriptionCatalogService.reset();
      }
    },
  );

  test('normal exhaustion is complete and records page boundaries', () async {
    final result = await collect([
      Success([_article('1'), _article('2')]),
      const Success([]),
    ]);
    expect(EntrySnapshotCollector.isComplete(result), isTrue);
    final data = audit(result)['data'] as Map;
    expect(data['stopReason'], 'empty_page');
    expect((data['pages'] as List).length, 2);
    expect((data['pages'] as List).first['lastId'], '2');
    expect(data['count'], 2);
  });
  test('a short final page is complete', () async {
    final result = await collect([
      Success([_article('1')]),
    ]);
    expect(EntrySnapshotCollector.isComplete(result), isTrue);
  });
  test(
    'partial request failure preserves results but forbids inference',
    () async {
      final result = await collect([
        Success([_article('1'), _article('2')]),
        const LoadError('failed'),
      ]);
      expect((result as Success<List<ArticleModel>>).response.length, 2);
      expect(EntrySnapshotCollector.isComplete(result), isFalse);
      expect((audit(result)['data'] as Map)['stopReason'], 'request_failed');
    },
  );
  test('a repeated page is incomplete', () async {
    final page = Success([_article('1'), _article('2')]);
    final result = await collect([page, page]);
    expect(EntrySnapshotCollector.isComplete(result), isFalse);
    expect((audit(result)['data'] as Map)['stopReason'], 'no_progress');
  });
  test('a repeated cursor with new IDs is incomplete', () async {
    final result = await collect([
      Success([_article('1'), _article('2')]),
      Success([_article('3'), _article('4')]),
    ]);
    expect(EntrySnapshotCollector.isComplete(result), isFalse);
    expect((audit(result)['data'] as Map)['stopReason'], 'repeated_cursor');
  });
  test('missing cursor and explicit page cap are incomplete', () async {
    final missing = await collect([
      Success([_article('1'), _article('2', date: '')]),
    ]);
    expect(EntrySnapshotCollector.isComplete(missing), isFalse);
    final limited = await collect([
      Success([_article('1'), _article('2')]),
    ], maxPages: 1);
    expect(EntrySnapshotCollector.isComplete(limited), isFalse);
    expect((audit(limited)['data'] as Map)['stopReason'], 'page_limit');
  });
  test('parsing failure is audited without exception content', () async {
    final result = await EntrySnapshotCollector.collect(
      source: 'feeds',
      read: false,
      limit: 2,
      loadPage: (_) async => throw StateError('private-body-marker'),
    );
    expect(result, isA<LoadError<List<ArticleModel>>>());
    final events = GStorage.analysisEvents.values.whereType<Map>();
    expect(events.last['data']['stopReason'], 'parse_exception');
    expect(events.toString(), isNot(contains('private-body-marker')));
  });
  test(
    'malformed successful HTTP body is not treated as an empty snapshot',
    () async {
      Request.dio.httpClientAdapter = _Adapter((_) => _reply(null));
      expect(await FeedHttp.getEntries(), isA<LoadError<List<ArticleModel>>>());
      expect(
        await FeedHttp.getInboxEntries(inboxId: 'inbox'),
        isA<LoadError<List<ArticleModel>>>(),
      );
      expect(
        await FeedHttp.getInboxes(),
        isA<LoadError<List<Map<String, dynamic>>>>(),
      );
    },
  );
  test('one failed inbox prevents completeness of the aggregate', () async {
    Request.dio.httpClientAdapter = _Adapter((options) {
      if (options.path == ApiConstants.inboxesList) {
        return _reply([
          {'id': 'good'},
          {'id': 'bad'},
        ]);
      }
      final inbox = (options.data as Map)['inboxId'];
      return inbox == 'good' ? _reply([_row('1')]) : _reply(null, status: 503);
    });
    final result = await FeedHttp.collectAllInboxEntries();
    expect((result as Success<List<ArticleModel>>).response.length, 1);
    expect(EntrySnapshotCollector.isComplete(result), isFalse);
    expect((audit(result)['data'] as Map)['stopReason'], 'partial_inboxes');
  });
  testWidgets(
    'timeline keeps missing local articles unread for incomplete pages',
    (tester) async {
      await _pumpFeedback(tester);
      await tester.runAsync(() async {
        Get.put(AccountService());
        LocalArticleDbService.upsertOne(_article('missing'));
        var feedsCalls = 0;
        Request.dio.httpClientAdapter = _Adapter((options) {
          if (options.path == ApiConstants.inboxesList) return _reply([]);
          if ((options.data as Map)['view'] == 1) return _reply([]);
          feedsCalls++;
          // A full page followed by a transport failure is a partial snapshot.
          return feedsCalls == 1
              ? _reply(
                  List.generate(
                    AppConstants.defaultPageSize,
                    (i) => _row('returned-$i'),
                  ),
                )
              : _reply(null, status: 503);
        });
        final controller = TimelineController();
        await controller.loadData();
        expect(LocalArticleDbService.readArticle('missing')?.isRead, isFalse);
        expect(LocalArticleDbService.readArticle('returned-0'), isNotNull);
        expect(
          GStorage.analysisEvents.values.whereType<Map>().where(
            (event) =>
                event['type'] == 'mark_read' && event['articleId'] == 'missing',
          ),
          isEmpty,
        );
      });
      await dismissFeedback(tester);
    },
  );
  test(
    'account change stops old collection without writing into the new ledger',
    () async {
      final before = GStorage.analysisEvents.length;
      final result = await EntrySnapshotCollector.collect(
        source: 'feeds',
        read: false,
        limit: 2,
        loadPage: (_) async {
          AccountSessionGuard.invalidate();
          return Success([_article('old')]);
        },
      );
      expect(result, isA<LoadError<List<ArticleModel>>>());
      expect(GStorage.analysisEvents.length, before);
    },
  );
  testWidgets(
    'recent-read backfill refreshes silent badge with the unread list',
    (tester) async {
      await _pumpFeedback(tester);
      await tester.runAsync(() async {
        final account = Get.put(AccountService());
        account.isLoggedIn.value = true;
        final group = await FeedSilentSettingsService.createGroup('Daily');
        await FeedSilentSettingsService.setSilent(
          'feed',
          true,
          groupId: group.id,
        );
        final now = DateTime.now().toUtc().toIso8601String();
        LocalArticleDbService.upsertOne(_article('backfill', date: now));
        final subs = Get.put<SubscriptionsController>(_CountSubscriptions());
        subs.refreshUnreadCounts();
        expect(subs.unreadForSilentGroup(group.id), 1);
        Request.dio.httpClientAdapter = _Adapter((options) {
          if (options.path == ApiConstants.inboxesList) return _reply([]);
          final body = options.data as Map;
          if (body['view'] == 1) return _reply([]);
          // The later read-window response observes an article read after the
          // unread snapshot. No single-article notification follows that backfill.
          return _reply([
            {
              'entries': {
                'id': 'backfill',
                'title': 'Synthetic',
                'url': '',
                'publishedAt': now,
              },
              'feeds': {'id': 'feed'},
            },
          ]);
        });
        final timeline = TimelineController();
        timeline.setTimelineScope(silent: true, silentGroupId: group.id);
        final backfilled = Completer<void>();
        final worker = ever(timeline.articles, (_) {
          if (LocalArticleDbService.readArticle('backfill')?.isRead == true &&
              !backfilled.isCompleted) {
            backfilled.complete();
          }
        });
        try {
          await timeline.loadData();
          await backfilled.future.timeout(const Duration(seconds: 3));
          expect(timeline.articles, isEmpty);
          expect(subs.unreadForSilentGroup(group.id), 0);
        } finally {
          worker.dispose();
          await Get.delete<SubscriptionsController>(force: true);
        }
      });
      await dismissFeedback(tester);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    },
  );
}

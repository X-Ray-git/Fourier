import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/models/article.dart';
import 'package:fourier/pages/settings/task_center_page.dart';
import 'package:fourier/pages/timeline/widgets/filter_review_pipeline_status.dart';
import 'package:fourier/services/article_relation_service.dart';
import 'package:fourier/services/article_relation_worker.dart';
import 'package:fourier/services/summary_service.dart';
import 'package:fourier/utils/storage.dart';
import 'package:hive/hive.dart';

import 'support/hive_test_helper.dart';

void main() {
  setUp(() async {
    await HiveTestHelper.setUp();
    // Keep worker writes on the widget test's clock, including the retry delays.
    await GStorage.articleRelations.close();
    await GStorage.relationBatches.close();
    GStorage.articleRelations = await Hive.openBox(
      'articleRelations',
      bytes: Uint8List(0),
    );
    GStorage.relationBatches = await Hive.openBox(
      'relationBatches',
      bytes: Uint8List(0),
    );
    ArticleRelationWorker.resetForTest();
    await ArticleRelationService.resetForTest(activatedAt: 1);
    for (final id in ['a', 'b']) {
      await ArticleRelationService.onSummaryCompleted(
        ArticleModel(
          entryId: id,
          feedId: 'test',
          feedTitle: '测试',
          title: id,
          url: 'https://example.com/$id',
        ),
        const SummaryRecord(
          status: SummaryStatus.done,
          summaryText: '摘要',
          updatedAt: 1000,
        ),
      );
    }
  });

  tearDown(() async {
    ArticleRelationWorker.resetForTest();
    ArticleRelationService.resetForAccountChange();
    await HiveTestHelper.tearDown();
  });

  void expectMetric(String label, int value) {
    final metric = find
        .ancestor(of: find.text(label).last, matching: find.byType(Column))
        .first;
    expect(
      find.descendant(of: metric, matching: find.text('$value')),
      findsOneWidget,
    );
  }

  for (final restart in [false, true]) {
    testWidgets('关系建立失败与重试只显示当前阻塞的批次，重启=$restart', (tester) async {
      ArticleRelationService.resetForAccountChange();
      await ArticleRelationWorker.initialize();
      tester.view.physicalSize = const Size(350, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const screen = MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              FilterReviewPipelineStatus(),
              Expanded(child: TaskCenterPage(embedded: true)),
            ],
          ),
        ),
      );
      await tester.pumpWidget(screen);
      expect(find.text('关系建立排队中'), findsOneWidget);
      expect(find.text('关系建立 2/128'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
      var attempts = 0;
      ArticleRelationWorker.debugRequestOverride = (_) async {
        attempts++;
        throw StateError('测试网络错误');
      };
      ArticleRelationService.notifySummaryQueueIdle();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(attempts, 3);
      if (restart) {
        await tester.pumpWidget(const SizedBox());
        ArticleRelationWorker.resetForTest();
        ArticleRelationService.resetForAccountChange();
        await ArticleRelationWorker.initialize();
        await tester.pumpWidget(screen);
      }
      expect(ArticleRelationWorker.failedThisSession.value, restart ? 0 : 1);
      expectMetric('失败', 1);
      expectMetric('排队', 2);
      expectMetric('处理中', 0);
      expect(find.text('关系建立待重试'), findsOneWidget);
      expect(find.text('关系建立 待重试'), findsOneWidget);
      expect(find.textContaining('测试网络错误'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      final result = Completer<ArticleRelationApiResult>();
      ArticleRelationWorker.debugRequestOverride = (_) => result.future;
      await tester.tap(find.text('重试'));
      await tester.pump();
      await tester.pump();
      expectMetric('失败', 0);
      expectMetric('处理中', 1);
      expect(find.text('后台处理中'), findsOneWidget);
      expect(find.text('关系建立 处理中'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
      expect(find.textContaining('测试网络错误'), findsNothing);
      result.complete(const ArticleRelationApiResult(groups: []));
      await tester.pumpAndSettle();
      expectMetric('排队', 0);
      expectMetric('失败', 0);
      expect(find.text('后台空闲'), findsOneWidget);
      expect(find.text('关系建立 完成'), findsOneWidget);
      expect(ArticleRelationService.historyCount, 2);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }
}

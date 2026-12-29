import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/common/widgets/app_glass.dart';
import 'package:fourier/models/article.dart';
import 'package:fourier/pages/article/article_page.dart';
import 'package:fourier/pages/article/widgets/settled_article_pager.dart';
import 'package:fourier/services/account_session_guard.dart';
import 'package:fourier/services/article_image_cache_service.dart';
import 'package:fourier/services/macos_app_menu_service.dart';
import 'package:fourier/services/summary_service.dart';
import 'package:fourier/services/translation_service.dart';
import 'package:fourier/utils/storage.dart';
import 'package:get/get.dart';

import 'support/hive_test_helper.dart';

class _Reader extends ArticleController {
  _Reader(super.article);

  @override
  Future<void> markAsRead({bool showSuccess = true}) async {
    isRead.value = true;
  }
}

void main() {
  final article = ArticleModel(
    entryId: 'empty-reader',
    feedId: 'feed',
    feedTitle: 'Test feed',
    title: 'Empty article',
    url: '',
    content: '',
  );
  late _Reader reader;
  setUp(() async {
    await HiveTestHelper.setUp();
    await HiveTestHelper.useInMemoryReaderStores();
    AccountSessionGuard.finishAccountChange();
    ArticleImageCacheService.setEnabledForTesting(false);
    SummaryService.resetForAccountChange();
    TranslationService.resetForAccountChange();
    reader = _Reader(article);
    Get.put<ArticleController>(reader, tag: article.entryId, permanent: true);
    for (var i = 0; i < 100 && reader.isParsingContent.value; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(reader.isParsingContent.value, isFalse);
  });

  tearDown(() async {
    Get.reset();
    ArticleImageCacheService.setEnabledForTesting(null);
    await HiveTestHelper.tearDown();
  });

  testWidgets(
    'an empty sequence opens the requested article and shows its empty state',
    (tester) async {
      await tester.pumpWidget(const GetMaterialApp(home: SizedBox()));
      Get.to<void>(
        () => const ArticlePage(),
        arguments: {
          'article': article,
          'sequence': <ArticleModel>[],
          'index': 0,
        },
      );
      await tester.pumpAndSettle();
      expect(find.byType(SettledArticlePager), findsNothing);
      expect(
        tester.widget<ArticlePageView>(find.byType(ArticlePageView)).article,
        same(article),
      );
      expect(find.text('暂无正文内容'), findsOneWidget);
      expect(find.text('正在加载正文…'), findsNothing);
    },
  );

  testWidgets(
    'marking a related article read in the toolbar returns to the preceding route',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MacArticleDetailStack(
            rootBuilder: (_, open) => TextButton(
              onPressed: () => open(article),
              child: const Text('Open related'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open related'));
      await tester.pumpAndSettle();
      final mark = find.byWidgetPredicate(
        (widget) =>
            widget is AppGlassIconButton && widget.tooltip == '标为已读 (M)',
      );
      await tester.tap(mark);
      await tester.pumpAndSettle();
      expect(reader.isRead.value, isTrue);
      expect(find.byType(ArticlePageView), findsNothing);
      expect(find.text('Open related'), findsOneWidget);
    },
    skip: !Platform.isMacOS,
  );

  testWidgets('macOS menu follows the active summary and toggles the card', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: ArticlePageView(article: article)),
    );
    final target = MacOSAppMenuService.instance.activeArticleTarget!;
    expect(target.summaryLabel(), '摘要');
    final pointer = await tester.startGesture(
      tester.getCenter(find.text('摘要')),
    );
    await tester.pump(const Duration(milliseconds: 120));
    reader.isSummarizing.value = true;
    await tester.pump();
    expect(target.summaryLabel(), '摘要中…');
    expect(target.performSummaryAction(), isNull);
    await pointer.up();
    reader.isSummarizing.value = false;
    await GStorage.summaries.put(article.entryId, 'Background result');
    SummaryService.resetForAccountChange();
    await tester.pump();
    expect(target.summaryLabel(), '隐藏摘要');
    expect(find.text('文章摘要'), findsOneWidget);
    target.performSummaryAction()!();
    await tester.pump();
    expect(find.text('文章摘要'), findsNothing);
    expect(target.summaryLabel(), '显示摘要');
    SummaryService.deleteSummary(article.entryId);
    await tester.pump();
    expect(target.summaryLabel(), '摘要');
  }, skip: !Platform.isMacOS);
}

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/models/article.dart';
import 'package:fourier/services/auto_summary_worker.dart';
import 'package:fourier/services/llm_config.dart';
import 'package:fourier/services/llm_operation.dart';
import 'package:fourier/services/llm_failure_policy.dart';
import 'package:fourier/services/llm_usage_ledger.dart';
import 'package:fourier/services/summary_service.dart';
import 'package:fourier/services/article_visual_context_service.dart';
import 'package:fourier/utils/article_content_utils.dart';
import 'package:fourier/utils/storage.dart';

import 'support/hive_test_helper.dart';
import 'support/llm_response.dart';
import 'support/visual_image_test_helper.dart';

ArticleModel _imageArticle() => ArticleModel(
  entryId: 'summary-image-entry',
  feedId: 'feed-1',
  feedTitle: '测试源',
  title: '图片文章',
  url: 'https://example.com/article',
  content: '<p>请看图片</p><img src="https://example.com/evidence.png">',
  publishedAt: '2026-08-01T00:00:00Z',
);

DioException _requestFailure() => DioException(
  requestOptions: RequestOptions(path: '/chat/completions'),
  type: DioExceptionType.connectionError,
  message: 'vision unavailable',
);

void main() {
  setUp(() async {
    await HiveTestHelper.setUp();
    await VisualImageTestHelper.setUp();
    await GStorage.setting.put('deepseek_api_key', 'test-key');
    await GStorage.setting.put('auto_retry_max_count', 0);
    SummaryService.resetForAccountChange();
  });

  tearDown(() async {
    SummaryService.debugPostOverride = null;
    SummaryService.resetForAccountChange();
    ArticleContentUtils.clearCache();
    await HiveTestHelper.tearDown();
    await VisualImageTestHelper.tearDown();
  });

  test('六张大内嵌图片不占用摘要文字，保留图注和原文缓存', () async {
    final image =
        '<img alt="海报" title="图片标题" '
        'src="data:image/jpeg;base64,${'abcd' * 350344}">';
    final article = _imageArticle().copyWith(
      content:
          '<p>开头</p><figure>${image * 6}<figcaption>图注</figcaption>'
          '</figure><p>结尾</p>',
    );
    final messages = <String>[];
    SummaryService.debugPostOverride = (_, {data, options}) async {
      messages.add((data as Map)['messages'].last['content'] as String);
      return llmSuccess('{"needs_visual_context":true,"summary":"按图注概括"}');
    };

    final record = await SummaryService.summarizeArticle(
      article,
      automatic: true,
      deferRelationTail: true,
    );

    expect(record.summaryText, '按图注概括');
    final text = messages.single;
    expect(text.length, lessThan(4096));
    expect(text, isNot(contains('data:image')));
    expect('<img'.allMatches(text), hasLength(6));
    expect(text, contains('alt="海报"'));
    expect(text, contains('title="图片标题"'));
    expect(text, contains('<figcaption>图注</figcaption>'));
    expect(text, contains('<p>开头</p>'));
    expect(text, contains('<p>结尾</p>'));
    final original = ArticleContentUtils.normalizeHtmlForEntry(
      article.entryId,
      article.content!,
      sourceUrl: article.url,
      feedId: article.feedId,
      category: article.category,
    );
    expect('data:image/jpeg;base64,'.allMatches(original), hasLength(6));
  });

  test('摘要两阶段均清理内嵌资源，网络图片仍仅作为视觉附件加载', () async {
    final loads = <String>[];
    ArticleVisualContextService.debugImageFileLoader = (_, url) async {
      loads.add(url);
      return VisualImageTestHelper.image;
    };
    final requests = <dynamic>[];
    SummaryService.debugPostOverride = (_, {data, options}) async {
      requests.add((data as Map)['messages'].last['content']);
      return llmSuccess('{"needs_visual_context":true,"summary":"图文摘要"}');
    };
    const embedded = 'DaTa:ImAgE/png;BaSe64,DEAD\nBEEF';
    final record = await SummaryService.summarizeArticle(
      _imageArticle(),
      overrideContent:
          '''
      <p style="background: url('$embedded')">图文内容</p>
      <picture><source srcset="$embedded 2x"><img src="/photo.png"
          data-original="$embedded" data-src="$embedded"
          data-lazy-src="$embedded" data-srcset="$embedded 1x"></picture>
      <img src="data:image/svg+xml,%3Csvg%3E" alt="矢量图">
      <img src="data:;base64,QUJD" data-src="data:application/octet-stream;base64,REVG">
      <code>data:image/png;base64,example</code>
      ''',
      deferRelationTail: true,
    );

    expect(record.summaryText, '图文摘要');
    expect(loads, ['https://example.com/photo.png']);
    expect(requests, hasLength(2));
    final vision = requests.last as List;
    expect(vision, hasLength(2));
    expect(
      vision.last['image_url']['url'],
      startsWith('data:image/png;base64,'),
    );
    for (final text in [requests.first, vision.first['text']]) {
      expect(text, isNot(contains('DEAD')));
      expect(text, isNot(contains('BEEF')));
      expect(text, isNot(contains('%3Csvg%3E')));
      expect(text, isNot(contains('QUJD')));
      expect(text, isNot(contains('REVG')));
      expect(text, contains('图文内容'));
      expect(text, contains('alt="矢量图"'));
      expect(text, contains('src="https://example.com/photo.png"'));
      expect(text, contains('<code>data:image/png;base64,example</code>'));
    }
  });

  test(
    'uses the configured vision model when text requests visual context',
    () async {
      final models = <String>[];
      SummaryService.debugPostOverride = (_, {data, options}) async {
        final body = Map<String, dynamic>.from(data! as Map);
        models.add(body['model'] as String);
        if (models.length == 1) {
          return llmSuccess(
            '{"needs_visual_context":true,"summary":"图片承载核心内容"}',
          );
        }
        final messages = body['messages'] as List<dynamic>;
        final userMessage = Map<String, dynamic>.from(messages.last as Map);
        expect(userMessage['content'], isA<List<dynamic>>());
        expect(
          userMessage['content'][1]['image_url']['url'],
          startsWith('data:image/png;base64,'),
        );
        return llmSuccess('{"summary":"图片展示了关键性能表格"}');
      };

      final record = await SummaryService.summarizeArticle(
        _imageArticle(),
        deferRelationTail: true,
      );

      expect(record.status, SummaryStatus.done);
      expect(record.summaryText, '图片展示了关键性能表格');
      expect(models, [LlmConfig.flashModel, LlmConfig.flashModel]);
    },
  );

  test('取消中的请求不再占用相同 ID，迟到响应不能覆盖或释放新请求', () async {
    final article = _imageArticle();
    final first = Completer<Response<dynamic>>();
    final next = Completer<Response<dynamic>>();
    var calls = 0;
    SummaryService.debugPostOverride = (_, {data, options}) =>
        ++calls == 1 ? first.future : next.future;
    addTearDown(AutoSummaryWorker.cancelProcessing);
    AutoSummaryWorker.enqueueIfNeeded(article);
    final old = SummaryService.summarizeArticle(article);
    expect(SummaryService.statusOf(article.entryId), SummaryStatus.pending);
    AutoSummaryWorker.cancelProcessing();
    expect(SummaryService.statusOf(article.entryId), SummaryStatus.idle);

    final current = SummaryService.summarizeArticle(article, automatic: true);
    final stale = expectLater(old, throwsA(isA<StaleLlmOperation>()));
    first.complete(
      llmSuccess('{"needs_visual_context":false,"summary":"旧结果"}'),
    );
    await stale;
    expect(calls, 2);
    expect(GStorage.summaries.isEmpty, isTrue);
    expect(SummaryService.summarizeArticle(article), same(current));
    next.complete(llmSuccess('{"needs_visual_context":false,"summary":"新结果"}'));
    expect((await current).summaryText, '新结果');
    expect(GStorage.summaries.get(article.entryId)['summaryText'], '新结果');
  });

  test('does not use vision when the text summary is sufficient', () async {
    var loads = 0;
    ArticleVisualContextService.debugImageFileLoader = (_, _) async {
      loads++;
      return VisualImageTestHelper.image;
    };
    var requests = 0;
    SummaryService.debugPostOverride = (_, {data, options}) async {
      requests++;
      return llmSuccess(
        '{"needs_visual_context":false,"summary":"正文已经完整说明核心内容"}',
      );
    };

    final record = await SummaryService.summarizeArticle(
      _imageArticle(),
      deferRelationTail: true,
    );

    expect(loads, 0);
    expect(requests, 1);
    expect(record.status, SummaryStatus.done);
    expect(record.summaryText, '正文已经完整说明核心内容');
  });

  test('取消摘要后不再读取下一张图片或发起视觉请求', () async {
    final article = _imageArticle().copyWith(
      content: '<img src="https://example.com/1.png"><img src="https://example.com/2.png">',
    );
    final started = Completer<void>();
    final release = Completer<void>();
    var requests = 0;
    var loads = 0;
    SummaryService.debugPostOverride = (_, {data, options}) async {
      requests++;
      return llmSuccess('{"needs_visual_context":true,"summary":"待分析图片"}');
    };
    ArticleVisualContextService.debugImageFileLoader = (_, _) async {
      if (++loads == 1) {
        started.complete();
        await release.future;
      }
      return VisualImageTestHelper.image;
    };
    addTearDown(AutoSummaryWorker.cancelProcessing);
    AutoSummaryWorker.enqueueIfNeeded(article);
    final result = SummaryService.summarizeArticle(article);
    await started.future.timeout(const Duration(seconds: 3));
    AutoSummaryWorker.cancelProcessing();
    release.complete();
    await expectLater(result, throwsA(isA<StaleLlmOperation>()));
    expect(loads, 1);
    expect(requests, 1);
    expect(SummaryService.statusOf(article.entryId), SummaryStatus.idle);
    expect(GStorage.summaries.isEmpty, isTrue);
  });

  test(
    'content rejection stops retries and persists a readable error',
    () async {
      await GStorage.setting.put('auto_retry_max_count', 3);
      var requests = 0;
      SummaryService.debugPostOverride = (_, {data, options}) async {
        requests++;
        throw llmContentRiskFailure();
      };

      final record = await SummaryService.summarizeArticle(
        _imageArticle(),
        deferRelationTail: true,
        automatic: true,
      );

      expect(requests, 1);
      expect(record.status, SummaryStatus.error);
      expect(record.errorMessage, LlmFailurePolicy.contentRiskMessage);
    },
  );

  test('manual summary retries clear an automatic retry block', () async {
    const decision = LlmFailureDecision(
      code: LlmFailureCode.contentRisk,
      userMessage: LlmFailurePolicy.contentRiskMessage,
    );
    await LlmAutoRetryBlockService.block(
      LlmTaskType.summary,
      _imageArticle().entryId,
      decision,
    );
    SummaryService.debugPostOverride = (_, {data, options}) async =>
        llmSuccess('{"needs_visual_context":false,"summary":"手动重试成功"}');

    final record = await SummaryService.summarizeArticle(
      _imageArticle(),
      deferRelationTail: true,
    );

    expect(record.summaryText, '手动重试成功');
    expect(
      LlmAutoRetryBlockService.isBlocked(
        LlmTaskType.summary,
        _imageArticle().entryId,
      ),
      isFalse,
    );
  });

  test('image download failure retains existing text fallback', () async {
    ArticleVisualContextService.debugImageFileLoader = (_, _) async =>
        throw StateError('offline');
    var requests = 0;
    SummaryService.debugPostOverride = (_, {data, options}) async {
      requests++;
      return llmSuccess('{"needs_visual_context":true,"summary":"文本降级结果"}');
    };
    final record = await SummaryService.summarizeArticle(
      _imageArticle(),
      deferRelationTail: true,
    );
    expect(requests, 1);
    expect(record.summaryText, '文本降级结果');
    expect(record.status, SummaryStatus.done);
  });

  test('keeps the text summary when the vision request fails', () async {
    var requests = 0;
    SummaryService.debugPostOverride = (_, {data, options}) async {
      requests++;
      if (requests == 1) {
        return llmSuccess(
          '{"needs_visual_context":true,"summary":"当前只能确认文章附有图片"}',
        );
      }
      throw _requestFailure();
    };

    final record = await SummaryService.summarizeArticle(
      _imageArticle(),
      deferRelationTail: true,
    );

    expect(requests, 2);
    expect(record.status, SummaryStatus.done);
    expect(record.summaryText, '当前只能确认文章附有图片');
  });
}

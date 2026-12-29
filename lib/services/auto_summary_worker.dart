import 'package:flutter/foundation.dart';

import '../models/article.dart';
import 'auto_ai_worker_queue.dart';
import 'llm_config.dart';
import 'llm_operation.dart';
import 'llm_failure_policy.dart';
import 'llm_usage_ledger.dart';
import 'summary_service.dart';
import 'article_relation_service.dart';

/// 后台自动摘要任务队列 — 滚动补位调度
///
/// 独立于翻译/过滤 worker：独立队列、独立并发配置（[LlmConfig.loadSummary]）
/// 与独立生命周期。任务完成后立即补位，运行中数量始终不超过并发配置。
abstract final class AutoSummaryWorker {
  static final _queue = AutoAiWorkerQueue(
    concurrency: () => LlmConfig.loadSummary().concurrency,
    run: _runTask,
    onDropped: SummaryService.releasePending,
    onIdle: ArticleRelationService.notifySummaryQueueIdle,
  );
  static final processingCount = _queue.processingCount;

  /// 测试注入点：替换实际摘要调用，避免测试触发真实网络请求。
  @visibleForTesting
  static Future<void> Function(ArticleModel article)? debugRunOverride;

  /// 排队文章自动摘要（对所有未摘要的文章）
  static void enqueueIfNeeded(ArticleModel article) {
    if (article.entryId.isEmpty) return;
    if (SummaryService.hasSummary(article.entryId)) return;
    if (LlmAutoRetryBlockService.isBlocked(
      LlmTaskType.summary,
      article.entryId,
    )) {
      return;
    }
    final content = (article.content ?? '').trim();
    if (content.isEmpty) return;

    _queue.enqueue(article);
  }

  /// 排队多篇文章
  static void enqueueIfNeededMany(List<ArticleModel> articles) {
    for (final article in articles) {
      enqueueIfNeeded(article);
    }
  }

  static Future<void> _runTask(
    ArticleModel article,
    LlmOperation operation,
  ) async {
    final override = debugRunOverride;
    if (override != null) {
      await override(article);
      return;
    }
    try {
      await SummaryService.summarizeArticle(
        article,
        deferRelationTail: true,
        automatic: true,
        operation: operation,
      );
    } catch (e) {
      // 静默处理
    }
  }

  static int get queueSize => _queue.queueSize;
  static int get runningCount => _queue.runningCount;

  static void cancelProcessing() {
    _queue.cancel();
  }
}

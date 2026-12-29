import 'package:flutter/foundation.dart';

import '../models/article.dart';
import 'auto_ai_worker_queue.dart';
import 'llm_config.dart';
import 'llm_operation.dart';
import 'llm_failure_policy.dart';
import 'llm_usage_ledger.dart';
import 'translation_service.dart';
import 'feed_automation.dart';

/// 后台自动翻译任务队列 — 滚动补位调度
///
/// 与 [AutoSummaryWorker]、[AutoFilterWorker] 各自独立：独立的队列、
/// 独立的并发配置（[LlmConfig.loadTranslate]）与独立的生命周期。
/// 任何任务完成后立即补充一个新任务，运行中数量始终不超过并发配置；
/// 动态修改并发数在下次补位时生效，不中断正在运行的任务。
abstract final class AutoTranslationWorker {
  static final _queue = AutoAiWorkerQueue(
    concurrency: () => LlmConfig.loadTranslate().concurrency,
    run: _runTask,
    onQueued: TranslationService.markPending,
    onDropped: TranslationService.releasePending,
  );
  static final processingCount = _queue.processingCount;

  /// 测试注入点：替换实际翻译调用，避免测试触发真实网络请求。
  @visibleForTesting
  static Future<void> Function(ArticleModel article)? debugRunOverride;

  /// 排队文章自动翻译（如果该feed启用了自动翻译）
  static void enqueueIfEnabled(ArticleModel article) {
    if (article.feedId.isEmpty) return;
    if (debugRunOverride == null &&
        (TranslationService.getApiKey()?.trim() ?? '').isEmpty) {
      return;
    }
    if (TranslationService.hasTranslation(article.entryId)) return;
    if (TranslationService.isPending(article.entryId)) return;
    if (LlmAutoRetryBlockService.isBlocked(
      LlmTaskType.translation,
      article.entryId,
    )) {
      return;
    }
    final content = (article.content ?? '').trim();
    if (content.isEmpty) return;
    if (!FeedAutomation.translation.isEnabled(article.feedId)) {
      return;
    }

    _queue.enqueue(article);
  }

  /// 排队多篇文章
  static void enqueueIfEnabledMany(List<ArticleModel> articles) {
    for (final article in articles) {
      enqueueIfEnabled(article);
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
      await TranslationService.translateArticle(
        article,
        targetLang: '简体中文',
        automatic: true,
        operation: operation,
      );
      if (kDebugMode) {
        debugPrint('[AutoTranslation] completed');
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('[AutoTranslation] failed: ${e.runtimeType}');
      }
    }
  }

  static int get queueSize => _queue.queueSize;
  static int get runningCount => _queue.runningCount;

  static void cancelProcessing() {
    _queue.cancel();
  }
}

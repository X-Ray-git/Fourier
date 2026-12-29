import 'package:flutter/foundation.dart';

import '../models/article.dart';
import '../utils/storage.dart';
import 'classification_updates.dart';
import 'analysis_event_ledger.dart';
import 'article_filter_service.dart';
import 'article_state_notifier.dart';
import 'auto_ai_worker_queue.dart';
import 'llm_config.dart';
import 'llm_operation.dart';
import 'llm_failure_policy.dart';
import 'llm_usage_ledger.dart';
import 'local_article_db_service.dart';

/// 后台 AI 过滤任务队列 — 滚动补位调度
///
/// 独立于翻译/摘要 worker：独立队列、独立并发配置（[LlmConfig.loadFilter]）
/// 与独立生命周期。任务完成后立即补位，运行中数量始终不超过并发配置。
/// 已读 / 已判 / 已捞回的文章在出队时按最新持久化状态跳过。
abstract final class AutoFilterWorker {
  static final _queue = AutoAiWorkerQueue(
    concurrency: () => LlmConfig.loadFilter().concurrency,
    run: _runTask,
    isStale: _isStale,
  );
  static final processingCount = _queue.processingCount;
  static final queuedCount = _queue.queuedCount;

  /// 测试注入点：替换实际过滤调用，避免测试触发真实网络请求。
  @visibleForTesting
  static Future<void> Function(ArticleModel article)? debugRunOverride;

  /// 排队文章 AI 过滤
  static void enqueue(ArticleModel article) {
    if (article.entryId.isEmpty) return;
    if (LlmAutoRetryBlockService.isBlocked(
      LlmTaskType.filter,
      article.entryId,
    )) {
      return;
    }
    final local = GStorage.articleDb.get(article.entryId);
    if (local is Map) {
      if (local['filterReviewed'] == true) return;
      if (local['isRejectedByAi'] == true) return;
    }
    if (article.isRejectedByAi) return;
    if (article.filterReviewed) return;
    if (article.isRead) return;
    if (article.content == null || article.content!.trim().isEmpty) return;
    _queue.enqueue(article);
  }

  static bool _isStale(ArticleModel article) {
    final local = GStorage.articleDb.get(article.entryId);
    if (local is Map) {
      if (local['isRead'] == true) return true;
      if (local['filterReviewed'] == true) return true;
      if (local['isRejectedByAi'] == true) return true;
    }
    return article.isRead;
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
      final result = await ArticleFilterService.filterArticle(
        article,
        automatic: true,
        operation: operation,
      );
      if (!operation.isCurrent) return;
      // The request may outlive a read/review action or a full-text fetch.
      // Change only classification fields on the latest local record.
      final raw = GStorage.articleDb.get(article.entryId);
      if (raw is! Map ||
          _isStale(article) ||
          LocalArticleDbService.readOverrideOf(article.entryId) == true) {
        return;
      }
      final updated = Map<String, dynamic>.from(raw);
      updated['isRejectedByAi'] = result.shouldReject;
      if (result.shouldReject) {
        updated['filterReason'] = result.reason;
        updated['filteredAt'] = DateTime.now().millisecondsSinceEpoch;
      } else {
        updated['filterReviewed'] = true;
      }
      await GStorage.articleDb.put(article.entryId, updated);
      if (!operation.isCurrent) return;
      LocalArticleDbService.invalidateCache();
      ClassificationUpdates.enqueue(article.entryId);
      final snapshot = ArticleModel.fromCache(updated);
      AnalysisEventLedger.recordAiClassification(
        article: snapshot,
        shouldReject: result.shouldReject,
        reason: result.shouldReject ? result.reason : null,
        after: AnalysisEventLedger.stateSnapshotOf(snapshot),
      );
    } catch (e) {
      // Failed silently
    }
  }

  static int get queueSize => _queue.queueSize;
  static int get runningCount => _queue.runningCount;

  static void cancelProcessing() {
    ClassificationUpdates.clear();
    _queue.cancel();
  }

  /// 清除单篇文章的过滤状态（用户捞回）
  static void unReject(String entryId, {String? userAction}) {
    if (entryId.isEmpty) return;
    LocalArticleDbService.clearFilterState(entryId, userAction: userAction);
    ArticleStateNotifier.tick(entryId);
  }
}

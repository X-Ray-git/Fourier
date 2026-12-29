import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart';

import '../common/constants/constants.dart';
import '../models/article_relation.dart';
import '../utils/storage.dart';
import 'account_session_guard.dart';
import 'article_relation_service.dart';
import 'article_relation_prompt_service.dart';
import 'llm_client.dart';
import 'llm_config.dart';
import 'llm_operation.dart';
import 'llm_usage_ledger.dart';

class ArticleRelationApiResult {
  const ArticleRelationApiResult({
    required this.groups,
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.cacheHitTokens = 0,
    this.cacheMissTokens = 0,
    this.totalTokens = 0,
  });

  final List<ArticleRelationCandidateGroup> groups;
  final int promptTokens;
  final int completionTokens;
  final int cacheHitTokens;
  final int cacheMissTokens;
  final int totalTokens;
}

/// 摘要关系批处理 worker。
///
/// 固定单飞：128 是每批新摘要上限，而不是并发请求数。失败时 pending
/// 原样保留，历史窗口也不推进；用户可在任务中心重试。
abstract final class ArticleRelationWorker {
  static const int _truncatedRetryMaxTokens = 65536;
  static const int _maxAttempts = 3;
  static String get promptVersion =>
      'relation-v5@${ArticleRelationPromptService.promptFingerprint}';

  static final _client = LlmClient();

  static final processingCount = 0.obs;
  static final currentNewCount = 0.obs;
  static final currentHistoryCount = 0.obs;
  static final completedThisSession = 0.obs;
  static final failedThisSession = 0.obs;
  static final lastError = RxnString();

  static bool _initialized = false;
  static bool _running = false;
  static bool _scheduled = false;
  static bool _flushPartialRequested = false;
  static bool _retryRequired = false;
  static int _generation = 0;

  @visibleForTesting
  static Future<ArticleRelationApiResult> Function(
    ArticleRelationBatchInput input,
  )?
  debugRequestOverride;

  static Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    await ArticleRelationPromptService.migrateLegacyDefaultPrompt();
    ArticleRelationService.registerScheduler(schedule);
    await ArticleRelationService.migrateToSingleKind();
    if (!ArticleRelationService.isEnabled) {
      await ArticleRelationService.discardPending();
      return;
    }
    await ArticleRelationService.initialize();
    _restoreRuntimeStateAndSchedule();
  }

  static void _restoreRuntimeStateAndSchedule() {
    final failedBatch = _latestFailedPendingBatch();
    if (failedBatch != null) {
      _retryRequired = true;
      lastError.value = failedBatch.error ?? '上次关系请求失败';
      return;
    }
    if (ArticleRelationService.pendingCount >=
        ArticleRelationService.batchSize) {
      schedule(flushPartial: false);
    }
  }

  static Future<void> setEnabled(bool enabled) async {
    if (enabled == ArticleRelationService.isEnabled) return;
    if (!enabled) {
      await GStorage.setting.put(StorageKeys.articleRelationEnabled, false);
      ArticleRelationService.recordsVersion.value++;
      cancelProcessing();
      await ArticleRelationService.discardPending();
      return;
    }

    _retryRequired = false;
    lastError.value = null;
    await ArticleRelationService.activateFromNow();
    await GStorage.setting.put(StorageKeys.articleRelationEnabled, true);
    ArticleRelationService.recordsVersion.value++;
  }

  /// 配置导入后同步运行时开关；关闭仍执行“不积压”的清理语义。
  static Future<void> applyStoredEnabledSetting(bool wasEnabled) async {
    final enabled = ArticleRelationService.isEnabled;
    if (enabled == wasEnabled) return;
    if (!enabled) {
      cancelProcessing();
      await ArticleRelationService.discardPending();
      return;
    }
    _retryRequired = false;
    lastError.value = null;
    await ArticleRelationService.activateFromNow();
  }

  static void schedule({required bool flushPartial}) {
    if (AccountSessionGuard.isTransitioning ||
        !ArticleRelationService.isEnabled ||
        _retryRequired) {
      return;
    }
    _flushPartialRequested = _flushPartialRequested || flushPartial;
    if (_running || _scheduled) return;
    final generation = _generation;
    final operation = LlmOperation(
      isActive: () =>
          generation == _generation && ArticleRelationService.isEnabled,
    );
    _scheduled = true;
    scheduleMicrotask(() {
      if (generation != _generation) return;
      _scheduled = false;
      if (operation.isCurrent) unawaited(_pump(operation));
    });
  }

  static void retryPending() {
    if (!ArticleRelationService.isEnabled) return;
    _retryRequired = false;
    lastError.value = null;
    schedule(flushPartial: true);
  }

  static Future<void> _pump(LlmOperation operation) async {
    if (_running) return;
    _running = true;
    final generation = _generation;
    var flushPartial = false;
    try {
      while (operation.isCurrent) {
        flushPartial = flushPartial || _flushPartialRequested;
        _flushPartialRequested = false;
        final input = await ArticleRelationService.prepareNextBatch(
          flushPartial: flushPartial,
          operation: operation,
        );
        if (input == null || !operation.isCurrent) break;
        // 空闲通知跨满批保留，直到真正取出尾批；不延伸到尾批运行期间新增的摘要。
        flushPartial =
            flushPartial &&
            input.newNodes.length == ArticleRelationService.batchSize;
        final ok = await _runBatch(input, operation);
        if (!ok || !operation.isCurrent) break;
        // 满批连续处理；不足一批时需要本轮保留的空闲通知或新通知。
        if (ArticleRelationService.pendingCount >=
            ArticleRelationService.batchSize) {
          continue;
        }
        if (flushPartial || _flushPartialRequested) continue;
        break;
      }
    } finally {
      if (generation == _generation) {
        _running = false;
        processingCount.value = 0;
        currentNewCount.value = 0;
        currentHistoryCount.value = 0;
        if (operation.isCurrent && _flushPartialRequested) {
          schedule(flushPartial: true);
        }
      }
    }
  }

  static Future<bool> _runBatch(
    ArticleRelationBatchInput input,
    LlmOperation operation,
  ) async {
    final startedAt = DateTime.now().millisecondsSinceEpoch;
    final config = LlmConfig.loadRelation();
    processingCount.value = 1;
    currentNewCount.value = input.newNodes.length;
    currentHistoryCount.value = input.historyNodes.length;
    lastError.value = null;

    final batchPromptVersion = promptVersion;
    final newIds = input.newNodes.map((node) => node.articleId).toList();
    final historyIds = input.historyNodes
        .map((node) => node.articleId)
        .toList();
    Future<void> save(
      String status, {
      String? error,
      ArticleRelationApiResult? result,
    }) {
      final completedAt = status == 'running'
          ? null
          : DateTime.now().millisecondsSinceEpoch;
      final record = ArticleRelationBatchRecord(
        id: input.id,
        status: status,
        newArticleIds: newIds,
        historyArticleIds: historyIds,
        model: config.model,
        promptVersion: batchPromptVersion,
        schemaVersion: ArticleRelationService.schemaVersion,
        startedAt: startedAt,
        completedAt: completedAt,
        durationMs: completedAt == null ? 0 : completedAt - startedAt,
        error: error,
        groupCount: result?.groups.length ?? 0,
        promptTokens: result?.promptTokens ?? 0,
        completionTokens: result?.completionTokens ?? 0,
        cacheHitTokens: result?.cacheHitTokens ?? 0,
        cacheMissTokens: result?.cacheMissTokens ?? 0,
        totalTokens: result?.totalTokens ?? 0,
      );
      return GStorage.relationBatches.put(record.id, record.toJson());
    }

    Future<bool> superseded() async {
      // 仅当原尾批未真正提交时，保留本次扫尾请求供新版摘要使用。
      if (newIds.length < ArticleRelationService.batchSize) {
        _flushPartialRequested = true;
      }
      await save('superseded');
      return true;
    }

    await save('running');
    Object? finalError;
    var expandOutputBudget = false;
    for (var attempt = 1; attempt <= _maxAttempts; attempt++) {
      if (!operation.isCurrent) return false;
      // 等待期间同一篇文章可能重新生成摘要。放弃旧输入，由下一轮取新版。
      if (!ArticleRelationService.isBatchCurrent(input)) return superseded();
      try {
        final override = debugRequestOverride;
        final result = override == null
            ? await _request(
                input,
                expandOutputBudget &&
                        config.maxTokens < _truncatedRetryMaxTokens
                    ? config.copyWith(maxTokens: _truncatedRetryMaxTokens)
                    : config,
                attempt,
              )
            : await override(input);
        if (!operation.isCurrent) return false;
        final committed = await ArticleRelationService.completeBatch(
          input,
          result.groups,
          operation: operation,
        );
        if (!operation.isCurrent) return false;
        if (!committed) return await superseded();
        await save('done', result: result);
        if (!operation.isCurrent) return false;
        completedThisSession.value++;
        return true;
      } catch (error) {
        if (!operation.isCurrent) return false;
        if (!ArticleRelationService.isBatchCurrent(input)) return superseded();
        finalError = error;
        if (error is _TruncatedRelationResponse) {
          expandOutputBudget = true;
        }
        if (attempt < _maxAttempts) {
          await Future<void>.delayed(Duration(seconds: attempt));
        }
      }
    }

    if (!operation.isCurrent) return false;
    final message = _errorMessage(finalError);
    await save('failed', error: message);
    if (!operation.isCurrent) return false;
    failedThisSession.value++;
    _retryRequired = true;
    _flushPartialRequested = false;
    lastError.value = message;
    return false;
  }

  static Future<ArticleRelationApiResult> _request(
    ArticleRelationBatchInput input,
    LlmConfig config,
    int attempt,
  ) async {
    final apiKey =
        GStorage.setting.get('deepseek_api_key', defaultValue: '') as String;
    if (apiKey.trim().isEmpty) {
      throw StateError('DeepSeek API key not configured');
    }
    final labels = _labelsFor(input);
    final newLabels = input.newNodes.map(_stableLabel).toSet();

    final prompt = ArticleRelationPromptService.getPrompt();
    final trace = LlmRequestTrace(
      task: LlmTaskType.relation,
      config: config,
      prompt: prompt,
      batchId: input.id,
      attempt: attempt,
    );
    try {
      final data = await _client.send(
        trace: trace,
        apiKey: apiKey,
        messages: [
          {'role': 'system', 'content': prompt},
          {'role': 'user', 'content': jsonEncode(buildUserPayload(input))},
        ],
      );
      final result = parseResponse(
        data,
        labels,
        newLabels: newLabels,
        relationGroups: input.relationGroups,
      );
      await trace.complete();
      return result;
    } catch (error) {
      await trace.fail(error);
      rethrow;
    }
  }

  @visibleForTesting
  static ArticleRelationApiResult parseResponse(
    dynamic responseData,
    Map<String, ArticleRelationNode> labels, {
    required Set<String> newLabels,
    List<ArticleRelationGroup> relationGroups = const [],
  }) {
    if (responseData is! Map) {
      throw const FormatException('关系响应不是 JSON 对象');
    }
    final choices = responseData['choices'] as List<dynamic>?;
    if (choices == null || choices.isEmpty || choices.first is! Map) {
      throw const FormatException('关系响应缺少 choices');
    }
    final choice = choices.first as Map;
    final finishReason = choice['finish_reason']?.toString();
    if (finishReason != null && finishReason != 'stop') {
      if (finishReason == 'length') {
        throw const _TruncatedRelationResponse();
      }
      throw FormatException('关系响应未完整结束：$finishReason');
    }
    final message = choice['message'];
    final content = message is Map ? message['content']?.toString().trim() : '';
    if (content == null || content.isEmpty) {
      throw const FormatException('关系响应内容为空');
    }
    final parsed = jsonDecode(normalizeLlmJson(content));
    if (parsed is! Map<String, dynamic>) {
      throw const FormatException('关系响应根节点格式错误');
    }
    final rawGroups = parsed['groups'];
    if (rawGroups is! List) {
      throw const FormatException('关系响应缺少 groups 数组');
    }
    final groups = <ArticleRelationCandidateGroup>[];
    for (final raw in rawGroups) {
      if (raw is! Map) continue;
      // Storage conversion is deliberately separate from the current API contract.
      // Never accept a newly generated same_event as a near-duplicate relation.
      final kind = ArticleRelationKindX.tryParse(raw['type']);
      if (kind == null) {
        throw const FormatException('关系类型必须为 equivalent，请检查关系提示词');
      }
      final rawMembers = raw['members'];
      if (rawMembers is! List ||
          rawMembers.any((id) => id is! String || !labels.containsKey(id))) {
        continue;
      }
      final memberLabels = rawMembers.cast<String>().toSet().toList(
        growable: false,
      );
      final rawGroupId = raw['group_id'];
      if (rawGroupId != null && rawGroupId is! String) continue;
      final groupId = rawGroupId as String?;
      final joining = groupId != null;
      if (joining && !relationGroups.any((g) => g.id == groupId)) {
        continue;
      }
      if (memberLabels.length < (joining ? 1 : 2) ||
          !memberLabels.any(newLabels.contains)) {
        continue;
      }
      final rawTopic = raw['topic'];
      if (rawTopic != null && rawTopic is! String) {
        throw const FormatException('关系概述必须为一句话文本');
      }
      final topic = (rawTopic as String? ?? '').trim();
      final inheritedTopic = joining
          ? relationGroups.firstWhere((g) => g.id == groupId).topic.trim()
          : '';
      if ((topic.isEmpty && inheritedTopic.isEmpty) || topic == '暂无关系概述') {
        throw const FormatException('关系缺少一句话概述');
      }
      final reason = raw['reason']?.toString().trim() ?? '';
      final confidence = ((raw['confidence'] as num?)?.toDouble() ?? 0.5).clamp(
        0.0,
        1.0,
      );
      groups.add(
        ArticleRelationCandidateGroup(
          kind: kind,
          groupId: groupId,
          topic: topic,
          memberIds: memberLabels
              .map((label) => labels[label]!.articleId)
              .toList(growable: false),
          reason: reason,
          confidence: confidence,
        ),
      );
    }
    final usage = responseData['usage'];
    int token(String key) =>
        usage is Map ? (usage[key] as num?)?.toInt() ?? 0 : 0;
    return ArticleRelationApiResult(
      groups: groups,
      promptTokens: token('prompt_tokens'),
      completionTokens: token('completion_tokens'),
      cacheHitTokens: token('prompt_cache_hit_tokens'),
      cacheMissTokens: token('prompt_cache_miss_tokens'),
      totalTokens: token('total_tokens'),
    );
  }

  @visibleForTesting
  static Map<String, dynamic> buildUserPayload(
    ArticleRelationBatchInput input,
  ) {
    final labels = _labelsFor(input);
    return {
      // history 始终在前、new 只追加到末尾。文章晋升为历史后，整条记录
      // 与稳定 ID 均不改变；变化的 new_ids 放在最后保护文章数据前缀。
      'articles': [
        for (final entry in labels.entries)
          _nodePayload(entry.key, entry.value),
      ],
      'new_ids': [for (final node in input.newNodes) _stableLabel(node)],
      // Mutable group state belongs after the reusable article prefix.
      'relation_groups': [
        for (final group in input.relationGroups)
          {
            'id': group.id,
            'topic': group.topic,
            'member_ids': [
              for (final entry in labels.entries)
                if (group.memberIds.contains(entry.value.articleId)) entry.key,
            ].take(3).toList(),
          },
      ],
      'article_group_ids': {
        for (final entry in labels.entries)
          if (input.relationGroups.any(
            (g) => g.memberIds.contains(entry.value.articleId),
          ))
            entry.key: [
              for (final group in input.relationGroups)
                if (group.memberIds.contains(entry.value.articleId)) group.id,
            ],
      },
      'protocol': ArticleRelationPromptService.protocolSuffix,
    };
  }

  static Map<String, ArticleRelationNode> _labelsFor(
    ArticleRelationBatchInput input,
  ) {
    final labels = <String, ArticleRelationNode>{};
    for (final node in [...input.historyNodes, ...input.newNodes]) {
      final label = _stableLabel(node);
      if (labels.containsKey(label)) {
        throw StateError('Duplicate article relation sequence: $label');
      }
      labels[label] = node;
    }
    return labels;
  }

  static String _stableLabel(ArticleRelationNode node) {
    if (node.sequence <= 0) {
      throw StateError('Invalid article relation sequence: ${node.sequence}');
    }
    return 'A${node.sequence.toString().padLeft(6, '0')}';
  }

  static Map<String, dynamic> _nodePayload(
    String id,
    ArticleRelationNode node,
  ) {
    return {
      'id': id,
      'title': node.title,
      'source': node.feedTitle,
      if ((node.author ?? '').isNotEmpty) 'author': node.author,
      if (node.publishedAt.isNotEmpty) 'published_at': node.publishedAt,
      'summary': node.summary,
    };
  }

  static ArticleRelationBatchRecord? _latestFailedPendingBatch() {
    ArticleRelationBatchRecord? latest;
    for (final value in GStorage.relationBatches.values) {
      if (value is! Map) continue;
      final record = ArticleRelationBatchRecord.fromJson(
        value.cast<dynamic, dynamic>(),
      );
      if (record.schemaVersion != ArticleRelationService.schemaVersion ||
          record.startedAt < (ArticleRelationService.activatedAt ?? 0)) {
        continue;
      }
      if (latest == null || record.startedAt > latest.startedAt) {
        latest = record;
      }
    }
    if (latest?.status != 'failed') return null;
    final pendingIds = ArticleRelationService.pendingArticleIds.toSet();
    return latest!.newArticleIds.any(pendingIds.contains) ? latest : null;
  }

  static String _errorMessage(Object? error) {
    if (error is DioException) return error.message ?? '关系请求失败';
    if (error is StateError) return error.message;
    if (error is FormatException) return error.message;
    return error?.toString() ?? '关系请求失败';
  }

  static void cancelProcessing() {
    _generation++;
    _running = false;
    _scheduled = false;
    _flushPartialRequested = false;
    _retryRequired = false;
    processingCount.value = 0;
    currentNewCount.value = 0;
    currentHistoryCount.value = 0;
    lastError.value = null;
  }

  @visibleForTesting
  static void resetForTest() {
    cancelProcessing();
    _initialized = false;
    completedThisSession.value = 0;
    failedThisSession.value = 0;
    debugRequestOverride = null;
  }
}

class _TruncatedRelationResponse extends FormatException {
  const _TruncatedRelationResponse() : super('关系响应因输出上限被截断');
}

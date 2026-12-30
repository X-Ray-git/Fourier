import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:html/parser.dart' as html_parser;

import '../models/article.dart';
import '../utils/article_content_utils.dart';
import '../utils/storage.dart';
import 'subscription_catalog_service.dart';
import 'llm_article_records.dart';
import 'llm_client.dart';
import 'llm_config.dart';
import 'llm_failure_policy.dart';
import 'llm_usage_ledger.dart';
import 'llm_operation.dart';
import 'article_relation_service.dart';
import 'article_visual_context_service.dart';
import 'llm_multimodal_protocol.dart';

enum SummaryStatus { idle, pending, done, error }

class SummaryRecord {
  final SummaryStatus status;
  final String? summaryText;
  final String? errorMessage;
  final int updatedAt;

  const SummaryRecord({
    required this.status,
    this.summaryText,
    this.errorMessage,
    required this.updatedAt,
  });

  bool get isPending => status == SummaryStatus.pending;
  bool get isSummarized => status == SummaryStatus.done;

  SummaryRecord copyWith({
    SummaryStatus? status,
    String? summaryText,
    String? errorMessage,
    int? updatedAt,
  }) {
    return SummaryRecord(
      status: status ?? this.status,
      summaryText: summaryText ?? this.summaryText,
      errorMessage: errorMessage,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toJson() => {
    'status': status.name,
    'summaryText': summaryText,
    'errorMessage': errorMessage,
    'updatedAt': updatedAt,
  };

  factory SummaryRecord.fromJson(Map<dynamic, dynamic> json) {
    final statusName = json['status'] as String? ?? SummaryStatus.done.name;
    final status = SummaryStatus.values.firstWhere(
      (value) => value.name == statusName,
      orElse: () => SummaryStatus.done,
    );
    return SummaryRecord(
      status: status,
      summaryText: json['summaryText'] as String?,
      errorMessage: json['errorMessage'] as String?,
      updatedAt:
          json['updatedAt'] as int? ?? DateTime.now().millisecondsSinceEpoch,
    );
  }
}

abstract final class SummaryService {
  static final _client = LlmClient();

  @visibleForTesting
  static LlmPost? debugPostOverride;

  static final _records = LlmArticleRecords<SummaryRecord, SummaryStatus>(
    (record) => record.status,
  );
  static final recordsVersion = _records.recordsVersion;
  static bool _hydrated = false;
  static String? _apiKey;

  static void setApiKey(String key) => _apiKey = key.trim();

  static String? getApiKey() =>
      _apiKey ?? (GStorage.setting.get('deepseek_api_key') as String?);

  static String getPrompt(String targetLang) {
    final template = GStorage.setting.get(
      'summary_prompt',
      defaultValue: _defaultPrompt,
    ) as String;
    return template.replaceAll('{targetLang}', targetLang);
  }

  static Future<void> setPrompt(String prompt) async {
    await GStorage.setting.put('summary_prompt', prompt);
  }

  static void resetPrompt() {
    GStorage.setting.delete('summary_prompt');
  }

  static final _inlineImage = RegExp(
    r'data:\s*(?:image/|(?:application/octet-stream\s*)?;\s*base64\s*,)',
    caseSensitive: false,
  );

  /// 只清理摘要文字副本。按属性处理，避免换行编码、srcset 和 CSS
  /// 背景图残留大段数据，也避免误删正文或代码示例中的 data URL。
  static String _htmlForSummary(String html) {
    if (!_inlineImage.hasMatch(html)) return html;
    final fragment = html_parser.parseFragment(html);
    for (final element in fragment.querySelectorAll('*')) {
      element.attributes.removeWhere(
        (name, value) =>
            name != 'alt' && name != 'title' && _inlineImage.hasMatch(value),
      );
    }
    return fragment.outerHtml;
  }

  static const String _defaultPrompt = '''
你是一个专业的文章摘要助手。请用{targetLang}生成一个简洁的文章摘要。

要求：
1. 摘要应该抓住文章的核心观点和重要信息
2. 如果原文内容较长，请控制在一到两句话，约 100-300 字
3. 如果原文极短（如推文），请保持摘要同样简短，绝对不能超过原文长度
4. 禁止自行发散或补充文字与图片中均未提及的细节
''';

  static void ensureHydrated() {
    if (_hydrated) return;
    final box = GStorage.summaries;
    for (final key in box.keys.cast<String>()) {
      final value = box.get(key);
      if (value is Map) {
        _records.hydrate(
          key,
          SummaryRecord.fromJson(value.cast<dynamic, dynamic>()),
        );
      } else if (value is String && value.isNotEmpty) {
        _records.hydrate(
          key,
          SummaryRecord(
            status: SummaryStatus.done,
            summaryText: value,
            updatedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      }
    }
    _hydrated = true;
  }

  static RxInt versionFor(String entryId) => _records.versionFor(entryId);
  static void releasePending(String entryId) =>
      _records.releasePending(entryId);

  static SummaryRecord? recordOf(String entryId) {
    try {
      ensureHydrated();
    } catch (e) {
      debugPrint('[Summary] hydrate skipped: $e');
    }
    return _records[entryId];
  }

  static SummaryStatus statusOf(String entryId) {
    return recordOf(entryId)?.status ?? SummaryStatus.idle;
  }

  static bool hasSummary(String entryId) =>
      statusOf(entryId) == SummaryStatus.done;

  static int countByStatus(SummaryStatus status) {
    ensureHydrated();
    return _records.countByStatus(status);
  }

  static Map<String, SummaryRecord> recordsByStatus(SummaryStatus status) {
    ensureHydrated();
    return _records.recordsByStatus(status);
  }

  static Future<SummaryRecord> summarizeArticle(
    ArticleModel article, {
    String targetLang = '简体中文',
    String? overrideContent,
    bool deferRelationTail = false,
    bool automatic = false,
    LlmOperation? operation,
  }) {
    ensureHydrated();
    final task = operation ?? LlmOperation();
    return _records.runOnce(
      article.entryId,
      task,
      () => _summarizeArticleInternal(
        article,
        targetLang,
        overrideContent,
        task,
        deferRelationTail,
        automatic,
      ),
    );
  }

  static Future<SummaryRecord> _summarizeArticleInternal(
    ArticleModel article,
    String targetLang,
    String? overrideContent,
    LlmOperation operation,
    bool deferRelationTail,
    bool automatic,
  ) async {
    operation.ensureCurrent();
    if (!automatic) {
      await LlmAutoRetryBlockService.clear(
        LlmTaskType.summary,
        article.entryId,
      );
      operation.ensureCurrent();
    }
    final apiKey = getApiKey()?.trim();
    if (apiKey == null || apiKey.isEmpty) {
      throw StateError('DeepSeek API key not configured');
    }

    final previous = recordOf(article.entryId);
    _records.markPending(
      article.entryId,
      SummaryRecord(
        status: SummaryStatus.pending,
        summaryText: previous?.summaryText,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );

    final htmlContent = ArticleContentUtils.normalizeHtmlForEntry(
      article.entryId,
      overrideContent ?? article.content ?? '',
      sourceUrl: article.url,
      feedId: article.feedId,
      feedUrl: SubscriptionCatalogService.feedUrlFor(article.feedId),
      category: article.category,
    );
    if (htmlContent.isEmpty) {
      final record = SummaryRecord(
        status: SummaryStatus.error,
        errorMessage: '文章内容为空，无法生成摘要',
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      _writeRecord(article.entryId, record, operation: operation);
      return record;
    }

    final visualContext = ArticleVisualContextService.prepare(
      article,
      htmlContent,
    );
    final summaryHtml = _htmlForSummary(htmlContent);
    final articlePayload =
        '标题：\n${article.title}\n\nHTML：\n<html>$summaryHtml</html>\n\n'
        '${visualContext.structureMetadata}';

    final systemPrompt = getPrompt(targetLang);
    final maxRetries =
        GStorage.setting.get('auto_retry_max_count', defaultValue: 3) as int;
    final totalAttempts = maxRetries > 0 ? maxRetries + 1 : 1;
    List<String>? inlineImages;

    for (int attempt = 1; attempt <= totalAttempts; attempt++) {
      operation.ensureCurrent();
      final llmConfig = LlmConfig.loadSummary();
      try {
        final parsed = await _requestJson(
          apiKey: apiKey,
          articleId: article.entryId,
          attempt: attempt,
          operation: operation,
          config: llmConfig,
          businessPrompt: systemPrompt,
          protocol: LlmMultimodalProtocol.summaryText,
          messages: LlmMultimodalProtocol.textMessages(
            protocol: LlmMultimodalProtocol.summaryText,
            businessPrompt: systemPrompt,
            articlePayload: articlePayload,
          ),
        );
        operation.ensureCurrent();
        final textSummary = _summaryFromJson(parsed);
        final handoffValue = parsed['needs_visual_context'];
        final needsVisualContext =
            visualContext.hasImages &&
            (handoffValue is bool ? handoffValue : true);
        var finalSummary = textSummary;

        if (needsVisualContext) {
          final visionConfig = LlmMultimodalProtocol.visionConfig(
            llmConfig,
            visionModel: LlmConfig.loadSummaryVisionModel(),
          );
          try {
            inlineImages ??= await ArticleVisualContextService.loadInlineImages(
              article.entryId,
              visualContext.imageUrls,
              operation: operation,
            );
            operation.ensureCurrent();
            final visionParsed = await _requestJson(
              apiKey: apiKey,
              articleId: article.entryId,
              attempt: attempt,
              operation: operation,
              config: visionConfig,
              businessPrompt: systemPrompt,
              protocol: LlmMultimodalProtocol.summaryVision,
              messages: LlmMultimodalProtocol.visionMessages(
                protocol: LlmMultimodalProtocol.summaryVision,
                businessPrompt: systemPrompt,
                articlePayload: articlePayload,
                imageUrls: inlineImages,
              ),
            );
            operation.ensureCurrent();
            finalSummary = _summaryFromJson(visionParsed);
          } catch (error) {
            if (!operation.isCurrent) {
              rethrow;
            }
            if (LlmFailurePolicy.classify(error) == null &&
                attempt < totalAttempts) {
              rethrow;
            }
            debugPrint(
              '[Summary] Vision fallback failed for ${article.entryId}; '
              'using the text-only result.',
            );
          }
        }

        final record = SummaryRecord(
          status: SummaryStatus.done,
          summaryText: finalSummary,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );
        await _writeCompletedRecord(
          article,
          record,
          operation: operation,
          deferRelationTail: deferRelationTail,
        );
        return record;
      } catch (e) {
        if (!operation.isCurrent) {
          rethrow;
        }
        final failure = LlmFailurePolicy.classify(e);
        if (failure != null) {
          await LlmAutoRetryBlockService.block(
            LlmTaskType.summary,
            article.entryId,
            failure,
          );
        }
        if (failure == null && attempt < totalAttempts) {
          debugPrint(
            '[Summary] Attempt $attempt failed for ${article.entryId}, retrying in 1s...',
          );
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }

        final failureRecord = SummaryRecord(
          status: SummaryStatus.error,
          errorMessage: LlmFailurePolicy.displayMessage(e),
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );
        final stored = previous != null && previous.isSummarized
            ? previous.copyWith(
                errorMessage: failureRecord.errorMessage,
                updatedAt: failureRecord.updatedAt,
              )
            : failureRecord;
        _writeRecord(article.entryId, stored, operation: operation);
        return failureRecord;
      }
    }

    return SummaryRecord(
      status: SummaryStatus.error,
      errorMessage: '重试次数已用尽',
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
  }

  static Future<Map<String, dynamic>> _requestJson({
    required String apiKey,
    required String articleId,
    required int attempt,
    required LlmOperation operation,
    required LlmConfig config,
    required String businessPrompt,
    required String protocol,
    required List<Map<String, dynamic>> messages,
  }) async {
    final trace = LlmRequestTrace(
      task: LlmTaskType.summary,
      config: config,
      prompt: LlmMultimodalProtocol.tracePrompt(protocol, businessPrompt),
      articleId: articleId,
      attempt: attempt,
    );

    try {
      final response = await _client.send(
        trace: trace,
        apiKey: apiKey,
        messages: messages,
        postOverride: debugPostOverride,
      );
      operation.ensureCurrent();

      final content = _extractMessageContent(response);
      if (content == null || content.trim().isEmpty) {
        throw StateError('DeepSeek returned an empty summary result');
      }

      final parsed =
          jsonDecode(normalizeLlmJson(content)) as Map<String, dynamic>;
      await trace.complete();
      return parsed;
    } catch (error) {
      await trace.fail(error);
      rethrow;
    }
  }

  static String _summaryFromJson(Map<String, dynamic> parsed) {
    final summary = (parsed['summary'] ?? '').toString().trim();
    if (summary.isEmpty) {
      throw StateError('DeepSeek summary result missing summary field');
    }
    return summary;
  }

  static void deleteSummary(String entryId) {
    ensureHydrated();
    _records.remove(entryId);
    _records.notifyChanged(entryId);
    GStorage.summaries.delete(entryId);
  }

  static void resetForAccountChange() {
    _hydrated = false;
    _records.reset();
  }

  static void _writeRecord(
    String entryId,
    SummaryRecord record, {
    required LlmOperation operation,
  }) {
    if (!operation.isCurrent) {
      return;
    }
    ensureHydrated();
    _records.set(entryId, record);
    GStorage.summaries.put(entryId, record.toJson());
  }

  static Future<void> _writeCompletedRecord(
    ArticleModel article,
    SummaryRecord record, {
    required LlmOperation operation,
    required bool deferRelationTail,
  }) async {
    if (!operation.isCurrent) return;
    ensureHydrated();
    _records.set(article.entryId, record);
    await GStorage.summaries.put(article.entryId, record.toJson());
    if (!operation.isCurrent) return;
    try {
      await ArticleRelationService.onSummaryCompleted(article, record);
      if (operation.isCurrent && !deferRelationTail) {
        ArticleRelationService.notifySummaryQueueIdle();
      }
    } catch (error) {
      // 关系建立是摘要之上的增益功能；其存储异常不能把已成功的摘要改判为失败。
      debugPrint('[ArticleRelation] summary enqueue failed: $error');
    }
  }

  static String? _extractMessageContent(dynamic data) {
    if (data is! Map) return null;
    final choices = data['choices'] as List<dynamic>?;
    if (choices == null || choices.isEmpty) return null;
    final firstChoice = choices.first as Map<String, dynamic>?;
    if (firstChoice == null) return null;
    final message = firstChoice['message'];
    if (message is! Map) return null;
    return message['content'] as String?;
  }
}

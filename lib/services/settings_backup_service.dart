import 'dart:convert';

import 'package:flutter/services.dart';

import '../common/constants/constants.dart';
import '../models/folo_account_profile.dart';
import '../utils/storage.dart';
import 'account_service.dart';
import 'article_relation_prompt_service.dart';
import 'article_relation_service.dart';
import 'article_relation_worker.dart';
import 'feed_automation.dart';
import 'feed_silent_settings_service.dart';
import 'llm_config.dart';
import 'summary_service.dart';
import 'translation_service.dart';

class SettingsBackupSummary {
  final int settingCount;
  final int feedPreferenceCount;
  final bool hasFoloCredentials;
  final bool hasDeepseekApiKey;

  const SettingsBackupSummary({
    required this.settingCount,
    required this.feedPreferenceCount,
    required this.hasFoloCredentials,
    required this.hasDeepseekApiKey,
  });

  bool get containsSensitiveData => hasFoloCredentials || hasDeepseekApiKey;
}

class SettingsBackupPayload {
  const SettingsBackupPayload({required this.settings, required this.summary});

  final Map<String, dynamic> settings;
  final SettingsBackupSummary summary;

  String? get sessionToken => settings[StorageKeys.sessionToken] as String?;
}

abstract final class SettingsBackupService {
  static const String backupType = 'fourier_settings';
  // Existing Auto Folo exports are the supported migration path after the
  // application identifiers change to Fourier.
  static const Set<String> _supportedBackupTypes = {
    backupType,
    'auto_folo_settings',
  };
  static const int currentVersion = 1;

  static const _deepseekApiKey = StorageKeys.deepseekApiKey;
  static const _autoRetryMaxCount = 'auto_retry_max_count';
  static const _translationPrompt = 'translation_prompt';
  static const _summaryPrompt = 'summary_prompt';
  static const _filterPrompt = 'filter_prompt';
  static const _relationPrompt = 'relation_prompt';

  static const _llmPrefixes = [
    'llm_translate_',
    'llm_summary_',
    'llm_filter_',
    'llm_relation_',
  ];
  static final _feedPreferencePrefixes = [
    FeedSilentSettingsService.silentKeyPrefix,
    for (final feature in FeedAutomation.values) feature.keyPrefix,
  ];

  static const _fixedKeys = {
    StorageKeys.sessionToken,
    StorageKeys.readSyncWindowDays,
    StorageKeys.appearanceMode,
    StorageKeys.badgeStrategy,
    StorageKeys.articleContentMaxWidth,
    StorageKeys.relatedArticlesPreviewCount,
    StorageKeys.macosMaxFlingVelocity,
    StorageKeys.articleRelationEnabled,
    _deepseekApiKey,
    _autoRetryMaxCount,
    _translationPrompt,
    _summaryPrompt,
    _filterPrompt,
    _relationPrompt,
  };

  static const _stringKeys = {
    StorageKeys.sessionToken,
    StorageKeys.appearanceMode,
    StorageKeys.badgeStrategy,
    _deepseekApiKey,
    _translationPrompt,
    _summaryPrompt,
    _filterPrompt,
    _relationPrompt,
  };

  static const _intKeys = {
    StorageKeys.readSyncWindowDays,
    StorageKeys.articleContentMaxWidth,
    StorageKeys.relatedArticlesPreviewCount,
    StorageKeys.macosMaxFlingVelocity,
    _autoRetryMaxCount,
  };

  static const _boolKeys = {StorageKeys.articleRelationEnabled};

  static Future<SettingsBackupSummary> exportToClipboard() async {
    final settings = exportSettings();
    final payload = {
      'type': backupType,
      'version': currentVersion,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'settings': settings,
    };
    const encoder = JsonEncoder.withIndent('  ');
    await Clipboard.setData(ClipboardData(text: encoder.convert(payload)));
    return summarize(settings);
  }

  static Map<String, dynamic> exportSettings() {
    if (GStorage.accountChange.pending) {
      throw StateError('账号切换尚未完成，请稍后再导出');
    }
    final settings = <String, dynamic>{};
    for (final rawKey in GStorage.setting.keys) {
      if (rawKey is! String || !_isManagedKey(rawKey)) continue;
      final value = GStorage.setting.get(rawKey);
      if (_isJsonPrimitive(value)) {
        settings[rawKey] = rawKey.endsWith('model') && value is String
            ? LlmConfig.canonicalModelName(value)
            : value;
      }
    }
    return settings;
  }

  static Future<SettingsBackupPayload> readFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) {
      throw const FormatException('剪贴板没有可导入的配置 JSON');
    }
    return parseJson(text);
  }

  static Future<SettingsBackupSummary> importFromJson(String text) async {
    final payload = parseJson(text);
    await applyPayload(payload);
    return payload.summary;
  }

  static SettingsBackupPayload parseJson(String text) {
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw const FormatException('配置 JSON 顶层必须是对象');
    }

    if (!_supportedBackupTypes.contains(decoded['type'])) {
      throw const FormatException('不是 Fourier 设置备份');
    }

    final version = decoded['version'];
    if (version is! int || version < 1 || version > currentVersion) {
      throw FormatException('不支持的配置版本：$version');
    }

    final rawSettings = decoded['settings'];
    if (rawSettings is! Map) {
      throw const FormatException('配置 JSON 缺少 settings 对象');
    }

    final settings = <String, dynamic>{};
    for (final entry in rawSettings.entries) {
      final key = entry.key;
      if (key is! String || !_isManagedKey(key)) continue;
      // Hive encodes a string key's UTF-8 length in a single byte.
      if (utf8.encode(key).length > 255) {
        throw const FormatException('配置项名称超过 255 字节');
      }
      settings[key] = _normalizeValue(key, entry.value);
    }

    final rawGroups = settings[FeedSilentSettingsService.groupsKey];
    final groupIds = rawGroups is String
        ? FeedSilentSettingsService.parseGroupsJson(rawGroups)
              .map((group) => group.id)
              .toSet()
        : const <String>{};
    settings.removeWhere(
      (key, value) =>
          key.startsWith(FeedSilentSettingsService.assignmentKeyPrefix) &&
          (!groupIds.contains(value) ||
              settings['${FeedSilentSettingsService.silentKeyPrefix}'
                      '${key.substring(FeedSilentSettingsService.assignmentKeyPrefix.length)}'] !=
                  true),
    );

    return SettingsBackupPayload(
      settings: settings,
      summary: summarize(settings),
    );
  }

  static Future<void> applyPayload(
    SettingsBackupPayload payload, {
    AccountService? account,
    FoloAccountProfile? profile,
  }) async {
    final relationWasEnabled = ArticleRelationService.isEnabled;
    final settings = payload.settings;
    final keysToDelete = [
      for (final key in GStorage.setting.keys.whereType<String>())
        if (!settings.containsKey(key) &&
            (_isManagedKey(key) || _isLegacyCredentialKey(key)))
          key,
    ];
    Future<void> persist() async {
      await GStorage.setting.putAll(settings);
      await GStorage.setting.deleteAll(keysToDelete);
      await ArticleRelationPromptService.migrateLegacyDefaultPrompt();
    }

    if (account != null) {
      await account.applyAccountChange(
        nextSessionToken: payload.sessionToken,
        nextProfile: profile,
        rollbackKeys: [...settings.keys, ...keysToDelete],
        persist: persist,
      );
    } else {
      final current = GStorage.setting.get(StorageKeys.sessionToken) as String?;
      if ((current?.trim() ?? '') != (payload.sessionToken ?? '') ||
          GStorage.accountChange.pending) {
        throw StateError('切换账号时必须通过账号管理器导入配置');
      }
      await persist();
    }
    // In particular, disabling relations may delete a pending batch. Do not
    // notify workers while an account switch can still roll back.
    _notifyPreferenceChanges(keysToDelete, settings);
    _refreshRuntimeCaches();
    await ArticleRelationWorker.applyStoredEnabledSetting(relationWasEnabled);
  }

  static SettingsBackupSummary summarize(Map<String, dynamic> settings) {
    final feedPreferenceCount = settings.keys
        .where((key) => _startsWithAny(key, _feedPreferencePrefixes))
        .length;
    final hasFoloCredentials =
        (settings[StorageKeys.sessionToken] as String?)?.isNotEmpty == true;
    final hasDeepseekApiKey =
        (settings[_deepseekApiKey] as String?)?.isNotEmpty == true;

    return SettingsBackupSummary(
      settingCount: settings.length,
      feedPreferenceCount: feedPreferenceCount,
      hasFoloCredentials: hasFoloCredentials,
      hasDeepseekApiKey: hasDeepseekApiKey,
    );
  }

  static void _notifyPreferenceChanges(
    List<String> keysToDelete,
    Map<String, dynamic> settings,
  ) {
    if (_changesPrefix(
      keysToDelete,
      settings,
      FeedSilentSettingsService.silentKeyPrefix,
    )) {
      FeedSilentSettingsService.version.value++;
    }
    for (final feature in FeedAutomation.values) {
      if (_changesPrefix(keysToDelete, settings, feature.keyPrefix)) {
        feature.version.value++;
      }
    }
  }

  static void _refreshRuntimeCaches() {
    final apiKey = GStorage.setting.get(_deepseekApiKey) as String?;
    TranslationService.setApiKey(apiKey ?? '');
    SummaryService.setApiKey(apiKey ?? '');
  }

  static bool _isManagedKey(String key) {
    return _fixedKeys.contains(key) ||
        _startsWithAny(key, _llmPrefixes) ||
        _startsWithAny(key, _feedPreferencePrefixes);
  }

  static bool _isLegacyCredentialKey(String key) =>
      key == StorageKeys.clientId || key == StorageKeys.sessionId;

  static bool _startsWithAny(String key, List<String> prefixes) {
    return prefixes.any(key.startsWith);
  }

  static bool _changesPrefix(
    List<String> deletedKeys,
    Map<String, dynamic> importedSettings,
    String prefix,
  ) {
    return deletedKeys.any((key) => key.startsWith(prefix)) ||
        importedSettings.keys.any((key) => key.startsWith(prefix));
  }

  static bool _isJsonPrimitive(Object? value) {
    return value == null || value is String || value is num || value is bool;
  }

  static dynamic _normalizeValue(String key, Object? value) {
    if (key == StorageKeys.sessionToken && value is String) {
      return value.trim();
    }
    if (key == StorageKeys.appearanceMode) {
      if (value == 'system' || value == 'light' || value == 'dark') {
        return value;
      }
      throw FormatException('$key 必须是 system、light 或 dark');
    }

    if (LlmConfig.isVisionModelSettingKey(key)) {
      if (value is! String) throw FormatException('$key 必须是字符串');
      final canonical = LlmConfig.canonicalModelName(value);
      if (!LlmConfig.isSupportedVisionModel(canonical)) {
        throw FormatException('$key 包含不支持的视觉模型：$value');
      }
      return canonical;
    }

    if (key == FeedSilentSettingsService.groupsKey ||
        key.startsWith(FeedSilentSettingsService.assignmentKeyPrefix)) {
      if (value is String) return value;
      throw FormatException('$key 必须是字符串');
    }

    if (_stringKeys.contains(key) ||
        key.endsWith('model') ||
        key.endsWith('reasoning_effort')) {
      if (value is String) {
        return key.endsWith('model')
            ? LlmConfig.canonicalModelName(value)
            : value;
      }
      throw FormatException('$key 必须是字符串');
    }

    if (key == StorageKeys.relatedArticlesPreviewCount) {
      if (value is num &&
          value.isFinite &&
          value == value.roundToDouble() &&
          value >= 1) {
        return value.toInt();
      }
      throw const FormatException('相关文章默认展示条数必须是大于等于 1 的整数');
    }

    if (_intKeys.contains(key) ||
        key.endsWith('max_tokens') ||
        key.endsWith('concurrency')) {
      if (value is int) return value;
      if (value is num && value == value.roundToDouble()) {
        return value.toInt();
      }
      throw FormatException('$key 必须是整数');
    }

    if (key.endsWith('temperature')) {
      if (value is num) return value.toDouble();
      throw FormatException('$key 必须是数字');
    }

    if (_boolKeys.contains(key) ||
        key.endsWith('thinking') ||
        _startsWithAny(key, _feedPreferencePrefixes)) {
      if (value is bool) return value;
      throw FormatException('$key 必须是布尔值');
    }

    throw FormatException('不支持的配置项：$key');
  }
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'package:fourier/common/constants/constants.dart';
import 'package:fourier/services/llm_config.dart';
import 'package:fourier/services/settings_backup_service.dart';
import 'package:fourier/utils/storage.dart';

void main() {
  group('SettingsBackupService.summarize', () {
    test('treats a session token as complete Folo credentials', () {
      final summary = SettingsBackupService.summarize({
        StorageKeys.sessionToken: 'token',
      });

      expect(summary.hasFoloCredentials, isTrue);
      expect(summary.containsSensitiveData, isTrue);
    });

    test('does not treat legacy client and session ids as credentials', () {
      final summary = SettingsBackupService.summarize({
        StorageKeys.clientId: 'client',
        StorageKeys.sessionId: 'session',
      });

      expect(summary.hasFoloCredentials, isFalse);
      expect(summary.containsSensitiveData, isFalse);
    });
  });

  group('SettingsBackupService.parseJson', () {
    test('rejects a managed key that would overflow the Hive byte count', () {
      final feedId = '源' * 80;
      final key = 'feed_auto_translate_$feedId';
      expect(
        () => SettingsBackupService.parseJson(
          '{"type":"fourier_settings","version":1,"settings":{"$key":true}}',
        ),
        throwsFormatException,
      );
    });

    test('accepts a Fourier backup', () {
      final payload = SettingsBackupService.parseJson('''
{
  "type": "fourier_settings",
  "version": 1,
  "settings": {
    "session_token": "existing-token",
    "summary_prompt": "prompt",
    "client_id": "legacy-client"
  }
}
''');

      expect(payload.sessionToken, 'existing-token');
      expect(payload.settings['summary_prompt'], 'prompt');
      expect(payload.settings, isNot(contains(StorageKeys.clientId)));
      expect(payload.summary.hasFoloCredentials, isTrue);
    });

    test('keeps the configurable relation prompt', () {
      final payload = SettingsBackupService.parseJson('''
{
  "type": "fourier_settings",
  "version": 1,
  "settings": {"relation_prompt": "relation rules"}
}
''');

      expect(payload.settings['relation_prompt'], 'relation rules');
    });

    test('keeps the relation feature toggle as a boolean', () {
      final payload = SettingsBackupService.parseJson('''
{
  "type": "fourier_settings",
  "version": 1,
  "settings": {"article_relation_enabled": true}
}
''');

      expect(payload.settings[StorageKeys.articleRelationEnabled], isTrue);
    });

    test('keeps valid silent group definitions and assignments', () {
      final payload = SettingsBackupService.parseJson(r'''
{
  "type": "fourier_settings",
  "version": 1,
  "settings": {
    "feed_silent_feed-a": true,
    "feed_silent_groups_v1": "[{\"id\":\"group-a\",\"name\":\"技术资料\"}]",
    "feed_silent_group_assignment_feed-a": "group-a"
  }
}
''');

      expect(payload.settings['feed_silent_feed-a'], isTrue);
      expect(
        payload.settings['feed_silent_group_assignment_feed-a'],
        'group-a',
      );
    });

    test('drops an assignment to a missing silent group', () {
      final payload = SettingsBackupService.parseJson(r'''
{
  "type": "fourier_settings",
  "version": 1,
  "settings": {
    "feed_silent_feed-a": true,
    "feed_silent_group_assignment_feed-a": "missing"
  }
}
''');

      expect(payload.settings['feed_silent_feed-a'], isTrue);
      expect(
        payload.settings,
        isNot(contains('feed_silent_group_assignment_feed-a')),
      );
    });

    test('migrates retired summary and filter vision aliases', () {
      final payload = SettingsBackupService.parseJson('''
{
  "type": "fourier_settings",
  "version": 1,
  "settings": {
    "llm_summary_vision_model": "deepseek-v4-flash-vision-exp",
    "llm_filter_vision_model": "deepseek-v4-flash-vision-exp"
  }
}
''');

      expect(
        payload.settings['llm_summary_vision_model'],
        LlmConfig.flashModel,
      );
      expect(payload.settings['llm_filter_vision_model'], LlmConfig.flashModel);
    });

    test('migrates retired text model aliases without changing custom IDs', () {
      final payload = SettingsBackupService.parseJson('''
{
  "type": "fourier_settings",
  "version": 1,
  "settings": {
    "llm_summary_model": "deepseek-v4-flash",
    "llm_translate_model": "custom-model"
  }
}
''');

      expect(payload.settings['llm_summary_model'], LlmConfig.flashModel);
      expect(payload.settings['llm_translate_model'], 'custom-model');
    });

    test('rejects unsupported vision models', () {
      expect(
        () => SettingsBackupService.parseJson('''
{
  "type": "fourier_settings",
  "version": 1,
  "settings": {"llm_summary_vision_model": "unknown-vision-model"}
}
'''),
        throwsFormatException,
      );
    });

    test('keeps an Auto Folo version 1 session token for migration', () {
      final payload = SettingsBackupService.parseJson('''
{
  "type": "auto_folo_settings",
  "version": 1,
  "settings": {
    "session_token": "legacy-token",
    "summary_prompt": "legacy-prompt"
  }
}
''');

      expect(payload.sessionToken, 'legacy-token');
      expect(payload.settings['summary_prompt'], 'legacy-prompt');
    });

    test('rejects unsupported backup versions before applying settings', () {
      expect(
        () => SettingsBackupService.parseJson('''
{"type":"fourier_settings","version":2,"settings":{}}
'''),
        throwsFormatException,
      );
    });
  });

  group('SettingsBackupService.exportSettings', () {
    late Directory tempDir;

    setUpAll(() async {
      tempDir = await Directory.systemTemp.createTemp(
        'fourier_settings_backup_test_',
      );
      Hive.init(tempDir.path);
      GStorage.setting = await Hive.openBox('setting');
    });

    setUp(() => GStorage.setting.clear());

    tearDownAll(() async {
      await GStorage.setting.close();
      await tempDir.delete(recursive: true);
    });

    test('exports retired model aliases using the canonical name', () async {
      await GStorage.setting.putAll({
        'llm_summary_model': 'deepseek-v4-flash',
        'llm_summary_vision_model': 'deepseek-v4-flash-vision-exp',
      });

      final settings = SettingsBackupService.exportSettings();

      expect(settings['llm_summary_model'], LlmConfig.flashModel);
      expect(settings['llm_summary_vision_model'], LlmConfig.flashModel);
    });
  });
}

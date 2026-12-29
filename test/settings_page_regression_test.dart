import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/common/constants/constants.dart';
import 'package:fourier/common/widgets/app_glass.dart';
import 'package:fourier/pages/settings/settings_page.dart';
import 'package:fourier/services/account_service.dart';
import 'package:fourier/services/llm_config.dart';
import 'package:fourier/services/settings_backup_service.dart';
import 'package:fourier/utils/storage.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';

import 'support/feedback_test_helper.dart';
import 'support/hive_test_helper.dart';

// Delay a model write while letting the import use the same underlying box.
class _DelayedModelWrite extends Fake implements Box<dynamic> {
  _DelayedModelWrite(this.store);
  final Box<dynamic> store;
  final release = Completer<void>();
  bool started = false;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      store.get(key, defaultValue: defaultValue);

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    started = true;
    await release.future;
    await store.putAll(entries);
  }
}

Future<void> _openSettings(WidgetTester tester) async {
  Get.put(AccountService());
  tester.view.physicalSize = const Size(1100, 690);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      builder: FlutterSmartDialog.init(),
      navigatorObservers: [FlutterSmartDialog.observer],
      home: const SettingsPage(),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() async {
    await HiveTestHelper.setUp();
    // Keep writes on the widget test's clock instead of waiting for file I/O.
    await GStorage.setting.close();
    GStorage.setting = await Hive.openBox('setting', bytes: Uint8List(0));
  });
  tearDown(() async {
    Get.reset();
    await HiveTestHelper.tearDown();
  });

  testWidgets('macOS sidebar reaches sections after expanding a model', (
    tester,
  ) async {
    await _openSettings(tester);
    expect(find.text('桌面角标显示规则'), findsNothing);
    expect(find.text('应用角标'), findsNothing);
    expect(find.textContaining('new/history'), findsNothing);
    expect(find.textContaining('article_group_ids'), findsWidgets);

    await tester.tap(find.text('AI 参数'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('摘要 LLM 参数'));
    await tester.pumpAndSettle();
    final about = find.text('关于').first;
    await tester.ensureVisible(about);
    await tester.pumpAndSettle();
    await tester.tap(about);
    await tester.pumpAndSettle();
    expect(find.text('开源许可证').hitTestable(), findsOneWidget);

    final auth = find.text('认证');
    await tester.ensureVisible(auth);
    await tester.pumpAndSettle();
    await tester.tap(auth);
    await tester.pumpAndSettle();
    expect(find.text('使用浏览器登录 Folo').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isMacOS);

  testWidgets(
    'integer preferences save inclusive bounds and restore invalid edits',
    (tester) async {
      await _openSettings(tester);
      for (final (label, key, valid, invalid) in [
        ('已读拉取窗口（天）', StorageKeys.readSyncWindowDays, 1, 0),
        ('相关文章默认展示条数', StorageKeys.relatedArticlesPreviewCount, 1, 0),
        ('正文最大宽度（px）', StorageKeys.articleContentMaxWidth, 480, 479),
        ('正文最大宽度（px）', StorageKeys.articleContentMaxWidth, 1200, 1201),
        ('macOS 滚动惯性上限', StorageKeys.macosMaxFlingVelocity, 1000, 999),
        ('macOS 滚动惯性上限', StorageKeys.macosMaxFlingVelocity, 8000, 8001),
      ]) {
        final field = tester.widget<AppGlassTextField>(
          find.byWidgetPredicate(
            (widget) => widget is AppGlassTextField && widget.label == label,
          ),
        );
        field.controller!.text = '$valid';
        field.onFieldSubmitted!('$valid');
        await tester.pump();
        expect(GStorage.setting.get(key), valid);
        field.controller!.text = '$invalid';
        field.onFieldSubmitted!('$invalid');
        await tester.pumpAndSettle();
        expect(field.controller!.text, '$valid');
        expect(GStorage.setting.get(key), valid);
        await dismissFeedback(tester);
      }
      await tester.pumpWidget(const SizedBox());
    },
    skip: !Platform.isMacOS,
  );

  testWidgets('import reloads mounted prompts and independent model editors', (
    tester,
  ) async {
    await GStorage.setting.putAll({
      'summary_prompt': 'original summary prompt',
      'llm_translate_concurrency': 5,
    });
    await _openSettings(tester);
    expect(find.text('original summary prompt'), findsOneWidget);
    expect(find.text('${LlmConfig.flashModel}  |  并发 5'), findsOneWidget);

    final pending = _DelayedModelWrite(GStorage.setting);
    GStorage.setting = pending;
    try {
      final concurrency = tester.widget<AppGlassTextField>(
        find
            .byWidgetPredicate(
              (widget) => widget is AppGlassTextField && widget.label == '并发数',
            )
            .first,
      );
      concurrency.controller!.text = '8';
      concurrency.onFieldSubmitted!('8');
      await tester.pump();
      expect(pending.started, isTrue);
    } finally {
      GStorage.setting = pending.store;
    }

    final backup = jsonEncode({
      'type': SettingsBackupService.backupType,
      'version': SettingsBackupService.currentVersion,
      'settings': {
        StorageKeys.sessionToken: '   ',
        'summary_prompt': 'imported summary prompt',
        'relation_prompt': 'imported relation prompt',
        'llm_translate_concurrency': 23,
        'llm_summary_concurrency': 27,
        'llm_relation_concurrency': 7,
      },
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async =>
          call.method == 'Clipboard.getData' ? {'text': backup} : null,
    );
    await tester.tap(find.text('从剪贴板导入'));
    await tester.pumpAndSettle();
    expect(find.textContaining('文章缓存、已读历史、摘要和翻译结果不会被导入'), findsOneWidget);
    expect(
      find.textContaining('更换登录凭据或移除当前登录时，会清除本机现有的文章、阅读历史、摘要、翻译和媒体缓存'),
      findsOneWidget,
    );
    await tester.tap(find.text('从剪贴板导入').last);
    await tester.pumpAndSettle();
    expect(find.text('配置已导入'), findsNothing);
    expect(LlmConfig.loadTranslate().concurrency, 5);
    pending.release.complete();
    await tester.pumpAndSettle();
    expect(find.text('配置已导入'), findsOneWidget);
    expect(LlmConfig.loadTranslate().concurrency, 23);
    expect(AccountService.instance.isLoggedIn.value, isFalse);
    expect(find.text('original summary prompt'), findsNothing);
    expect(find.text('imported summary prompt'), findsOneWidget);
    expect(find.text('imported relation prompt'), findsOneWidget);
    for (final count in [23, 27, 1]) {
      expect(
        find.text('${LlmConfig.flashModel}  |  并发 $count'),
        findsOneWidget,
      );
    }
    await dismissFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isMacOS);

  testWidgets('leaving settings while clipboard import is pending is safe', (
    tester,
  ) async {
    await _openSettings(tester);
    final clipboard = Completer<Map<String, String>>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async =>
          call.method == 'Clipboard.getData' ? clipboard.future : null,
    );
    await tester.tap(find.text('从剪贴板导入'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从剪贴板导入').last);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    clipboard.complete({
      'text': jsonEncode({
        'type': SettingsBackupService.backupType,
        'version': SettingsBackupService.currentVersion,
        'settings': {'summary_prompt': 'persist after disposal'},
      }),
    });
    await tester.pumpAndSettle();
    expect(GStorage.setting.get('summary_prompt'), 'persist after disposal');
    expect(tester.takeException(), isNull);
  }, skip: !Platform.isMacOS);
}

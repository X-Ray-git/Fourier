import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/pages/settings/widgets/android_badge_setting.dart';
import 'package:fourier/pages/settings/widgets/android_update_dialog.dart';
import 'package:fourier/services/app_update_service.dart';
import 'package:permission_handler/permission_handler.dart';

import 'support/feedback_test_helper.dart';

void main() {
  testWidgets('badges request notifications only on active user selections', (
    tester,
  ) async {
    const channel = MethodChannel('flutter.baseflow.com/permissions/methods');
    final requests = <MethodCall>[];
    var status = PermissionStatus.granted;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      requests.add(call);
      return {Permission.notification.value: status.index};
    });

    final changes = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        builder: FlutterSmartDialog.init(),
        navigatorObservers: [FlutterSmartDialog.observer],
        home: Scaffold(
          body: AndroidBadgeSetting(
            value: 'unread_count',
            onChanged: changes.add,
          ),
        ),
      ),
    );

    Future<void> select(String option) async {
      await tester.tap(find.text('显示未读数量'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(option).last);
      await tester.pumpAndSettle();
    }

    expect(requests, isEmpty);
    await select('关闭角标');
    expect(requests, isEmpty);
    expect(changes, ['off']);

    await select('显示未读数量');
    expect(changes.last, 'unread_count');
    expect(requests.single.method, 'requestPermissions');
    expect(requests.single.arguments, [Permission.notification.value]);
    expect(find.text('未获得通知权限'), findsNothing);

    status = PermissionStatus.permanentlyDenied;
    await select('仅显示红点');
    expect(changes.last, 'dot_only');
    expect(requests.map((request) => request.method), [
      'requestPermissions',
      'requestPermissions',
    ]);
    expect(find.text('未获得通知权限'), findsOneWidget);
    await dismissFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('installer handoff restores progress, retry and back controls', (
    tester,
  ) async {
    final handoff = Completer<bool>();
    final release = AppUpdateRelease(
      version: '2.0.0',
      name: 'Test',
      notes: 'Test notes',
      publishedAt: null,
      asset: AppUpdateAsset(
        name: 'test.apk',
        size: 10,
        sha256: '',
        downloadUrl: Uri.parse('https://example.invalid/test.apk'),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AndroidUpdateDialog(
            release: release,
            downloadAndInstall: (_, {required onProgress, cancelToken}) {
              onProgress(5, 10);
              return handoff.future;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.text('下载并安装'));
    await tester.pump();
    expect(find.text('正在下载 50%'), findsOneWidget);
    expect(find.text('取消下载'), findsOneWidget);
    expect(tester.widget<PopScope>(find.byType(PopScope)).canPop, isFalse);

    handoff.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('稍后'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.widget<PopScope>(find.byType(PopScope)).canPop, isTrue);
    final button = find.ancestor(
      of: find.text('下载并安装'),
      matching: find.bySubtype<FilledButton>(),
    );
    expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
  });
}

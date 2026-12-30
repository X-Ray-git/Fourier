import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/http/init.dart';
import 'package:fourier/pages/settings/task_center_page.dart';
import 'package:fourier/services/account_session_guard.dart';
import 'package:fourier/services/folo_request_metadata.dart';
import 'package:fourier/services/read_sync_service.dart';
import 'package:fourier/utils/storage.dart';
import 'package:hive/hive.dart';

import 'support/feedback_test_helper.dart';
import 'support/hive_test_helper.dart';

class _ReadAdapter implements HttpClientAdapter {
  int attempts = 0;
  bool fail = true;
  bool invalidate = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    attempts++;
    if (invalidate) AccountSessionGuard.invalidate();
    return ResponseBody.fromString(
      fail ? '{"code":1}' : '{"code":0}',
      fail ? 503 : 200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late _ReadAdapter adapter;
  var initialized = false;
  setUp(() async {
    await HiveTestHelper.setUp();
    await GStorage.localCache.close();
    await GStorage.analysisEvents.close();
    GStorage.localCache = await Hive.openBox('localCache', bytes: Uint8List(0));
    GStorage.analysisEvents = await Hive.openBox(
      'analysisEvents',
      bytes: Uint8List(0),
    );
    if (!initialized) {
      await FoloRequestMetadata.init();
      initialized = true;
    }
    adapter = _ReadAdapter();
    Request.dio.interceptors.clear();
    Request.dio.httpClientAdapter = adapter;
    ReadSyncService.enqueue('test-article', isInbox: false);
  });
  tearDown(HiveTestHelper.tearDown);

  Future<void> tapSync(WidgetTester tester) async {
    final button = find.text('同步已读');
    // Top alignment places the label under the mobile app bar after scrolling.
    await Scrollable.ensureVisible(tester.element(button), alignment: 0.5);
    await tester.pumpAndSettle();
    expect(button.hitTestable(), findsOneWidget);
    await tester.tap(button);
  }

  Future<void> openAndSync(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: FlutterSmartDialog.init(),
        navigatorObservers: [FlutterSmartDialog.observer],
        home: const TaskCenterPage(),
      ),
    );
    await tester.pumpAndSettle();
    await tapSync(tester);
    await tester.pump();
  }

  testWidgets('read sync reports retained items until a retry succeeds', (
    tester,
  ) async {
    await openAndSync(tester);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(adapter.attempts, 3);
    expect(find.text('已读同步完成'), findsNothing);
    expect(find.text('还有 1 篇文章待同步，请稍后重试'), findsOneWidget);
    await dismissFeedback(tester);

    adapter.fail = false;
    await tapSync(tester);
    await tester.pumpAndSettle();
    expect(adapter.attempts, 4);
    expect(find.text('已读同步完成'), findsOneWidget);
    expect(find.text('已读同步队列为空'), findsOneWidget);
    await dismissFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('account switch suppresses the previous read sync result', (
    tester,
  ) async {
    adapter.invalidate = true;
    await openAndSync(tester);
    await tester.pumpAndSettle();
    expect(adapter.attempts, 1);
    expect(find.text('已读同步完成'), findsNothing);
    expect(find.text('已读同步未完成'), findsNothing);
    expect(find.text('同步已读'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}

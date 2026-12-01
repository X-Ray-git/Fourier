import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/common/widgets/diagnostic_overlay_marker.dart';
import 'package:fourier/common/widgets/feedback_toast.dart';
import 'package:fourier/main.dart' show FourierApp;

Future<void> _openReader(WidgetTester tester) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: FourierApp.dialogBuilder,
      navigatorObservers: [FlutterSmartDialog.observer],
      home: const Scaffold(body: Text('Reader')),
    ),
  );
  await tester.pumpAndSettle();
  AppFeedback.success('已刷新', '');
  await tester.pump();
  expect(find.text('已刷新'), findsOneWidget);
  expect(Material.maybeOf(tester.element(find.text('已刷新'))), isNotNull);
}

Future<void> _advanceFrames(
  WidgetTester tester,
  int milliseconds, {
  VoidCallback? observe,
}) async {
  for (var elapsed = 0; elapsed < milliseconds; elapsed += 10) {
    await tester.pump(const Duration(milliseconds: 10));
    observe?.call();
  }
}

void main() {
  for (final (interval, firstFrameDelay) in [
    (3100, 0),
    (2090, 0),
    (2250, 0),
    (2250, 200),
  ]) {
    testWidgets('refresh, sync and undo mount once in order '
        '(sync at ${interval}ms, frame delay ${firstFrameDelay}ms)', (
      tester,
    ) async {
      await _openReader(tester);
      final marker = find.byType(DiagnosticOverlayMarker);
      final mounted = <Element>{};
      final shown = <String?>[];
      void observe() {
        final visible = marker.evaluate().toList();
        expect(visible.length, lessThanOrEqualTo(1));
        if (visible.isEmpty || !mounted.add(visible.single)) return;
        final title = find.descendant(of: marker, matching: find.byType(Text));
        shown.add(tester.widget<Text>(title).data);
      }

      observe();
      await _advanceFrames(tester, interval, observe: observe);
      AppFeedback.info('已同步已读', '');
      if (firstFrameDelay > 0) {
        await tester.pump(Duration(milliseconds: firstFrameDelay));
        observe();
      }
      await _advanceFrames(tester, 500, observe: observe);
      AppFeedback.success('已撤销', '');
      await _advanceFrames(tester, 5000, observe: observe);

      expect(shown, ['已刷新', '已同步已读', '已撤销']);
      expect(marker, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a covered sync toast can remount after overlapping refresh', (
    tester,
  ) async {
    await _openReader(tester);
    final overlay = tester.state<OverlayState>(find.byType(Overlay).first);
    await _advanceFrames(tester, 2090);
    AppFeedback.info('已同步已读', '');
    await _advanceFrames(tester, 500);
    expect(find.text('已同步已读'), findsOneWidget);

    final cover = OverlayEntry(
      opaque: true,
      builder: (_) => const ColoredBox(color: Colors.black),
    );
    overlay.insert(cover);
    await tester.pump();
    expect(find.text('已同步已读'), findsNothing);
    cover.remove();
    cover.dispose();
    await tester.pump();
    expect(find.text('已同步已读'), findsOneWidget);
    await _advanceFrames(tester, 3000);
    expect(find.byType(DiagnosticOverlayMarker), findsNothing);
    expect(find.text('Reader'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a visible toast lets the reader receive taps and navigate back',
    (tester) async {
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          builder: FourierApp.dialogBuilder,
          navigatorObservers: [FlutterSmartDialog.observer],
          home: const Scaffold(body: Text('List')),
        ),
      );
      var taps = 0;
      navigator.currentState!.push<void>(
        MaterialPageRoute(
          builder: (_) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => taps++,
            child: const SizedBox.expand(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      AppFeedback.success('已撤销', '');
      await tester.pumpAndSettle();
      await tester.tapAt(tester.getCenter(find.text('已撤销')));
      expect(taps, 1);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('List'), findsOneWidget);
      await _advanceFrames(tester, 2500);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.macOS,
    }),
  );
}

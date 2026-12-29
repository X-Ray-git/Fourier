import 'package:flutter/material.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/common/widgets/loading_widget.dart';
import 'package:fourier/main.dart';

void main() {
  const colors = ColorScheme.dark(
    primary: Colors.cyan,
    onSurface: Colors.amber,
  );
  const duration = Duration(seconds: 1);

  Future<void> pumpReader(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(colorScheme: colors),
        builder: FourierApp.dialogBuilder,
        navigatorObservers: [FlutterSmartDialog.observer],
        home: const Scaffold(body: Text('Reader')),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('Fourier fallback toast uses the app theme and expires', (
    tester,
  ) async {
    await pumpReader(tester);
    SmartDialog.showToast('Saved', displayTime: duration, useAnimation: false);
    await tester.pump();
    final toast = find.text('Saved');
    expect(tester.widget<Text>(toast).style?.color, colors.onSurface);

    await tester.pump(duration);
    await tester.pumpAndSettle();
    expect(toast, findsNothing);
    expect(find.text('Reader'), findsOneWidget);
  });

  testWidgets('Fourier fallback loading uses the app theme and expires', (
    tester,
  ) async {
    await pumpReader(tester);
    SmartDialog.showLoading(
      msg: 'Updating',
      displayTime: duration,
      useAnimation: false,
    );
    await tester.pump();
    expect(find.byType(LoadingWidget), findsOneWidget);
    expect(find.text('Updating'), findsOneWidget);
    final spinner = tester.widget<CircularProgressIndicator>(
      find.byType(CircularProgressIndicator),
    );
    expect(spinner.color, colors.primary);

    await tester.pump(duration);
    await tester.pumpAndSettle();
    expect(find.byType(LoadingWidget), findsNothing);
    expect(find.text('Reader'), findsOneWidget);
  });
}

import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> dismissFeedback(WidgetTester tester) async {
  // Dismissal waits for the overlay's exit animation and a rendered frame.
  final closed = SmartDialog.dismiss(status: SmartStatus.allToast);
  await tester.pumpAndSettle();
  await closed;
}

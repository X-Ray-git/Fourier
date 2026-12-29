import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/services/ui_diagnostic_service.dart';
import 'package:path_provider/path_provider.dart';

Future<(String, List<Map<String, dynamic>>)> readUiLog(
  WidgetTester tester, {
  required int maxPumps,
}) async {
  var flushed = false;
  UiDiagnosticService.flushForTesting().then((_) => flushed = true);
  for (var i = 0; i < maxPumps && !flushed; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  expect(flushed, isTrue);
  final text = (await tester.runAsync(() async {
    final root = await getApplicationSupportDirectory();
    return File('${root.path}/diagnostics/ui.jsonl').readAsString();
  }))!;
  final rows = text
      .split('\n')
      .where((line) => line.isNotEmpty)
      .map((line) => jsonDecode(line) as Map<String, dynamic>)
      .toList();
  return (text, rows);
}

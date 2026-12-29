import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/utils/image_clipboard.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('io.github.xraygit.fourier/image_clipboard');
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  for (final written in [false, true]) {
    test(
      'macOS forwards the image and returns write result $written',
      () async {
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return written;
        });

        final bytes = Uint8List.fromList([0, 128, 255]);
        final result = await ImageClipboard.copyImageToClipboard(bytes);
        expect(calls.single.method, 'copyImage');
        expect(calls.single.arguments, isA<Uint8List>());
        expect(calls.single.arguments, bytes);
        expect(result, written);
      },
      skip: !Platform.isMacOS,
    );
  }
}

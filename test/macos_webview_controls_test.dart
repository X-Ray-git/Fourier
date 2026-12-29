import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/utils/macos_webview_controls.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('io.github.xraygit.fourier/webview_controls');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'macOS 12.0–12.2 can continue inline when fullscreen is unavailable',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        throw PlatformException(code: 'UNAVAILABLE');
      });
      await MacOSWebViewControls.enableElementFullscreen(17);
      expect(calls.single.method, 'enableElementFullscreen');
      expect(calls.single.arguments, {'webViewIdentifier': 17});

      // The official player needs a pause failure to trigger unloading.
      await expectLater(
        MacOSWebViewControls.pauseAllMediaPlayback(17),
        throwsA(
          isA<PlatformException>().having((e) => e.code, 'code', 'UNAVAILABLE'),
        ),
      );
      expect(calls.last.method, 'pauseAllMediaPlayback');
    },
    skip: !Platform.isMacOS,
  );

  test('missing WKWebView still fails player initialization', () async {
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'WEBVIEW_NOT_FOUND');
    });
    await expectLater(
      MacOSWebViewControls.enableElementFullscreen(17),
      throwsA(
        isA<PlatformException>().having(
          (e) => e.code,
          'code',
          'WEBVIEW_NOT_FOUND',
        ),
      ),
    );
  }, skip: !Platform.isMacOS);
}

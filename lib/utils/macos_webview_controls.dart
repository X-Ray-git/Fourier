import 'dart:io';

import 'package:flutter/services.dart';

class MacOSWebViewControls {
  const MacOSWebViewControls._();

  static const _channel = MethodChannel(
    'io.github.xraygit.fourier/webview_controls',
  );

  static Future<void> pauseAllMediaPlayback(int webViewIdentifier) =>
      _invoke('pauseAllMediaPlayback', webViewIdentifier);

  static Future<void> enableElementFullscreen(int webViewIdentifier) async {
    try {
      await _invoke('enableElementFullscreen', webViewIdentifier);
    } on PlatformException catch (error) {
      // macOS 12.0–12.2 supports inline playback but not element fullscreen.
      if (error.code != 'UNAVAILABLE') rethrow;
    }
  }

  static Future<void> _invoke(String method, int webViewIdentifier) async {
    if (!Platform.isMacOS) return;
    await _channel.invokeMethod<void>(method, {
      'webViewIdentifier': webViewIdentifier,
    });
  }
}

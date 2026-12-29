import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../../../services/article_image_service.dart';
import '../../../utils/macos_webview_controls.dart';

Future<WebViewController> createEmbedController() async {
  late final PlatformWebViewControllerCreationParams params;
  if (WebViewPlatform.instance is WebKitWebViewPlatform) {
    params = WebKitWebViewControllerCreationParams(
      allowsInlineMediaPlayback: true,
      mediaTypesRequiringUserAction: const <PlaybackMediaTypes>{},
    );
  } else {
    params = const PlatformWebViewControllerCreationParams();
  }

  final controller = WebViewController.fromPlatformCreationParams(params);
  final platform = controller.platform;
  if (platform is AndroidWebViewController) {
    await platform.setMediaPlaybackRequiresUserGesture(false);
  } else if (platform is WebKitWebViewController) {
    await MacOSWebViewControls.enableElementFullscreen(
      platform.webViewIdentifier,
    );
  }

  await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
  return controller;
}

/// Stop an abandoned page, including scripts that may still start playback.
Future<void> unloadEmbedDocument(WebViewController controller) async {
  try {
    await controller.loadHtmlString(
      '<!doctype html><body></body>',
      baseUrl: 'about:blank',
    );
  } catch (_) {
    // The native view may already have been removed.
  }
}

Widget embedIdleBackground(
  ColorScheme colorScheme,
  Uri? thumbnailUri,
  Widget? idleBackground,
) {
  if (thumbnailUri != null) {
    return CachedNetworkImage(
      imageUrl: thumbnailUri.toString(),
      httpHeaders: ArticleImageService.httpHeaders,
      fit: BoxFit.contain,
      placeholder: (_, _) =>
          ColoredBox(color: colorScheme.surfaceContainerHighest),
      errorWidget: (_, _, _) =>
          ColoredBox(color: colorScheme.surfaceContainerHighest),
    );
  }
  return idleBackground ??
      ColoredBox(color: colorScheme.surfaceContainerHighest);
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../../../services/animation_activity_monitor.dart';
import '../../../services/external_link_service.dart';
import '../../../common/widgets/diagnostic_activity_marker.dart';
import '../../../utils/macos_webview_controls.dart';
import 'embed_video_support.dart';
import 'media_play_button.dart';

typedef EmbedNavigationPredicate = bool Function(Uri uri);

class WebEmbedVideoPlayer extends StatefulWidget {
  const WebEmbedVideoPlayer({
    super.key,
    required this.providerName,
    required this.embedDocument,
    required this.clientBaseUrl,
    required this.externalUri,
    required this.isAllowedMainFrameUri,
    this.thumbnailUri,
    this.idleBackground,
    this.startOnMount = false,
  });

  final String providerName;
  final String embedDocument;
  final String clientBaseUrl;
  final Uri externalUri;
  final EmbedNavigationPredicate isAllowedMainFrameUri;
  final Uri? thumbnailUri;
  final Widget? idleBackground;
  final bool startOnMount;

  @override
  State<WebEmbedVideoPlayer> createState() => _WebEmbedVideoPlayerState();
}

class _WebEmbedVideoPlayerState extends State<WebEmbedVideoPlayer> {
  WebViewController? _controller;
  bool _isLoading = false;
  bool _hasError = false;
  bool _tickerEnabled = true;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    if (widget.startOnMount) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _startPlayback();
      });
    }
  }

  @override
  void dispose() {
    _stopPlayback();
    super.dispose();
  }

  // 官方播放器在跨域 iframe 中。WebKit 能直接暂停所有帧，其他平台
  // 或加载中的文档必须退出当前会话，回到封面后由用户手动重播。
  void _stopPlayback({bool covered = false}) {
    final controller = _controller;
    final platform = controller?.platform;
    if (covered &&
        !_isLoading &&
        Platform.isMacOS &&
        platform is WebKitWebViewController) {
      unawaited(_pauseWebKit(controller!, platform));
      return;
    }
    _generation++;
    _controller = null;
    _isLoading = false;
    if (controller != null) unawaited(unloadEmbedDocument(controller));
  }

  Future<void> _pauseWebKit(
    WebViewController controller,
    WebKitWebViewController platform,
  ) async {
    try {
      await MacOSWebViewControls.pauseAllMediaPlayback(
        platform.webViewIdentifier,
      );
    } catch (_) {
      if (mounted && identical(_controller, controller)) {
        setState(() => _stopPlayback());
      }
    }
  }

  Future<void> _startPlayback() async {
    if (_isLoading || !_tickerEnabled) return;
    final generation = ++_generation;
    bool current() => mounted && generation == _generation;
    setState(() {
      _isLoading = true;
      _hasError = false;
    });

    try {
      final controller = await createEmbedController();
      if (!current()) return;
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (_) {
            if (current()) setState(() => _isLoading = false);
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == true && current()) {
              setState(() {
                _isLoading = false;
                _hasError = true;
              });
            }
          },
          onNavigationRequest: (request) {
            if (!current()) {
              return request.url == 'about:blank'
                  ? NavigationDecision.navigate
                  : NavigationDecision.prevent;
            }
            if (!request.isMainFrame) return NavigationDecision.navigate;

            final uri = Uri.tryParse(request.url);
            if (uri != null &&
                (_isClientDocumentUri(uri) ||
                    widget.isAllowedMainFrameUri(uri))) {
              return NavigationDecision.navigate;
            }
            if (uri != null) {
              unawaited(
                ExternalLinkService.openUrlWithFeedback(uri.toString()),
              );
            }
            return NavigationDecision.prevent;
          },
        ),
      );
      if (!current()) return;
      setState(() => _controller = controller);
      await controller.loadHtmlString(
        widget.embedDocument,
        baseUrl: widget.clientBaseUrl,
      );
    } catch (_) {
      if (!current()) return;
      setState(() {
        _isLoading = false;
        _hasError = true;
        _controller = null;
      });
    }
  }

  bool _isClientDocumentUri(Uri requested) {
    final client = Uri.parse(widget.clientBaseUrl);
    return requested.scheme == client.scheme &&
        requested.host == client.host &&
        requested.path == client.path;
  }

  Future<void> _openExternally() =>
      ExternalLinkService.openUrlWithFeedback(widget.externalUri.toString());

  @override
  Widget build(BuildContext context) {
    // 路由被覆盖时暂停 WebView 播放，避免声音从下层路由传出。
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    if (_tickerEnabled && !tickerEnabled) {
      _stopPlayback(covered: true);
    }
    _tickerEnabled = tickerEnabled;

    final colorScheme = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: ColoredBox(
          color: Colors.black,
          child: Stack(
            fit: StackFit.expand,
            children: [
              DiagnosticActivityMarker(
                kind: AnimationActivityKind.webViewVisible,
                active: _controller != null,
                child: const SizedBox.shrink(),
              ),
              if (_controller != null)
                WebViewWidget(controller: _controller!)
              else
                embedIdleBackground(
                  colorScheme,
                  widget.thumbnailUri,
                  widget.idleBackground,
                ),
              if (_controller == null)
                ColoredBox(color: Colors.black.withValues(alpha: 0.2)),
              if (_controller == null && !_isLoading && !_hasError)
                Center(
                  child: MediaPlayButton(
                    isLoading: false,
                    onPressed: _startPlayback,
                  ),
                ),
              if (_isLoading)
                const Center(
                  child: MediaPlayButton(isLoading: true, onPressed: null),
                ),
              if (_hasError)
                Center(
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: _startPlayback,
                      onSecondaryTap: _openExternally,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.error_outline,
                            color: Colors.white,
                            size: 36,
                          ),
                          const SizedBox(height: 8),
                          Text(
                            '${widget.providerName} 加载失败，点击重试',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

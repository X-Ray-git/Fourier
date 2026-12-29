import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../../../services/animation_activity_monitor.dart';
import '../../../services/youtube_playback_server.dart';
import '../../../common/widgets/diagnostic_activity_marker.dart';
import 'article_video_playback_shortcut.dart';
import 'embed_video_support.dart';
import 'media_play_button.dart';

class ShakaEmbedSession {
  const ShakaEmbedSession({required this.pageUri, this.injectionScript});

  final Uri pageUri;
  final String? injectionScript;
}

typedef ShakaSessionBuilder = Future<ShakaEmbedSession> Function();

class ShakaEmbedPlayer extends StatefulWidget {
  const ShakaEmbedPlayer({
    super.key,
    required this.debugLabel,
    required this.sessionBuilder,
    required this.onFallback,
    this.thumbnailUri,
    this.idleBackground,
    this.onArticleScroll,
  });

  final String debugLabel;
  final ShakaSessionBuilder sessionBuilder;
  final VoidCallback onFallback;
  final Uri? thumbnailUri;
  final Widget? idleBackground;
  final ValueChanged<double>? onArticleScroll;

  @override
  State<ShakaEmbedPlayer> createState() => _ShakaEmbedPlayerState();
}

class _ShakaEmbedPlayerState extends State<ShakaEmbedPlayer> {
  static const _loadTimeout = Duration(seconds: 35);

  WebViewController? _controller;
  Timer? _timeout;
  bool _isLoading = false;
  bool _isPlaying = false;
  bool _didFallback = false;
  bool _tickerEnabled = true;
  int _generation = 0;

  bool get _active => mounted && _tickerEnabled && !_didFallback;

  @override
  void dispose() {
    _discardSession();
    super.dispose();
  }

  void _discardSession() {
    _generation++;
    ArticleVideoPlaybackShortcut.deactivate(this);
    _timeout?.cancel();
    _isPlaying = false;
    _isLoading = false;
    final controller = _controller;
    _controller = null;
    if (controller == null) return;
    unawaited(_pauseWebViewPlayback(controller));
    unawaited(unloadEmbedDocument(controller));
  }

  Future<void> _pauseWebViewPlayback(WebViewController? controller) async {
    try {
      await controller?.runJavaScript(
        'document.querySelectorAll("video").forEach(function(v){v.pause();});',
      );
    } catch (_) {
      // WebView 可能已随页面一起销毁。
    }
  }

  void _activatePlaybackShortcut() {
    if (!_active) return;
    ArticleVideoPlaybackShortcut.activate(this, _togglePlayback);
  }

  Future<void> _togglePlayback() async {
    if (!_active) return;
    await _controller?.runJavaScript(
      'globalThis.FourierVideoControls?.togglePlayPause();',
    );
  }

  Future<void> _startPlayback() async {
    if (_isLoading || _controller != null || !_active) return;
    final generation = ++_generation;
    bool current() => mounted && !_didFallback && generation == _generation;
    setState(() => _isLoading = true);
    _debugProbe('start');

    try {
      final session = await widget.sessionBuilder();
      if (!current()) return;
      _debugProbe(
        'session_ready',
        'scheme=${session.pageUri.scheme} host=${session.pageUri.host} '
            'hasInjection=${session.injectionScript != null}',
      );

      final controller = await createEmbedController();
      if (!current()) return;
      final platform = controller.platform;
      if (platform is AndroidWebViewController &&
          session.pageUri.scheme == 'https' &&
          session.injectionScript != null) {
        // YouTube 的真实 HTTPS embed 页需要访问只监听 127.0.0.1 的
        // HTTP 媒体代理。Android 没有 macOS 的运行时 OpenSSL，因而仅对
        // 这类注入会话放行 mixed content；network security config 仍将
        // 外部明文请求限制在 localhost 之外。
        await platform.setMixedContentMode(MixedContentMode.alwaysAllow);
      }
      if (!current()) return;
      if (kDebugMode) {
        await controller.setOnConsoleMessage((message) {
          if (!current()) return;
          debugPrint(
            '[${widget.debugLabel}PlayerConsole ${message.level.name}] '
            '${message.message}',
          );
        });
      }
      await controller.addJavaScriptChannel(
        'FourierVideoPlayer',
        onMessageReceived: (message) {
          if (current()) _handlePlayerMessage(message);
        },
      );
      var pendingInjection = session.injectionScript;
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onWebResourceError: (error) {
            if (current() && error.isForMainFrame == true) {
              _fallback(
                'main-frame error ${error.errorCode}: ${error.description}',
              );
            }
          },
          onPageFinished: (_) async {
            final injection = pendingInjection;
            if (!current() || injection == null) return;
            pendingInjection = null;
            _debugProbe('runtime_injection_start');
            try {
              await controller.runJavaScript(injection);
              if (current()) _debugProbe('runtime_injection_complete');
            } catch (error, stackTrace) {
              if (current()) {
                _fallback('runtime injection error: $error', stackTrace);
              }
            }
          },
          onSslAuthError: _handleSslAuthError,
          onNavigationRequest: (request) {
            if (!current()) {
              return request.url == 'about:blank'
                  ? NavigationDecision.navigate
                  : NavigationDecision.prevent;
            }
            final uri = Uri.tryParse(request.url);
            if (uri == null) return NavigationDecision.prevent;
            if (uri.scheme == 'about') {
              return NavigationDecision.navigate;
            }
            final pageUri = session.pageUri;
            if (uri.scheme == pageUri.scheme &&
                uri.host == pageUri.host &&
                uri.port == pageUri.port) {
              return NavigationDecision.navigate;
            }
            return NavigationDecision.prevent;
          },
        ),
      );

      if (!current()) return;
      setState(() => _controller = controller);
      _activatePlaybackShortcut();
      _armLoadTimeout('main-frame');
      await controller.loadRequest(session.pageUri);
      if (current()) _debugProbe('load_request_sent');
    } catch (error, stackTrace) {
      if (current()) _fallback('Dart setup error: $error', stackTrace);
    }
  }

  /// 只对 YouTube 播放器自己生成的 loopback 自签名证书放行：证书 DER 必须
  /// 与当前进程生成的一致，且 host/port 属于本机 loopback 服务。其余 TLS
  /// 错误一律取消，不削弱 WebView 对其他主机的校验。
  void _handleSslAuthError(SslAuthError error) {
    final platform = error.platform;
    final webKitError = platform is WebKitSslAuthError ? platform : null;
    final accepted = YouTubePlaybackServer.isTrustedLoopbackCertificate(
      certificateDer: error.certificate?.data,
      host: webKitError?.host,
      port: webKitError?.port,
    );
    if (accepted) {
      unawaited(error.proceed());
    } else {
      unawaited(error.cancel());
    }
  }

  void _handlePlayerMessage(JavaScriptMessage message) {
    if (!_active) {
      unawaited(_pauseWebViewPlayback(_controller));
      return;
    }
    try {
      final payload = jsonDecode(message.message) as Map<String, dynamic>;
      final type = payload['type'];
      if (type == 'ready' || type == 'playing' || type == 'error') {
        _debugProbe('message', 'type=$type');
      }
      switch (type) {
        case 'ready':
          _armLoadTimeout('runtime-ready');
        case 'progress':
          _armLoadTimeout('player-${payload['detail']}');
        case 'playing':
          _timeout?.cancel();
          _activatePlaybackShortcut();
          setState(() {
            _isLoading = false;
            _isPlaying = true;
          });
        case 'activated':
          _activatePlaybackShortcut();
        case 'togglePlayback':
          _activatePlaybackShortcut();
          ArticleVideoPlaybackShortcut.requestToggle(this);
        case 'scroll':
          final detail = payload['detail'];
          if (detail is num && detail.isFinite) {
            widget.onArticleScroll?.call(detail.toDouble());
          }
        case 'error':
          _fallback('JavaScript player error: ${payload['detail']}');
      }
    } catch (error, stackTrace) {
      _fallback('invalid player message: $error', stackTrace);
    }
  }

  void _fallback(String reason, [StackTrace? stackTrace]) {
    if (_didFallback || !mounted) return;
    if (kDebugMode) {
      debugPrint('[${widget.debugLabel}PlayerFallback] $reason');
      if (stackTrace != null) debugPrintStack(stackTrace: stackTrace);
    }
    _didFallback = true;
    _discardSession();
    widget.onFallback();
  }

  void _armLoadTimeout(String stage) {
    if (_didFallback || _isPlaying) return;
    _timeout?.cancel();
    _debugProbe(
      'timeout_armed',
      'stage=$stage seconds=${_loadTimeout.inSeconds}',
    );
    _timeout = Timer(
      _loadTimeout,
      () => _fallback(
        'playback timeout at $stage after '
        '${_loadTimeout.inSeconds}s without progress',
      ),
    );
  }

  void _debugProbe(String event, [String details = '']) {
    if (!kDebugMode) return;
    final suffix = details.isEmpty ? '' : ' $details';
    debugPrint('[${widget.debugLabel}PlayerProbe] event=$event$suffix');
  }

  @override
  Widget build(BuildContext context) {
    // 路由被覆盖（例如从文章进入相关文章）时 ModalRoute 会关闭非当前路由
    // 的 Ticker；此时必须暂停 WebView 里的播放，否则声音会从下层路由传出。
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    if (_tickerEnabled && !tickerEnabled) {
      if (_isLoading) {
        // An in-flight player.load() can still call play() after a pause.
        _discardSession();
      } else {
        ArticleVideoPlaybackShortcut.deactivate(this);
        unawaited(_pauseWebViewPlayback(_controller));
      }
    }
    _tickerEnabled = tickerEnabled;

    final colorScheme = Theme.of(context).colorScheme;
    // YouTube must first load its real embed page before the injected runtime
    // can take over the DOM. Keep that intermediate page fully covered until
    // playback starts so its error/loading chrome cannot leak through our
    // single loading indicator.
    final coverWebView = _controller == null || (_isLoading && !_isPlaying);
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
              if (_controller != null) WebViewWidget(controller: _controller!),
              if (coverWebView)
                embedIdleBackground(
                  colorScheme,
                  widget.thumbnailUri,
                  widget.idleBackground,
                ),
              if (coverWebView)
                ColoredBox(color: Colors.black.withValues(alpha: 0.2)),
              if (_controller == null && !_isLoading)
                Center(
                  child: MediaPlayButton(
                    isLoading: false,
                    onPressed: _startPlayback,
                  ),
                ),
              if (_isLoading && !_isPlaying)
                const Center(
                  child: MediaPlayButton(isLoading: true, onPressed: null),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

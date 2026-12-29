import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../../../services/article_image_service.dart';
import '../../../services/animation_activity_monitor.dart';
import '../../../services/article_video_cache_service.dart';
import '../../../common/widgets/diagnostic_activity_marker.dart';
import '../../../services/external_link_service.dart';
import '../../../utils/duration_extension.dart';
import 'article_video_playback_shortcut.dart';
import 'fullscreen_video_page.dart';
import 'media_play_button.dart';

abstract final class InlineVideoPlaybackVisibility {
  static bool shouldPause({
    required bool tickerEnabled,
    required bool fullscreenActive,
    required AppLifecycleState lifecycleState,
  }) {
    return lifecycleState != AppLifecycleState.resumed ||
        (!tickerEnabled && !fullscreenActive);
  }
}

/// 普通视频播放错误的分类。
enum _InlineVideoErrorKind { none, authExpiry, network, generic }

/// 内联视频播放器 — poster → 加载 → 播放（含进度条 + 拖拽定位）
class InlineVideoPlayer extends StatefulWidget {
  final String videoUrl;
  final String? posterUrl;

  /// Article identity used to keep a completed local video independent from
  /// short-lived signed query parameters in [videoUrl].
  final String? articleId;

  /// 文章原始 URL：带时效签名的 CDN 地址失效（401/403）时，
  /// 在错误界面安全地提供「打开原文」入口。
  final String? articleUrl;

  const InlineVideoPlayer({
    super.key,
    required this.videoUrl,
    this.posterUrl,
    this.articleId,
    this.articleUrl,
  });

  @override
  State<InlineVideoPlayer> createState() => _InlineVideoPlayerState();
}

class _InlineVideoPlayerState extends State<InlineVideoPlayer>
    with WidgetsBindingObserver {
  VideoPlayerController? _controller;
  bool _isInitializing = false;
  bool _hasError = false;
  _InlineVideoErrorKind _errorKind = _InlineVideoErrorKind.none;
  bool _showControls = true;
  Timer? _hideTimer;
  final FocusNode _focusNode = FocusNode();
  bool _tickerEnabled = true;
  bool _fullscreenActive = false;
  bool _pauseInProgress = false;
  late AppLifecycleState _lifecycleState;

  @override
  void initState() {
    super.initState();
    _lifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ArticleVideoPlaybackShortcut.deactivate(this);
    _focusNode.dispose();
    _hideTimer?.cancel();
    _controller
      ?..removeListener(_onControllerUpdate)
      ..dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
    if (_shouldPausePlayback) {
      unawaited(_pauseForInactivity());
    }
  }

  bool get _shouldPausePlayback => InlineVideoPlaybackVisibility.shouldPause(
    tickerEnabled: _tickerEnabled,
    fullscreenActive: _fullscreenActive,
    lifecycleState: _lifecycleState,
  );

  Future<void> _pauseForInactivity() async {
    ArticleVideoPlaybackShortcut.deactivate(this);
    _hideTimer?.cancel();

    final controller = _controller;
    if (_pauseInProgress ||
        controller == null ||
        !controller.value.isInitialized ||
        !controller.value.isPlaying) {
      return;
    }

    _pauseInProgress = true;
    try {
      await controller.pause();
      if (mounted && identical(_controller, controller)) {
        setState(() => _showControls = true);
      }
    } finally {
      _pauseInProgress = false;
    }
  }

  void _onControllerUpdate() {
    if (mounted) setState(() {});
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    if (_showControls && (_controller?.value.isPlaying ?? false)) {
      _hideTimer = Timer(const Duration(seconds: 3), () {
        if (mounted &&
            _showControls &&
            (_controller?.value.isPlaying ?? false)) {
          setState(() => _showControls = false);
        }
      });
    }
  }

  Future<void> _enterFullscreen() async {
    if (_controller == null) return;
    final shouldRestoreActivePlayer = ArticleVideoPlaybackShortcut.isActive(
      this,
    );
    if (shouldRestoreActivePlayer) {
      ArticleVideoPlaybackShortcut.deactivate(this);
    }

    _fullscreenActive = true;
    try {
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute(
          builder: (_) => FullscreenVideoPage(controller: _controller!),
        ),
      );
    } finally {
      _fullscreenActive = false;
    }

    if (mounted &&
        shouldRestoreActivePlayer &&
        _controller != null &&
        _controller!.value.isInitialized) {
      _activatePlaybackShortcut();
      _focusNode.requestFocus();
    }
  }

  void _activatePlaybackShortcut() {
    ArticleVideoPlaybackShortcut.activate(this, _togglePlayPause);
  }

  Future<void> _initAndPlay() async {
    if (_isInitializing) return;
    setState(() {
      _isInitializing = true;
      _hasError = false;
      _errorKind = _InlineVideoErrorKind.none;
    });

    try {
      final uri = Uri.tryParse(widget.videoUrl);
      if (uri == null) {
        setState(() {
          _isInitializing = false;
          _hasError = true;
          _errorKind = _InlineVideoErrorKind.generic;
        });
        return;
      }

      final cachedFile = await ArticleVideoCacheService.getCachedFile(
        articleId: widget.articleId ?? '',
        videoUrl: widget.videoUrl,
      );
      if (!mounted) return;
      var usingCachedFile = cachedFile != null;
      late VideoPlayerController controller;
      if (cachedFile != null) {
        controller = VideoPlayerController.file(cachedFile);
        _controller = controller;
        try {
          await controller.initialize();
        } catch (_) {
          // A stale/corrupt local file must not prevent one network attempt.
          if (!mounted || !identical(_controller, controller)) return;
          _controller = null;
          await controller.dispose();
          if (!mounted) return;
          await ArticleVideoCacheService.removeCachedFile(
            articleId: widget.articleId ?? '',
            videoUrl: widget.videoUrl,
          );
          usingCachedFile = false;
        }
      }
      if (!mounted) return;
      if (!usingCachedFile) {
        controller = VideoPlayerController.networkUrl(uri);
        _controller = controller;
        await controller.initialize();
      }
      if (!mounted || !identical(_controller, controller)) return;
      if (!usingCachedFile) {
        ArticleVideoCacheService.warmVideo(
          articleId: widget.articleId ?? '',
          videoUrl: widget.videoUrl,
        );
      }
      await controller.setLooping(false);
      if (!mounted || !identical(_controller, controller)) return;
      controller.addListener(_onControllerUpdate);
      if (_shouldPausePlayback) {
        setState(() => _isInitializing = false);
        return;
      }
      await controller.play();
      if (!mounted || !identical(_controller, controller)) return;
      _activatePlaybackShortcut();
      _focusNode.requestFocus();
      setState(() => _isInitializing = false);
      _startHideTimer();
    } catch (e) {
      if (!mounted) return;
      // 带时效签名的 CDN 地址失效通常表现为 401/403 鉴权错误；
      // 其余播放错误走通用文案。
      final errorText = _controller?.value.errorDescription ?? e.toString();
      final probeResult =
          await ArticleVideoCacheService.diagnosePlaybackFailure(
            widget.videoUrl,
            errorText,
          );
      if (!mounted) return;
      setState(() {
        _isInitializing = false;
        _hasError = true;
        _errorKind = probeResult == ArticleVideoProbeResult.expired
            ? _InlineVideoErrorKind.authExpiry
            : probeResult == ArticleVideoProbeResult.networkError
            ? _InlineVideoErrorKind.network
            : _InlineVideoErrorKind.generic;
      });
      _controller?.removeListener(_onControllerUpdate);
      _controller?.dispose();
      _controller = null;
    }
  }

  Future<void> _togglePlayPause() async {
    if (_controller == null) return;
    _activatePlaybackShortcut();
    if (mounted) _focusNode.requestFocus();
    if (_controller!.value.isPlaying) {
      await _controller!.pause();
      _hideTimer?.cancel();
      _showControls = true;
    } else {
      final value = _controller!.value;
      if (value.duration > Duration.zero && value.position >= value.duration) {
        await _controller!.seekTo(Duration.zero);
      }
      await _controller!.play();
      _startHideTimer();
    }
    if (mounted) setState(() {});
  }

  void _toggleControls() {
    _activatePlaybackShortcut();
    if (mounted) _focusNode.requestFocus();
    setState(() => _showControls = !_showControls);
    _startHideTimer();
  }

  String? get _articleUrl {
    final raw = widget.articleUrl;
    if (raw == null || raw.trim().isEmpty) return null;
    return raw;
  }

  @override
  Widget build(BuildContext context) {
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    if (_tickerEnabled != tickerEnabled) {
      _tickerEnabled = tickerEnabled;
      if (_shouldPausePlayback) {
        unawaited(_pauseForInactivity());
      }
    }

    final cs = Theme.of(context).colorScheme;

    // 正在播放或已就绪 → 显示视频
    if (_controller != null && _controller!.value.isInitialized) {
      final pos = _controller!.value.position;
      final dur = _controller!.value.duration;

      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Focus(
            focusNode: _focusNode,
            child: GestureDetector(
              onTap: _toggleControls,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  DiagnosticActivityMarker(
                    kind: AnimationActivityKind.nativeVideoPlaying,
                    active: _controller!.value.isPlaying,
                    child: const SizedBox.shrink(),
                  ),
                  ColoredBox(
                    color: Colors.black,
                    child: Center(
                      child: AspectRatio(
                        aspectRatio: _controller!.value.aspectRatio,
                        child: VideoPlayer(_controller!),
                      ),
                    ),
                  ),

                  // 控制层
                  IgnorePointer(
                    ignoring: !_showControls,
                    child: AnimatedOpacity(
                      opacity: _showControls ? 1 : 0,
                      duration: const Duration(milliseconds: 250),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          // 顶部渐变条
                          Container(
                            height: 40,
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.black.withValues(alpha: 0.4),
                                  Colors.transparent,
                                ],
                              ),
                            ),
                          ),
                          const Spacer(),

                          // 底部控制栏
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.transparent,
                                  Colors.black.withValues(alpha: 0.6),
                                ],
                              ),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // 可拖拽进度条
                                MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: VideoProgressIndicator(
                                    _controller!,
                                    allowScrubbing: true,
                                    colors: VideoProgressColors(
                                      playedColor: cs.primary,
                                      bufferedColor: cs.onSurface.withValues(
                                        alpha: 0.3,
                                      ),
                                      backgroundColor: cs.onSurface.withValues(
                                        alpha: 0.15,
                                      ),
                                    ),
                                    padding: EdgeInsets.zero,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                // 时间 + 播放/暂停
                                Row(
                                  children: [
                                    // 播放/暂停
                                    GestureDetector(
                                      onTap: _togglePlayPause,
                                      child: Icon(
                                        _controller!.value.isPlaying
                                            ? Icons.pause_rounded
                                            : Icons.play_arrow_rounded,
                                        color: Colors.white,
                                        size: 24,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    // 时间
                                    Text(
                                      '${pos.toVideoFormatString()} / ${dur.toVideoFormatString()}',
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12,
                                        fontFeatures: [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                    const Spacer(),
                                    GestureDetector(
                                      onTap: _enterFullscreen,
                                      child: const Icon(
                                        Icons.fullscreen,
                                        color: Colors.white,
                                        size: 24,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  // 中央播放按钮（仅在控制层隐藏且暂停时显示）
                  if (!_showControls && !(_controller!.value.isPlaying))
                    Center(
                      child: GestureDetector(
                        onTap: _togglePlayPause,
                        child: Container(
                          width: 56,
                          height: 56,
                          decoration: BoxDecoration(
                            color: cs.primary.withValues(alpha: 0.85),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.play_arrow_rounded,
                            size: 32,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    // 错误态
    if (_hasError) {
      final isAuthExpiry = _errorKind == _InlineVideoErrorKind.authExpiry;
      final isNetworkError = _errorKind == _InlineVideoErrorKind.network;
      final isKnownExpiringSource =
          ArticleVideoCacheService.isLikelyExpiringUrl(widget.videoUrl);
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Container(
            color: cs.surfaceContainerHighest,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  isAuthExpiry
                      ? Icons.link_off_rounded
                      : isNetworkError
                      ? Icons.wifi_off_rounded
                      : Icons.error_outline,
                  size: 36,
                  color: isAuthExpiry ? cs.error : cs.onSurfaceVariant,
                ),
                const SizedBox(height: 8),
                Text(
                  isAuthExpiry
                      ? '视频链接已失效'
                      : isNetworkError
                      ? '视频暂时无法连接'
                      : '视频无法播放',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: isAuthExpiry ? cs.error : cs.onSurface,
                  ),
                ),
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  child: Text(
                    isAuthExpiry
                        ? (isKnownExpiringSource
                              ? ArticleVideoCacheService.expiryMessage(
                                  widget.videoUrl,
                                )
                              : '媒体服务拒绝了当前播放地址，播放器无法生成新的地址。')
                        : isNetworkError
                        ? '未能连接媒体服务，可能是网络暂时不可用，请检查网络后重试。'
                        : '可能是网络暂时不可用或视频格式不受支持，请稍后重试。',
                    textAlign: TextAlign.center,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      height: 1.35,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isAuthExpiry && _articleUrl != null) ...[
                      TextButton.icon(
                        onPressed: () =>
                            ExternalLinkService.openUrlWithFeedback(
                              _articleUrl,
                            ),
                        icon: const Icon(Icons.open_in_new, size: 16),
                        label: const Text('打开原文'),
                      ),
                      const SizedBox(width: 8),
                    ],
                    OutlinedButton(
                      onPressed: _initAndPlay,
                      child: Text(isAuthExpiry ? '再次检测' : '重试'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    // 待播放态
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(
              color: Colors.black,
              child: widget.posterUrl != null
                  ? CachedNetworkImage(
                      cacheKey: 'v2_${widget.posterUrl}',
                      imageUrl: widget.posterUrl!,
                      httpHeaders: ArticleImageService.httpHeaders,
                      fit: BoxFit.contain,
                      fadeInDuration: const Duration(milliseconds: 80),
                      fadeOutDuration: const Duration(milliseconds: 80),
                      placeholder: (context, url) =>
                          Container(color: cs.surfaceContainerHighest),
                      errorWidget: (context, url, error) =>
                          Container(color: cs.surfaceContainerHighest),
                    )
                  : Container(color: cs.surfaceContainerHighest),
            ),
            Container(color: Colors.black.withValues(alpha: 0.2)),
            Center(
              child: MediaPlayButton(
                isLoading: _isInitializing,
                onPressed: _initAndPlay,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

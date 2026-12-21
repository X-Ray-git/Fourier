import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show PaintingContextCallback;
import 'package:flutter/widgets.dart';

PageRoute<void> macRelatedArticleRoute({required WidgetBuilder builder}) {
  return PageRouteBuilder<void>(
    transitionDuration: const Duration(milliseconds: 160),
    reverseTransitionDuration: const Duration(milliseconds: 140),
    pageBuilder: (context, _, _) => builder(context),
    transitionsBuilder: (_, animation, _, child) =>
        MacRelatedArticleTransition(animation: animation, child: child),
  );
}

/// Blend only the foreground pane. Applying opacity to the live article tree
/// (including its backdrop filters) can drop the whole Flutter surface on macOS.
class MacRelatedArticleTransition extends StatefulWidget {
  const MacRelatedArticleTransition({
    super.key,
    required this.animation,
    required this.child,
  });

  final Animation<double> animation;
  final Widget child;

  /// The first visible frame may still contain the typesetting indicator.
  /// Refresh it once when the first body is built, before this frame paints.
  static void bodyReady(BuildContext context) {
    final transition = context
        .findAncestorStateOfType<_MacRelatedArticleTransitionState>();
    if (transition != null &&
        transition.widget.animation.isForwardOrCompleted &&
        transition._snapshot.allowSnapshotting) {
      transition._snapshot.clear();
    }
  }

  @override
  State<MacRelatedArticleTransition> createState() =>
      _MacRelatedArticleTransitionState();
}

class _MacRelatedArticleTransitionState
    extends State<MacRelatedArticleTransition> {
  final _snapshot = SnapshotController();
  final _painter = _ArticleFadePainter();
  late CurvedAnimation _progress;

  @override
  void initState() {
    super.initState();
    _bindAnimation();
  }

  void _bindAnimation() {
    _progress = CurvedAnimation(
      parent: widget.animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    )..addListener(_tick);
    _tick();
  }

  void _tick() {
    final value = _progress.value;
    // Live at rest, with no texture retained on the Navigator's back stack.
    _snapshot.allowSnapshotting = value > 0 && value < 1;
    _painter.opacity = value;
  }

  @override
  void didUpdateWidget(MacRelatedArticleTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _progress.removeListener(_tick);
      _progress.dispose();
      _snapshot.clear();
      _bindAnimation();
    }
  }

  @override
  void dispose() {
    _progress.removeListener(_tick);
    _progress.dispose();
    _snapshot.dispose();
    _painter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SlideTransition(
      position: Tween<Offset>(
        begin: const Offset(0.025, 0),
        end: Offset.zero,
      ).animate(_progress),
      child: SnapshotWidget(
        mode: SnapshotMode.permissive,
        autoresize: true,
        controller: _snapshot,
        painter: _painter,
        child: widget.child,
      ),
    );
  }
}

class _ArticleFadePainter extends SnapshotPainter {
  final _paint = Paint()..filterQuality = FilterQuality.low;
  double _opacity = 0;

  set opacity(double value) {
    if (_opacity == value) return;
    _opacity = value;
    _paint.color = const Color(0xffffffff).withValues(alpha: value);
    notifyListeners();
  }

  @override
  void paintSnapshot(
    PaintingContext context,
    Offset offset,
    Size size,
    ui.Image image,
    Size sourceSize,
    double pixelRatio,
  ) {
    context.canvas.drawImageRect(
      image,
      Offset.zero & sourceSize,
      offset & size,
      _paint,
    );
  }

  @override
  void paint(
    PaintingContext context,
    Offset offset,
    Size size,
    PaintingContextCallback painter,
  ) {
    // At rest, or if a native platform view prevents snapshotting, paint the
    // live content directly. Keep the slide without adding a group opacity.
    if (_opacity > 0) painter(context, offset);
  }

  @override
  bool shouldRepaint(covariant _ArticleFadePainter oldPainter) =>
      oldPainter._opacity != _opacity;
}

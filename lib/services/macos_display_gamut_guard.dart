import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

/// Temporary workaround for Flutter 3.47.0. See the SDK upgrade checklist
/// before changing this or removing it (flutter/flutter#198806, #198848).
final class MacosDisplayGamutGuard {
  MacosDisplayGamutGuard({
    Stream<dynamic>? events,
    Future<void> Function()? evict,
    VoidCallback? requestFrame,
  }) : _evict = evict ?? evictStaleTargets,
       _requestFrame = requestFrame ?? SchedulerBinding.instance.scheduleFrame {
    _subscription = (events ?? _channel.receiveBroadcastStream()).listen(
      _onEvent,
      onError: (Object error) => debugPrint('Display gamut stream: $error'),
    );
  }

  static const _channel = EventChannel(
    'io.github.xraygit.fourier/display_gamut',
  );
  final Future<void> Function() _evict;
  final VoidCallback _requestFrame;
  late final StreamSubscription<dynamic> _subscription;
  bool? _lastP3;
  bool _provisional = false;
  bool _running = false;
  bool _pending = false;
  bool _disposed = false;

  void _onEvent(dynamic event) {
    if (_disposed || event is! Map) return;
    final p3 = event['p3'];
    final confirmed = event['confirmed'];
    if (p3 is! bool || confirmed is! bool) return;
    // If a startup/wake/topology check arrived before Flutter switched surfaces,
    // allow the actual screen notification to refresh the new surface once.
    if (p3 == _lastP3 && !(_provisional && confirmed)) return;
    _lastP3 = p3;
    _provisional = !confirmed;
    _pending = true;
    if (!_running) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    _running = true;
    // GPU work can be suspended while the app is hidden. Bound the backlog
    // to one more batch, even if the display changes A -> B -> A meanwhile.
    while (_pending && !_disposed) {
      _pending = false;
      try {
        await _evict();
        if (!_disposed && !_pending) _requestFrame();
      } catch (error) {
        if (!_pending) _lastP3 = null; // Retry on the next valid observation.
        debugPrint('Display gamut refresh: $error');
      }
    }
    _running = false;
  }

  /// Impeller keeps unused render targets for four frames. In 3.47.0 each
  /// offscreen pass also advances that clock (flutter/flutter#194307).
  /// Submit five passes together without reading any pixels from the window.
  @visibleForTesting
  static Future<void> evictStaleTargets() async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawRect(
      const ui.Rect.fromLTWH(0, 0, 1, 1),
      ui.Paint()..color = const ui.Color(0xffffffff),
    );
    final picture = recorder.endRecording();
    try {
      await Future.wait<void>(
        List.generate(5, (_) async {
          final image = await picture.toImage(1, 1);
          image.dispose();
        }),
      );
    } finally {
      picture.dispose();
    }
  }

  void dispose() {
    _disposed = true;
    unawaited(_subscription.cancel());
  }
}

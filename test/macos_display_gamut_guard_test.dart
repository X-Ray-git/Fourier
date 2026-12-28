import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/services/macos_display_gamut_guard.dart';

Map<String, bool> _screen(bool p3, {bool confirmed = true}) => {
  'p3': p3,
  'confirmed': confirmed,
};

void main() {
  testWidgets(
    'subscribe delivers the initial gamut and disposal unsubscribes',
    (tester) async {
      const channel = EventChannel('io.github.xraygit.fourier/display_gamut');
      late MockStreamHandlerEventSink sink;
      var frames = 0;
      var cancelled = false;
      tester.binding.defaultBinaryMessenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(
          onListen: (_, events) {
            sink = events;
            events.success(_screen(true, confirmed: false));
          },
          onCancel: (_) => cancelled = true,
        ),
      );
      final guard = MacosDisplayGamutGuard(
        evict: () async {},
        requestFrame: () => frames++,
      );
      await tester.pump();
      expect(frames, 1);
      sink.success(_screen(true, confirmed: false));
      await tester.pump();
      expect(frames, 1);
      // The window can first become visible after the initial reading.
      sink.success(_screen(true));
      await tester.pump();
      expect(frames, 2);
      sink.success(_screen(true));
      sink.success(_screen(true, confirmed: false));
      await tester.pump();
      expect(frames, 2);
      sink.success(_screen(false));
      await tester.pump();
      expect(frames, 3);
      guard.dispose();
      await tester.pump();
      expect(cancelled, isTrue);
    },
  );

  testWidgets('unknown screen, wake, and a late surface switch', (
    tester,
  ) async {
    final events = StreamController<Object?>(sync: true);
    var batches = 0;
    final guard = MacosDisplayGamutGuard(
      events: events.stream,
      evict: () async => batches++,
      requestFrame: () {},
    );
    addTearDown(guard.dispose);
    events.add(null);
    events.add({'p3': null, 'confirmed': true});
    expect(batches, 0);
    events.add(_screen(false));
    await tester.pump();
    events.add(_screen(false, confirmed: false));
    expect(batches, 1);
    // A screen-parameters notification can arrive before Flutter's
    // NSWindow notification actually replaces the render surface.
    events.add(_screen(true, confirmed: false));
    await tester.pump();
    events.add(_screen(true, confirmed: false));
    expect(batches, 2);
    events.add(_screen(true));
    await tester.pump();
    events.add(_screen(true));
    expect(batches, 3);
    unawaited(events.close());
    await tester.pump();
  });

  testWidgets('a suspended batch coalesces rapid A-B-A and paints only once', (
    tester,
  ) async {
    final events = StreamController<Object?>(sync: true);
    final first = Completer<void>();
    var batches = 0;
    var frames = 0;
    final guard = MacosDisplayGamutGuard(
      events: events.stream,
      evict: () async {
        if (++batches == 1) await first.future;
      },
      requestFrame: () => frames++,
    );
    addTearDown(guard.dispose);
    events.add(_screen(true));
    for (var i = 0; i < 10; i++) {
      events.add(_screen(false));
      events.add(_screen(true));
    }
    expect(batches, 1);
    expect(frames, 0);
    first.complete();
    await tester.pump();
    expect(batches, 2);
    expect(frames, 1);
    unawaited(events.close());
    await tester.pump();
  });

  testWidgets('a failed batch can retry on the next same-gamut observation', (
    tester,
  ) async {
    final events = StreamController<Object?>(sync: true);
    var attempts = 0;
    var frames = 0;
    final guard = MacosDisplayGamutGuard(
      events: events.stream,
      evict: () async {
        if (++attempts == 1) throw StateError('GPU unavailable');
      },
      requestFrame: () => frames++,
    );
    addTearDown(guard.dispose);
    events.add(_screen(true));
    await tester.pump();
    expect(frames, 0);
    events.add(_screen(true, confirmed: false));
    await tester.pump();
    expect(frames, 1);
    unawaited(events.close());
    await tester.pump();
  });

  testWidgets('disposal drops pending work and late repaints', (tester) async {
    final events = StreamController<Object?>(sync: true);
    final work = Completer<void>();
    var batches = 0;
    var frames = 0;
    final guard = MacosDisplayGamutGuard(
      events: events.stream,
      evict: () {
        batches++;
        return work.future;
      },
      requestFrame: () => frames++,
    );
    events.add(_screen(false));
    events.add(_screen(true));
    guard.dispose();
    work.complete();
    await tester.pump();
    expect(events.hasListener, isFalse);
    expect(batches, 1);
    expect(frames, 0);
    unawaited(events.close());
    await tester.pump();
  });

  testWidgets('one batch releases all five 1x1 images and the picture', (
    tester,
  ) async {
    final images = <ui.Image>[];
    final pictures = <ui.Picture>[];
    final imageCreated = ui.Image.onCreate;
    final pictureCreated = ui.Picture.onCreate;
    try {
      ui.Image.onCreate = (image) {
        imageCreated?.call(image);
        images.add(image);
      };
      ui.Picture.onCreate = (picture) {
        pictureCreated?.call(picture);
        pictures.add(picture);
      };
      await tester.runAsync(MacosDisplayGamutGuard.evictStaleTargets);
    } finally {
      ui.Image.onCreate = imageCreated;
      ui.Picture.onCreate = pictureCreated;
    }
    expect(pictures, hasLength(1));
    expect(pictures.single.debugDisposed, isTrue);
    expect(images, hasLength(5));
    for (final image in images) {
      expect((image.width, image.height), (1, 1));
      expect(image.debugDisposed, isTrue);
    }
  });
}

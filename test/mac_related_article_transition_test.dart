import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/pages/article/widgets/mac_related_article_transition.dart';

const _dark = ColoredBox(color: Color(0xff141414));
const _light = ColoredBox(color: Color(0xffeeeeee));

class _Pane {
  final boundary = GlobalKey();
  final navigator = GlobalKey<NavigatorState>();
  final width = ValueNotifier<double>(240);

  Widget build({Widget root = _dark}) => MaterialApp(
    home: Align(
      alignment: Alignment.topLeft,
      child: RepaintBoundary(
        key: boundary,
        child: ValueListenableBuilder(
          valueListenable: width,
          builder: (context, w, child) => SizedBox(
            width: w,
            height: 120,
            child: Row(
              children: [
                const SizedBox(
                  width: 40,
                  height: 120,
                  child: ColoredBox(color: Color(0xff505050)),
                ),
                Expanded(child: child!),
              ],
            ),
          ),
          child: Navigator(
            key: navigator,
            onGenerateInitialRoutes: (_, _) => [
              PageRouteBuilder<void>(pageBuilder: (_, _, _) => root),
            ],
          ),
        ),
      ),
    ),
  );

  void push([Widget child = _light]) {
    navigator.currentState!.push(macRelatedArticleRoute(builder: (_) => child));
  }

  Future<int> sample(WidgetTester tester) async {
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final result = await tester.runAsync(() async {
      final image = await render.toImage();
      try {
        final bytes = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        int red(int x) => bytes.getUint8((60 * image.width + x) * 4);
        expect(
          red(20),
          80,
          reason: 'The list beside the detail must not change.',
        );
        expect(bytes.getUint8((60 * image.width + 120) * 4 + 3), 255);
        return red(120);
      } finally {
        image.dispose();
      }
    });
    return result!;
  }
}

void main() {
  testWidgets(
    'both directions blend continuously with no blank or replayed frames',
    (tester) async {
      final pane = _Pane();
      await tester.pumpWidget(pane.build());
      await tester.pumpAndSettle();
      pane.push();
      await tester.pump();
      final host = find.byType(MacRelatedArticleTransition);
      final snap = find.descendant(
        of: host,
        matching: find.byType(SnapshotWidget),
      );
      final controller = tester.widget<SnapshotWidget>(snap).controller;
      expect(
        find.descendant(of: host, matching: find.byType(FadeTransition)),
        findsNothing,
      );
      final forward = [await pane.sample(tester)];
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        forward.add(await pane.sample(tester));
      }
      expect(forward.first, 20);
      expect(forward.last, 238);
      expect(forward, orderedEquals(forward.toList()..sort()));
      expect(forward.toSet().length, greaterThanOrEqualTo(6));
      expect(controller.allowSnapshotting, isFalse);
      await tester.pumpAndSettle();
      pane.navigator.currentState!.pop();
      await tester.pump();
      final backward = [await pane.sample(tester)];
      for (var i = 0; i < 7; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        backward.add(await pane.sample(tester));
      }
      expect(backward.first, 238);
      expect(backward.last, 20);
      expect(backward.reversed, orderedEquals(backward.toList()..sort()));
      expect(backward.toSet().length, greaterThanOrEqualTo(5));
      await tester.pumpAndSettle();
      expect(host, findsNothing);
    },
  );

  testWidgets(
    'first body replaces loading snapshot, then live content resumes',
    (tester) async {
      final pane = _Pane();
      final stage = ValueNotifier<int>(0);
      await tester.pumpWidget(pane.build());
      await tester.pumpAndSettle();
      pane.push(
        ValueListenableBuilder(
          valueListenable: stage,
          builder: (context, value, _) {
            if (value == 1) MacRelatedArticleTransition.bodyReady(context);
            return value == 1 ? _light : _dark;
          },
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(await pane.sample(tester), closeTo(20, 1));
      stage.value = 1;
      await tester.pump(const Duration(milliseconds: 30));
      expect(await pane.sample(tester), greaterThan(125));
      pane.width.value = 210;
      await tester.pump(const Duration(milliseconds: 20));
      expect(await pane.sample(tester), greaterThan(160));
      await tester.pumpAndSettle();
      expect(await pane.sample(tester), 238);
      stage.value = 2;
      await tester.pump();
      expect(await pane.sample(tester), 20);
      pane.navigator.currentState!.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(
        await pane.sample(tester),
        closeTo(20, 1),
        reason: 'pop must capture the current view',
      );
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a second filtered page fades back to the live first page', (
    tester,
  ) async {
    final pane = _Pane();
    final shade = ValueNotifier<int>(80);
    addTearDown(shade.dispose);
    Widget filtered(Widget child) => ClipRect(
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 4, sigmaY: 4),
        child: child,
      ),
    );

    await tester.pumpWidget(pane.build());
    await tester.pumpAndSettle();
    pane.push(
      filtered(
        ValueListenableBuilder(
          valueListenable: shade,
          builder: (_, value, _) =>
              ColoredBox(color: Color.fromARGB(255, value, value, value)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(await pane.sample(tester), 80);
    pane.push(filtered(_light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(await pane.sample(tester), inExclusiveRange(80, 238));
    await tester.pumpAndSettle();
    expect(await pane.sample(tester), 238);

    shade.value = 120;
    pane.navigator.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(await pane.sample(tester), inExclusiveRange(120, 238));
    await tester.pumpAndSettle();
    expect(await pane.sample(tester), 120);
    expect(pane.navigator.currentState!.canPop(), isTrue);
    pane.navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(await pane.sample(tester), 20);
  });

  testWidgets(
    'interrupted push reverses without jumping or resetting the parent',
    (tester) async {
      final pane = _Pane();
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        pane.build(
          root: ListView(
            controller: scroll,
            children: const [SizedBox(height: 800, child: _dark)],
          ),
        ),
      );
      await tester.pumpAndSettle();
      scroll.jumpTo(90);
      await tester.pump();
      pane.push();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final middle = await pane.sample(tester);
      pane.navigator.currentState!.pop();
      await tester.pump();
      expect(await pane.sample(tester), closeTo(middle, 1));
      await tester.pump(const Duration(milliseconds: 16));
      expect(await pane.sample(tester), lessThan(middle));
      await tester.pumpAndSettle();
      expect(scroll.offset, 90);
      expect(pane.navigator.currentState!.canPop(), isFalse);
      pane.push();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/common/widgets/hero_dialog_route.dart';
import 'package:fourier/common/widgets/interactiveviewer_gallery/interactive_viewer_boundary.dart';

void main() {
  final viewer = find.byType(InteractiveViewerBoundary);
  final slide = find.descendant(
    of: viewer,
    matching: find.byType(SlideTransition),
  );
  Offset offset(WidgetTester tester) =>
      tester.widget<SlideTransition>(slide).position.value;

  Future<void> openViewer(
    WidgetTester tester, {
    VoidCallback? onDismissed,
    VoidCallback? onReset,
  }) async {
    final controller = TransformationController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final navigator = Navigator.of(tester.element(find.byType(Scaffold)));
    navigator.push(
      HeroDialogRoute<void>(
        builder: (context) => InteractiveViewerBoundary(
          boundaryWidth: MediaQuery.widthOf(context),
          controller: controller,
          maxScale: 5,
          minScale: 1,
          onDismissed: onDismissed == null
              ? null
              : () {
                  onDismissed();
                  navigator.pop();
                },
          onReset: onReset,
          child: const SizedBox.expand(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'short drags rebound and a drag past the viewport dismisses once',
    (tester) async {
      var dismissals = 0;
      var resets = 0;
      await openViewer(
        tester,
        onDismissed: () => dismissals++,
        onReset: () => resets++,
      );
      final height = tester.getSize(viewer).height;
      await tester.drag(viewer, Offset(0, height * 0.15));
      await tester.pump();
      expect(offset(tester).dy, greaterThan(0));
      await tester.pumpAndSettle();
      expect(offset(tester), Offset.zero);
      expect(dismissals, 0);

      await tester.drag(viewer, Offset(0, height * 1.5));
      await tester.pumpAndSettle();
      expect(resets, 2);
      expect(dismissals, 1);
      expect(viewer, findsNothing);
    },
  );

  testWidgets(
    'a viewer without a dismiss callback rebounds after a long drag',
    (tester) async {
      await openViewer(tester);
      await tester.drag(viewer, Offset(0, tester.getSize(viewer).height * 1.5));
      await tester.pumpAndSettle();
      expect(offset(tester), Offset.zero);
    },
  );
}

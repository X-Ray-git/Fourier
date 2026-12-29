import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/common/widgets/no_overscroll_indicator_behavior.dart';

void main() {
  testWidgets(
    'a mounted list picks up a new fling cap without losing its offset',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final list = ListView(
        controller: controller,
        children: const [SizedBox(height: 2400)],
      );
      Future<void> setCap(double cap) => tester.pumpWidget(
        MaterialApp(
          home: ScrollConfiguration(
            behavior: NoOverscrollIndicatorBehavior(macosMaxFlingVelocity: cap)
                .copyWith(scrollbars: false),
            child: list,
          ),
        ),
      );

      await setCap(2000);
      final state = tester.state<ScrollableState>(find.byType(Scrollable));
      final first = controller.position;
      if (Platform.isMacOS) expect(first.physics.maxFlingVelocity, 2000);
      controller.jumpTo(120);
      await setCap(2000);
      expect(controller.position, same(first));

      await setCap(5000);
      expect(tester.state(find.byType(Scrollable)), same(state));
      expect(controller.offset, 120);
      expect(
        controller.position.physics.maxFlingVelocity,
        Platform.isMacOS ? 5000 : first.physics.maxFlingVelocity,
      );
    },
  );
}

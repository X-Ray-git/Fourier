import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/common/widgets/app_glass.dart';
import 'package:fourier/common/widgets/app_glass_selection_button.dart';
import 'package:fourier/common/widgets/app_glass_sync_button.dart';

void main() {
  final buttons = <String, Widget Function(bool enabled)>{
    'sync': (enabled) =>
        AppGlassSyncButton(syncing: !enabled, onPressed: () {}),
    'icon': (enabled) => AppGlassIconButton(
      icon: Icons.add,
      tooltip: 'Add',
      onPressed: enabled ? () {} : null,
    ),
    'label': (enabled) =>
        AppGlassButton(label: 'Add', onPressed: enabled ? () {} : null),
    'selection': (enabled) => AppGlassMorphSelectionButton<int>(
      value: 0,
      enabled: enabled,
      title: 'Sort',
      titleIcon: Icons.sort,
      tooltip: 'Sort',
      options: const [
        AppGlassSelectionOption(value: 0, label: 'A', icon: Icons.arrow_upward),
        AppGlassSelectionOption(
          value: 1,
          label: 'B',
          icon: Icons.arrow_downward,
        ),
      ],
      onChanged: (_) {},
    ),
  };

  for (final button in buttons.entries) {
    testWidgets('${button.key} button forgets hover and press when disabled', (
      tester,
    ) async {
      Future<void> setEnabled(bool enabled) => tester.pumpWidget(
        MaterialApp(home: Center(child: button.value(enabled))),
      );
      final scale = find.byType(AnimatedScale);
      Color? fill() {
        final content = tester.widget<AnimatedContainer>(
          find.descendant(of: scale, matching: find.byType(AnimatedContainer)),
        );
        return (content.decoration as BoxDecoration).color;
      }

      await setEnabled(true);
      final resting = fill();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(scale));
      await tester.pump();
      expect(fill(), isNot(resting));
      await mouse.down(tester.getCenter(scale));
      await tester.pump(const Duration(milliseconds: 120));
      expect(tester.widget<AnimatedScale>(scale).scale, lessThan(1));

      await setEnabled(false);
      await mouse.up();
      await mouse.moveTo(Offset.zero);
      await setEnabled(true);
      expect(fill(), resting);
      expect(tester.widget<AnimatedScale>(scale).scale, 1);
    });
  }
}

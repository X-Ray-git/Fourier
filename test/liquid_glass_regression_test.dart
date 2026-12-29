import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/common/liquid_glass/liquid_glass.dart';
import 'package:fourier/common/liquid_glass/src/renderer/liquid_glass.dart';
import 'package:fourier/common/liquid_glass/src/renderer/liquid_glass_blend_group.dart';
import 'package:fourier/common/liquid_glass/src/renderer/rendering/liquid_glass_render_object.dart';
import 'package:fourier/common/liquid_glass/utils/glass_quality_adapter.dart';
import 'package:fourier/common/liquid_glass/widgets/shared/lightweight_liquid_glass.dart';
import 'package:fourier/common/widgets/app_glass_selection_button.dart';

void main() {
  testWidgets('cold glass surfaces repaint together when the shader loads', (
    tester,
  ) async {
    LightweightLiquidGlass.resetForTesting();
    addTearDown(LightweightLiquidGlass.resetForTesting);
    const surface = LightweightLiquidGlass(
      shape: LiquidOval(),
      settings: LiquidGlassSettings(blur: 5),
      child: SizedBox.square(dimension: 30),
    );
    await tester.pumpWidget(
      const MediaQuery(
        data: MediaQueryData(),
        child: Row(
          textDirection: TextDirection.ltr,
          children: [surface, surface],
        ),
      ),
    );
    expect(tester.layers.whereType<BackdropFilterLayer>(), isEmpty);
    await tester.pumpAndSettle();
    expect(tester.layers.whereType<BackdropFilterLayer>(), hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('interactive fallback keeps blur only for high contrast', (
    tester,
  ) async {
    for (final highContrast in [false, true]) {
      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData(highContrast: highContrast),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: AdaptiveGlass(
              isInteractive: true,
              quality: highContrast
                  ? GlassQuality.standard
                  : GlassQuality.minimal,
              shape: const LiquidOval(),
              settings: const LiquidGlassSettings(saturation: 1),
              child: const SizedBox.square(dimension: 30),
            ),
          ),
        ),
      );
      expect(find.byType(LightweightLiquidGlass), findsNothing);
      expect(
        find.byType(BackdropFilter),
        highContrast ? findsOneWidget : findsNothing,
      );
    }
  });

  testWidgets('reduced motion skips the spring and hands off on close', (
    tester,
  ) async {
    final controller = GlassMorphController(vsync: tester);
    addTearDown(controller.dispose);
    final values = <double>[];
    controller.animation.addListener(() => values.add(controller.value));
    controller.setDisableAnimations(true);
    controller.open();
    expect(controller.value, 1);
    expect(controller.animation.isAnimating, isFalse);
    expect(controller.isShowing, isTrue);
    expect(controller.hasHandedOff, isFalse);
    controller.close();
    expect(controller.isShowing, isFalse);
    expect(controller.hasHandedOff, isTrue);
    expect(controller.animation.isAnimating, isFalse);
    expect(controller.value, 0);
    await tester.pump(const Duration(milliseconds: 200));
    expect(values, [1, 0]);
    controller.open();
    expect(controller.hasHandedOff, isFalse);
  });

  testWidgets('reduced motion also settles an active transition', (
    tester,
  ) async {
    final controller = GlassMorphController(vsync: tester);
    addTearDown(controller.dispose);
    controller.open();
    expect(controller.animation.isAnimating, isTrue);
    controller.setDisableAnimations(true);
    expect(controller.value, 1);
    controller.setDisableAnimations(false);
    controller.close();
    expect(controller.animation.isAnimating, isTrue);
    controller.setDisableAnimations(true);
    expect(controller.hasHandedOff, isTrue);
    expect(controller.isShowing, isFalse);
  });

  testWidgets('switching to reduced motion while a menu opens is safe', (
    tester,
  ) async {
    final reduceMotion = ValueNotifier(false);
    addTearDown(reduceMotion.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: reduceMotion,
            builder: (context, disable, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: disable),
              child: child!,
            ),
            child: AppGlassMorphSelectionButton<int>(
              value: 0,
              title: '范围',
              titleIcon: Icons.sort_rounded,
              tooltip: '范围',
              options: const [
                AppGlassSelectionOption(
                  value: 0,
                  label: '未读',
                  icon: Icons.mail,
                ),
                AppGlassSelectionOption(
                  value: 1,
                  label: '全部',
                  icon: Icons.list,
                ),
              ],
              onChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.mail));
    await tester.pump();
    reduceMotion.value = true;
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('全部'));
    await tester.pump();
    expect(find.text('全部'), findsNothing);
  });

  test('wrap forwards both adaptive quality thresholds', () {
    final scope = LiquidGlassWidgets.wrap(
      adaptiveQuality: true,
      adaptiveConfig: const GlassAdaptiveScopeConfig(
        warmupPremiumThresholdMs: 11,
        warmupStandardThresholdMs: 16,
      ),
      child: const SizedBox.shrink(),
    ) as GlassAdaptiveScope;
    expect(scope.warmupPremiumThresholdMs, 11);
    expect(scope.warmupStandardThresholdMs, 16);
  });

  test('warmup reports quality and reset keeps a stopped adapter stopped', () {
    addTearDown(GlassQualityAdapter.clearSessionCache);
    final changes = <(GlassQuality, GlassQuality)>[];
    final results = <(GlassQuality, double, int)>[];
    final adapter = GlassQualityAdapter(
      minQuality: GlassQuality.minimal,
      maxQuality: GlassQuality.premium,
      targetFrameMs: 16,
      allowStepUp: false,
      warmupPremiumThresholdMs: 11,
      warmupStandardThresholdMs: 16,
      onQualityChanged: (from, to) => changes.add((from, to)),
      onWarmupComplete: (quality, p75, frames) =>
          results.add((quality, p75, frames)),
    );
    final count = GlassQualityAdapter.warmupFrames;
    adapter.simulateFrameTimings(
      List.filled(
        GlassQualityAdapter.skipInitialFrames + count,
        ui.FrameTiming(
          vsyncStart: 0,
          buildStart: 0,
          buildFinish: 0,
          rasterStart: 0,
          rasterFinish: 15000,
          rasterFinishWallTime: 15000,
        ),
      ),
    );
    expect(changes, [(GlassQuality.premium, GlassQuality.standard)]);
    expect(results, [(GlassQuality.standard, 15.0, count)]);
    adapter.reset();
    expect(adapter.phase, AdaptivePhase.warmup);
    expect(adapter.isRunning, isFalse);
    expect(adapter.currentQuality, GlassQuality.standard);
  });

  testWidgets('spring controller respects its initial value and bounds', (
    tester,
  ) async {
    final spring = GlassSpring.smooth();
    final controller = SingleSpringController(
      vsync: tester,
      spring: spring,
      initialValue: 3,
      lowerBound: 2,
      upperBound: 4,
    );
    addTearDown(controller.dispose);
    expect(controller.spring, same(spring));
    expect(controller.value, 3);
    controller.setValue(5);
    expect(controller.value, 4);
    controller.setValue(1);
    expect(controller.value, 2);
  });

  testWidgets('a radius-only theme change rebuilds dependents', (tester) async {
    final radii = <double?>[];
    final child = Builder(
      builder: (context) {
        radii.add(GlassTheme.of(context).data.light.borderRadius);
        return const SizedBox.shrink();
      },
    );
    for (final radius in [10.0, 10.0, 20.0]) {
      await tester.pumpWidget(
        GlassTheme(
          data: GlassThemeData(
            light: GlassThemeVariant.light.copyWith(borderRadius: radius),
          ),
          child: child,
        ),
      );
    }
    expect(radii, [10, 20]);
  });

  testWidgets('shape changes rebuild geometry and detach empties the group', (
    tester,
  ) async {
    final program = await ui.FragmentProgram.fromAsset(
      'shaders/liquid_glass/liquid_glass_geometry_blended.frag',
    );
    final shader = program.fragmentShader();
    addTearDown(shader.dispose);
    final link = GlassGroupLink();
    final owner = PipelineOwner();
    final group = RenderLiquidGlassBlendGroup(
      renderLink: GeometryRenderLink(),
      geometryShader: shader,
      devicePixelRatio: 1,
      settings: const LiquidGlassSettings(),
      link: link,
      blend: 0,
    );
    group.attach(owner);
    expect(group.maybeRebuildGeometry(), isNull);
    final shape = RenderLiquidGlass(
      shape: const LiquidOval(),
      glassContainsChild: false,
      blendGroupLink: link,
    );
    group.child = shape;
    group.layout(BoxConstraints.tight(const Size(80, 40)));
    expect(link.hasShapes, isTrue);
    final initial = group.maybeRebuildGeometry()!;
    expect(initial.shapes.single.shape, isA<LiquidOval>());
    expect(group.maybeRebuildGeometry(), same(initial));
    const rounded = LiquidRoundedSuperellipse(borderRadius: 12);
    shape.shape = rounded;
    shape.glassContainsChild = true;
    expect(link.shapeEntries.single.value, (rounded, true));
    final updated = group.maybeRebuildGeometry()!.shapes.single;
    expect(updated.rawCornerRadius, 12);
    expect(updated.glassContainsChild, isTrue);
    group.child = null;
    expect(link.hasShapes, isFalse);
    expect(group.maybeRebuildGeometry(), isNull);
    shape.dispose();
    group.detach();
    group.dispose();
    link.dispose();
    owner.dispose();
  });
}

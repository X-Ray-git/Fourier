import 'package:flutter/cupertino.dart'
    show CupertinoDesktopTextSelectionToolbarButton;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/pages/article/widgets/article_selection_menu.dart';
import 'package:fourier/pages/article/widgets/html_chunk_card.dart';
import 'package:fourier/utils/html_chunk_parser.dart';

const _text = 'Fourier reads articles';

Future<RenderParagraph> _mount(
  WidgetTester tester,
  ValueChanged<SelectedContent?> onSelectionChanged,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomRight,
          child: SelectionArea(
            contextMenuBuilder: buildArticleSelectionMenu,
            onSelectionChanged: onSelectionChanged,
            child: SizedBox(
              width: 340,
              child: HtmlChunkCard(
                chunk: HtmlChunkParser.parseSync('<p>$_text</p>').single,
                articleId: 'menu-test',
                maxWidth: 340,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  return tester.renderObject<RenderParagraph>(find.byType(RichText).last);
}

Offset _point(RenderParagraph p, int index) => p.localToGlobal(
  p.getOffsetForCaret(TextPosition(offset: index), Rect.zero) +
      Offset(1, p.preferredLineHeight / 2),
);

void main() {
  testWidgets(
    'macOS selection fades without backdrop readback and keeps copy and select all',
    (tester) async {
      String? copied;
      String? selection;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = call.arguments['text'] as String;
          }
          return null;
        },
      );
      final paragraph = await _mount(tester, (v) => selection = v?.plainText);
      final toolbar = find.byType(DesktopTextSelectionToolbar);
      final button = find.byType(CupertinoDesktopTextSelectionToolbarButton);
      Future<void> open(int index) async {
        final point = _point(paragraph, index);
        await tester.tapAt(
          point,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          tester.widget<DesktopTextSelectionToolbar>(toolbar).anchor,
          point,
        );
        expect(find.byType(BackdropFilter), findsNothing);
        expect(button, findsNWidgets(2));
        final fades = tester.widgetList<FadeTransition>(
          find.ancestor(of: toolbar, matching: find.byType(FadeTransition)),
        );
        expect(
          fades.any((w) => w.opacity.value > 0 && w.opacity.value < 1),
          isTrue,
        );
        await tester.pumpAndSettle();
        final bounds = tester.getRect(find.byType(Scaffold));
        for (final b in button.evaluate()) {
          expect(
            bounds.contains(tester.getCenter(find.byWidget(b.widget))),
            isTrue,
          );
        }
      }

      await open(2);
      expect(selection, 'Fourier');
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copied, 'Fourier');
      expect(toolbar, findsNothing);
      await open(16);
      expect(selection, 'articles');
      await tester.tap(find.text('Select All'));
      await tester.pumpAndSettle();
      expect(selection, _text);
      expect(toolbar, findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('Android long press still opens the adaptive mobile toolbar', (
    tester,
  ) async {
    final paragraph = await _mount(tester, (_) {});
    await tester.longPressAt(_point(paragraph, 2));
    await tester.pumpAndSettle();
    expect(find.byType(TextSelectionToolbar), findsOneWidget);
    expect(find.byType(DesktopTextSelectionToolbar), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}

import 'package:flutter/material.dart';

/// Keep Flutter's selection actions, anchor and fade. On macOS the default
/// toolbar puts a BackdropFilter inside that fade, which can drop the whole
/// window frame when Impeller reuses a texture from a different display gamut.
Widget buildArticleSelectionMenu(
  BuildContext context,
  SelectableRegionState region,
) {
  if (Theme.of(context).platform != TargetPlatform.macOS) {
    return AdaptiveTextSelectionToolbar.selectableRegion(
      selectableRegionState: region,
    );
  }

  final items = region.contextMenuButtonItems;
  if (items.isEmpty) return const SizedBox.shrink();

  // The desktop shell uses a solid surface. The buttons keep the macOS
  // appearance and the same inset as the Cupertino desktop menu.
  final buttons = AdaptiveTextSelectionToolbar.getAdaptiveButtons(
    context,
    items,
  );
  return DesktopTextSelectionToolbar(
    anchor: region.contextMenuAnchors.primaryAnchor,
    children: [
      Padding(
        padding: const EdgeInsets.all(6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: buttons.toList(),
        ),
      ),
    ],
  );
}

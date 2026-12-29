import 'package:flutter/material.dart';

import '../../services/animation_activity_monitor.dart';
import 'diagnostic_activity_marker.dart';

class LoadingWidget extends StatelessWidget {
  final String? msg;

  const LoadingWidget({super.key, this.msg});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DiagnosticActivityMarker(
            kind: AnimationActivityKind.pageLoadingSpinner,
            child: CircularProgressIndicator(color: colorScheme.primary),
          ),
          if (msg != null) ...[
            const SizedBox(height: 16),
            Text(
              msg!,
              style: TextStyle(
                color: colorScheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

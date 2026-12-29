import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../common/widgets/feedback_toast.dart';
import 'mobile_settings_chrome.dart';

class AndroidBadgeSetting extends StatelessWidget {
  const AndroidBadgeSetting({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final String value;
  final ValueChanged<String> onChanged;

  Future<void> _select(BuildContext context, String strategy) async {
    if (strategy == 'off') {
      onChanged(strategy);
      return;
    }

    var granted = false;
    try {
      granted = (await Permission.notification.request()).isGranted;
    } on PlatformException {
      // Some launchers can still show a badge without notification access.
    } on MissingPluginException {
      // Keep the selected badge preference on unsupported devices.
    }
    if (!context.mounted) return;
    // Write even on reselection so the timeline refreshes after a grant.
    onChanged(strategy);
    if (!granted) {
      AppFeedback.warning('未获得通知权限', '部分桌面可能无法显示角标，可在系统设置中允许 Fourier 发送通知');
    }
  }

  @override
  Widget build(BuildContext context) => MobileSettingsSelectField<String>(
    value: value,
    options: const ['unread_count', 'dot_only', 'off'],
    labelFor: (option) => switch (option) {
      'unread_count' => '显示未读数量',
      'dot_only' => '仅显示红点',
      'off' => '关闭角标',
      _ => option,
    },
    label: '应用角标',
    helper: '选择或重选显示规则可申请通知权限',
    allowReselect: true,
    onChanged: (option) => _select(context, option),
  );
}

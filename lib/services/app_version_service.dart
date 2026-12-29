import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';

abstract final class AppVersionService {
  static String _version = '0.0.0';

  static String get version => _version;

  static Future<void> init() async {
    try {
      final info = await PackageInfo.fromPlatform();
      _version = info.version;
    } catch (error) {
      debugPrint('AppVersion init skipped: $error');
    }
  }
}

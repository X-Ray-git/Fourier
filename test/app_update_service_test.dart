import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/services/app_update_service.dart';
import 'package:path_provider/path_provider.dart';

import 'support/hive_test_helper.dart';

void main() {
  test(
    'cancelling a cached APK handoff leaves it available for retry',
    () async {
      await HiveTestHelper.setUp();
      addTearDown(HiveTestHelper.tearDown);
      final directory = await getTemporaryDirectory();
      final file = File('${directory.path}/test.apk');
      final bytes = [1, 2, 3];
      await file.writeAsBytes(bytes);
      final release = AppUpdateRelease(
        version: '2.0.0',
        name: 'test',
        notes: '',
        publishedAt: null,
        asset: AppUpdateAsset(
          name: 'test.apk',
          size: bytes.length,
          sha256: sha256.convert(bytes).toString(),
          downloadUrl: Uri.parse('https://example.invalid/test.apk'),
        ),
      );
      const channel = MethodChannel('io.github.xraygit.fourier/app_update');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Future<bool> install(CancelToken token) =>
          AppUpdateService.downloadAndInstallAndroid(
            release,
            onProgress: (_, _) => fail('cached file should not be downloaded'),
            cancelToken: token,
          );
      final token = CancelToken();
      final attempt = install(token);
      token.cancel('dialog_disposed');
      await expectLater(attempt, throwsA(same(token.cancelError)));
      expect(calls, isEmpty);
      expect(await file.readAsBytes(), bytes);
      expect(await install(CancelToken()), isTrue);
      expect(calls.single.method, 'installAndroidApk');
      expect(calls.single.arguments, file.path);
    },
  );

  group('AppUpdateService.compareVersions', () {
    test('compares semantic version components numerically', () {
      expect(AppUpdateService.compareVersions('2.1.0', '2.0.9'), isPositive);
      expect(AppUpdateService.compareVersions('2.0.10', '2.0.9'), isPositive);
      expect(AppUpdateService.compareVersions('1.9.9', '2.0.0'), isNegative);
    });

    test('accepts a release tag prefix', () {
      expect(AppUpdateService.compareVersions('v2.0.0', '2.0.0'), 0);
    });

    test('rejects unsupported version formats', () {
      expect(
        () => AppUpdateService.compareVersions('2.0.0-beta.1', '2.0.0'),
        throwsFormatException,
      );
    });
  });

  group('AppUpdateService.parseAndroidReleaseData', () {
    test('selects the signed Android asset for the release version', () {
      final release = AppUpdateService.parseAndroidReleaseData({
        'tag_name': 'v2.1.0',
        'name': 'v2.1.0',
        'body': 'release notes',
        'published_at': '2026-08-18T12:00:00Z',
        'assets': [
          {
            'name': 'Fourier-macOS-arm64-v2.1.0.zip',
            'browser_download_url': 'https://example.test/macos.zip',
            'size': 20,
            'digest': 'sha256:${List.filled(64, 'a').join()}',
          },
          {
            'name': 'Fourier-android-v2.1.0.apk',
            'browser_download_url': 'https://example.test/android.apk',
            'size': 10,
            'digest': 'sha256:${List.filled(64, 'b').join()}',
          },
        ],
      });

      expect(release.version, '2.1.0');
      expect(release.asset.name, 'Fourier-android-v2.1.0.apk');
      expect(release.asset.sha256, List.filled(64, 'b').join());
    });

    test('rejects an asset without a GitHub digest', () {
      expect(
        () => AppUpdateService.parseAndroidReleaseData({
          'tag_name': 'v2.1.0',
          'assets': [
            {
              'name': 'Fourier-android-v2.1.0.apk',
              'browser_download_url': 'https://example.test/android.apk',
              'size': 10,
              'digest': null,
            },
          ],
        }),
        throwsFormatException,
      );
    });
  });
}

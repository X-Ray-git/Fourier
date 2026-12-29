import 'package:fourier/services/app_license_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(AppLicenseService.register);

  test('registers bundled project and third-party licenses', () async {
    final entries = await LicenseRegistry.licenses.toList();
    final packages = entries.expand((entry) => entry.packages).toSet();

    expect(
      packages,
      containsAll(<String>{
        'Fourier',
        'Folo',
        'Fourier third-party notices',
        'PiliPlus',
        'Flutter',
        'interactiveviewer_gallery',
        'liquid_glass_widgets',
        'liquid_glass_renderer',
        'weibo-emoji (EqualMa)',
        'weibo-face (itorr)',
      }),
    );
  });

  test('builds a sorted package catalog without duplicate text', () async {
    LicenseRegistry.addLicense(() async* {
      for (final text in ['first', 'second', 'first']) {
        yield LicenseEntryWithLineBreaks(['alpha-test'], text);
      }
    });
    final records = await AppLicenseService.loadCatalog();
    final names = records.map((record) => record.packageName).toList();

    expect(records, isNotEmpty);
    expect(names.first, 'Fourier');
    expect(names, contains('PiliPlus'));
    expect(names.toSet(), hasLength(names.length));
    final remaining = names.skip(1).map((name) => name.toLowerCase());
    expect(remaining, orderedEquals(remaining.toList()..sort()));
    expect(records.every((record) => record.text.trim().isNotEmpty), isTrue);
    final sample = records.singleWhere((r) => r.packageName == 'alpha-test');
    expect(sample.text, 'first\n\n---\n\nsecond');
  });
}

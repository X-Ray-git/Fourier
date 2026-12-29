import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/utils/color_parser.dart';

void main() {
  group('ColorParser', () {
    test('RGB has three channels and only RGBA accepts optional alpha', () {
      const opaque = Color.fromRGBO(18, 52, 86, 1.0);
      expect(ColorParser.parseCssColor('RGB(18,52, 86)'), opaque);
      expect(ColorParser.parseCssColor('rgba(18, 52, 86)'), opaque);
      expect(ColorParser.parseCssColor('rgb(18, 52, 86, 0.5)'), isNull);
      expect(
        ColorParser.parseCssColor('rgba(18, 52, 86, 0.5)'),
        const Color.fromRGBO(18, 52, 86, 0.5),
      );
    });

    test('parses supported hexadecimal CSS colors', () {
      expect(ColorParser.parseCssColor('#0f8'), const Color(0xFF00FF88));
      expect(ColorParser.parseCssColor('#123456'), const Color(0xFF123456));
      expect(ColorParser.parseCssColor('#12345680'), const Color(0x80123456));
    });

    test(
      'returns null instead of throwing for malformed hexadecimal colors',
      () {
        expect(ColorParser.parseCssColor('#0g0'), isNull);
        expect(ColorParser.parseCssColor('#12345z'), isNull);
        expect(ColorParser.parseCssColor('#'), isNull);
      },
    );
  });
}

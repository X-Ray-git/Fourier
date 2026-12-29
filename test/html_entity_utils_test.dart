import 'package:fourier/utils/html_entity_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('decodeText decodes common named and numeric entities', () {
    expect(
      HtmlEntityUtils.decodeText(
        'OpenClaw &amp; DeepSeek &#8211; &quot;fast&quot;',
      ),
      'OpenClaw & DeepSeek \u2013 "fast"',
    );
    expect(HtmlEntityUtils.decodeText('A &#x26; B'), 'A & B');
    expect(HtmlEntityUtils.decodeText('A &#X26; B'), 'A & B');
    const invalid = '&#XD800; &#X110000; &#X0;';
    expect(HtmlEntityUtils.decodeText(invalid), invalid);
    expect(HtmlEntityUtils.decodeText('A &ndash; B'), 'A \u2013 B');
    expect(HtmlEntityUtils.decodeText('A&ensp;B'), 'A B');
    expect(HtmlEntityUtils.decodeText('A&emsp;B'), 'A B');
    expect(HtmlEntityUtils.decodeText('A&middot;B'), 'A\u00B7B');
    expect(
      HtmlEntityUtils.decodeText('A&notARealEntity;B'),
      'A&notARealEntity;B',
    );
  });

  test(
    'decodeText keeps non-entity text and literal angle brackets intact',
    () {
      expect(HtmlEntityUtils.decodeText('A < B && C > D'), 'A < B && C > D');
    },
  );
}

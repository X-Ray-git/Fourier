import 'dart:convert';

const videoEmbedClientBaseUrl = 'https://github.com/X-Ray-git/Fourier/';

String buildVideoEmbedDocument(Uri uri, {required String title}) {
  const escape = HtmlEscape(HtmlEscapeMode.attribute);
  final escapedUrl = escape.convert(uri.toString());
  final escapedTitle = escape.convert(title);
  return '''
<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
  <meta name="referrer" content="strict-origin-when-cross-origin">
  <style>
    html, body { margin: 0; width: 100%; height: 100%; overflow: hidden; background: #000; }
    iframe { display: block; width: 100%; height: 100%; border: 0; }
  </style>
</head>
<body>
  <iframe
    src="$escapedUrl"
    title="$escapedTitle"
    allow="autoplay; encrypted-media; picture-in-picture; fullscreen"
    allowfullscreen
    referrerpolicy="strict-origin-when-cross-origin">
  </iframe>
</body>
</html>
''';
}

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fourier/pages/article/widgets/html_chunk_card.dart';
import 'package:fourier/services/article_image_cache_service.dart';
import 'package:fourier/utils/html_chunk_parser.dart';

// Keep the real image widget on its placeholder without starting a download.
class _PendingImageCache extends Fake implements ImageCacheManager {
  @override
  Stream<FileResponse> getImageFile(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
    int? maxHeight,
    int? maxWidth,
  }) => const Stream.empty();
}

void main() {
  test(
    'escaped text survives a second HTML parse in paragraphs and headings',
    () {
      final chunks = HtmlChunkParser.parseSync(
        '&lt;stdatomic.h&gt;'
        '<h2>&lt;vector&gt; &amp;amp; <em>API</em>'
        '<img src="//example.com/icon.png"></h2>',
      );

      expect(chunks.map((chunk) => chunk.type), [
        HtmlChunkType.paragraph,
        HtmlChunkType.heading,
        HtmlChunkType.image,
      ]);
      expect(chunks.first.content, '&lt;stdatomic.h&gt;');
      expect(chunks[1].content, '&lt;vector&gt; &amp;amp; <em>API</em>');
    },
  );

  test('heading keeps linked text and emits its nested image once', () {
    final chunks = HtmlChunkParser.parseSync(
      '<h2><a href="#details"><strong>标题</strong>'
      '<img src=" //example.com/photo.png "></a></h2>',
    );

    expect(chunks.map((chunk) => chunk.type), [
      HtmlChunkType.heading,
      HtmlChunkType.image,
    ]);
    expect(chunks.first.headingLevel, 2);
    expect(chunks.first.content, '<a href="#details"><strong>标题</strong></a>');
    expect(chunks.last.imageSrc, 'https://example.com/photo.png');
  });

  test('relative lengths and line height do not set media dimensions', () {
    final chunks = HtmlChunkParser.parseSync('''
<img src="https://example.com/a" width="100%" height="2em"
     style="max-width: 120px; line-height: 40px">
<iframe src="https://example.com/b" style="width: 80vw; height: 50%"></iframe>
<img src="https://example.com/c" width="-20" height="30px-invalid">
''');

    expect(chunks, hasLength(3));
    for (final chunk in chunks) {
      expect(chunk.imageWidth, isNull);
      expect(chunk.imageHeight, isNull);
    }
  });

  test('fixed attributes take precedence over exact style properties', () {
    final chunks = HtmlChunkParser.parseSync('''
<img src="https://example.com/a" width="320" height="auto"
     style="width: 40px; line-height: 20px; HEIGHT: 120.5px !important">
<img src="https://example.com/b" width="100%" height="64px"
     style="min-width: 1px; width: 128px">
''');

    expect((chunks.first.imageWidth, chunks.first.imageHeight), (320, 120.5));
    expect((chunks.last.imageWidth, chunks.last.imageHeight), (128, 64));
  });

  test('absolute CSS lengths convert to pixels', () {
    for (final unit in ['1in', '2.54cm', '25.4mm', '101.6Q', '72pt', '6pc']) {
      expect(HtmlChunkParser.pixelDimension(unit), closeTo(96, 0.001));
    }
  });

  testWidgets('image width caps survive parsing and preserve proportions', (
    tester,
  ) async {
    ArticleImageCacheService.setEnabledForTesting(false);
    final previous = CachedNetworkImageProvider.defaultCacheManager;
    CachedNetworkImageProvider.defaultCacheManager = _PendingImageCache();
    addTearDown(() {
      CachedNetworkImageProvider.defaultCacheManager = previous;
      ArticleImageCacheService.setEnabledForTesting(null);
    });
    Future<Size> render(String attrs, {bool embedded = false}) async {
      final image = '<img src="https://example.com/logo.png" $attrs>';
      final chunk = HtmlChunkParser.parseSync(
        embedded ? '<blockquote>$image</blockquote>' : image,
      ).single;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HtmlChunkCard(chunk: chunk, articleId: 'logo', maxWidth: 400),
          ),
        ),
      );
      return tester.getSize(find.byType(CachedNetworkImage));
    }

    expect((await render('style="max-width:96px"')).width, 96);
    expect(
      await render('width="640" height="320" style="max-width:96px"'),
      const Size(96, 48),
    );
    expect(
      await render('width="64" height="32" style="max-width:96px"'),
      const Size(64, 32),
    );
    expect((await render('width="50%" style="max-width:250px"')).width, 200);
    expect((await render('style="width:75%;max-width:50%"')).width, 200);
    expect((await render('style="max-width:800px"')).width, 400);
    expect(
      await render(
        'style="width:320px; height:160px; max-width:96px"',
        embedded: true,
      ),
      const Size(96, 48),
    );
  });

  test(
    'layout can use maximum dimensions without overriding intrinsic size',
    () {
      const style = 'min-height: 2px; max-height: 24px; line-height: 18px';
      expect(HtmlChunkParser.stylePixelDimension(style, 'height'), isNull);
      expect(
        HtmlChunkParser.stylePixelDimension(style, 'height', includeMax: true),
        24,
      );
    },
  );

  test('empty formatting structures do not become selectable text chunks', () {
    const html = '''
<p><br></p>
<p><span></span></p>
<p><a href="https://example.com"></a></p>
<blockquote><br></blockquote>
<ul><li><span></span></li></ul>
<table><tbody><tr><td><br></td></tr></tbody></table>
<source type="image/webp" srcset="https://example.com/image.webp">
<input disabled type="checkbox">
<button><svg></svg></button>
''';

    expect(HtmlChunkParser.parseSync(html), isEmpty);
  });

  test('meaningful text and widget-only content remain renderable', () {
    const html = '''
<p>Hello <code>world</code> <a href="https://example.com">link</a></p>
<blockquote><img src="https://example.com/image.webp"></blockquote>
<hr>
''';

    final chunks = HtmlChunkParser.parseSync(html);

    expect(
      chunks.map((chunk) => chunk.type),
      containsAll(<HtmlChunkType>[
        HtmlChunkType.paragraph,
        HtmlChunkType.blockquote,
        HtmlChunkType.horizontalRule,
      ]),
    );
  });

  test('resource-less media remains as an unavailable chunk', () {
    final chunks = HtmlChunkParser.parseSync('<audio></audio>');

    expect(chunks, hasLength(1));
    expect(chunks.single.type, HtmlChunkType.iframeVideo);
    expect(chunks.single.attributes['mediaTag'], 'audio');
    expect(chunks.single.attributes['mediaUnavailableReason'], 'missingSource');
    expect(chunks.single.imageSrc, isNull);
  });

  test('media with a source is not marked unavailable', () {
    final chunks = HtmlChunkParser.parseSync(
      '<video src="https://example.com/video.mp4"></video>',
    );

    expect(chunks, hasLength(1));
    expect(chunks.single.attributes['mediaTag'], 'video');
    expect(chunks.single.attributes, isNot(contains('mediaUnavailableReason')));
    expect(chunks.single.imageSrc, 'https://example.com/video.mp4');
  });

  test('audio with a child source is not marked unavailable', () {
    final chunks = HtmlChunkParser.parseSync(
      '<audio><source src="https://example.com/audio.mp3"></audio>',
    );

    expect(chunks, hasLength(1));
    expect(chunks.single.attributes['mediaTag'], 'audio');
    expect(chunks.single.attributes, isNot(contains('mediaUnavailableReason')));
    expect(chunks.single.imageSrc, 'https://example.com/audio.mp3');
  });

  test('compact author markup becomes one author-list chunk', () {
    const html = '''
<fourier-author-list>
  <fourier-author name="Jane Doe" handle="jane"
      avatar="https://example.com/jane.png"
      profile="https://huggingface.co/jane"></fourier-author>
  <fourier-author name="John Doe" handle="john"
      avatar="https://example.com/john.png"
      profile="https://huggingface.co/john"></fourier-author>
</fourier-author-list>
''';

    final chunks = HtmlChunkParser.parseSync(html);

    expect(chunks, hasLength(1));
    expect(chunks.single.type, HtmlChunkType.authorList);
    expect(chunks.single.authors, hasLength(2));
    expect(chunks.single.authors.first.name, 'Jane Doe');
    expect(chunks.single.authors.first.handle, 'jane');
    expect(
      chunks.single.authors.first.profileUrl,
      'https://huggingface.co/jane',
    );
  });

  test('legacy Auto Folo author markup remains readable', () {
    const html = '''
<auto-folo-author-list>
  <auto-folo-author name="Legacy Author"
      avatar="https://example.com/legacy.png"></auto-folo-author>
</auto-folo-author-list>
''';

    final chunks = HtmlChunkParser.parseSync(html);

    expect(chunks, hasLength(1));
    expect(chunks.single.type, HtmlChunkType.authorList);
    expect(chunks.single.authors.single.name, 'Legacy Author');
  });

  testWidgets('resource-less media explains the problem instead of hiding it', (
    tester,
  ) async {
    final chunk = HtmlChunkParser.parseSync('<iframe></iframe>').single;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HtmlChunkCard(
            chunk: chunk,
            articleId: 'entry-id',
            articleUrl: 'https://example.com/article',
            maxWidth: 420,
          ),
        ),
      ),
    );

    expect(find.text('嵌入内容不可用'), findsOneWidget);
    expect(find.text('源内容未提供可用的媒体地址'), findsOneWidget);
    expect(find.text('打开原文'), findsOneWidget);
  });

  testWidgets('HtmlChunkCard invalidates cached content when chunk changes', (
    tester,
  ) async {
    final first = HtmlChunkParser.parseSync('<p>First content</p>').single;
    final second = HtmlChunkParser.parseSync('<p>Second content</p>').single;

    Widget build(HtmlChunk chunk) => MaterialApp(
      home: Scaffold(
        body: HtmlChunkCard(
          key: const ValueKey('stable-chunk-slot'),
          chunk: chunk,
          articleId: 'entry-id',
          maxWidth: 420,
        ),
      ),
    );

    await tester.pumpWidget(build(first));
    expect(find.text('First content'), findsOneWidget);

    await tester.pumpWidget(build(second));
    expect(find.text('First content'), findsNothing);
    expect(find.text('Second content'), findsOneWidget);
  });

  testWidgets('Bilibili iframe renders as a lazy video player', (tester) async {
    final chunk = HtmlChunkParser.parseSync(
      '<iframe src="https://player.bilibili.com/player.html?bvid=BV1ZiM86BEwu&amp;autoplay=false"></iframe>',
    ).single;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HtmlChunkCard(
            chunk: chunk,
            articleId: 'entry-id',
            articleUrl: 'https://sspai.com/post/112169',
            maxWidth: 420,
          ),
        ),
      ),
    );

    expect(find.text('Bilibili'), findsOneWidget);
    expect(find.text('外部网页'), findsNothing);
  });
}

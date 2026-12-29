import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file/memory.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/pages/article/widgets/article_video_playback_shortcut.dart';
import 'package:fourier/pages/article/widgets/inline_video_player.dart';
import 'package:fourier/pages/article/widgets/media_play_button.dart';
import 'package:fourier/pages/article/widgets/shaka_embed_player.dart';
import 'package:fourier/pages/article/widgets/web_embed_video_player.dart';
import 'package:fourier/services/article_video_cache_service.dart';
import 'package:fourier/utils/storage.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import 'support/hive_test_helper.dart';

void main() {
  late _WebViews views;
  setUp(() {
    views = _WebViews();
    WebViewPlatform.instance = views;
  });

  Widget reader(Widget player, {bool covered = false}) => MaterialApp(
    home: TickerMode(enabled: !covered, child: player),
  );

  final officialPlayer = WebEmbedVideoPlayer(
    providerName: 'test',
    embedDocument: '<iframe src="https://video.test/embed"></iframe>',
    clientBaseUrl: 'https://reader.test/',
    externalUri: Uri.parse('https://video.test'),
    isAllowedMainFrameUri: (_) => false,
    startOnMount: true,
  );

  testWidgets(
    'macOS pauses all WebKit frames and unloads if the channel fails',
    (tester) async {
      views.useWebKit = true;
      const channel = MethodChannel(
        'io.github.xraygit.fourier/webview_controls',
      );
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      var failPause = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (failPause) throw PlatformException(code: 'WEBVIEW_NOT_FOUND');
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await tester.pumpWidget(reader(officialPlayer));
      await tester.pump();
      views.navigation.onFinished(officialPlayer.clientBaseUrl);
      final view = views.controller;
      await tester.pumpWidget(reader(officialPlayer, covered: true));
      expect(calls.last.method, 'pauseAllMediaPlayback');
      expect(calls.last.arguments, {'webViewIdentifier': 17});
      expect(view.documents.single, officialPlayer.embedDocument);
      await tester.pumpWidget(reader(officialPlayer));
      failPause = true;
      await tester.pumpWidget(reader(officialPlayer, covered: true));
      await tester.pump();
      expect(view.documents.last, isNot(contains('iframe')));
      expect(find.byType(MediaPlayButton), findsOneWidget);
    },
    skip: !Platform.isMacOS,
  );

  testWidgets(
    'covering the official embed unloads cross-origin media without WebKit',
    (tester) async {
      final player = officialPlayer;
      await tester.pumpWidget(reader(player));
      await tester.pump();
      final view = views.controller;
      expect(view.documents.single, player.embedDocument);
      views.navigation.onFinished(player.clientBaseUrl);
      await tester.pumpWidget(reader(player, covered: true));
      expect(view.documents.last, isNot(contains('iframe')));
      expect(view.documents, hasLength(2));
      await tester.pumpWidget(reader(player));
      expect(find.byType(MediaPlayButton), findsOneWidget);
      expect(view.documents, hasLength(2));
    },
  );

  testWidgets(
    'covering a loading Shaka session unloads it and ignores late callbacks',
    (tester) async {
      final uri = Uri.parse('https://video.test/player');
      var fallbacks = 0;
      final player = ShakaEmbedPlayer(
        debugLabel: 'late',
        sessionBuilder: () async =>
            ShakaEmbedSession(pageUri: uri, injectionScript: 'init()'),
        onFallback: () => fallbacks++,
      );
      await tester.pumpWidget(reader(player));
      final owner = tester.state(find.byType(ShakaEmbedPlayer));
      await tester.tap(find.byType(MediaPlayButton));
      await tester.pump();
      final view = views.controller;
      final navigation = views.navigation;
      Future<NavigationDecision> navigate(String url) async =>
          navigation.onNavigate(NavigationRequest(url: url, isMainFrame: true));
      expect(await navigate(uri.toString()), NavigationDecision.navigate);
      expect(
        await navigate('https://elsewhere.test'),
        NavigationDecision.prevent,
      );
      navigation.onFinished(uri.toString());
      view.emit('ready');

      await tester.pumpWidget(reader(player, covered: true));
      expect(view.documentBases, ['about:blank']);
      expect(view.documents.single, isNot(contains('script')));
      expect(await navigate('about:blank'), NavigationDecision.navigate);
      expect(await navigate(uri.toString()), NavigationDecision.prevent);
      navigation.onFinished('about:blank');
      view.emit('playing');
      expect(ArticleVideoPlaybackShortcut.isActive(owner), isFalse);
      await tester.pump(const Duration(seconds: 36));
      expect(fallbacks, 0);

      await tester.pumpWidget(reader(player));
      await tester.tap(find.byType(MediaPlayButton));
      await tester.pump();
      final replacement = views.controller;
      expect(replacement, isNot(same(view)));
      view.emit('error');
      expect(fallbacks, 0);
      expect(replacement.documents, isEmpty);
      replacement.emit('error');
      expect(fallbacks, 1);
      expect(replacement.documentBases, ['about:blank']);
      await tester.pumpWidget(const SizedBox());
      expect(replacement.documents, hasLength(1));
    },
  );

  testWidgets(
    'Shaka injects once and ignores shortcut messages after cover and dispose',
    (tester) async {
      final pageUri = Uri.parse('https://video.test');
      final player = ShakaEmbedPlayer(
        debugLabel: 'test',
        sessionBuilder: () async =>
            ShakaEmbedSession(pageUri: pageUri, injectionScript: 'init()'),
        onFallback: () => fail('unexpected fallback'),
      );
      await tester.pumpWidget(reader(player));
      final owner = tester.state(find.byType(ShakaEmbedPlayer));
      await tester.tap(find.byType(MediaPlayButton));
      await tester.pump();
      final view = views.controller;
      views.navigation.onFinished(pageUri.toString());
      views.navigation.onFinished(pageUri.toString());
      expect(view.scripts, ['init()']);
      view.emit('playing');
      await tester.pump();
      expect(ArticleVideoPlaybackShortcut.isActive(owner), isTrue);
      await tester.pumpWidget(reader(player, covered: true));
      expect(view.scripts.last, contains('pause()'));
      for (final type in ['playing', 'activated', 'togglePlayback']) {
        view.emit(type);
        expect(ArticleVideoPlaybackShortcut.isActive(owner), isFalse);
      }
      expect(view.scripts.join(), isNot(contains('togglePlayPause')));
      expect(view.documents, isEmpty);
      await tester.pumpWidget(reader(player));
      expect(views.controller, same(view));
      expect(view.documents, isEmpty);
      expect(find.byType(MediaPlayButton), findsNothing);
      await tester.pumpWidget(const SizedBox());
      expect(view.documentBases, ['about:blank']);
      view.emit('activated');
      expect(ArticleVideoPlaybackShortcut.isActive(owner), isFalse);
    },
  );

  test('pre-upgrade cache collisions are ignored but rotated signatures still match', () async {
    const stored = 'https://video.test/file.mp4?a=1%26b%3D2&sig=old';
    final file = MemoryFileSystem().file('/cached.mp4')..writeAsBytesSync([1]);
    final cache = _DelayedCache();
    cache.result.complete(
      FileInfo(file, FileSource.Cache, DateTime.now(), stored),
    );
    ArticleVideoCacheService.setEnabledForTesting(true);
    ArticleVideoCacheService.setCacheManagerForTesting(cache);
    addTearDown(() {
      ArticleVideoCacheService.setCacheManagerForTesting(null);
      ArticleVideoCacheService.setEnabledForTesting(null);
    });
    Future<File?> lookup(String query) =>
        ArticleVideoCacheService.getCachedFile(
          articleId: 'entry',
          videoUrl: 'https://video.test/file.mp4?$query',
        );
    expect(await lookup('a=1&b=2'), isNull);
    expect(await lookup('a=1%26b%3D2&sig=new'), same(file));
  });

  group('v2.5.7 video cache upgrade', () {
    const stored = 'https://cdn.example/v.mp4?MediaID=42&Expires=1';
    const rotated = 'https://cdn.example/v.mp4?Expires=2&MediaID=42';
    final key = ArticleVideoCacheService.cacheKey('entry', stored);
    // The previous identity normalized query key casing before hashing.
    final digest = sha256.convert(utf8.encode('cdn.example?/v.mp4?mediaid=42'));
    final legacyKey = 'article-video-v1:5:entry:$digest';
    const indexKey = '__article_video_cache_index_v1__';
    late _KeyedCache cache;
    Future<File?> lookup(String url) => ArticleVideoCacheService.getCachedFile(
      articleId: 'entry',
      videoUrl: url,
    );

    setUp(() async {
      await HiveTestHelper.setUp();
      cache = _KeyedCache();
      ArticleVideoCacheService.setEnabledForTesting(true);
      ArticleVideoCacheService.setCacheManagerForTesting(cache);
      await ArticleVideoCacheService.resetForAccountChange();
      cache.store(legacyKey, stored);
    });
    tearDown(() async {
      ArticleVideoCacheService.setCacheManagerForTesting(null);
      ArticleVideoCacheService.setEnabledForTesting(null);
      await HiveTestHelper.tearDown();
    });

    test(
      'expired URLs use the verified legacy file and its actual index key',
      () async {
        final file = cache.files[legacyKey]!.file;
        expect(await lookup(stored), same(file));
        expect(cache.lookups, [key, legacyKey]);
        expect(await lookup(rotated), same(file));
        expect((GStorage.localCache.get(indexKey) as Map).keys, [legacyKey]);

        await ArticleVideoCacheService.removeCachedFile(
          articleId: 'entry',
          videoUrl: rotated,
        );
        expect(cache.removed, [legacyKey]);
        expect(GStorage.localCache.get(indexKey), isEmpty);
        expect(await lookup(stored), isNull);
      },
    );

    test(
      'warming reuses the legacy file, modern hits skip the fallback',
      () async {
        await ArticleVideoCacheService.warmVideo(
          articleId: 'entry',
          videoUrl: rotated,
        );
        expect(cache.lookups, [key, legacyKey]);
        expect((GStorage.localCache.get(indexKey) as Map).keys, [legacyKey]);
        cache.store(key, rotated);
        cache.lookups.clear();
        expect(await lookup(stored), same(cache.files[key]!.file));
        expect(cache.lookups, [key]);
      },
    );

    test('a legacy collision cannot be played or deleted', () async {
      cache.store(legacyKey, 'https://cdn.example/v.mp4?mediaid=42');
      expect(await lookup(stored), isNull);
      await ArticleVideoCacheService.removeCachedFile(
        articleId: 'entry',
        videoUrl: stored,
      );
      expect(cache.lookups, [key, legacyKey, key, legacyKey]);
      expect(cache.removed, isEmpty);
      expect(GStorage.localCache.get(indexKey), isEmpty);
    });

    test('account reset discards a delayed fallback before indexing', () async {
      final started = Completer<void>();
      final resume = Completer<void>();
      cache.beforeReturn = (requestedKey) async {
        if (requestedKey == legacyKey) {
          started.complete();
          await resume.future;
        }
      };
      final pending = lookup(stored);
      await started.future.timeout(const Duration(seconds: 2));
      await ArticleVideoCacheService.resetForAccountChange();
      resume.complete();
      expect(await pending, isNull);
      expect(GStorage.localCache.get(indexKey), isEmpty);
    });
  });

  testWidgets('a cache hit after disposal does not create a native player', (
    tester,
  ) async {
    final cache = _DelayedCache();
    final video = _NativePlayer();
    final previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = video;
    ArticleVideoCacheService.setEnabledForTesting(true);
    ArticleVideoCacheService.setCacheManagerForTesting(cache);
    addTearDown(() {
      ArticleVideoCacheService.setCacheManagerForTesting(null);
      ArticleVideoCacheService.setEnabledForTesting(null);
      VideoPlayerPlatform.instance = previous;
    });
    const url = 'https://video.test/file.mp4';
    await tester.pumpWidget(
      reader(const InlineVideoPlayer(articleId: 'entry', videoUrl: url)),
    );
    await tester.tap(find.byType(MediaPlayButton));
    await tester.pump();
    expect(cache.requested, isTrue);
    await tester.pumpWidget(const SizedBox());
    final file = MemoryFileSystem().file('/video.mp4')..writeAsBytesSync([1]);
    cache.result.complete(
      FileInfo(file, FileSource.Cache, DateTime.now(), url),
    );
    await tester.pump();
    expect(video.created, 0);
  });
}

class _NativePlayer extends VideoPlayerPlatform {
  int created = 0;
  @override
  Future<void> init() async {}
  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async =>
      ++created;
}

class _KeyedCache extends Fake implements BaseCacheManager {
  final files = <String, FileInfo>{};
  final lookups = <String>[];
  final removed = <String>[];
  Future<void> Function(String)? beforeReturn;

  void store(String key, String url) {
    final file = MemoryFileSystem().file('/cached.mp4')..writeAsBytesSync([1]);
    files[key] = FileInfo(file, FileSource.Cache, DateTime(2020), url);
  }

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    lookups.add(key);
    final result = files[key];
    await beforeReturn?.call(key);
    return result;
  }

  @override
  Future<void> removeFile(String key) async {
    removed.add(key);
    files.remove(key);
  }

  @override
  Future<void> emptyCache() async => files.clear();
}

class _DelayedCache extends Fake implements BaseCacheManager {
  final result = Completer<FileInfo?>();
  bool requested = false;
  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) {
    requested = true;
    return result.future;
  }
}

class _WebViews extends WebViewPlatform {
  bool useWebKit = false;
  late _Controller controller;
  late _Navigation navigation;
  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) => navigation = _Navigation(params);
  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) => controller = useWebKit ? _WebKitController(params) : _Controller(params);
  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) => _Surface(params);
}

class _Surface extends PlatformWebViewWidget {
  _Surface(super.params) : super.implementation();
  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

class _Navigation extends PlatformNavigationDelegate {
  _Navigation(super.params) : super.implementation();
  late PageEventCallback onFinished;
  late NavigationRequestCallback onNavigate;
  @override
  Future<void> setOnPageFinished(PageEventCallback callback) async =>
      onFinished = callback;
  @override
  Future<void> setOnNavigationRequest(
    NavigationRequestCallback callback,
  ) async => onNavigate = callback;
  @override
  Future<void> setOnWebResourceError(WebResourceErrorCallback callback) async {}
  @override
  Future<void> setOnSSlAuthError(SslAuthErrorCallback callback) async {}
}

class _WebKitController extends _Controller implements WebKitWebViewController {
  _WebKitController(super.params);
  @override
  int get webViewIdentifier => 17;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Controller extends PlatformWebViewController {
  _Controller(super.params) : super.implementation();
  final documents = <String>[];
  final documentBases = <String?>[];
  final scripts = <String>[];
  late JavaScriptChannelParams channel;
  void emit(String type) =>
      channel.onMessageReceived(JavaScriptMessage(message: '{"type":"$type"}'));

  @override
  Future<void> setJavaScriptMode(JavaScriptMode mode) async {}
  @override
  Future<void> setPlatformNavigationDelegate(
    PlatformNavigationDelegate handler,
  ) async {}
  @override
  Future<void> setOnConsoleMessage(
    void Function(JavaScriptConsoleMessage) callback,
  ) async {}
  @override
  Future<void> addJavaScriptChannel(JavaScriptChannelParams params) async =>
      channel = params;
  @override
  Future<void> loadRequest(LoadRequestParams params) async {}
  @override
  Future<void> loadHtmlString(String html, {String? baseUrl}) async {
    documents.add(html);
    documentBases.add(baseUrl);
  }

  @override
  Future<void> runJavaScript(String javaScript) async =>
      scripts.add(javaScript);
}

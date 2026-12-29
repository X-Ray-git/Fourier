import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:fourier/services/account_session_guard.dart';
import 'package:fourier/services/auto_translation_worker.dart';
import 'package:fourier/services/feed_automation.dart';
import 'package:fourier/services/llm_operation.dart';
import 'package:fourier/services/translation_chunks.dart';
import 'package:fourier/models/article.dart';
import 'package:fourier/models/feed.dart';
import 'package:fourier/services/llm_failure_policy.dart';
import 'package:fourier/services/translation_service.dart';
import 'package:fourier/services/subscription_catalog_service.dart';
import 'package:fourier/utils/storage.dart';

import 'support/hive_test_helper.dart';

const _successBody = '''
{
  "choices": [
    {
      "message": {
        "role": "assistant",
        "content": "{\\"translated_title\\":\\"标题译文\\",\\"translated_html\\":\\"<p>译文内容</p>\\"}"
      },
      "finish_reason": "stop"
    }
  ]
}
''';

ArticleModel _article({String content = '<p>原文内容</p>'}) {
  return ArticleModel(
    entryId: 'entry-persist',
    feedId: 'feed-1',
    feedTitle: '测试源',
    title: '标题',
    url: 'https://example.com/article',
    content: content,
    publishedAt: '2026-08-01T00:00:00Z',
  );
}

Future<void> _reopenTranslations() async {
  TranslationService.resetForAccountChange();
  await GStorage.translations.close();
  GStorage.translations = await Hive.openBox('translations');
}

_FakeResponseSpec _completion(String content) => _FakeResponseSpec(
  statusCode: 200,
  body: jsonEncode({
    'choices': [
      {
        'message': {'role': 'assistant', 'content': content},
        'finish_reason': 'stop',
      },
    ],
  }),
);

void main() {
  setUp(() async {
    await HiveTestHelper.setUp();
    SubscriptionCatalogService.reset();
    // 不重试，避免失败路径的 1s 退避拖慢测试。
    await GStorage.setting.put('auto_retry_max_count', 0);
    TranslationService.setApiKey('test-key');
    TranslationService.debugRetryDelayOverride = (_) async {};
    HttpOverrides.global = _FakeHttpOverrides();
    _FakeResponseSpec.queued.clear();
    _FakeResponseSpec.requestCount = 0;
    _FakeResponseSpec.requestBodies.clear();
    _FakeResponseSpec.current = const _FakeResponseSpec(
      statusCode: 200,
      body: _successBody,
    );
  });

  tearDown(() async {
    AutoTranslationWorker.cancelProcessing();
    HttpOverrides.global = null;
    _FakeResponseSpec.current = null;
    _FakeResponseSpec.queued.clear();
    TranslationService.debugRetryDelayOverride = null;
    TranslationService.resetForAccountChange();
    SubscriptionCatalogService.reset();
    await HiveTestHelper.tearDown();
  });

  test('translation input cleans feed instructions independently of article URL or display name', () async {
    SubscriptionCatalogService.upsertLocal(
      FeedModel(
        feedId: 'feed-1',
        title: 'Renamed source',
        url: 'http://feeds-origin.appinn.com/appinns',
      ),
    );
    const content =
        '<p>原文内容</p><p>你看到的内容可能由第三方 AI 基于小众软件文章提炼总结而成，可能与原文真实意图存在偏差。不代表小众软件观点和立场。请<a href="https://example.com/original">点击链接阅读原文</a>细致比对和校验。</p>';
    final record = await TranslationService.translateArticle(
      _article(content: content),
    );
    expect(record.isTranslated, isTrue);
    expect(_FakeResponseSpec.requestBodies, hasLength(1));
    final request = _FakeResponseSpec.requestBodies.single;
    expect(request, contains('原文内容'));
    expect(request, isNot(contains('第三方 AI')));
    expect(request, isNot(contains('点击链接阅读原文')));
  });

  test('Hive 写入尚未完成时，翻译 Future 不得提前完成', () async {
    TranslationService.ensureHydrated();
    final box = GStorage.translations;
    final delayed = _DelayedWriteBox(box);
    GStorage.translations = delayed;
    var completed = false;
    final result = TranslationService.translateArticle(_article())
        .whenComplete(() {
          completed = true;
        });
    try {
      await delayed.started.future.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      expect(TranslationService.isPending('entry-persist'), isTrue);
    } finally {
      delayed.release.complete();
      GStorage.translations = box;
    }
    expect((await result).isTranslated, isTrue);
    expect(box.get('entry-persist')['status'], 'done');
  });

  test('普通翻译：重新打开数据库，译文不丢失', () async {
    final record = await TranslationService.translateArticle(_article());
    expect(record.isTranslated, isTrue);
    expect(record.translatedContent, contains('译文内容'));

    await _reopenTranslations();
    final reloaded = TranslationService.recordOf('entry-persist');
    expect(reloaded, isNotNull);
    expect(reloaded!.isTranslated, isTrue);
    expect(reloaded.translatedContent, contains('译文内容'));
    expect(reloaded.translatedTitle, '标题译文');
  });

  test('JSON 模式返回字符串内裸换行时仍能保留完整译文', () async {
    const malformed =
        '{"translated_title":"标题译文","translated_html":"<p><a href=\\"https://example.com\\">第一段</a></p>\n\n<p>第二段</p>"}';
    _FakeResponseSpec.current = _completion(malformed);

    final record = await TranslationService.translateArticle(_article());

    expect(record.isTranslated, isTrue);
    expect(
      record.translatedContent,
      '<p><a href="https://example.com">第一段</a></p>\n\n<p>第二段</p>',
    );
  });

  test(r'JSON 模式返回非法 \% 转义时仍能保留原字符', () async {
    const malformed =
        r'{"translated_title":"标题译文","translated_html":"<p>提升 45\%</p>"}';
    _FakeResponseSpec.current = _completion(malformed);

    final record = await TranslationService.translateArticle(_article());

    expect(record.isTranslated, isTrue);
    expect(record.translatedContent, r'<p>提升 45\%</p>');
  });

  test('真正截断的 JSON 不会被恢复为成功译文', () async {
    const truncated =
        '{"translated_title":"标题译文","translated_html":"<p>未完成</p>';
    _FakeResponseSpec.current = _completion(truncated);

    final record = await TranslationService.translateArticle(_article());

    expect(record.status, TranslationStatus.error);
    expect(record.translatedContent, isNull);
  });

  test('分块翻译按 UTF-8 限制单段大小，重新打开库后保留所有分块', () async {
    // UTF-16 码元数小于 35 KiB，按字节计算超过分块阈值。
    final text = '块内容。' * 4000;
    final parts = ['一', '二', '三', '四'];
    _FakeResponseSpec.queued.addAll(
      parts.map(
        (part) => _completion(
          jsonEncode({
            'translated_title': part == '一' ? '标题译文' : '忽略后续标题',
            'translated_html': '<html>$part</html>',
          }),
        ),
      ),
    );
    final record = await TranslationService.translateArticle(
      _article(content: '<p>$text</p>'),
    );
    expect(record.isTranslated, isTrue);
    final requests = _FakeResponseSpec.requestBodies;
    expect(requests.length, greaterThan(1));
    final sent = StringBuffer();
    for (final request in requests) {
      final user = jsonDecode(request)['messages'].last['content'] as String;
      final chunk = user.split('<html>').last.split('</html>').first;
      expect(utf8.encode(chunk).length, lessThanOrEqualTo(12 * 1024));
      sent.write(chunk);
    }
    expect(sent.toString(), text);
    final expected = '<p>${parts.join()}</p>';
    expect(record.translatedContent, expected);
    await _reopenTranslations();
    final reloaded = TranslationService.recordOf('entry-persist');
    expect(reloaded?.isTranslated, isTrue);
    expect(reloaded?.translatedTitle, '标题译文');
    expect(reloaded?.translatedContent, expected);
  });

  for (final (label, separator) in [
    ('无注释', ''),
    ('短注释', '<!-- wp -->'),
    ('WordPress 注释', '<!-- /wp:paragraph -->\n<!-- wp:paragraph -->'),
  ]) {
    test('100 段长文按大小合并为 4 次翻译请求，保留 HTML（$label）', () async {
      final paragraph = '<p>${'word ' * 76}</p>$separator';
      final content = '<div>${paragraph * 100}</div>';
      final record = await TranslationService.translateArticle(
        _article(content: content),
      );
      expect(record.isTranslated, isTrue);
      expect(_FakeResponseSpec.requestCount, 4);
      final sent = <String>[];
      for (final request in _FakeResponseSpec.requestBodies) {
        final user = jsonDecode(request)['messages'].last['content'] as String;
        final chunk = user.split('<html>').last.split('</html>').first;
        expect(utf8.encode(chunk).length, lessThanOrEqualTo(12 * 1024));
        expect(chunk, contains('<p>'));
        sent.add(chunk);
      }
      expect(TranslationChunks(content).assemble(sent), content);
    });
  }

  test('边界和超限注释本地保留，不单独翻译注释与空白', () {
    final full = 'x' * TranslationChunks.maxBytes;
    final content =
        '<div><!-- 开头 -->\n$full<!-- 段间 --> \n'
        '<!--${'中' * 5000}--> 尾段</div>';
    final chunks = TranslationChunks(content);
    expect(chunks.requests, [full, '尾段']);
    expect(chunks.assemble(chunks.requests), content);
  });

  test('长标签、实体、换行和组合表情在切分与拼接后完整保留', () {
    final content =
        '<div class="source"><p>${'中文 &amp; 👩‍💻  é\n' * 9000}</p>'
        '<a title="${'长' * 5000}">链接</a><br>尾段</div>';
    final chunks = TranslationChunks(content);
    expect(chunks.requests.length, greaterThan(2));
    for (final chunk in chunks.requests) {
      expect(utf8.encode(chunk).length, lessThanOrEqualTo(12 * 1024));
      expect(chunk, isNot(contains('�')));
      expect(chunk, isNot(endsWith('👩')));
      expect(chunk, isNot(startsWith('💻')));
      expect(chunk, isNot(matches(RegExp(r'&(?:a|am|amp)?$'))));
    }
    expect(chunks.assemble(chunks.requests), content);
    expect(() => chunks.assemble(const []), throwsStateError);
  });

  test('超长图片标签单独留在本地，仍翻译标题并保留原图', () async {
    final image = '<img src="data:image/png;base64,${'A' * 40000}">';
    _FakeResponseSpec.current = _completion(
      '{"translated_title":"译后标题","translated_html":"不应替换图片"}',
    );
    final record = await TranslationService.translateArticle(
      _article(content: image),
    );
    final request = _FakeResponseSpec.requestBodies.single;
    expect(request, contains('只翻译标题'));
    expect(request, isNot(contains('data:image')));
    expect(record.isTranslated, isTrue);
    expect(record.translatedTitle, '译后标题');
    expect(record.translatedContent, image);
  });

  test('只有超长标签时，空标题响应不能被记为翻译成功', () async {
    final image = '<img src="data:image/png;base64,${'A' * 40000}">';
    _FakeResponseSpec.current = _completion('{"translated_title":"&nbsp;"}');
    final record = await TranslationService.translateArticle(
      _article(content: image),
    );
    expect(_FakeResponseSpec.requestCount, 1);
    expect(record.status, TranslationStatus.error);
    expect(TranslationService.hasTranslation('entry-persist'), isFalse);
  });

  test('分块翻译只重试失败的分块', () async {
    await GStorage.setting.put('auto_retry_max_count', 1);
    _FakeResponseSpec.queued.addAll([
      const _FakeResponseSpec(statusCode: 200, body: _successBody),
      const _FakeResponseSpec(statusCode: 500, body: '{"error":"retry"}'),
    ]);

    final paragraph = '<p>${'块内容。' * 1800}</p>';
    final record = await TranslationService.translateArticle(
      _article(content: List.filled(6, paragraph).join()),
    );

    expect(record.isTranslated, isTrue);
    final translatedChunkCount = RegExp('译文内容')
        .allMatches(record.translatedContent!)
        .length;
    expect(translatedChunkCount, greaterThan(1));
    expect(_FakeResponseSpec.requestCount, translatedChunkCount + 1);
  });

  test('自动翻译无密钥不标记等待，补齐后同篇可以成功翻译', () async {
    await FeedAutomation.translation.setEnabled('feed-1', true);
    TranslationService.setApiKey('  ');
    AutoTranslationWorker.enqueueIfEnabled(_article());
    expect(TranslationService.isPending('entry-persist'), isFalse);
    expect(AutoTranslationWorker.runningCount, 0);
    expect(_FakeResponseSpec.requestCount, 0);

    TranslationService.setApiKey('test-key');
    final finished = AutoTranslationWorker.processingCount.stream.firstWhere(
      (n) => n == 0,
    );
    AutoTranslationWorker.enqueueIfEnabled(_article());
    await finished.timeout(const Duration(seconds: 3));
    expect(_FakeResponseSpec.requestCount, 1);
    expect(TranslationService.hasTranslation('entry-persist'), isTrue);
  });

  test('自动翻译退避时换号，不再重试也不写回失败状态', () async {
    await GStorage.setting.put('auto_retry_max_count', 2);
    _FakeResponseSpec.current = const _FakeResponseSpec(
      statusCode: 500,
      body: '{}',
    );
    TranslationService.debugRetryDelayOverride = (_) async {
      AccountSessionGuard.invalidate();
      TranslationService.resetForAccountChange();
    };
    await expectLater(
      TranslationService.translateArticle(_article(), automatic: true),
      throwsA(isA<StaleLlmOperation>()),
    );
    expect(_FakeResponseSpec.requestCount, 1);
    expect(GStorage.translations.isEmpty, isTrue);
    expect(TranslationService.recordOf('entry-persist'), isNull);
  });

  test('自动翻译耗尽重试后进入任务中心错误列表，再次失败仍可手动重试', () async {
    await GStorage.setting.put('auto_retry_max_count', 1);
    await FeedAutomation.translation.setEnabled('feed-1', true);
    _FakeResponseSpec.current = const _FakeResponseSpec(
      statusCode: 500,
      body: '{}',
    );
    final finished = AutoTranslationWorker.processingCount.stream.firstWhere(
      (n) => n == 0,
    );
    AutoTranslationWorker.enqueueIfEnabled(_article());
    expect(TranslationService.isPending('entry-persist'), isTrue);
    await finished.timeout(const Duration(seconds: 3));
    expect(_FakeResponseSpec.requestCount, 2);
    expect(
      TranslationService.recordsByStatus(TranslationStatus.error),
      contains('entry-persist'),
    );
    expect(
      (await TranslationService.translateArticle(_article())).status,
      TranslationStatus.error,
    );
    await _reopenTranslations();
    expect(
      TranslationService.recordsByStatus(TranslationStatus.error),
      contains('entry-persist'),
    );
    _FakeResponseSpec.current = const _FakeResponseSpec(
      statusCode: 200,
      body: _successBody,
    );
    expect(
      (await TranslationService.translateArticle(_article())).isTranslated,
      isTrue,
    );
    expect(TranslationService.countByStatus(TranslationStatus.error), 0);
  });

  test('重新翻译失败时保留此前已完成的译文', () async {
    final first = await TranslationService.translateArticle(_article());
    expect(first.isTranslated, isTrue);
    _FakeResponseSpec.current = const _FakeResponseSpec(
      statusCode: 500,
      body: '{}',
    );
    final failure = await TranslationService.translateArticle(_article());
    expect(failure.status, TranslationStatus.error);
    await _reopenTranslations();
    final stored = TranslationService.recordOf('entry-persist');
    expect(stored?.status, TranslationStatus.done);
    expect(stored?.translatedContent, first.translatedContent);
    expect(stored?.errorMessage, failure.errorMessage);
  });

  test('错误态：重新打开数据库，错误状态不丢失', () async {
    _FakeResponseSpec.current = const _FakeResponseSpec(
      statusCode: 500,
      body: '{"error":"boom"}',
    );

    final record = await TranslationService.translateArticle(_article());
    expect(record.status, TranslationStatus.error);

    await _reopenTranslations();
    final reloaded = TranslationService.recordOf('entry-persist');
    expect(reloaded, isNotNull);
    expect(reloaded!.status, TranslationStatus.error);
    expect(reloaded.errorMessage, isNotNull);
  });

  test('内容安全拒绝不会重试，并持久化明确错误', () async {
    await GStorage.setting.put('auto_retry_max_count', 3);
    _FakeResponseSpec.current = const _FakeResponseSpec(
      statusCode: 400,
      body: '{"error":{"message":"Content Exists Risk","type":"invalid_request_error"}}',
    );

    final record = await TranslationService.translateArticle(
      _article(),
      automatic: true,
    );

    expect(_FakeResponseSpec.requestCount, 1);
    expect(record.status, TranslationStatus.error);
    expect(record.errorMessage, LlmFailurePolicy.contentRiskMessage);

    await _reopenTranslations();
    final reloaded = TranslationService.recordOf('entry-persist');
    expect(reloaded?.status, TranslationStatus.error);
    expect(reloaded?.errorMessage, LlmFailurePolicy.contentRiskMessage);
  });

  test('pending 只存在内存中，重新打开数据库后不恢复', () async {
    TranslationService.markPending('entry-pending');
    expect(TranslationService.isPending('entry-pending'), isTrue);

    await _reopenTranslations();
    expect(TranslationService.isPending('entry-pending'), isFalse);
    expect(TranslationService.recordOf('entry-pending'), isNull);
  });
}

class _DelayedWriteBox implements Box<dynamic> {
  _DelayedWriteBox(this.box);
  final Box<dynamic> box;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> put(dynamic key, dynamic value) async {
    started.complete();
    await release.future;
    await box.put(key, value);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// ─── 内存级 Fake HttpClient（不产生真实网络请求） ────────────────
//
// dio 的 IOHttpClientAdapter 会缓存 HttpClient 实例，因此 fake 通过
// 可变的当前响应规格（[ _FakeResponseSpec.current]）按请求时刻取值。

class _FakeResponseSpec {
  final int statusCode;
  final String body;

  const _FakeResponseSpec({required this.statusCode, required this.body});

  static _FakeResponseSpec? current;
  static final List<_FakeResponseSpec> queued = [];
  static int requestCount = 0;
  static final List<String> requestBodies = [];
}

class _FakeHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _FakeHttpClient();
}

class _FakeHttpClient implements HttpClient {
  @override
  Duration? connectionTimeout;

  @override
  Duration idleTimeout = const Duration(seconds: 15);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _FakeRequest();

  @override
  Future<void> close({bool force = false}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      'Unsupported HttpClient member: ${invocation.memberName}',
    );
  }
}

class _FakeRequest implements HttpClientRequest {
  final HttpHeaders _headers = _FakeHeaders();
  final BytesBuilder _body = BytesBuilder();

  @override
  bool followRedirects = false;

  @override
  int maxRedirects = 0;

  @override
  bool persistentConnection = false;

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      _body.add(chunk);
    }
  }

  @override
  Future<HttpClientResponse> close() async {
    _FakeResponseSpec.requestCount++;
    _FakeResponseSpec.requestBodies.add(utf8.decode(_body.toBytes()));
    final spec = _FakeResponseSpec.queued.isNotEmpty
        ? _FakeResponseSpec.queued.removeAt(0)
        : _FakeResponseSpec.current ??
              const _FakeResponseSpec(statusCode: 500, body: 'no fake spec');
    return _FakeResponse(statusCode: spec.statusCode, body: spec.body);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      'Unsupported HttpClientRequest member: ${invocation.memberName}',
    );
  }
}

class _FakeHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = [value.toString()];
  }

  @override
  void forEach(void Function(String name, List<String> values) action) {
    _values.forEach(action);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      'Unsupported HttpHeaders member: ${invocation.memberName}',
    );
  }
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  @override
  final int statusCode;
  final String body;
  late final List<List<int>> _chunks;

  _FakeResponse({required this.statusCode, required this.body}) {
    _chunks = body.isEmpty ? <List<int>>[] : <List<int>>[utf8.encode(body)];
  }

  @override
  HttpHeaders get headers =>
      _FakeHeaders()
        ..set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');

  @override
  bool get isRedirect => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  String get reasonPhrase => statusCode == 200 ? 'OK' : 'Error';

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.fromIterable(_chunks).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      'Unsupported HttpClientResponse member: ${invocation.memberName}',
    );
  }
}

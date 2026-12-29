import 'package:dio/dio.dart';

import 'llm_usage_ledger.dart';

typedef LlmPost = Future<Response<dynamic>> Function(
  String path, {
  Object? data,
  Options? options,
});

/// 各服务保留自己的连接池、超时和重试策略。每次响应先记用量，
/// 解析、账号校验与最终成功/失败的结算时机由调用方决定。
final class LlmClient {
  LlmClient({Duration timeout = const Duration(seconds: 300)})
    : _dio = Dio(
        BaseOptions(
          baseUrl: 'https://api.deepseek.com',
          connectTimeout: timeout,
          receiveTimeout: timeout,
          sendTimeout: timeout,
        ),
      );

  final Dio _dio;

  Future<dynamic> send({
    required LlmRequestTrace trace,
    required String apiKey,
    required List<Map<String, dynamic>> messages,
    LlmPost? postOverride,
  }) async {
    final LlmPost post = postOverride ?? _dio.post;
    final response = await post(
      '/chat/completions',
      data: {
        'messages': messages,
        'response_format': {'type': 'json_object'},
        'stream': false,
        ...trace.config.toRequestBody(),
      },
      options: Options(
        headers: {
          'Authorization': 'Bearer $apiKey',
          'Content-Type': 'application/json',
        },
      ),
    );
    await trace.recordResponse(response.data, httpStatus: response.statusCode);
    return response.data;
  }
}

String stripLlmFence(String raw, {bool anyLanguage = false}) {
  final value = raw.trim();
  if (!value.startsWith('```')) return value;
  final fence = anyLanguage
      ? RegExp(r'^```[a-zA-Z0-9]*\s*')
      : RegExp(r'^```(?:json)?\s*');
  return value.replaceFirst(fence, '').replaceFirst(RegExp(r'\s*```$'), '');
}

String normalizeLlmJson(String raw, {bool anyLanguage = false}) {
  final value = stripLlmFence(raw, anyLanguage: anyLanguage);
  final first = value.indexOf('{');
  final last = value.lastIndexOf('}');
  return first >= 0 && last > first ? value.substring(first, last + 1) : value;
}

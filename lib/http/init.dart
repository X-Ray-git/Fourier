import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';

import '../common/constants/constants.dart';
import '../services/account_session_guard.dart';
import '../services/folo_request_metadata.dart';
import '../utils/storage.dart';
import 'folo_api_contract.dart';

abstract final class Request {
  static final Dio dio = _createClient();

  static Dio _createClient() {
    final options = BaseOptions(
      baseUrl: ApiConstants.baseUrl,
      connectTimeout: const Duration(milliseconds: AppConstants.defaultTimeout),
      receiveTimeout: const Duration(milliseconds: AppConstants.defaultTimeout),
      sendTimeout: const Duration(milliseconds: AppConstants.defaultTimeout),
      followRedirects: false,
      headers: {
        'Accept': 'application/json',
        'Content-Type': 'application/json',
        ...FoloRequestMetadata.protocolHeaders,
      },
    );

    final dio = Dio(options);

    if (!kIsWeb) {
      dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          return HttpClient()..idleTimeout = const Duration(seconds: 15);
        },
      );
    }

    dio.interceptors.add(_AuthInterceptor());

    if (kDebugMode) {
      dio.interceptors.add(
        LogInterceptor(
          request: true,
          requestHeader: false,
          requestBody: false,
          responseHeader: false,
          responseBody: false,
          error: true,
        ),
      );
    }
    return dio;
  }
}

/// 认证拦截器 — 注入 Folo session token
class _AuthInterceptor extends Interceptor {
  static const _accountRevisionKey = 'fourier.accountRevision';

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final uri = options.uri;
    if (!FoloApiContract.isApiUri(uri)) {
      handler.reject(
        DioException(
          requestOptions: options,
          type: DioExceptionType.cancel,
          message: 'Folo API client rejected a non-Folo request',
        ),
      );
      return;
    }
    if (AccountSessionGuard.isTransitioning || GStorage.accountChange.pending) {
      handler.reject(
        DioException(
          requestOptions: options,
          type: DioExceptionType.cancel,
          message: 'Account change is in progress',
        ),
      );
      return;
    }
    final token = (GStorage.setting.get(
      StorageKeys.sessionToken,
      defaultValue: '',
    ) as String).trim();

    if (token.isNotEmpty) {
      options.headers['Cookie'] = FoloApiContract.sessionCookie(token);
    }

    options.extra[_accountRevisionKey] = AccountSessionGuard.revision;

    handler.next(options);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    final revision = response.requestOptions.extra[_accountRevisionKey];
    if (revision is int && !AccountSessionGuard.isCurrent(revision)) {
      handler.reject(
        DioException(
          requestOptions: response.requestOptions,
          response: response,
          type: DioExceptionType.cancel,
          message: 'Account changed while request was in flight',
        ),
      );
      return;
    }
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final revision = err.requestOptions.extra[_accountRevisionKey];
    if (revision is int && !AccountSessionGuard.isCurrent(revision)) {
      handler.reject(
        DioException(
          requestOptions: err.requestOptions,
          response: err.response,
          type: DioExceptionType.cancel,
          message: 'Account changed while request was in flight',
        ),
      );
      return;
    }
    handler.next(err);
  }
}

/// 加载状态密封类
sealed class LoadingState<T> {
  const LoadingState();
}

class Loading<T> extends LoadingState<T> {
  const Loading();
}

class Success<T> extends LoadingState<T> {
  final T response;
  const Success(this.response);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is Success<T> && response == other.response;
  }

  @override
  int get hashCode => response.hashCode;
}

class LoadError<T> extends LoadingState<T> {
  final int? code;
  final String? errMsg;
  const LoadError(this.errMsg, {this.code});

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LoadError && errMsg == other.errMsg && code == other.code;
  }

  @override
  int get hashCode => Object.hash(errMsg, code);

  @override
  String toString() => errMsg ?? code?.toString() ?? '未知错误';
}

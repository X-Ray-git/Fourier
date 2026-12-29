import 'package:dio/dio.dart';

Response<dynamic> llmSuccess(String content) => Response<dynamic>(
  requestOptions: RequestOptions(path: '/chat/completions'),
  statusCode: 200,
  data: {
    'choices': [
      {
        'message': {'content': content},
      },
    ],
  },
);

DioException llmContentRiskFailure() => DioException(
  requestOptions: RequestOptions(path: '/chat/completions'),
  response: Response<dynamic>(
    requestOptions: RequestOptions(path: '/chat/completions'),
    statusCode: 400,
    data: {
      'error': {'message': 'Content Exists Risk'},
    },
  ),
  type: DioExceptionType.badResponse,
);

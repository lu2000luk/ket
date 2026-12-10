/// `KetDioInterceptor`: client spans and `traceparent` for Dio requests (21 §6.3).
library;

import 'package:dio/dio.dart';

import 'src/tracing.dart';

/// `dio.interceptors.add(KetDioInterceptor())`.
class KetDioInterceptor extends Interceptor {
  static const _key = 'ket.span';

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final url = options.uri.toString();
    final s = KetTracing.clientSpan(options.method, url);
    if (s != null) {
      options.extra[_key] = s;
      options.headers.addAll(KetTracing.headersFor(url, s));
    }
    handler.next(options);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    (response.requestOptions.extra.remove(_key) as KetSpan?)?.endHttp(response.statusCode ?? 0);
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    (err.requestOptions.extra.remove(_key) as KetSpan?)?.endHttp(err.response?.statusCode ?? 0);
    handler.next(err);
  }
}

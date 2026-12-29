import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fourier/services/playback_proxy.dart' as proxy;

void main() {
  for (final method in ['GET', 'HEAD']) {
    test(
      'forwards $method ranges without forwarding cookies or identity',
      () async {
        final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => origin.close(force: true));
        final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => local.close(force: true));
        final client = HttpClient()..findProxy = (_) => 'DIRECT';
        addTearDown(() => client.close(force: true));
        Uri url(HttpServer server) => Uri.http('127.0.0.1:${server.port}', '/');

        late HttpRequest received;
        late bool followsRedirects;
        origin.listen((request) async {
          received = request;
          final response = request.response;
          response.statusCode = HttpStatus.partialContent;
          response.headers
            ..set('set-cookie', 'session=secret')
            ..set('cache-control', 'public')
            ..set('content-range', 'bytes 2-4/10');
          response.contentLength = 3;
          if (method == 'GET') response.add([2, 3, 4]);
          await response.close();
        });
        local.listen((request) async {
          final upstream = await proxy.openRequest(
            client,
            request,
            url(origin),
          );
          followsRedirects = upstream.followRedirects;
          await proxy.forwardResponse(request, await upstream.close());
        });

        final request = await client.openUrl(method, url(local));
        request.headers
          ..set('user-agent', 'VideoWebView')
          ..set('origin', 'https://example.org')
          ..set('referer', 'https://example.org/embed')
          ..set('cookie', 'key=value')
          ..set('range', 'bytes=2-4');
        final response = await request.close();
        expect(followsRedirects, isFalse);
        expect(received.method, method);
        expect(received.headers.value('range'), 'bytes=2-4');
        expect(received.headers.value('user-agent'), 'VideoWebView');
        for (final name in ['cookie', 'origin', 'referer']) {
          expect(received.headers[name], isNull);
        }
        expect(response.statusCode, HttpStatus.partialContent);
        expect(response.headers.value('content-range'), 'bytes 2-4/10');
        expect(response.headers.value('cache-control'), 'no-store');
        expect(response.headers.value('x-content-type-options'), 'nosniff');
        expect(response.headers['set-cookie'], isNull);
        expect(
          await response.expand((chunk) => chunk).toList(),
          method == 'HEAD' ? isEmpty : equals([2, 3, 4]),
        );
      },
    );
  }
}

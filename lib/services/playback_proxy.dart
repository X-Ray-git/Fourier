import 'dart:io';

const _requestHeadersToDrop = {
  'accept-encoding',
  'connection',
  'content-length',
  'cookie',
  'host',
  'origin',
  'referer',
  'transfer-encoding',
};
const _responseHeadersToDrop = {
  'connection',
  'content-length',
  'set-cookie',
  'transfer-encoding',
};

/// The caller validates the initial URL and each redirect, then sets the
/// provider's own origin, referrer and other identity headers.
Future<HttpClientRequest> openRequest(
  HttpClient client,
  HttpRequest localRequest,
  Uri target,
) async {
  final upstream = await client.openUrl(localRequest.method, target);
  upstream.followRedirects = false;
  localRequest.headers.forEach((name, values) {
    if (_requestHeadersToDrop.contains(name.toLowerCase())) return;
    // Replace HttpClient defaults such as the Dart user agent.
    upstream.headers.set(name, values);
  });
  return upstream;
}

Future<void> forwardResponse(
  HttpRequest localRequest,
  HttpClientResponse upstream,
) async {
  final response = localRequest.response;
  response.statusCode = upstream.statusCode;
  upstream.headers.forEach((name, values) {
    if (_responseHeadersToDrop.contains(name.toLowerCase())) return;
    response.headers.add(name, values);
  });
  response.headers
    ..set(HttpHeaders.cacheControlHeader, 'no-store')
    ..set('X-Content-Type-Options', 'nosniff');
  if (localRequest.method == 'HEAD') {
    await upstream.drain<void>();
    await response.close();
    return;
  }
  await upstream.pipe(response);
}

bool isHostOrSubdomain(String host, String domain) =>
    host == domain || host.endsWith('.$domain');

bool isRedirect(int statusCode) =>
    statusCode == HttpStatus.movedPermanently ||
    statusCode == HttpStatus.found ||
    statusCode == HttpStatus.seeOther ||
    statusCode == HttpStatus.temporaryRedirect ||
    statusCode == HttpStatus.permanentRedirect;

Future<void> sendStatus(
  HttpResponse response,
  int statusCode, {
  String? allow,
}) async {
  response.statusCode = statusCode;
  if (allow != null) response.headers.set(HttpHeaders.allowHeader, allow);
  await response.close();
}

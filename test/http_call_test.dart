import 'dart:convert';
import 'dart:io';

import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

/// [httpCall] with loopback, where these tests' sites listen, standing in
/// for a public address.
Future<HttpResult> callSite(OutgoingRequest request, int maxBytes) =>
    httpCall(request, maxBytes, isNotPublic: (_) => false);

void main() {
  late HttpServer site;
  late HttpServer elsewhere;
  late List<String> reachedElsewhere;
  late List<({Map<String, List<String>> headers, String body})> received;

  setUp(() async {
    reachedElsewhere = [];
    received = [];
    elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    elsewhere.listen((r) async {
      await r.drain<void>();
      reachedElsewhere.add('${r.method} ${r.uri}');
      await r.response.close();
    });
    site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    site.listen((r) async {
      final headers = <String, List<String>>{};
      r.headers.forEach((name, values) => headers[name] = values);
      received.add((headers: headers, body: await utf8.decoder.bind(r).join()));
      final status = int.tryParse(r.uri.queryParameters['status'] ?? '');
      if (status != null) {
        r.response
          ..statusCode = status
          ..headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${elsewhere.port}/file?sig=temporary',
          );
      } else {
        r.response.write('answered');
      }
      await r.response.close();
    });
  });

  tearDown(() async {
    await site.close(force: true);
    await elsewhere.close(force: true);
  });

  Uri url(String query) => Uri.parse('http://127.0.0.1:${site.port}/$query');

  final body = sentText(TextRequestBody.of('{}', ContentType.json)!);
  // Built inside each test: the site's port is known only once it's up.
  for (final (name, status, OutgoingRequest Function(Uri) send) in [
    for (final status in [301, 302, 303, 307, 308])
      ('GET', status, (Uri u) => OutgoingGet(u, authorization: 'Bearer token')),
    (
      'POST',
      303,
      (Uri u) => OutgoingChange(ChangingMethod.post, u, body: body),
    ),
    ('PUT', 307, (Uri u) => OutgoingChange(ChangingMethod.put, u, body: body)),
  ]) {
    test('answers a $name redirect $status without following it', () async {
      final r = await callSite(send(url('?status=$status')), 1 << 20);
      expect(r.status, status);
      expect(reachedElsewhere, isEmpty);
    });
  }

  test('carries out a request that is not redirected', () async {
    final r = await callSite(
      OutgoingChange(ChangingMethod.post, url(''), body: body),
      1 << 20,
    );
    expect(r.status, 200);
    expect(utf8.decode(r.body!), 'answered');
  });

  test('sends only the body, its content type and the account', () async {
    await callSite(
      OutgoingChange(
        ChangingMethod.post,
        url(''),
        authorization: 'Bearer token',
        body: sentText(TextRequestBody.of('{"a":1}', ContentType.json)!),
      ),
      1 << 20,
    );
    final seen = received.single;
    expect(seen.headers['authorization'], ['Bearer token']);
    expect(seen.headers['content-type'], ['application/json']);
    expect(seen.body, '{"a":1}');
  });

  // As if `http_proxy` named a proxy: dart:io's default would send the
  // request, bearer and all, through it.
  test('never goes through a proxy the environment names', () async {
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final reachedProxy = <String>[];
    proxy.listen((r) async {
      await r.drain<void>();
      reachedProxy.add('${r.method} ${r.uri}');
      await r.response.close();
    });
    final before = HttpOverrides.current;
    HttpOverrides.global = _ProxyFromEnvironment('127.0.0.1:${proxy.port}');
    addTearDown(() async {
      HttpOverrides.global = before;
      await proxy.close(force: true);
    });
    final r = await callSite(
      OutgoingChange(
        ChangingMethod.post,
        url(''),
        authorization: 'Bearer token',
        body: body,
      ),
      1 << 20,
    );
    expect(utf8.decode(r.body!), 'answered');
    expect(reachedProxy, isEmpty);
  });
}

/// The environment's proxy, as dart:io would read it from `http_proxy`.
final class _ProxyFromEnvironment extends HttpOverrides {
  _ProxyFromEnvironment(this._proxy);

  final String _proxy;

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      'PROXY $_proxy';
}

import 'dart:convert';
import 'dart:io';

import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

void main() {
  late HttpServer site;
  late HttpServer elsewhere;
  late List<String> reachedElsewhere;

  setUp(() async {
    reachedElsewhere = [];
    elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    elsewhere.listen((r) async {
      await r.drain<void>();
      reachedElsewhere.add('${r.method} ${r.uri}');
      await r.response.close();
    });
    site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    site.listen((r) async {
      await r.drain<void>();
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

  for (final (method, status) in [
    (Method.get, 301),
    (Method.get, 302),
    (Method.get, 303),
    (Method.get, 307),
    (Method.get, 308),
    (Method.post, 303),
    (Method.put, 307),
  ]) {
    test(
      'answers a ${method.name} redirect $status without following it',
      () async {
        final r = await httpCall(
          method,
          url('?status=$status'),
          {'authorization': 'Bearer token', 'x-tool': 'header'},
          '',
          1 << 20,
        );
        expect(r.status, status);
        expect(reachedElsewhere, isEmpty);
      },
    );
  }

  test('carries out a request that is not redirected', () async {
    final r = await httpCall(Method.post, url(''), {}, 'body', 1 << 20);
    expect(r.status, 200);
    expect(utf8.decode(r.body!), 'answered');
  });

  // dart:io refuses a GET's body with an error that repeats it, so the
  // body would reach whatever logs the error.
  test('never writes a GET body', () async {
    final r = await httpCall(Method.get, url(''), {}, 'SECRET', 1 << 20);
    expect(r.status, 200);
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
    final r = await httpCall(
      Method.post,
      url(''),
      {'authorization': 'Bearer token'},
      'body',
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

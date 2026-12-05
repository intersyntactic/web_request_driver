import 'dart:convert';
import 'dart:io';

import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'test_certificates.dart';

/// [httpCall] staying outside the local network, against real sockets: a
/// site on loopback that counts every connection, and names resolved by a
/// fake lookup.
void main() {
  late HttpServer site;
  late ServerSocket listening;
  late int accepted;

  setUp(() async {
    site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    site.listen((r) async {
      await r.drain<void>();
      r.response.write('answered');
      await r.response.close();
    });
    accepted = 0;
    listening = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    listening.listen((socket) {
      accepted++;
      socket.destroy();
    });
  });

  tearDown(() async {
    await site.close(force: true);
    await listening.close();
  });

  Future<List<InternetAddress>> Function(String) resolvingTo(
    List<String> addresses,
  ) =>
      (_) async => [for (final a in addresses) InternetAddress(a)];

  Uri hop(String host) => Uri.parse('http://$host:${site.port}/admin');

  // Loopback is where [listening] really accepts, so a refusal is the only
  // reason no connection arrives there.
  for (final address in [
    '127.0.0.1',
    '10.0.0.1',
    '192.168.1.1',
    '169.254.169.254',
    '::ffff:10.0.0.1',
    '64:ff9b::a00:1',
    'fe80::1',
  ]) {
    test(
      'refuses a name resolving only to $address, sending nothing',
      () async {
        await expectLater(
          httpCall(
            OutgoingGet(
              Uri.parse('http://public.test:${listening.port}/admin'),
            ),
            1 << 20,
            lookUp: resolvingTo([address, '127.0.0.1']),
          ),
          throwsA(
            isA<LocalNetworkAddressRefused>().having(
              (e) => e.host,
              'host',
              'public.test',
            ),
          ),
        );
        expect(accepted, 0);
      },
    );
  }

  test('connects only to an address that passed', () async {
    final r = await httpCall(
      OutgoingGet(hop('mixed.test')),
      1 << 20,
      lookUp: resolvingTo(['10.0.0.1', '127.0.0.1']),
      // Loopback stands in for a public address; 10.x stays local.
      isLocal: (raw) => raw.first == 10,
    );
    expect(r.status, 200);
    expect(utf8.decode(r.body!), 'answered');
  });

  // With nothing injected: the real lookup and the real local-network test.
  test('refuses loopback by default, sending nothing', () async {
    await expectLater(
      httpCall(
        OutgoingGet(Uri.parse('http://127.0.0.1:${listening.port}/')),
        1 << 20,
      ),
      throwsA(isA<LocalNetworkAddressRefused>()),
    );
    expect(accepted, 0);
  });

  test('refuses a request that changes something, sending nothing', () async {
    await expectLater(
      httpCall(
        OutgoingChange(
          ChangingMethod.post,
          Uri.parse('http://router.test:${listening.port}/admin'),
        ),
        1 << 20,
        lookUp: resolvingTo(['192.168.1.1', '127.0.0.1']),
      ),
      throwsA(isA<LocalNetworkAddressRefused>()),
    );
    expect(accepted, 0);
  });

  group('https by address', () {
    late TestCertificates certificates;
    late HttpServer secure;
    late SecurityContext trusted;

    setUpAll(() async {
      certificates = await TestCertificates.make('good.test');
    });

    tearDownAll(() => certificates.delete());

    setUp(() async {
      secure = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain(certificates.leafCertificate)
          ..usePrivateKey(certificates.leafKey),
      );
      secure.listen((r) async {
        await r.drain<void>();
        r.response.write('over tls');
        await r.response.close();
      });
      trusted = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificates(certificates.caCertificate);
    });

    tearDown(() => secure.close(force: true));

    Future<HttpResult> fetch(String host) => httpCall(
      OutgoingGet(Uri.parse('https://$host:${secure.port}/')),
      1 << 20,
      lookUp: resolvingTo(['127.0.0.1']),
      isLocal: (_) => false,
      trusted: trusted,
    );

    test('runs TLS, verified against the name', () async {
      final r = await fetch('good.test');
      expect(r.status, 200);
      expect(utf8.decode(r.body!), 'over tls');
    });

    test(
      'refuses a certificate for another name at the same address',
      () async {
        await expectLater(
          fetch('evil.test'),
          throwsA(isA<HandshakeException>()),
        );
      },
    );

    // A connection factory's socket is used as it is, so one that skipped
    // TLS would get a plain HTTP site's 200 here.
    test('never speaks plain HTTP to an https address', () async {
      await expectLater(
        httpCall(
          OutgoingGet(Uri.parse('https://good.test:${site.port}/')),
          1 << 20,
          lookUp: resolvingTo(['127.0.0.1']),
          isLocal: (_) => false,
          trusted: trusted,
        ),
        throwsA(isA<TlsException>()),
      );
    });
  });
}

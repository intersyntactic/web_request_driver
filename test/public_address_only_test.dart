import 'dart:convert';
import 'dart:io';

import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'test_certificates.dart';

/// [httpCall] connecting only to public addresses, against real sockets: a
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

  Future<HttpResult> fetchOutside(
    Uri url,
    Future<List<InternetAddress>> Function(String) lookUp,
  ) => httpCall(
    OutgoingGet(url),
    1 << 20,
    lookUp: lookUp,
    isNotPublic: (_) => false,
  );

  test('says nothing was sent when the name does not resolve', () async {
    await expectLater(
      fetchOutside(
        hop('nowhere.test'),
        (_) async => throw const SocketException('Failed host lookup'),
      ),
      throwsA(notConnectedBy('lookup')),
    );
  });

  test('says nothing was sent when the lookup finds no address', () async {
    await expectLater(
      fetchOutside(hop('empty.test'), (_) async => []),
      throwsA(notConnectedBy('lookup found no address')),
    );
  });

  test('says nothing was sent when no address accepts', () async {
    final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = closed.port;
    await closed.close();
    await expectLater(
      fetchOutside(
        Uri.parse('http://closed.test:$port/'),
        resolvingTo(['127.0.0.1']),
      ),
      throwsA(isA<NotConnected>()),
    );
  });

  // 192.0.2.1 is reserved for documentation, so a connection to it gets no
  // answer; one tried alone would use up the whole ten seconds.
  test('reaches a later address while an earlier one never answers', () async {
    final clock = Stopwatch()..start();
    final r = await fetchOutside(
      hop('two.test'),
      resolvingTo(['192.0.2.1', '127.0.0.1']),
    );
    expect(r.status, 200);
    expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
  });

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
            isA<NotPublicAddressRefused>().having(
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

  // The address judged not public is where [listening] counts connections, so a
  // connection there, even one that fails over to ::1, is seen.
  test('connects only to an address that passed', () async {
    final public = await HttpServer.bind(
      InternetAddress.loopbackIPv6,
      listening.port,
      v6Only: true,
    );
    addTearDown(() => public.close(force: true));
    public.listen((r) async {
      await r.drain<void>();
      r.response.write('answered');
      await r.response.close();
    });
    final r = await httpCall(
      OutgoingGet(Uri.parse('http://mixed.test:${listening.port}/')),
      1 << 20,
      lookUp: resolvingTo(['127.0.0.1', '::1']),
      // ::1 stands in for a public address; IPv4 loopback stays local.
      isNotPublic: (raw) => raw.length == 4,
    );
    expect(r.status, 200);
    expect(utf8.decode(r.body!), 'answered');
    expect(accepted, 0);
  });

  // [quiet] is a second, so each stall gives up quickly.
  test('says nothing was sent when no address ever answers', () async {
    await expectLater(
      httpCall(
        OutgoingGet(hop('silent.test')),
        1 << 20,
        lookUp: resolvingTo(['192.0.2.1']),
        isNotPublic: (_) => false,
        quiet: const Duration(seconds: 1),
      ),
      throwsA(isA<NotConnected>()),
    );
  });

  // With nothing injected: the real lookup and the real public-address test.
  test('refuses loopback by default, sending nothing', () async {
    await expectLater(
      httpCall(
        OutgoingGet(Uri.parse('http://127.0.0.1:${listening.port}/')),
        1 << 20,
      ),
      throwsA(isA<NotPublicAddressRefused>()),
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
      throwsA(isA<NotPublicAddressRefused>()),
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
      isNotPublic: (_) => false,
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
        await expectLater(fetch('evil.test'), throwsA(notConnectedBy('TLS')));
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
          isNotPublic: (_) => false,
          trusted: trusted,
        ),
        throwsA(notConnectedBy('TLS')),
      );
    });

    // A site that accepts and never answers the TLS hello: nothing of the
    // request was sent, so it is NotConnected, not an ordinary socket error.
    test('says nothing was sent when TLS never finishes', () async {
      final tarpit = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final held = <Socket>[];
      tarpit.listen(held.add);
      addTearDown(() async {
        for (final socket in held) {
          socket.destroy();
        }
        await tarpit.close();
      });
      await expectLater(
        httpCall(
          OutgoingGet(Uri.parse('https://good.test:${tarpit.port}/')),
          1 << 20,
          lookUp: resolvingTo(['127.0.0.1']),
          isNotPublic: (_) => false,
          trusted: trusted,
          quiet: const Duration(seconds: 1),
        ),
        throwsA(notConnectedBy('timed out')),
      );
    });
  });
}

/// A [NotConnected] whose reason starts with [why].
Matcher notConnectedBy(String why) =>
    isA<NotConnected>().having((e) => e.why, 'why', startsWith(why));

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

    test('closes the connection after a request', () async {
      await fetch('good.test');
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (secure.connectionsInfo().total > 0) {
        if (DateTime.now().isAfter(deadline)) fail('connection still open');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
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

    // `dart:io` gives no way to close a socket mid-handshake once
    // SecureSocket.secure has it, so a site that never answers would keep
    // one of the driver's descriptors for as long as it likes.
    test('closes the connection when TLS never finishes', () async {
      final tarpit = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final held = <Socket>[];
      final driverClosed = Completer<void>();
      tarpit.listen((socket) {
        held.add(socket);
        void closed() {
          if (!driverClosed.isCompleted) driverClosed.complete();
        }

        socket.listen((_) {}, onDone: closed, onError: (_) => closed());
      });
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
      await driverClosed.future.timeout(const Duration(seconds: 2));
    });

    test('carries a body larger than one socket write each way', () async {
      final large = String.fromCharCodes(
        List.generate(4 << 20, (i) => 32 + i * 7 % 95),
      );
      final echo = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain(certificates.leafCertificate)
          ..usePrivateKey(certificates.leafKey),
      );
      addTearDown(() => echo.close(force: true));
      echo.listen((r) async {
        final got = BytesBuilder(copy: false);
        await r.forEach(got.add);
        r.response.add(got.takeBytes());
        await r.response.close();
      });
      final r = await httpCall(
        OutgoingChange(
          ChangingMethod.post,
          Uri.parse('https://good.test:${echo.port}/'),
          body: sentText(TextRequestBody.of(large, ContentType.json)!),
        ),
        16 << 20,
        lookUp: resolvingTo(['127.0.0.1']),
        isNotPublic: (_) => false,
        trusted: trusted,
      );
      expect(r.status, 200);
      expect(r.body, utf8.encode(large));
    });

    // TLS holds back closing the connection while it still has bytes to
    // send, so a site that stops reading an upload would keep it.
    test('closes the connection when the site stops reading', () async {
      final stalled = await RawSecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain(certificates.leafCertificate)
          ..usePrivateKey(certificates.leafKey),
      );
      final held = <RawSecureSocket>[];
      stalled.listen((socket) => held.add(socket..readEventsEnabled = false));
      addTearDown(() async {
        for (final socket in held) {
          socket.close().ignore();
        }
        await stalled.close();
      });
      await expectLater(
        httpCall(
          OutgoingChange(
            ChangingMethod.post,
            Uri.parse('https://good.test:${stalled.port}/'),
            body: sentText(
              TextRequestBody.of('x' * (32 << 20), ContentType.json)!,
            ),
          ),
          1 << 20,
          lookUp: resolvingTo(['127.0.0.1']),
          isNotPublic: (_) => false,
          trusted: trusted,
          quiet: const Duration(seconds: 1),
        ),
        throwsA(isA<TimeoutException>()),
      );
      // Asked of the operating system, not of the site: reading would drain
      // the upload, and then TLS would close the connection by itself.
      expect(held, hasLength(1));
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (await _openConnectionsTo(stalled.port) > 0) {
        if (DateTime.now().isAfter(deadline)) fail('connection still open');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    });

    test('says nothing was sent when the site resets during TLS', () async {
      final resetting = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      resetting.listen((socket) {
        socket
          ..setRawOption(
            RawSocketOption(
              RawSocketOption.levelSocket,
              _soLinger,
              // struct linger: on, for zero seconds.
              Uint8List(8)..[0] = 1,
            ),
          )
          ..destroy();
      });
      addTearDown(resetting.close);
      await expectLater(
        httpCall(
          OutgoingGet(Uri.parse('https://good.test:${resetting.port}/')),
          1 << 20,
          lookUp: resolvingTo(['127.0.0.1']),
          isNotPublic: (_) => false,
          trusted: trusted,
          quiet: const Duration(seconds: 1),
        ),
        throwsA(isA<NotConnected>()),
      );
    });
  });
}

/// How many of this process's TCP connections lead to [port] on loopback,
/// where this process also listens on [port]: from the kernel's own table on
/// Linux, where `lsof` may not be installed, and from `lsof` elsewhere.
Future<int> _openConnectionsTo(int port) async => Platform.isLinux
    ? _openConnectionsInKernelTable(port)
    : await _openConnectionsLsofSees(port);

/// Read from `/proc/net/tcp`: after its heading, each line's second to
/// fourth fields are the local address, the remote one and the state, and
/// its tenth is the inode, 0 once no process holds the socket.
int _openConnectionsInKernelTable(int port) {
  const listening = '0A';
  final hex = port.toRadixString(16).toUpperCase().padLeft(4, '0');
  final sockets = [
    for (final line in File('/proc/net/tcp').readAsLinesSync().skip(1))
      line.trim().split(RegExp(r'\s+')),
  ];
  if (!sockets.any((s) => s[1].endsWith(':$hex') && s[3] == listening)) {
    fail('/proc/net/tcp does not show a listener on $port');
  }
  return sockets.where((s) => s[2].endsWith(':$hex') && s[9] != '0').length;
}

/// lsof answers the same when it sees no connection and when it sees
/// nothing at all, so the listener has to show before a zero counts.
Future<int> _openConnectionsLsofSees(int port) async {
  final r = await Process.run('lsof', ['-nP', '-a', '-p', '$pid', '-iTCP']);
  final lines = '${r.stdout}'.split('\n');
  if (!lines.any((line) => line.contains(':$port (LISTEN)'))) {
    fail('lsof did not see this process listen on $port: ${r.stderr}');
  }
  return lines.where((line) => line.contains('->127.0.0.1:$port ')).length;
}

/// `SO_LINGER`, which with a zero timeout makes a close send a reset.
final _soLinger = Platform.isMacOS ? 0x80 : 13;

/// A [NotConnected] whose reason starts with [why].
Matcher notConnectedBy(String why) =>
    isA<NotConnected>().having((e) => e.why, 'why', startsWith(why));

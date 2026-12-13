import 'dart:io';

import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'start_driver.dart';

/// A hop under [RedirectsToAnyPublicSite], through the driver and the real
/// [httpCall] with real sockets: names come from a fake lookup, and ::1
/// stands in for a public address while IPv4 loopback is not public.
void main() {
  late HttpServer public;
  late ServerSocket notPublic;
  late int accepted;
  late CarriesOutWebRequests driver;

  setUp(() async {
    accepted = 0;
    notPublic = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    notPublic.listen((socket) {
      accepted++;
      socket.destroy();
    });
    final inside = notPublic.port;
    public = await HttpServer.bind(
      InternetAddress.loopbackIPv6,
      0,
      v6Only: true,
    );
    public.listen((r) async {
      await r.drain<void>();
      final to = switch (r.uri.path) {
        '/literal' => 'http://127.0.0.1:$inside/admin',
        '/named' => 'http://inside.test:$inside/admin',
        '/public' => 'http://other.test:${public.port}/ok',
        _ => null,
      };
      if (to == null) {
        r.response.write('ok');
      } else {
        r.response
          ..statusCode = 302
          ..headers.set('location', to);
      }
      await r.response.close();
    });

    Future<List<InternetAddress>> lookUp(String host) async => [
      InternetAddress.tryParse(host) ??
          switch (host) {
            'inside.test' => InternetAddress.loopbackIPv4,
            _ => InternetAddress.loopbackIPv6,
          },
    ];
    final socket = await freshSocket();
    final started = await WebRequestDriver.start(
      const {},
      caller: me,
      socket: socket,
      http: (request, maxBytes) => httpCall(
        request,
        maxBytes,
        lookUp: lookUp,
        isNotPublic: (raw) => raw.length == 4,
      ),
    );
    addTearDown(started.close);
    driver = CallerOverSocket(socket);
  });

  tearDown(() async {
    await public.close(force: true);
    await notPublic.close();
  });

  GrantedRequest fetching(String path) => granted(
    ProposedRequest.get(
      Origin.parse('http://public.test:${public.port}')!,
      path: WebPath.parse(path)!,
      keep: BodyToKeep.text,
    ),
    const RedirectsToAnyPublicSite(),
  );

  RedirectNotFollowedResponse notFollowed(Outcome<WebResponse> out) =>
      (out as Ran<WebResponse>).output as RedirectNotFollowedResponse;

  test('follows a hop to a public address', () async {
    final out = await driver.carryOutWebRequest(fetching('/public'));
    final r = (out as Ran<WebResponse>).output as SuccessfulResponse;
    expect((r.body as TextBody).text, 'ok');
    expect(r.redirects, [Origin.parse('http://other.test:${public.port}')]);
  });

  test('refuses a hop to a literal address that is not public, '
      'connecting to nothing', () async {
    final out = await driver.carryOutWebRequest(fetching('/literal'));
    expect(
      notFollowed(out).notFollowed,
      isA<HopRefused>().having(
        (r) => r.why,
        'why',
        WhyHopRefused.notPublicAddress,
      ),
    );
    expect(accepted, 0);
  });

  test('refuses a hop to a name resolving to no public address, '
      'connecting to nothing', () async {
    final out = await driver.carryOutWebRequest(fetching('/named'));
    expect(
      notFollowed(out).notFollowed,
      isA<HopRefused>().having(
        (r) => r.why,
        'why',
        WhyHopRefused.notPublicAddress,
      ),
    );
    expect(accepted, 0);
  });
}

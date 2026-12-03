import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:test/test.dart';

import 'start_driver.dart';

final api = Origin.parse('https://api.example')!;
final bot = SignIn.parse('some-bot')!;
final app = Credential.parse(
  jsonEncode({
    'kind': 'client-credentials',
    'tokenUrl': 'https://auth.example/token',
    'clientId': 'app',
    'secret': 's3cret',
    'scope': 'https://api.example/.default',
    'origins': ['$api'],
    'created': 'id',
    'refusedBecause': 'error.code',
  }),
);

HttpResult answer(int status, String body, [Uri? location]) =>
    (status: status, body: utf8.encode(body), location: location);

typedef Call = ({Method method, Uri url, Map<String, String> headers});

void main() {
  late List<Call> calls;
  late DateTime clock;
  late String reply;

  Iterable<Call> tokenCalls() =>
      calls.where((c) => c.url.host == 'auth.example');

  Future<CarriesOutWebRequests> driver() => startDriver(
    {bot: app},
    now: () => clock,
    http: (method, url, headers, body, _) async {
      calls.add((method: method, url: url, headers: headers));
      if (url.host == 'auth.example') {
        expect(body, contains('client_secret=s3cret'));
        expect(body, contains('grant_type=client_credentials'));
        return answer(
          200,
          jsonEncode({
            'access_token': 'tok${calls.length}',
            'expires_in': 3600,
          }),
        );
      }
      return answer(201, reply);
    },
  );

  GrantedRequest post({SignIn? signIn, String path = '/v3/things'}) =>
      grantedWholeSite(
        ProposedRequest(
          api,
          method: Method.post,
          path: WebPath.parse(path)!,
          signIn: signIn,
          body: '{}',
        ),
      );

  setUp(() {
    calls = [];
    clock = DateTime.utc(2026, 11, 18);
    reply = '{"id":"1:abc"}';
  });

  test('signs with a client-credentials token and reads created', () async {
    final out = await (await driver()).carryOutWebRequest(post(signIn: bot));
    final sent = (out as Ran<WebResponse>).output;
    expect(sent.status, 201);
    expect(sent.created, '1:abc');
    expect(calls.last.url.toString(), 'https://api.example/v3/things');
    expect(calls.last.headers['authorization'], 'Bearer tok1');
  });

  test('keeps a token until five minutes before it expires', () async {
    final d = await driver();
    await d.carryOutWebRequest(post(signIn: bot));
    clock = clock.add(const Duration(minutes: 54));
    await d.carryOutWebRequest(post(signIn: bot));
    expect(tokenCalls(), hasLength(1));
    clock = clock.add(const Duration(minutes: 2));
    await d.carryOutWebRequest(post(signIn: bot));
    expect(tokenCalls(), hasLength(2));
  });

  test('concurrent sends share one token fetch', () async {
    final d = await driver();
    await Future.wait([
      for (var i = 0; i < 5; i++) d.carryOutWebRequest(post(signIn: bot)),
    ]);
    expect(tokenCalls(), hasLength(1));
  });

  test('never shows a sign-in to a site it is not for', () async {
    final other = grantedWholeSite(
      ProposedRequest(Origin.parse('https://example.com')!, signIn: bot),
    );
    expect(await (await driver()).carryOutWebRequest(other), isA<NothingRan>());
    expect(calls, isEmpty);
  });

  test('refuses a sign-in it does not hold', () async {
    expect(
      await (await driver()).carryOutWebRequest(
        post(signIn: SignIn.parse('nobody')!),
      ),
      isA<NothingRan>(),
    );
    expect(calls, isEmpty);
  });

  test('sends under no sign-in without a credential', () async {
    final out = await (await driver()).carryOutWebRequest(post());
    expect((out as Ran<WebResponse>).output.created, isNull);
    expect(calls.single.headers, isNot(contains('authorization')));
  });

  test('a refusal from the destination still ran, and made nothing', () async {
    final d = await startDriver(
      {bot: app},
      now: () => clock,
      http: (_, url, _, _, _) async => url.host == 'auth.example'
          ? answer(200, '{"access_token":"t","expires_in":3600}')
          : answer(403, '{"id":"x"}'),
    );
    final sent = ((await d.carryOutWebRequest(
      post(signIn: bot),
    )) as Ran<WebResponse>).output;
    expect(sent.status, 403);
    expect(sent.created, isNull);
  });

  test(
    'says why the destination refused, in the outcome and the log',
    () async {
      final log = <String>[];
      final d = await startDriver(
        {bot: app},
        now: () => clock,
        log: log.add,
        http: (_, url, _, _, _) async => url.host == 'auth.example'
            ? answer(200, '{"access_token":"t0ken","expires_in":3600}')
            : answer(
                404,
                '{"error":{"code":"ConversationNotFound",'
                '"message":"Conversation 19:abc@thread not found"}}',
              ),
      );
      final sent = ((await d.carryOutWebRequest(
        post(signIn: bot),
      )) as Ran<WebResponse>).output;
      // The word the sign-in names, for the logbook; the rest only logged.
      expect(sent.refusedBecause, 'ConversationNotFound');
      expect(log.single, contains('19:abc@thread'));
      expect(sent.created, isNull);
      expect(log.single, contains('404'));
      expect(log.single, contains('ConversationNotFound'));
      expect(log.single, isNot(contains('t0ken')));
    },
  );

  test('logs why a token was refused, never the secret', () async {
    final log = <String>[];
    final d = await startDriver(
      {bot: app},
      log: log.add,
      http: (_, _, _, _, _) async =>
          answer(401, '{"error":"invalid_client","error_codes":[7000215]}'),
    );
    final out = await d.carryOutWebRequest(post(signIn: bot));
    // OAuth's own error code for the logbook; Microsoft's number only logged.
    expect((out as NothingRan).why, contains('invalid_client'));
    expect(out.why, isNot(contains('7000215')));
    expect(out.why, isNot(contains('s3cret')));
    expect(log.single, contains('7000215'));
    expect(log.single, isNot(contains('s3cret')));
  });

  test(
    'logs one line for a send that succeeds, never its path or body',
    () async {
      final log = <String>[];
      final d = await startDriver(
        {bot: app},
        now: () => clock,
        log: log.add,
        http: (_, url, _, _, _) async => url.host == 'auth.example'
            ? answer(200, '{"access_token":"t0ken","expires_in":3600}')
            : answer(201, '{"id":"1","name":"private"}'),
      );
      await d.carryOutWebRequest(
        post(signIn: bot, path: '/v3/conversations/19:abc/activities'),
      );
      expect(log.single, 'POST https://api.example as some-bot 201 created 1');
      expect(log.single, isNot(contains('19:abc')));
      expect(log.single, isNot(contains('private')));
      expect(log.single, isNot(contains('t0ken')));
    },
  );

  test('keeps a token whose lifetime is past any date for a day', () async {
    final d = await startDriver(
      {bot: app},
      now: () => clock,
      http: (_, url, _, _, _) async {
        calls.add((method: Method.post, url: url, headers: const {}));
        return url.host == 'auth.example'
            // Fits a Duration, but is past the last date a DateTime holds.
            ? answer(200, '{"access_token":"t","expires_in":9000000000000}')
            : answer(201, reply);
      },
    );
    expect(
      await d.carryOutWebRequest(post(signIn: bot)),
      isA<Ran<WebResponse>>(),
    );
    clock = clock.add(const Duration(hours: 23));
    await d.carryOutWebRequest(post(signIn: bot));
    expect(tokenCalls(), hasLength(1));
    clock = clock.add(const Duration(hours: 1));
    expect(
      await d.carryOutWebRequest(post(signIn: bot)),
      isA<Ran<WebResponse>>(),
    );
    expect(tokenCalls(), hasLength(2));
  });

  test('refuses an issued token that could not go in a header', () async {
    final d = await startDriver(
      {bot: app},
      http: (_, _, _, _, _) async => answer(
        200,
        jsonEncode({
          'access_token': 'tok\r\nx-injected: 1',
          'expires_in': 3600,
        }),
      ),
    );
    final out = await d.carryOutWebRequest(post(signIn: bot));
    expect((out as NothingRan).why, 'some-bot: token: unreadable reply');
  });

  test(
    'refuses a token lifetime that is not ahead, then fetches again',
    () async {
      var replies = [
        '{"access_token":"t","expires_in":-9000000000000}',
        '{"access_token":"t","expires_in":3600}',
      ];
      final d = await startDriver(
        {bot: app},
        now: () => clock,
        http: (_, url, _, _, _) async {
          if (url.host != 'auth.example') return answer(201, reply);
          final next = replies.first;
          replies = replies.skip(1).toList();
          return answer(200, next);
        },
      );
      final first = await d.carryOutWebRequest(post(signIn: bot));
      expect((first as NothingRan).why, 'some-bot: token: unreadable reply');
      expect(
        await d.carryOutWebRequest(post(signIn: bot)),
        isA<Ran<WebResponse>>(),
      );
    },
  );

  test('refuses an unsendable header before fetching a token', () async {
    final d = await startDriver(
      {bot: app},
      http: (method, url, headers, _, _) async {
        calls.add((method: method, url: url, headers: headers));
        return answer(500, '{}');
      },
    );
    final out = await d.carryOutWebRequest(
      grantedWholeSite(
        ProposedRequest(
          api,
          path: WebPath.parse('/v3/things')!,
          signIn: bot,
          headers: {'content-type': 'café'},
        ),
      ),
    );
    expect(
      (out as NothingRan).why,
      'header content-type cannot be sent over HTTP',
    );
    expect(calls, isEmpty);
  });

  group('caller headers', () {
    Future<Outcome<WebResponse>> sendWith(Map<String, String> headers) async {
      final d = await driver();
      return d.carryOutWebRequest(
        grantedWholeSite(
          ProposedRequest(
            api,
            method: Method.post,
            path: WebPath.parse('/v3/things')!,
            signIn: bot,
            headers: headers,
            body: '{}',
          ),
        ),
      );
    }

    // A shared front end picks the backend from these, so the bearer could
    // reach a tenant that never issued it.
    for (final name in [
      'host',
      'Host',
      'x-forwarded-host',
      'forwarded',
      'x-original-url',
      'accept',
      'connection',
      'transfer-encoding',
      'content-length',
      'if-match',
    ]) {
      test('refuses $name before fetching a token', () async {
        final out = await sendWith({name: 'other.example'});
        expect(
          (out as NothingRan).why,
          'header $name is not one the driver forwards',
        );
        expect(calls, isEmpty);
      });
    }

    // Not a token, so its name is not repeated in a reason that is kept.
    for (final name in [':authority', 'x\nb', 'x b']) {
      test('refuses ${jsonEncode(name)} without echoing it', () async {
        final out = await sendWith({name: 'v'});
        expect((out as NothingRan).why, 'a header name is not an HTTP token');
        expect(calls, isEmpty);
      });
    }

    test('cuts a long refused name short in its reason', () async {
      final out = await sendWith({'a' * 300: 'v'});
      expect(
        (out as NothingRan).why,
        'header ${'a' * 200}… is not one the driver forwards',
      );
    });

    test('forwards content-type, in any case', () async {
      final out = await sendWith({'Content-Type': 'application/json'});
      expect(out, isA<Ran<WebResponse>>());
      // Exactly these reach the transport: nothing else of the caller's.
      expect(calls.last.headers, {
        'Content-Type': 'application/json',
        'authorization': 'Bearer tok1',
      });
    });

    // HTTP trims these, so the value checked would not be the value sent.
    for (final value in [' application/json', 'application/json\t']) {
      test('refuses content-type ${jsonEncode(value)}', () async {
        final out = await sendWith({'content-type': value});
        expect(
          (out as NothingRan).why,
          'header content-type cannot be sent over HTTP',
        );
        expect(calls, isEmpty);
      });
    }
  });

  // A failure must not stay where a later request finds it: once it did,
  // the sign-in failed every request until the driver restarted.
  test('a token fetch that fails unforeseen is not kept', () async {
    var fetches = 0;
    final d = await startDriver(
      {bot: app},
      now: () => clock,
      log: (_) {},
      http: (method, url, headers, _, _) async {
        if (url.host != 'auth.example') {
          calls.add((method: method, url: url, headers: headers));
          return answer(201, reply);
        }
        if (fetches++ == 0) throw StateError('unforeseen');
        return answer(200, '{"access_token":"t","expires_in":3600}');
      },
    );
    // The request itself was never sent, so nothing ran.
    final failed = await d.carryOutWebRequest(post(signIn: bot));
    expect((failed as NothingRan).why, 'some-bot: token: failed (StateError)');
    expect(calls, isEmpty);
    expect(
      await d.carryOutWebRequest(post(signIn: bot)),
      isA<Ran<WebResponse>>(),
    );
  });

  test('a token the sign-in service refuses is a refusal', () async {
    final d = await startDriver({
      bot: app,
    }, http: (_, _, _, _, _) async => answer(401, '{}'));
    final out = await d.carryOutWebRequest(post(signIn: bot));
    expect((out as NothingRan).why, isNot(contains('s3cret')));
  });

  test('a token request that drops never names its address', () async {
    final d = await startDriver(
      {
        bot: Credential.parse(
          jsonEncode({
            'kind': 'client-credentials',
            'tokenUrl': 'https://auth.example/token?key=SECRET',
            'clientId': 'app',
            'secret': 's3cret',
            'scope': 'https://api.example/.default',
            'origins': ['$api'],
          }),
        ),
      },
      http: (_, url, _, _, _) async =>
          throw HttpException('Connection reset', uri: url),
    );
    final out = await d.carryOutWebRequest(post(signIn: bot));
    // No token, so the request itself was never sent.
    final why = (out as NothingRan).why;
    expect(why, contains('Connection reset'));
    expect(why, isNot(contains('SECRET')));
  });

  test('a request that drops may have reached the site', () async {
    final d = await startDriver(
      {},
      http: (_, url, _, _, _) async =>
          throw HttpException('Connection reset', uri: url),
    );
    final out = await d.carryOutWebRequest(post());
    final stopped = out as StoppedPartway<WebResponse>;
    expect(stopped.why, contains('Connection reset'));
    // No answer arrived, so what the POST did is not known.
    expect(stopped.done, isNull);
  });

  test('a request that times out may have reached the site', () async {
    final d = await startDriver(
      {},
      http: (_, _, _, _, _) async => throw TimeoutException('no progress'),
    );
    final out = await d.carryOutWebRequest(post());
    final stopped = out as StoppedPartway<WebResponse>;
    expect(stopped.why, contains('timed out'));
    expect(stopped.done, isNull);
  });

  group('bodies and redirects', () {
    final files = Origin.parse('https://files.example')!;
    final reader = Credential.parse(
      jsonEncode({
        'kind': 'client-credentials',
        'tokenUrl': 'https://auth.example/token',
        'clientId': 'app',
        'secret': 's3cret',
        'scope': 'https://api.example/.default',
        'origins': ['$api', '$files'],
      }),
    );
    late Map<String, HttpResult> site;
    late Set<String> drops;
    late List<String> log;

    Future<CarriesOutWebRequests> reading({int maxBodyBytes = 1 << 20}) =>
        startDriver(
          {bot: reader},
          now: () => clock,
          log: log.add,
          maxBodyBytes: maxBodyBytes,
          http: (method, url, headers, body, maxBytes) async {
            calls.add((method: method, url: url, headers: headers));
            if (url.host == 'auth.example') {
              return answer(200, '{"access_token":"t0ken","expires_in":3600}');
            }
            final key = '${method.name.toUpperCase()} $url';
            if (drops.contains(key)) {
              throw HttpException(
                'Connection closed before full header was received',
                uri: url,
              );
            }
            final r = site[key] ?? answer(404, 'no such page');
            final read = r.body;
            return read != null && read.length > maxBytes
                ? (status: r.status, body: null, location: r.location)
                : r;
          },
        );

    GrantedRequest get(
      String path, {
      BodyToKeep keep = BodyToKeep.text,
      PathPrefix? granted,
    }) => GrantedRequest.under(
      ProposedRequest(
        api,
        path: WebPath.parse(path)!,
        signIn: bot,
        headers: {'content-type': 'text/plain'},
        keep: keep,
      ),
      granted ?? wholeSite,
    );

    HttpResult redirect(String to) => answer(302, '', Uri.parse(to));

    Future<WebResponse> ran(Future<Outcome<WebResponse>> out) async =>
        ((await out) as Ran<WebResponse>).output;

    StoppedPartway<WebResponse> partway(Outcome<WebResponse> out) =>
        out as StoppedPartway<WebResponse>;

    setUp(() {
      site = {};
      drops = {};
      log = [];
    });

    test('keeps a 2xx body as text when asked', () async {
      site['GET https://api.example/a'] = answer(200, 'héllo');
      final r = await ran((await reading()).carryOutWebRequest(get('/a')));
      expect((r.body as TextBody).text, 'héllo');
      expect(r.redirects, isEmpty);
    });

    // Sent without it, the GET would be a different request.
    test('refuses a GET with a body before fetching a token', () async {
      final out = await (await reading()).carryOutWebRequest(
        GrantedRequest.under(
          ProposedRequest(
            api,
            path: WebPath.parse('/a')!,
            signIn: bot,
            body: 'SECRET-BODY',
          ),
          wholeSite,
        ),
      );
      expect((out as NothingRan).why, 'a GET carries no body');
      expect(calls, isEmpty);
    });

    test('a request that drops never logs its query', () async {
      drops.add('GET https://api.example/a?token=SECRET');
      final out = await (await reading()).carryOutWebRequest(
        get('/a?token=SECRET'),
      );
      expect(out, isA<StoppedPartway<WebResponse>>());
      expect(log.single, contains('https://api.example/a'));
      expect(log.single, isNot(contains('SECRET')));
    });

    test('a non-2xx answer never logs the query', () async {
      site['GET https://api.example/a?token=SECRET'] = answer(500, 'oops');
      await (await reading()).carryOutWebRequest(get('/a?token=SECRET'));
      expect(log.single, contains('https://api.example/a'));
      expect(log.single, isNot(contains('SECRET')));
    });

    test('keeps a body as its exact bytes', () async {
      final zip = Uint8List.fromList([0x50, 0x4b, 0x03, 0x04, 0xff, 0x00]);
      site['GET https://api.example/a'] = (
        status: 200,
        body: zip,
        location: null,
      );
      final r = await ran(
        (await reading()).carryOutWebRequest(get('/a', keep: BodyToKeep.bytes)),
      );
      expect((r.body as BytesBody).bytes, zip);
    });

    test('keeps nothing unless asked, and nothing of a non-2xx', () async {
      site['GET https://api.example/a'] = answer(200, 'kept?');
      site['GET https://api.example/b'] = answer(500, 'error page');
      final d = await reading();
      final none = await ran(
        d.carryOutWebRequest(get('/a', keep: BodyToKeep.none)),
      );
      final failed = await ran(d.carryOutWebRequest(get('/b')));
      expect(none.body, isA<NoBody>());
      expect(failed.body, isA<NoBody>());
      expect(failed.status, 500);
    });

    test('keeps a leading byte order mark in a text body', () async {
      site['GET https://api.example/a'] = (
        status: 200,
        body: Uint8List.fromList([0xef, 0xbb, 0xbf, ...utf8.encode('hi')]),
        location: null,
      );
      final r = await ran((await reading()).carryOutWebRequest(get('/a')));
      expect((r.body as TextBody).text, '\u{feff}hi');
    });

    test('refuses text that is not UTF-8', () async {
      site['GET https://api.example/a'] = (
        status: 200,
        body: Uint8List.fromList([0xff, 0xfe]),
        location: null,
      );
      final out = await (await reading()).carryOutWebRequest(get('/a'));
      // The site answered, so what it answered is what was done.
      final stopped = partway(out);
      expect(stopped.why, contains('not UTF-8'));
      expect(stopped.done?.status, 200);
      expect(stopped.done?.body, isA<NoBody>());
    });

    test('refuses to keep a body over the limit', () async {
      site['GET https://api.example/a'] = answer(200, 'x' * 11);
      final out = await (await reading(maxBodyBytes: 10))
          .carryOutWebRequest(get('/a', keep: BodyToKeep.bytes));
      final stopped = partway(out);
      expect(stopped.why, contains('over 10 bytes'));
      expect(stopped.done?.status, 200);
      expect(stopped.done?.body, isA<NoBody>());
    });

    test('a large body it was not asked to keep still ran', () async {
      site['POST https://api.example/a'] = answer(201, 'x' * 11);
      final r = await ran(
        (await reading(maxBodyBytes: 10)).carryOutWebRequest(
          grantedWholeSite(
            ProposedRequest(
              api,
              method: Method.post,
              path: WebPath.parse('/a')!,
              signIn: bot,
            ),
          ),
        ),
      );
      expect(r.status, 201);
      expect(r.body, isA<NoBody>());
    });

    test(
      'follows a redirect to a site the sign-in is for, without its secret',
      () async {
        site['GET https://api.example/a'] = redirect(
          'https://files.example/f.docx?tempauth=SECRET',
        );
        site['GET https://files.example/f.docx?tempauth=SECRET'] = answer(
          200,
          'the file',
        );
        final r = await ran((await reading()).carryOutWebRequest(get('/a')));
        expect((r.body as TextBody).text, 'the file');
        expect(r.redirects.map((h) => '$h'), ['https://files.example/f.docx']);
        final hop = calls.last;
        expect(hop.url.host, 'files.example');
        expect(hop.headers, isNot(contains('authorization')));
        expect(hop.headers['content-type'], 'text/plain');
      },
    );

    test('keeps the sign-in on a redirect within its own site', () async {
      site['GET https://api.example/a'] = redirect('/b');
      site['GET https://api.example/b'] = answer(200, 'moved');
      final r = await ran((await reading()).carryOutWebRequest(get('/a')));
      expect(r.redirects.map((h) => '$h'), ['https://api.example/b']);
      expect(calls.last.headers['authorization'], 'Bearer t0ken');
    });

    test('refuses a redirect to a site the sign-in is not for', () async {
      site['GET https://api.example/a'] = redirect('https://evil.example/x');
      final out = await (await reading()).carryOutWebRequest(get('/a'));
      // The redirect itself is the answer that arrived.
      final stopped = partway(out);
      expect(stopped.why, contains('https://evil.example'));
      expect(stopped.done?.status, 302);
      expect(stopped.done?.redirects, isEmpty);
      expect(calls.where((c) => c.url.host == 'evil.example'), isEmpty);
    });

    test('with no sign-in, follows only within the site decided', () async {
      site['GET https://api.example/a'] = redirect('https://files.example/f');
      final out = await (await reading()).carryOutWebRequest(
        grantedWholeSite(ProposedRequest(api, path: WebPath.parse('/a')!)),
      );
      expect(out, isA<StoppedPartway<WebResponse>>());
      expect(calls.where((c) => c.url.host == 'files.example'), isEmpty);
    });

    test('refuses a fourth redirect', () async {
      for (final (from, to) in [
        ('a', 'b'),
        ('b', 'c'),
        ('c', 'd'),
        ('d', 'e'),
      ]) {
        site['GET https://api.example/$from'] = redirect('/$to');
      }
      site['GET https://api.example/e'] = answer(200, 'too far');
      final out = await (await reading()).carryOutWebRequest(get('/a'));
      // Three hops were followed before the fourth answer arrived.
      final stopped = partway(out);
      expect(stopped.why, contains('more than 3'));
      expect(stopped.done?.redirects, hasLength(3));
    });

    group('a redirect on the request\'s own site stays under its grant', () {
      final drive = PathPrefix.parse('/v1.0/drives/d/')!;
      const content = '/v1.0/drives/d/items/i/content';

      Future<Outcome<WebResponse>> granted() async =>
          (await reading()).carryOutWebRequest(get(content, granted: drive));

      void expectNeverCalled(String path) => expect(
        calls.where((c) => c.url.host == 'api.example' && c.url.path == path),
        isEmpty,
      );

      test('follows a hop within the grant, its query and all', () async {
        site['GET https://api.example$content'] = redirect(
          '/v1.0/drives/d/items/i/raw?sig=a@b..c',
        );
        site['GET https://api.example/v1.0/drives/d/items/i/raw?sig=a@b..c'] =
            answer(200, 'the file');
        final r = await ran(granted());
        expect((r.body as TextBody).text, 'the file');
      });

      test(
        'refuses a hop out of the grant, naming only site and prefix',
        () async {
          site['GET https://api.example$content'] = redirect(
            '/v1.0/drives/other/x?tempauth=SECRET',
          );
          final out = await granted();
          final why = partway(out).why;
          expect(why, contains('https://api.example'));
          expect(why, contains('/v1.0/drives/d/'));
          expect(why, isNot(contains('SECRET')));
          expect(why, isNot(contains('other')));
          expect(log.join('\n'), isNot(contains('SECRET')));
          expectNeverCalled('/v1.0/drives/other/x');
        },
      );

      test('refuses escaped dot segments that resolve out of it', () async {
        site['GET https://api.example$content'] = redirect(
          '/v1.0/drives/d/%2e%2e/%2E%2E/other/x',
        );
        expect(await granted(), isA<StoppedPartway<WebResponse>>());
        expectNeverCalled('/v1.0/other/x');
      });

      test('refuses a path a server could decode twice', () async {
        site['GET https://api.example$content'] = redirect(
          '/v1.0/drives/d/%252e%252e/x',
        );
        expect(await granted(), isA<StoppedPartway<WebResponse>>());
        expectNeverCalled('/v1.0/drives/d/%252e%252e/x');
      });

      test('leaves a hop to another site to the sign-in', () async {
        site['GET https://api.example$content'] = redirect(
          'https://files.example/f?tempauth=SECRET',
        );
        site['GET https://files.example/f?tempauth=SECRET'] = answer(200, 'f');
        final r = await ran(granted());
        expect((r.body as TextBody).text, 'f');
      });

      test('holds on a hop back from another site', () async {
        site['GET https://api.example$content'] = redirect(
          'https://files.example/f',
        );
        site['GET https://files.example/f'] = redirect(
          'https://api.example/v1.0/drives/other/x',
        );
        expect(await granted(), isA<StoppedPartway<WebResponse>>());
        expectNeverCalled('/v1.0/drives/other/x');
      });

      test('a grant of the whole site follows a hop anywhere on it', () async {
        site['GET https://api.example$content'] = redirect('/elsewhere/x/y');
        site['GET https://api.example/elsewhere/x/y'] = answer(200, 'there');
        final r = await ran(
          (await reading()).carryOutWebRequest(
            get(content, granted: wholeSite),
          ),
        );
        expect((r.body as TextBody).text, 'there');
        expect(r.redirects.map((h) => '$h'), [
          'https://api.example/elsewhere/x/y',
        ]);
      });

      test('reads a hop to the bare site as its root', () async {
        site['GET https://api.example/a'] = redirect('https://api.example?x=1');
        site['GET https://api.example?x=1'] = answer(200, 'home');
        final whole = await ran(
          (await reading()).carryOutWebRequest(
            get('/a', granted: PathPrefix.parse('/')!),
          ),
        );
        expect((whole.body as TextBody).text, 'home');
        site['GET https://api.example$content'] = redirect(
          'https://api.example',
        );
        expect(await granted(), isA<StoppedPartway<WebResponse>>());
      });
    });

    test('answers a redirect to anything but a GET', () async {
      site['POST https://api.example/a'] = answer(
        303,
        '',
        Uri.parse('https://files.example/f'),
      );
      final r = await ran(
        (await reading()).carryOutWebRequest(
          grantedWholeSite(
            ProposedRequest(
              api,
              method: Method.post,
              path: WebPath.parse('/a')!,
              signIn: bot,
            ),
          ),
        ),
      );
      expect(r.status, 303);
      expect(r.redirects, isEmpty);
      expect(calls.where((c) => c.url.host == 'files.example'), isEmpty);
    });

    test('never logs where a redirect led beyond its path', () async {
      site['GET https://api.example/a'] = redirect(
        'https://files.example/f?tempauth=SECRET',
      );
      site['GET https://files.example/f?tempauth=SECRET'] = answer(403, 'no');
      await (await reading()).carryOutWebRequest(get('/a'));
      expect(log.single, contains('https://files.example/f'));
      expect(log.single, isNot(contains('SECRET')));
    });

    test(
      'a connection dropped after a redirect never names its query',
      () async {
        site['GET https://api.example/a'] = redirect(
          'https://files.example/f?tempauth=SECRET',
        );
        drops.add('GET https://files.example/f?tempauth=SECRET');
        final out = await (await reading()).carryOutWebRequest(get('/a'));
        // The connection closed on the second hop, after the first answered.
        final stopped = partway(out);
        expect(stopped.done?.status, 302);
        final why = stopped.why;
        expect(why, contains('https://files.example'));
        expect(why, contains('Connection closed'));
        expect(why, isNot(contains('SECRET')));
        expect(log.single, contains('https://files.example/f'));
        expect(log.single, isNot(contains('SECRET')));
      },
    );
  });

  group('Credential', () {
    final file = {
      'kind': 'client-credentials',
      'tokenUrl': 'https://auth.example/token',
      'clientId': 'a',
      'secret': 's3cret',
      'origins': ['https://api.example'],
      'created': 'id',
      'refusedBecause': 'error.code',
    };

    test('loads one file per sign-in', () async {
      final dir = await Directory.systemTemp.createTemp('creds');
      addTearDown(() => dir.delete(recursive: true));
      await File('${dir.path}/some-bot').writeAsString(jsonEncode(file));
      final loaded = await Credential.load(dir);
      expect(loaded[bot]?.origins, {api});
      expect(loaded[bot]?.created?.read('{"id":"1"}'), '1');
      expect(
        loaded[bot]?.refusedBecause?.read('{"error":{"code":"BadArgument"}}'),
        'BadArgument',
      );
    });

    for (final (why, broken) in [
      ('no secret', {...file}..remove('secret')),
      ('no origins', {...file, 'origins': <String>[]}),
      (
        'an origin with a path',
        {
          ...file,
          'origins': ['https://a.example/x'],
        },
      ),
      ('a token url in the clear', {...file, 'tokenUrl': 'http://a.example'}),
      (
        'a token url in the clear with a key in it',
        {...file, 'tokenUrl': 'http://a.example/token?key=s3cret'},
      ),
      (
        'an origin with a key in its query',
        {
          ...file,
          'origins': ['https://api.example/?key=s3cret'],
        },
      ),
      (
        'a pin that is not a prefix with a key in it',
        {
          ...file,
          'pathPrefixes': {
            'https://api.example': ['/x?key=s3cret'],
          },
        },
      ),
      (
        'a site in the clear',
        {
          ...file,
          'origins': ['https://api.example', 'http://api.example'],
        },
      ),
      ('a field path with an empty key', {...file, 'refusedBecause': 'a..b'}),
      ('a field path holding a key', {...file, 'refusedBecause': 's3cret..b'}),
      ('a kind holding a key', {...file, 'kind': 's3cret'}),
    ]) {
      test('refuses $why, never naming the secret', () {
        expect(
          () => Credential.parse(jsonEncode(broken)),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              isNot(contains('s3cret')),
            ),
          ),
        );
      });
    }

    // Origin.parse trims, so the file's own text for a site can differ from
    // the site; only the parsed site is named.
    test('names a pinned site as parsed, not as the file wrote it', () {
      expect(
        () => Credential.parse(
          jsonEncode({
            ...file,
            'pathPrefixes': {
              ' https://api.example\n': ['not a prefix'],
            },
          }),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'pathPrefixes lists a non-prefix for https://api.example',
          ),
        ),
      );
    });

    final bearerFile = {
      'kind': 'bearer-token',
      'token': 't0p-secret',
      'origins': ['https://graph.facebook.com', 'https://cdn.example'],
      'created': 'messages.0.id',
      'refusedBecause': 'error.code',
      'pathPrefixes': {
        'https://graph.facebook.com': ['/v27.0/123/'],
      },
    };

    test('reads a bearer token with its path pins', () {
      final c = Credential.parse(jsonEncode(bearerFile));
      expect(c, isA<BearerToken>());
      expect(c.origins, hasLength(2));
    });

    // Nothing that holds a credential can widen where it is shown.
    test('keeps its sites and pins unchangeable', () {
      final c = Credential.parse(jsonEncode(bearerFile));
      final graph = Origin.parse('https://graph.facebook.com')!;
      expect(() => c.origins.add(api), throwsUnsupportedError);
      expect(() => c.pathPrefixes.remove(graph), throwsUnsupportedError);
      expect(
        () => c.pathPrefixes[graph]!.add(PathPrefix.parse('/')!),
        throwsUnsupportedError,
      );
    });

    // RFC 6750's token form would refuse this, and a credential file
    // holding one would stop the driver starting.
    test("reads a token outside RFC 6750's form, such as Meta's", () {
      final c = Credential.parse(
        jsonEncode({...bearerFile, 'token': '1234567890|aBc-dEf_g'}),
      );
      expect((c as BearerToken).authorization, 'Bearer 1234567890|aBc-dEf_g');
    });

    for (final (why, broken) in [
      ('no token', {...bearerFile}..remove('token')),
      ('an empty token', {...bearerFile, 'token': ''}),
      ('a token with a line break', {...bearerFile, 'token': 't0p-secret\n'}),
      ('a token with a space', {...bearerFile, 'token': 't0p-secret x'}),
      (
        'pins that are not an object',
        {...bearerFile, 'pathPrefixes': <String>[]},
      ),
      (
        'a pin on a site it is not for',
        {
          ...bearerFile,
          'pathPrefixes': {
            'https://evil.example': ['/x/'],
          },
        },
      ),
      (
        'a pin that is not a path prefix',
        {
          ...bearerFile,
          'pathPrefixes': {
            'https://graph.facebook.com': ['/v27.0/123/messages'],
          },
        },
      ),
      (
        'a site with no pins listed',
        {
          ...bearerFile,
          'pathPrefixes': {'https://graph.facebook.com': <String>[]},
        },
      ),
    ]) {
      test('refuses $why, never naming the token', () {
        expect(
          () => Credential.parse(jsonEncode(broken)),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              isNot(contains('t0p-secret')),
            ),
          ),
        );
      });
    }
  });

  group('ReplyField', () {
    String? read(String path, String body) =>
        ReplyField.parse(path)!.read(body);

    test('a numeric key indexes a list', () {
      expect(
        read('messages.0.id', '{"messages":[{"id":"wamid.X"}]}'),
        'wamid.X',
      );
      expect(read('messages.1.id', '{"messages":[{"id":"wamid.X"}]}'), isNull);
      expect(read('messages.-1.id', '{"messages":[{"id":"wamid.X"}]}'), isNull);
    });

    test('a numeric key on an object is still a key', () {
      expect(read('a.0', '{"a":{"0":"zero"}}'), 'zero');
    });

    test('a whole number reads as its decimal text', () {
      expect(read('error.code', '{"error":{"code":190}}'), '190');
      expect(read('error.code', '{"error":{"code":true}}'), isNull);
      expect(read('error.code', '{"error":{"code":1.5}}'), isNull);
    });
  });

  group('bearer token', () {
    final graph = Origin.parse('https://graph.facebook.com')!;
    final cdn = Origin.parse('https://cdn.example')!;
    final claude = SignIn.parse('claude-whatsapp')!;
    final token = Credential.parse(
      jsonEncode({
        'kind': 'bearer-token',
        'token': 't0p-secret',
        'origins': ['$graph', '$cdn'],
        'pathPrefixes': {
          '$graph': ['/v27.0/123/'],
        },
        'created': 'messages.0.id',
        'refusedBecause': 'error.code',
      }),
    );
    late Map<String, HttpResult> site;

    Future<CarriesOutWebRequests> sending() => startDriver(
      {claude: token},
      now: () => clock,
      log: (_) {},
      http: (method, url, headers, body, _) async {
        calls.add((method: method, url: url, headers: headers));
        return site['${method.name.toUpperCase()} $url'] ??
            answer(404, 'no such page');
      },
    );

    GrantedRequest to(String path, {Method method = Method.post}) =>
        grantedWholeSite(
          ProposedRequest(
            graph,
            method: method,
            path: WebPath.parse(path)!,
            signIn: claude,
            body: method == Method.post ? '{}' : null,
          ),
        );

    setUp(() => site = {});

    test('sends the token as it is, fetching nothing', () async {
      site['POST https://graph.facebook.com/v27.0/123/messages'] = answer(
        200,
        '{"messages":[{"id":"wamid.X"}]}',
      );
      final out = await (await sending()).carryOutWebRequest(
        to('/v27.0/123/messages'),
      );
      expect((out as Ran<WebResponse>).output.created, 'wamid.X');
      expect(calls.single.headers['authorization'], 'Bearer t0p-secret');
    });

    test("names Meta's numeric error code as the refusal's word", () async {
      site['POST https://graph.facebook.com/v27.0/123/messages'] = answer(
        401,
        '{"error":{"message":"expired","type":"OAuthException","code":190}}',
      );
      final out = await (await sending()).carryOutWebRequest(
        to('/v27.0/123/messages'),
      );
      expect((out as Ran<WebResponse>).output.refusedBecause, '190');
    });

    for (final path in ['/v27.0/999/messages', '/v27.0/123']) {
      test('refuses $path outside its pin, unsent', () async {
        final out = await (await sending()).carryOutWebRequest(to(path));
        final why = (out as NothingRan).why;
        expect(why, contains('/v27.0/123/'));
        expect(why, isNot(contains('t0p-secret')));
        expect(calls, isEmpty);
      });
    }

    test('holds the pin on a redirect within its site', () async {
      site['GET https://graph.facebook.com/v27.0/123/media'] = answer(
        302,
        '',
        Uri.parse('/v27.0/999/x?access_token=leak'),
      );
      final out = await (await sending()).carryOutWebRequest(
        to('/v27.0/123/media', method: Method.get),
      );
      expect((out as StoppedPartway<WebResponse>).why, isNot(contains('leak')));
      expect(calls.where((c) => c.url.path == '/v27.0/999/x'), isEmpty);
    });

    test('a site with no pin is unbounded, and never sees the token', () async {
      site['GET https://graph.facebook.com/v27.0/123/media'] = answer(
        302,
        '',
        Uri.parse('https://cdn.example/any/where'),
      );
      site['GET https://cdn.example/any/where'] = answer(200, 'image');
      final out = await (await sending()).carryOutWebRequest(
        to('/v27.0/123/media', method: Method.get),
      );
      expect(out, isA<Ran<WebResponse>>());
      expect(calls.last.headers, isNot(contains('authorization')));
    });
  });
}

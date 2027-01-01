import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Agency, NumberedSuit;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:test/test.dart';

import 'sender_for_tests.dart';

final api = Origin.parse('https://api.example')!;
final bot = Account.parse('some-bot')!;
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

HttpResult answer(int status, String body, [Uri? location]) => (
  status: status,
  body: utf8.encode(body),
  location: location,
  contentType: null,
);

typedef Call = ({Method method, Uri url, Map<String, String> headers});

/// [out]'s 2xx, which the test means it to be.
SuccessfulResponse successful(Outcome<WebResponse> out) =>
    (out as Ran<WebResponse>).output as SuccessfulResponse;

/// [out]'s 1xx, 4xx or 5xx, which the test means it to be.
UnsuccessfulResponse unsuccessful(Outcome<WebResponse> out) =>
    (out as Ran<WebResponse>).output as UnsuccessfulResponse;

/// [out]'s 3xx that was not followed, which the test means it to be.
RedirectNotFollowedResponse notFollowed(Outcome<WebResponse> out) =>
    (out as Ran<WebResponse>).output as RedirectNotFollowedResponse;

/// Why [out]'s redirect was not followed: a [WhyHopRefused] or a [WhyNoHop].
Enum whyNotFollowed(Outcome<WebResponse> out) =>
    switch (notFollowed(out).notFollowed) {
      HopRefused(:final why) => why,
      NoHop(:final why) => why,
    };

/// A [RedirectsTo] [sites], each of which the test means to be https.
RedirectsTo? redirectsToOrigins(Iterable<Origin> sites) =>
    RedirectsTo.of(sites.map((site) => HttpsOrigin.of(site)!));

/// The site [out]'s refused hop pointed at, which the test means it to be.
Origin hopRefusedTo(Outcome<WebResponse> out) =>
    (notFollowed(out).notFollowed as HopRefused).to;

void main() {
  late List<Call> calls;
  late DateTime clock;
  late String siteBody;

  Iterable<Call> tokenCalls() =>
      calls.where((c) => c.url.host == 'auth.example');

  CarriesOutWebRequests driver() => senderFor(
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
      return answer(201, siteBody);
    },
  );

  GrantedRequest post({
    Account? account,
    String path = '/v3/things',
    BodyToKeep keep = BodyToKeep.none,
  }) => grantedWholeSite(
    ProposedRequest.change(
      api,
      method: ChangingMethod.post,
      path: WebPath.parse(path)!,
      account: account,
      body: TextRequestBody.of('{}', ContentType.json)!,
      keep: keep,
    ),
  );

  setUp(() {
    calls = [];
    clock = DateTime.utc(2026, 11, 18);
    siteBody = '{"id":"1:abc"}';
  });

  test('signs with a client-credentials token and reads created', () async {
    final out = await driver().carryOutWebRequest(post(account: bot));
    final sent = successful(out);
    expect(sent.status.code, 201);
    expect(sent.created, CreatedId.parse('1:abc'));
    expect(calls.last.url.toString(), 'https://api.example/v3/things');
    expect(calls.last.headers['authorization'], 'Bearer tok1');
  });

  test('keeps a token until five minutes before it expires', () async {
    final d = driver();
    await d.carryOutWebRequest(post(account: bot));
    clock = clock.add(const Duration(minutes: 54));
    await d.carryOutWebRequest(post(account: bot));
    expect(tokenCalls(), hasLength(1));
    clock = clock.add(const Duration(minutes: 2));
    await d.carryOutWebRequest(post(account: bot));
    expect(tokenCalls(), hasLength(2));
  });

  test('concurrent sends share one token fetch', () async {
    final d = driver();
    await Future.wait([
      for (var i = 0; i < 5; i++) d.carryOutWebRequest(post(account: bot)),
    ]);
    expect(tokenCalls(), hasLength(1));
  });

  test('never shows an account to a site it is not for', () async {
    final other = grantedWholeSite(
      ProposedRequest.get(Origin.parse('https://example.com')!, account: bot),
    );
    expect(await driver().carryOutWebRequest(other), isA<NothingRan>());
    expect(calls, isEmpty);
  });

  group('files', () {
    final suit = NumberedSuit.of(Agency.parse('ens')!, 2)!;
    final docx = ContentType.parse('application/octet-stream')!;
    late Directory root;
    late SuitFiles files;
    late List<Uint8List> sent;

    setUp(() {
      root = Directory.systemTemp.createTempSync('web_files_');
      files = SuitFiles(root: root.path);
      files.fetchedFolder(suit).createSync(recursive: true);
      files.builtFolder(suit).createSync(recursive: true);
      sent = [];
    });
    tearDown(() => root.deleteSync(recursive: true));

    /// A driver whose site answers every request with [status] and
    /// [body], or no body past the call's limit, as the real call does.
    /// [whileAnswering] runs after the request is sent, before its answer.
    CarriesOutWebRequests answering(
      int status,
      String body, {
      void Function()? whileAnswering,
    }) => senderFor(
      {},
      files: files,
      sentBytes: sent.add,
      http: (method, url, headers, _, maxBytes) async {
        calls.add((method: method, url: url, headers: headers));
        whileAnswering?.call();
        final bytes = utf8.encode(body);
        return (
          status: status,
          body: bytes.length > maxBytes ? null : bytes,
          location: null,
          contentType: ContentType.parse('application/pdf'),
        );
      },
    );

    GrantedRequest toFile({int mostBytes = 1024}) =>
        GrantedRequest.savingToFile(
          ProposedRequest.fetchingToFile(api),
          const FollowsNoRedirect(),
          saves: SavesBodyToFile.upTo(mostBytes)!,
          suit: suit,
        )!;

    GrantedRequest sendingFile(ObjectId id, {int mostBytes = 1024}) =>
        GrantedRequest.sendingBuiltFile(
          ProposedRequest.change(
            api,
            method: ChangingMethod.put,
            body: BuiltFile(id, docx),
          ),
          const FollowsNoRedirect(),
          sends: SendsBuiltFile.upTo(mostBytes)!,
          keeps: const KeepsWholeBody(),
          suit: suit,
        )!;

    List<String> fetchedNames() => [
      for (final e in files.fetchedFolder(suit).listSync())
        e.uri.pathSegments.last,
    ];

    test('saves a fetched body under its sha256, and answers only its name, '
        'size and type', () async {
      final out = await answering(
        200,
        'a document',
      ).carryOutWebRequest(toFile());
      final id = ObjectId.of(utf8.encode('a document'));
      final saved = successful(out).savedFile!;
      expect(saved.sha256, id);
      expect(saved.sizeInBytes, 10);
      expect(saved.contentType, ContentType.parse('application/pdf'));
      expect(successful(out).body, const NoBody());
      expect(fetchedNames(), [id.hex]);
    });

    test('stops a body over the grant\'s cap, saving nothing', () async {
      final out = await answering(
        200,
        'more than four',
      ).carryOutWebRequest(toFile(mostBytes: 4));
      expect(out, isA<StoppedPartway<WebResponse>>());
      expect(fetchedNames(), isEmpty);
    });

    test('saves nothing from a refusal, and answers it as one', () async {
      final out = await answering(
        404,
        'not found',
      ).carryOutWebRequest(toFile());
      expect(out, isA<Ran<WebResponse>>());
      expect((out as Ran<WebResponse>).output, isA<UnsuccessfulResponse>());
      expect(fetchedNames(), isEmpty);
    });

    test('sends nothing when the suit\'s folder is not there', () async {
      files.fetchedFolder(suit).deleteSync();
      final out = await answering(200, 'x').carryOutWebRequest(toFile());
      expect(out, isA<NothingRan>());
      expect(calls, isEmpty);
      expect(files.fetchedFolder(suit).existsSync(), isFalse);
    });

    test('stops, the fetch done, saving nothing into a folder made again for '
        'the suit\'s next trajectory while the fetch ran', () async {
      final fetched = files.fetchedFolder(suit);
      final out = await answering(
        200,
        'x',
        whileAnswering: () => fetched
          ..deleteSync(recursive: true)
          ..createSync(),
      ).carryOutWebRequest(toFile());
      expect(out, isA<StoppedPartway<WebResponse>>());
      expect(calls, hasLength(1));
      expect(fetchedNames(), isEmpty);
    });

    test('sends a built file\'s checked bytes', () async {
      final bytes = utf8.encode('built bytes');
      final id = ObjectId.of(bytes);
      File('${files.builtFolder(suit).path}/${id.hex}').writeAsBytesSync(bytes);
      final out = await answering(
        201,
        '{}',
      ).carryOutWebRequest(sendingFile(id));
      expect(successful(out).status.code, 201);
      expect(sent.single, bytes);
      expect(calls.single.headers['content-type'], docx.value);
    });

    test('refuses a built file that does not hash to its name, before '
        'anything is sent', () async {
      final id = ObjectId.of(utf8.encode('what was built'));
      File('${files.builtFolder(suit).path}/${id.hex}')
          .writeAsStringSync('swapped in');
      final out = await answering(
        201,
        '{}',
      ).carryOutWebRequest(sendingFile(id));
      expect(out, isA<NothingRan>());
      expect(calls, isEmpty);
    });

    test('refuses a built file over the grant\'s cap, or not there, before '
        'anything is sent', () async {
      final bytes = utf8.encode('twelve bytes');
      final id = ObjectId.of(bytes);
      File('${files.builtFolder(suit).path}/${id.hex}').writeAsBytesSync(bytes);
      final d = answering(201, '{}');
      expect(
        await d.carryOutWebRequest(sendingFile(id, mostBytes: 11)),
        isA<NothingRan>(),
      );
      expect(
        await d.carryOutWebRequest(
          sendingFile(ObjectId.of(utf8.encode('absent'))),
        ),
        isA<NothingRan>(),
      );
      expect(calls, isEmpty);
    });
  });

  test('an error it did not foresee may have reached the site, says only its '
      'type, and the next request is sent', () async {
    final log = <String>[];
    var sends = 0;
    final d = senderFor(
      {bot: app},
      now: () => clock,
      log: log.add,
      http: (_, url, headers, _, _) async {
        if (url.host == 'auth.example') {
          return answer(200, '{"access_token":"t0ken","expires_in":3600}');
        }
        if (sends++ == 0) throw StateError('saw ${headers['authorization']}');
        return answer(201, '{"id":"1"}');
      },
    );
    final failed = await d.carryOutWebRequest(post(account: bot));
    expect((failed as StoppedPartway<WebResponse>).done, isNull);
    expect(failed.why, isNot(contains('t0ken')));
    expect(log.join('\n'), contains('StateError'));
    expect(log.join('\n'), isNot(contains('t0ken')));
    expect(
      successful(await d.carryOutWebRequest(post(account: bot))),
      isNotNull,
    );
  });

  test('a log that throws changes no answer', () async {
    for (final status in [201, 400]) {
      final d = senderFor(
        const {},
        log: (_) => throw StateError('log closed'),
        http: (_, _, _, _, _) async => answer(status, '{}'),
      );
      expect(await d.carryOutWebRequest(post()), isA<Ran<WebResponse>>());
    }
  });

  test('refuses an account it does not hold', () async {
    expect(
      await driver().carryOutWebRequest(
        post(account: Account.parse('nobody')!),
      ),
      isA<NothingRan>(),
    );
    expect(calls, isEmpty);
  });

  test('sends under no account without a credential', () async {
    final out = await driver().carryOutWebRequest(post());
    expect(successful(out).created, isNull);
    expect(calls.single.headers, isNot(contains('authorization')));
  });

  test('a refusal from the destination still ran, and made nothing', () async {
    final d = senderFor(
      {bot: app},
      now: () => clock,
      http: (_, url, _, _, _) async => url.host == 'auth.example'
          ? answer(200, '{"access_token":"t","expires_in":3600}')
          : answer(403, '{"id":"x"}'),
    );
    final sent = unsuccessful(await d.carryOutWebRequest(post(account: bot)));
    expect(sent.status.code, 403);
  });

  test(
    'says why the destination refused, in the outcome and the log',
    () async {
      final log = <String>[];
      final d = senderFor(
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
      final sent = unsuccessful(await d.carryOutWebRequest(post(account: bot)));
      // The word the account names, and never the rest, which can repeat
      // what was sent.
      expect(sent.refusedBecause?.text, 'ConversationNotFound');
      expect(log.single, isNot(contains('19:abc@thread')));
      expect(log.single, contains('404'));
      expect(log.single, contains('ConversationNotFound'));
      expect(log.single, isNot(contains('t0ken')));
    },
  );

  test('logs why a token was refused, never the secret', () async {
    final log = <String>[];
    final d = senderFor(
      {bot: app},
      log: log.add,
      http: (_, _, _, _, _) async =>
          answer(401, '{"error":"invalid_client","error_codes":[7000215]}'),
    );
    final out = await d.carryOutWebRequest(post(account: bot));
    // OAuth's own error code for the logbook; Microsoft's number only logged.
    expect((out as NothingRan).why, contains('invalid_client'));
    expect(out.why, isNot(contains('7000215')));
    expect(out.why, isNot(contains('s3cret')));
    expect(log.single, contains('7000215'));
    expect(log.single, isNot(contains('s3cret')));
  });

  group('a token service\'s answer refusing a token', () {
    Future<({String logged, String why})> refused(
      int status,
      String Function(String sent) body,
    ) async {
      final log = <String>[];
      final d = senderFor(
        {bot: app},
        log: log.add,
        http: (_, _, _, sent, _) async => answer(status, body(sent)),
      );
      final out = await d.carryOutWebRequest(post(account: bot));
      return (logged: log.single, why: (out as NothingRan).why);
    }

    for (final (where, body) in <(String, String Function(String))>[
      ('a page', (sent) => '<p>$sent</p>'),
      ('its error', (sent) => jsonEncode({'error': sent})),
      ('its error, alone', (_) => jsonEncode({'error': 's3cret'})),
      (
        'its explanation',
        (sent) =>
            jsonEncode({'error': 'invalid_client', 'error_description': sent}),
      ),
      (
        'its codes',
        (sent) => jsonEncode({
          'error': 'invalid_client',
          'error_codes': [sent, 's3cret'],
        }),
      ),
      ('a list', (sent) => jsonEncode([sent])),
    ]) {
      test('puts the secret in neither the log nor the outcome when it '
          'repeats it in $where', () async {
        final ran = await refused(400, (sent) {
          expect(sent, contains('s3cret'), reason: 'it was sent');
          return body(sent);
        });
        expect(ran.logged, startsWith('token from auth.example 400: '));
        expect(ran.logged, isNot(contains('s3cret')));
        expect(ran.why, isNot(contains('s3cret')));
      });
    }

    for (final (body, logged, why) in [
      (
        '{"error":"invalid_client","error_codes":[7000222],'
            '"error_description":"expired","trace_id":"t"}',
        'invalid_client, codes 7000222',
        'token: 401 invalid_client',
      ),
      (
        '{"error":"interaction_required"}',
        'an error not on the list',
        'token: 401 an error not on the list',
      ),
      (
        '{"error":7}',
        'an error not on the list',
        'token: 401 an error not on the list',
      ),
      ('{}', 'no error given', 'token: 401'),
      ('', 'no error given', 'token: 401'),
      (
        '{"error":"invalid_scope","error_codes":'
            '[1.5,-1,0,99999999,100000000,70011]}',
        'invalid_scope, codes 99999999',
        'token: 401 invalid_scope',
      ),
    ]) {
      test('is logged as "$logged" for $body', () async {
        final ran = await refused(401, (_) => body);
        expect(ran.logged, 'token from auth.example 401: $logged');
        expect(ran.why, endsWith(why));
      });
    }
  });

  test(
    'logs one line for a send that succeeds, never its path or body',
    () async {
      final log = <String>[];
      final d = senderFor(
        {bot: app},
        now: () => clock,
        log: log.add,
        http: (_, url, _, _, _) async => url.host == 'auth.example'
            ? answer(200, '{"access_token":"t0ken","expires_in":3600}')
            : answer(201, '{"id":"1","name":"private"}'),
      );
      await d.carryOutWebRequest(
        post(account: bot, path: '/v3/conversations/19:abc/activities'),
      );
      expect(log.single, 'POST https://api.example as some-bot 201 created 1');
      expect(log.single, isNot(contains('19:abc')));
      expect(log.single, isNot(contains('private')));
      expect(log.single, isNot(contains('t0ken')));
    },
  );

  test('logs a 2xx whose body is not kept, after its created id', () async {
    final log = <String>[];
    final d = senderFor(
      {bot: app},
      now: () => clock,
      log: log.add,
      http: (_, url, _, _, _) async => url.host == 'auth.example'
          ? answer(200, '{"access_token":"t0ken","expires_in":3600}')
          : (
              status: 201,
              body: Uint8List.fromList([
                ...utf8.encode('{"id":"1","x":"'),
                0xff,
                ...utf8.encode('"}'),
              ]),
              location: null,
              contentType: null,
            ),
    );
    final out = await d.carryOutWebRequest(
      post(account: bot, keep: BodyToKeep.text),
    );
    expect(out, isA<StoppedPartway<WebResponse>>());
    expect(log, [
      'POST https://api.example as some-bot 201 created 1',
      'POST https://api.example as some-bot 201: body not kept: body is not '
          'UTF-8',
    ]);
  });

  test('keeps a token whose lifetime is past any date for a day', () async {
    final d = senderFor(
      {bot: app},
      now: () => clock,
      http: (_, url, _, _, _) async {
        calls.add((method: Method.post, url: url, headers: const {}));
        return url.host == 'auth.example'
            // Fits a Duration, but is past the last date a DateTime holds.
            ? answer(200, '{"access_token":"t","expires_in":9000000000000}')
            : answer(201, siteBody);
      },
    );
    expect(
      await d.carryOutWebRequest(post(account: bot)),
      isA<Ran<WebResponse>>(),
    );
    clock = clock.add(const Duration(hours: 23));
    await d.carryOutWebRequest(post(account: bot));
    expect(tokenCalls(), hasLength(1));
    clock = clock.add(const Duration(hours: 1));
    expect(
      await d.carryOutWebRequest(post(account: bot)),
      isA<Ran<WebResponse>>(),
    );
    expect(tokenCalls(), hasLength(2));
  });

  test('refuses an issued token that could not go in a header', () async {
    final d = senderFor(
      {bot: app},
      http: (_, _, _, _, _) async => answer(
        200,
        jsonEncode({
          'access_token': 'tok\r\nx-injected: 1',
          'expires_in': 3600,
        }),
      ),
    );
    final out = await d.carryOutWebRequest(post(account: bot));
    expect((out as NothingRan).why, 'some-bot: token: unreadable response');
  });

  test(
    'refuses a token lifetime that is not ahead, then fetches again',
    () async {
      var tokenAnswers = [
        '{"access_token":"t","expires_in":-9000000000000}',
        '{"access_token":"t","expires_in":3600}',
      ];
      final d = senderFor(
        {bot: app},
        now: () => clock,
        http: (_, url, _, _, _) async {
          if (url.host != 'auth.example') return answer(201, siteBody);
          final next = tokenAnswers.first;
          tokenAnswers = tokenAnswers.skip(1).toList();
          return answer(200, next);
        },
      );
      final first = await d.carryOutWebRequest(post(account: bot));
      expect((first as NothingRan).why, 'some-bot: token: unreadable response');
      expect(
        await d.carryOutWebRequest(post(account: bot)),
        isA<Ran<WebResponse>>(),
      );
    },
  );

  // A request has no headers of its own, so nothing a caller writes can
  // name another backend behind a shared front end.
  test('sends only the body, its content type and the account', () async {
    final out = await driver().carryOutWebRequest(post(account: bot));
    expect(out, isA<Ran<WebResponse>>());
    expect(calls.last.headers, {
      'authorization': 'Bearer tok1',
      'content-type': 'application/json',
    });
  });

  // A failure must not stay where a later request finds it: once it did,
  // the account failed every request until the driver restarted.
  test('a token fetch that fails unforeseen is not kept', () async {
    var fetches = 0;
    final d = senderFor(
      {bot: app},
      now: () => clock,
      log: (_) {},
      http: (method, url, headers, _, _) async {
        if (url.host != 'auth.example') {
          calls.add((method: method, url: url, headers: headers));
          return answer(201, siteBody);
        }
        if (fetches++ == 0) throw StateError('unforeseen');
        return answer(200, '{"access_token":"t","expires_in":3600}');
      },
    );
    // The request itself was never sent, so nothing ran.
    final failed = await d.carryOutWebRequest(post(account: bot));
    expect((failed as NothingRan).why, 'some-bot: token: failed (StateError)');
    expect(calls, isEmpty);
    expect(
      await d.carryOutWebRequest(post(account: bot)),
      isA<Ran<WebResponse>>(),
    );
  });

  test('a token the account service refuses is a refusal', () async {
    final d = senderFor({
      bot: app,
    }, http: (_, _, _, _, _) async => answer(401, '{}'));
    final out = await d.carryOutWebRequest(post(account: bot));
    expect((out as NothingRan).why, isNot(contains('s3cret')));
  });

  test('a token request that drops never names its address', () async {
    final d = senderFor(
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
    final out = await d.carryOutWebRequest(post(account: bot));
    // No token, so the request itself was never sent.
    final why = (out as NothingRan).why;
    expect(why, contains('Connection reset'));
    expect(why, isNot(contains('SECRET')));
  });

  test('a request that drops may have reached the site', () async {
    final d = senderFor(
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
    final d = senderFor(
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
    late List<Uri> refused;

    CarriesOutWebRequests reading({
      int maxBodyBytes = 1 << 20,
      Set<String> notPublicHosts = const {},
      Set<String> unreachableHosts = const {},
    }) => senderFor(
      {bot: reader},
      notPublicHosts: notPublicHosts,
      unreachableHosts: unreachableHosts,
      refused: refused.add,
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
            ? (
                status: r.status,
                body: null,
                location: r.location,
                contentType: null,
              )
            : r;
      },
    );

    /// Follows hops anywhere on api.example, with the account.
    final staysOnApi = RedirectsStayUnder(AddressPrefix.of(api, wholeSite));

    GrantedRequest get(
      String path, {
      BodyToKeep keep = BodyToKeep.text,
      RedirectRule? redirects,
      Account? account,
      ResponseBodyRule keeps = const KeepsWholeBody(),
    }) => granted(
      ProposedRequest.get(
        api,
        path: WebPath.parse(path)!,
        account: account ?? bot,
        keep: keep,
      ),
      redirects ?? staysOnApi,
      keeps: keeps,
    );

    HttpResult redirect(String to) => answer(302, '', Uri.parse(to));

    Future<SuccessfulResponse> ran(Future<Outcome<WebResponse>> out) async =>
        successful(await out);

    StoppedPartway<WebResponse> partway(Outcome<WebResponse> out) =>
        out as StoppedPartway<WebResponse>;

    /// Why [out]'s redirect was not followed.
    Enum whyNot(Outcome<WebResponse> out) => whyNotFollowed(out);

    setUp(() {
      site = {};
      drops = {};
      log = [];
      refused = [];
    });

    test('keeps a 2xx body as text when asked', () async {
      site['GET https://api.example/a'] = answer(200, 'héllo');
      final r = await ran(reading().carryOutWebRequest(get('/a')));
      expect((r.body as TextBody).text, 'héllo');
      expect(r.redirects, isEmpty);
    });

    // A path or a query can carry a token, however it is encoded.
    test('a request that drops logs its site alone', () async {
      drops.add('GET https://api.example/a%3Ftoken=SECRET?q=SECRET');
      final out = await reading().carryOutWebRequest(
        get('/a%3Ftoken=SECRET?q=SECRET'),
      );
      expect(out, isA<StoppedPartway<WebResponse>>());
      expect(log.single, startsWith('GET https://api.example: '));
      expect(log.single, isNot(contains('SECRET')));
    });

    test('a non-2xx answer logs its site alone', () async {
      site['GET https://api.example/a%3Ftoken=SECRET?q=SECRET'] = answer(
        500,
        'oops',
      );
      await reading().carryOutWebRequest(get('/a%3Ftoken=SECRET?q=SECRET'));
      expect(log.single, startsWith('GET https://api.example as some-bot 500'));
      expect(log.single, isNot(contains('SECRET')));
    });

    test('keeps a body as its exact bytes', () async {
      final zip = Uint8List.fromList([0x50, 0x4b, 0x03, 0x04, 0xff, 0x00]);
      site['GET https://api.example/a'] = (
        status: 200,
        body: zip,
        location: null,
        contentType: null,
      );
      final r = await ran(
        reading().carryOutWebRequest(get('/a', keep: BodyToKeep.bytes)),
      );
      expect((r.body as BytesBody).bytes, zip);
    });

    test('keeps nothing unless asked, and nothing of a non-2xx', () async {
      site['GET https://api.example/a'] = answer(200, 'kept?');
      site['GET https://api.example/b'] = answer(500, 'error page');
      final d = reading();
      final none = await ran(
        d.carryOutWebRequest(get('/a', keep: BodyToKeep.none)),
      );
      final failed = unsuccessful(await d.carryOutWebRequest(get('/b')));
      expect(none.body, isA<NoBody>());
      expect(failed.status.code, 500);
    });

    test('keeps a leading byte order mark in a text body', () async {
      site['GET https://api.example/a'] = (
        status: 200,
        body: Uint8List.fromList([0xef, 0xbb, 0xbf, ...utf8.encode('hi')]),
        location: null,
        contentType: null,
      );
      final r = await ran(reading().carryOutWebRequest(get('/a')));
      expect((r.body as TextBody).text, '\u{feff}hi');
    });

    test('refuses text that is not UTF-8', () async {
      site['GET https://api.example/a'] = (
        status: 200,
        body: Uint8List.fromList([0xff, 0xfe]),
        location: null,
        contentType: null,
      );
      final out = await reading().carryOutWebRequest(get('/a'));
      // The site answered, so what it answered is what was done.
      final stopped = partway(out);
      expect(stopped.why, contains('not UTF-8'));
      final done = stopped.done as SuccessfulResponse;
      expect(done.status.code, 200);
      expect(done.body, isA<NoBody>());
    });

    test('refuses to keep a body over the limit', () async {
      site['GET https://api.example/a'] = answer(200, 'x' * 11);
      final out = await reading(maxBodyBytes: 10)
          .carryOutWebRequest(get('/a', keep: BodyToKeep.bytes));
      final stopped = partway(out);
      expect(stopped.why, contains('over 10 bytes'));
      final done = stopped.done as SuccessfulResponse;
      expect(done.status.code, 200);
      expect(done.body, isA<NoBody>());
    });

    test('a large body it was not asked to keep still ran', () async {
      site['POST https://api.example/a'] = answer(201, 'x' * 11);
      final r = await ran(
        reading(maxBodyBytes: 10).carryOutWebRequest(
          grantedWholeSite(
            ProposedRequest.changeWithNoBody(
              api,
              method: ChangingMethod.post,
              path: WebPath.parse('/a')!,
              account: bot,
            ),
          ),
        ),
      );
      expect(r.status.code, 201);
      expect(r.body, isA<NoBody>());
    });

    group('a grant that keeps only named JSON fields', () {
      JsonFieldName name(String raw) => JsonFieldName.parse(raw)!;

      /// Each listed item's id and name, as a drive listing grant names them.
      final idAndName = KeepsJsonFields(
        JsonFieldsToKeep.of({
          name('value'): JsonFieldsToKeep.of({
            name('id'): const KeptScalar(),
            name('name'): const KeptScalar(),
          })!,
        })!,
      );

      // Shaped as a Microsoft Graph drive listing: the annotations carry
      // pre-signed links that work without an account.
      final listing = jsonEncode({
        '@odata.context': 'https://api.example/\$metadata#items',
        'value': [
          {
            'id': '01',
            'name': 'a.txt',
            '@microsoft.graph.downloadUrl': 'https://dl.example/a?SECRET',
            '@microsoft.graph.downloadUrlNoAuth': 'https://dl.example/a?SECRET',
            'name@odata.type': 'SECRET',
            'size': 3,
          },
        ],
      });

      test('keeps only the named fields of a 2xx body', () async {
        site['GET https://api.example/a'] = answer(200, listing);
        final r = await ran(
          reading().carryOutWebRequest(get('/a', keeps: idAndName)),
        );
        final text = (r.body as TextBody).text;
        expect(jsonDecode(text), {
          'value': [
            {'id': '01', 'name': 'a.txt'},
          ],
        });
        expect(text, isNot(contains('SECRET')));
        expect(text, isNot(contains('@')));
      });

      test('reads the created id only from a field the grant keeps', () async {
        final describing = Credential.parse(
          jsonEncode({
            'kind': 'bearer-token',
            'token': 't0ken',
            'origins': ['$api'],
            'created': 'id',
          }),
        );
        final web = senderFor(
          {bot: describing},
          log: log.add,
          http: (method, url, headers, body, maxBytes) async =>
              answer(200, '{"id":"/made/1","value":[{"id":"01"}]}'),
        );
        final withoutId = await ran(
          web.carryOutWebRequest(get('/a', keeps: idAndName)),
        );
        expect(withoutId.created, isNull);
        expect(log.join('\n'), isNot(contains('/made/1')));
        final naming = KeepsJsonFields(
          JsonFieldsToKeep.of({name('id'): const KeptScalar()})!,
        );
        final withId = await ran(
          web.carryOutWebRequest(get('/a', keeps: naming)),
        );
        expect(withId.created, CreatedId.parse('/made/1'));
      });

      test('keeps only the named fields after following a redirect', () async {
        site['GET https://api.example/a'] = redirect('https://api.example/b');
        site['GET https://api.example/b'] = answer(200, listing);
        final r = await ran(
          reading().carryOutWebRequest(get('/a', keeps: idAndName)),
        );
        expect(r.redirects, [api]);
        expect((r.body as TextBody).text, isNot(contains('SECRET')));
      });

      test('withholds a body that is not JSON, keeping the status', () async {
        site['GET https://api.example/a'] = answer(200, 'SECRET, not JSON');
        final r = await ran(
          reading().carryOutWebRequest(get('/a', keeps: idAndName)),
        );
        expect(r.status.code, 200);
        expect(r.body, isA<BodyNotJson>());
      });

      test('withholds JSON behind a byte order mark', () async {
        site['GET https://api.example/a'] = (
          status: 200,
          body: Uint8List.fromList([0xef, 0xbb, 0xbf, ...utf8.encode(listing)]),
          location: null,
          contentType: null,
        );
        final r = await ran(
          reading().carryOutWebRequest(get('/a', keeps: idAndName)),
        );
        expect(r.body, isA<BodyNotJson>());
      });

      test('withholds a named number too large to write back', () async {
        site['GET https://api.example/a'] = answer(
          200,
          '{"value":[{"id":1e400,"name":"SECRET"}]}',
        );
        final r = await ran(
          reading().carryOutWebRequest(get('/a', keeps: idAndName)),
        );
        expect(r.body, isA<BodyDoesNotFitFields>());
      });

      test('withholds a named field holding an object', () async {
        site['GET https://api.example/a'] = answer(
          200,
          '{"value":[{"id":{"token":"SECRET"}}]}',
        );
        final r = await ran(
          reading().carryOutWebRequest(get('/a', keeps: idAndName)),
        );
        expect(r.body, isA<BodyDoesNotFitFields>());
      });

      test('reads a non-2xx answer as before', () async {
        site['GET https://api.example/a'] = answer(500, 'error page');
        final out = await reading().carryOutWebRequest(
          get('/a', keeps: idAndName),
        );
        expect(unsuccessful(out).status.code, 500);
      });
    });

    group('a redirect to one named download site', () {
      final download = Origin.parse('https://download.example')!;
      final toDownload = redirectsToOrigins([download])!;

      test('follows one hop there, query and all, without the secret, '
          'recording the site', () async {
        site['GET https://api.example/a'] = redirect(
          'https://download.example/f.docx?tempauth=SECRET',
        );
        site['GET https://download.example/f.docx?tempauth=SECRET'] = answer(
          200,
          'the file',
        );
        final r = await ran(
          reading().carryOutWebRequest(get('/a', redirects: toDownload)),
        );
        expect((r.body as TextBody).text, 'the file');
        expect(r.redirects, [download]);
        final hop = calls.last;
        expect(hop.url.host, 'download.example');
        expect(hop.headers, isEmpty);
      });

      // The site gets no secret, so the account need not list it: reader's
      // origins don't include download.example.
      test('needs no account listing the site', () async {
        site['GET https://api.example/a'] = redirect(
          'https://download.example/f',
        );
        site['GET https://download.example/f'] = answer(200, 'f');
        expect(
          await reading().carryOutWebRequest(get('/a', redirects: toDownload)),
          isA<Ran<WebResponse>>(),
        );
      });

      test('follows no hop to any other site', () async {
        site['GET https://api.example/a'] = redirect('https://files.example/f');
        final out = await reading().carryOutWebRequest(
          get('/a', redirects: toDownload),
        );
        expect(whyNot(out), WhyHopRefused.otherOrigin);
        expect(hopRefusedTo(out), files);
        expect(calls.where((c) => c.url.host == 'files.example'), isEmpty);
      });

      test('follows one hop to any of several named sites', () async {
        site['GET https://api.example/a'] = redirect('https://files.example/f');
        site['GET https://files.example/f'] = answer(200, 'f');
        final r = await ran(
          reading().carryOutWebRequest(
            get('/a', redirects: redirectsToOrigins([download, files])!),
          ),
        );
        expect((r.body as TextBody).text, 'f');
        expect(r.redirects, [files]);
      });

      // The account names fields of its own API's responses, not the download
      // host's, and that host's error can repeat the signed address.
      group('reads nothing of the download host\'s body', () {
        final describing = Credential.parse(
          jsonEncode({
            'kind': 'client-credentials',
            'tokenUrl': 'https://auth.example/token',
            'clientId': 'app',
            'secret': 's3cret',
            'origins': ['$api'],
            'created': 'id',
            'refusedBecause': 'error.code',
          }),
        );

        Future<Outcome<WebResponse>> fetchFromDownload(HttpResult there) async {
          final d = senderFor(
            {bot: describing},
            now: () => clock,
            log: log.add,
            http: (_, url, _, _, _) async => switch (url.host) {
              'auth.example' => answer(
                200,
                '{"access_token":"t0ken","expires_in":3600}',
              ),
              'api.example' => redirect(
                'https://download.example/f?tempauth=SECRET',
              ),
              _ => there,
            },
          );
          return d.carryOutWebRequest(get('/a', redirects: toDownload));
        }

        test('no refusal word, and no body in the log', () async {
          final out = await fetchFromDownload(
            answer(403, '{"error":{"code":"tempauth=SECRET expired"}}'),
          );
          expect(unsuccessful(out).refusedBecause, isNull);
          expect(log.single, contains('403'));
          expect(log.single, isNot(contains('SECRET')));
        });

        test('no created id', () async {
          final out = await fetchFromDownload(answer(200, '{"id":"SECRET"}'));
          expect(successful(out).created, isNull);
          expect(log.join('\n'), isNot(contains('SECRET')));
        });
      });

      test('follows no second hop', () async {
        site['GET https://api.example/a'] = redirect(
          'https://download.example/f',
        );
        site['GET https://download.example/f'] = redirect(
          'https://download.example/g',
        );
        final out = await reading().carryOutWebRequest(
          get('/a', redirects: toDownload),
        );
        expect(whyNot(out), WhyHopRefused.tooManyRedirects);
        expect(notFollowed(out).redirects, [download]);
      });
    });

    test('keeps the account on a redirect within its own site', () async {
      site['GET https://api.example/a'] = redirect('/b');
      site['GET https://api.example/b'] = answer(200, 'moved');
      final r = await ran(reading().carryOutWebRequest(get('/a')));
      expect(r.redirects, [api]);
      expect(calls.last.headers['authorization'], 'Bearer t0ken');
    });

    test('answers a redirect it does not follow, naming its site', () async {
      site['GET https://api.example/a'] = redirect('https://evil.example/x');
      final out = await reading().carryOutWebRequest(get('/a'));
      // The redirect itself is the answer.
      final r = notFollowed(out);
      expect(r.status.code, 302);
      expect(
        r.notFollowed,
        HopRefused(
          WhyHopRefused.otherOrigin,
          to: Origin.parse('https://evil.example')!,
        ),
      );
      expect(r.redirects, isEmpty);
      expect(calls.where((c) => c.url.host == 'evil.example'), isEmpty);
    });

    test('answers a redirect that names no address', () async {
      site['GET https://api.example/a'] = answer(302, '');
      final out = await reading().carryOutWebRequest(get('/a'));
      expect(whyNot(out), WhyNoHop.noLocation);
    });

    test('follows no redirect a grant does not name', () async {
      site['GET https://api.example/a'] = redirect('/b');
      final out = await reading().carryOutWebRequest(
        get('/a', redirects: const FollowsNoRedirect()),
      );
      expect(whyNot(out), WhyHopRefused.noRedirectGranted);
      expect(calls.where((c) => c.url.path == '/b'), isEmpty);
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
      final out = await reading().carryOutWebRequest(get('/a'));
      // Three hops were followed before the fourth answer arrived.
      expect(whyNot(out), WhyHopRefused.tooManyRedirects);
      expect(notFollowed(out).redirects, hasLength(3));
    });

    // A hop that carries the account stays where the account reaches, as
    // well as where the grant allows.
    test('holds a signed hop to the account\'s pins', () async {
      final pinned = Credential.parse(
        jsonEncode({
          'kind': 'client-credentials',
          'tokenUrl': 'https://auth.example/token',
          'clientId': 'app',
          'secret': 's3cret',
          'origins': ['$api'],
          'pathPrefixes': {
            '$api': ['/in/'],
          },
        }),
      );
      final d = senderFor(
        {bot: pinned},
        now: () => clock,
        http: (method, url, headers, _, _) async {
          calls.add((method: method, url: url, headers: headers));
          return url.host == 'auth.example'
              ? answer(200, '{"access_token":"t0ken","expires_in":3600}')
              : redirect('/out/x');
        },
      );
      final out = await d.carryOutWebRequest(get('/in/a'));
      expect(whyNot(out), WhyHopRefused.outsideAccountPins);
      expect(calls.where((c) => c.url.path == '/out/x'), isEmpty);
    });

    group('a redirect to any public site', () {
      const anyPublic = RedirectsToAnyPublicSite();
      final router = Origin.parse('http://router.example')!;
      final cdn = Origin.parse('https://cdn.example')!;

      // The rule refuses a request with an account, so none here has one.
      GrantedRequest unsigned(String path) => granted(
        ProposedRequest.get(
          api,
          path: WebPath.parse(path)!,
          keep: BodyToKeep.text,
        ),
        anyPublic,
      );

      test('follows a hop to a public site', () async {
        site['GET https://api.example/a'] = redirect('https://cdn.example/f');
        site['GET https://cdn.example/f'] = answer(200, 'f');
        final r = await ran(reading().carryOutWebRequest(unsigned('/a')));
        expect((r.body as TextBody).text, 'f');
        expect(r.redirects, [cdn]);
      });

      test('answers notPublicAddress for a hop whose name resolves to no '
          'public address, reaching nothing there', () async {
        site['GET https://api.example/a'] = redirect(
          'http://router.example/admin',
        );
        final out = await reading(notPublicHosts: {'router.example'})
            .carryOutWebRequest(unsigned('/a'));
        expect(whyNot(out), WhyHopRefused.notPublicAddress);
        expect(hopRefusedTo(out), router);
        expect(notFollowed(out).status.code, 302);
        expect(notFollowed(out).redirects, isEmpty);
        expect(refused, [Uri.parse('http://router.example/admin')]);
        expect(log.last, contains("no public address"));
      });

      // The request itself never left, so it is safe to retry: not a stop
      // partway.
      test('answers NothingRan for a request whose own name resolves to no '
          'public address', () async {
        final out = await reading(notPublicHosts: {'api.example'})
            .carryOutWebRequest(unsigned('/a'));
        expect(
          (out as NothingRan).why,
          'api.example resolves to no public address',
        );
        expect(refused, [Uri.parse('https://api.example/a')]);
        expect(calls, isEmpty);
      });

      test('answers NothingRan for a request that could not connect', () async {
        final out = await reading(unreachableHosts: {'api.example'})
            .carryOutWebRequest(unsigned('/a'));
        expect(
          (out as NothingRan).why,
          'api.example: not connected: no address answered',
        );
      });

      // The request before the hop was sent and answered, so this one is
      // partway.
      test('stops partway when a hop could not connect', () async {
        site['GET https://api.example/a'] = redirect('https://cdn.example/f');
        final out = await reading(unreachableHosts: {'cdn.example'})
            .carryOutWebRequest(unsigned('/a'));
        expect(
          (out as StoppedPartway).why,
          'cdn.example: not connected: no address answered',
        );
      });

      test('answers NothingRan, with no request sent, when the account\'s '
          'token service resolves to no public address', () async {
        final out = await reading(notPublicHosts: {'auth.example'})
            .carryOutWebRequest(get('/a'));
        expect(
          (out as NothingRan).why,
          'some-bot: token: auth.example resolves to no public address',
        );
        expect(refused, [Uri.parse('https://auth.example/token')]);
        expect(calls, isEmpty);
      });

      test('keeps the hops before a refused one', () async {
        site['GET https://api.example/a'] = redirect('https://cdn.example/f');
        site['GET https://cdn.example/f'] = redirect('http://router.example/');
        final out = await reading(notPublicHosts: {'router.example'})
            .carryOutWebRequest(unsigned('/a'));
        expect(whyNot(out), WhyHopRefused.notPublicAddress);
        expect(notFollowed(out).redirects, [cdn]);
      });

      // A grant naming the site approves the name, not where it resolves.
      test('checks a hop under a rule naming its site too', () async {
        site['GET https://api.example/a'] = redirect(
          'https://download.example/f',
        );
        site['GET https://download.example/f'] = answer(200, 'f');
        final out = await reading(notPublicHosts: {'download.example'})
            .carryOutWebRequest(
              get(
                '/a',
                redirects: redirectsToOrigins([
                  Origin.parse('https://download.example')!,
                ])!,
              ),
            );
        expect(whyNot(out), WhyHopRefused.notPublicAddress);
        expect(refused, [Uri.parse('https://download.example/f')]);
      });

      // The grant judges a hop by its site, so the driver must dial that
      // site and not the spelling the redirect used.
      test('dials the granted site for a hop spelled another way', () async {
        site['GET https://api.example/a'] = redirect('https://2130706433/f');
        site['GET https://127.0.0.1/f'] = answer(200, 'f');
        final r = await ran(
          reading().carryOutWebRequest(
            get(
              '/a',
              redirects: redirectsToOrigins([
                Origin.parse('https://127.0.0.1')!,
              ])!,
            ),
          ),
        );
        expect((r.body as TextBody).text, 'f');
        expect(calls.last.url.host, '127.0.0.1');
      });
    });

    group('a redirect on the request\'s own site stays under its grant', () {
      final drive = PathPrefix.parse('/v1.0/drives/d/')!;
      const content = '/v1.0/drives/d/items/i/content';

      Future<Outcome<WebResponse>> underDrive() async =>
          await reading().carryOutWebRequest(
            get(
              content,
              redirects: RedirectsStayUnder(AddressPrefix.of(api, drive)),
            ),
          );

      void expectNeverCalled(String path) => expect(
        calls.where((c) => c.url.host == 'api.example' && c.url.path == path),
        isEmpty,
      );

      test('follows a hop within the grant', () async {
        site['GET https://api.example$content'] = redirect(
          '/v1.0/drives/d/items/i/raw',
        );
        site['GET https://api.example/v1.0/drives/d/items/i/raw'] = answer(
          200,
          'the file',
        );
        final r = await ran(underDrive());
        expect((r.body as TextBody).text, 'the file');
      });

      // The hop carries the account and is recorded, so a token in its query
      // would be both shown to a site and written down.
      test('follows no hop with a query', () async {
        site['GET https://api.example$content'] = redirect(
          '/v1.0/drives/d/items/i/raw?sig=SECRET',
        );
        final out = await underDrive();
        expect(whyNot(out), WhyHopRefused.carriesQueryFragmentOrCredentials);
        expect(log.join('\n'), isNot(contains('SECRET')));
        expectNeverCalled('/v1.0/drives/d/items/i/raw');
      });

      test('answers a hop out of the grant, naming only its site', () async {
        site['GET https://api.example$content'] = redirect(
          '/v1.0/drives/other/x',
        );
        final out = await underDrive();
        expect(whyNot(out), WhyHopRefused.outsidePrefix);
        expect(hopRefusedTo(out), api);
        expectNeverCalled('/v1.0/drives/other/x');
      });

      test('refuses escaped dot segments that resolve out of it', () async {
        site['GET https://api.example$content'] = redirect(
          '/v1.0/drives/d/%2e%2e/%2E%2E/other/x',
        );
        expect(await underDrive(), isA<Ran<WebResponse>>());
        expectNeverCalled('/v1.0/other/x');
        expect(calls.where((c) => c.url.host == 'api.example'), hasLength(1));
      });

      test('refuses a path a server could decode twice', () async {
        site['GET https://api.example$content'] = redirect(
          '/v1.0/drives/d/%252e%252e/x',
        );
        expect(whyNot(await underDrive()), WhyHopRefused.pathNotCheckable);
        expectNeverCalled('/v1.0/drives/d/%252e%252e/x');
      });

      test('follows no hop to another site', () async {
        site['GET https://api.example$content'] = redirect(
          'https://files.example/f',
        );
        expect(whyNot(await underDrive()), WhyHopRefused.otherOrigin);
        expect(calls.where((c) => c.url.host == 'files.example'), isEmpty);
      });

      test('a grant of the whole site follows a hop anywhere on it', () async {
        site['GET https://api.example$content'] = redirect('/elsewhere/x/y');
        site['GET https://api.example/elsewhere/x/y'] = answer(200, 'there');
        final r = await ran(reading().carryOutWebRequest(get(content)));
        expect((r.body as TextBody).text, 'there');
        expect(r.redirects, [api]);
      });

      test('reads a hop to the bare site as its root', () async {
        site['GET https://api.example/a'] = redirect('https://api.example');
        site['GET https://api.example'] = answer(200, 'home');
        final whole = await ran(reading().carryOutWebRequest(get('/a')));
        expect((whole.body as TextBody).text, 'home');
        site['GET https://api.example$content'] = redirect(
          'https://api.example',
        );
        expect(whyNot(await underDrive()), WhyHopRefused.outsidePrefix);
      });
    });

    test('answers a redirect to anything but a GET', () async {
      site['POST https://api.example/a'] = answer(
        303,
        '',
        Uri.parse('https://files.example/f'),
      );
      final out = await reading().carryOutWebRequest(
        grantedWholeSite(
          ProposedRequest.changeWithNoBody(
            api,
            method: ChangingMethod.post,
            path: WebPath.parse('/a')!,
            account: bot,
          ),
        ),
      );
      final r = notFollowed(out);
      expect(r.status.code, 303);
      expect(whyNot(out), WhyHopRefused.notAGet);
      expect(r.redirects, isEmpty);
      expect(calls.where((c) => c.url.host == 'files.example'), isEmpty);
    });

    test('logs where a redirect led by its site alone', () async {
      site['GET https://api.example/a'] = redirect(
        'https://download.example/f?tempauth=SECRET',
      );
      site['GET https://download.example/f?tempauth=SECRET'] = answer(
        403,
        'no',
      );
      await reading().carryOutWebRequest(
        get(
          '/a',
          redirects: redirectsToOrigins([
            Origin.parse('https://download.example')!,
          ])!,
        ),
      );
      expect(log.single, contains('https://download.example'));
      expect(log.single, isNot(contains('/f')));
      expect(log.single, isNot(contains('SECRET')));
    });

    test('logs where a redirect led on a 2xx too, and on its body not kept '
        'line', () async {
      site['GET https://api.example/a'] = redirect(
        'https://download.example/f?tempauth=SECRET',
      );
      site['GET https://download.example/f?tempauth=SECRET'] = (
        status: 200,
        body: Uint8List.fromList([0xff]),
        location: null,
        contentType: null,
      );
      await reading().carryOutWebRequest(
        get(
          '/a',
          redirects: redirectsToOrigins([
            Origin.parse('https://download.example')!,
          ])!,
        ),
      );
      expect(log, [
        'GET https://api.example as some-bot via https://download.example 200',
        'GET https://api.example as some-bot via https://download.example '
            '200: body not kept: body is not UTF-8',
      ]);
    });

    test('a connection dropped after a redirect names only its site', () async {
      site['GET https://api.example/a'] = redirect(
        'https://download.example/f?tempauth=SECRET',
      );
      drops.add('GET https://download.example/f?tempauth=SECRET');
      final out = await reading().carryOutWebRequest(
        get(
          '/a',
          redirects: redirectsToOrigins([
            Origin.parse('https://download.example')!,
          ])!,
        ),
      );
      // A followed hop changed nothing, so nothing is known to be done.
      final stopped = partway(out);
      expect(stopped.done, isNull);
      final why = stopped.why;
      expect(why, contains('https://download.example'));
      expect(why, contains('Connection closed'));
      expect(why, isNot(contains('SECRET')));
      expect(log.single, contains('https://download.example'));
      expect(log.single, isNot(contains('/f')));
      expect(log.single, isNot(contains('SECRET')));
    });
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

    test('loads one file per account', () async {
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

  group('ResponseField', () {
    String? read(String path, String body) =>
        ResponseField.parse(path)!.read(body);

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
    final claude = Account.parse('claude-whatsapp')!;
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

    CarriesOutWebRequests sending() => senderFor(
      {claude: token},
      now: () => clock,
      log: (_) {},
      http: (method, url, headers, body, _) async {
        calls.add((method: method, url: url, headers: headers));
        return site['${method.name.toUpperCase()} $url'] ??
            answer(404, 'no such page');
      },
    );

    GrantedRequest to(String path) => grantedWholeSite(
      ProposedRequest.change(
        graph,
        method: ChangingMethod.post,
        path: WebPath.parse(path)!,
        account: claude,
        body: TextRequestBody.of('{}', ContentType.json)!,
      ),
    );

    setUp(() => site = {});

    test('sends the token as it is, fetching nothing', () async {
      site['POST https://graph.facebook.com/v27.0/123/messages'] = answer(
        200,
        '{"messages":[{"id":"wamid.X"}]}',
      );
      final out = await sending().carryOutWebRequest(to('/v27.0/123/messages'));
      expect(successful(out).created, CreatedId.parse('wamid.X'));
      expect(calls.single.headers['authorization'], 'Bearer t0p-secret');
    });

    test("names Meta's numeric error code as the refusal's word", () async {
      site['POST https://graph.facebook.com/v27.0/123/messages'] = answer(
        401,
        '{"error":{"message":"expired","type":"OAuthException","code":190}}',
      );
      final out = await sending().carryOutWebRequest(to('/v27.0/123/messages'));
      expect(unsuccessful(out).refusedBecause?.text, '190');
    });

    for (final path in ['/v27.0/999/messages', '/v27.0/123']) {
      test('refuses $path outside its pin, unsent', () async {
        final out = await sending().carryOutWebRequest(to(path));
        final why = (out as NothingRan).why;
        expect(why, contains('/v27.0/123/'));
        expect(why, isNot(contains('t0p-secret')));
        expect(calls, isEmpty);
      });
    }

    GrantedRequest read(String path, RedirectRule redirects) => granted(
      ProposedRequest.get(graph, path: WebPath.parse(path)!, account: claude),
      redirects,
    );

    test('holds the pin on a redirect within its site', () async {
      site['GET https://graph.facebook.com/v27.0/123/media'] = answer(
        302,
        '',
        Uri.parse('/v27.0/999/x'),
      );
      final out = await sending().carryOutWebRequest(
        read(
          '/v27.0/123/media',
          RedirectsStayUnder(AddressPrefix.of(graph, wholeSite)),
        ),
      );
      expect(whyNotFollowed(out), WhyHopRefused.outsideAccountPins);
      expect(calls.where((c) => c.url.path == '/v27.0/999/x'), isEmpty);
    });

    test('a download site the grant names never sees the token', () async {
      final cdn = Origin.parse('https://cdn.example')!;
      site['GET https://graph.facebook.com/v27.0/123/media'] = answer(
        302,
        '',
        Uri.parse('https://cdn.example/any/where?sig=1'),
      );
      site['GET https://cdn.example/any/where?sig=1'] = answer(200, 'image');
      final out = await sending().carryOutWebRequest(
        read('/v27.0/123/media', redirectsToOrigins([cdn])!),
      );
      expect(successful(out).redirects, [cdn]);
      expect(calls.last.headers, isNot(contains('authorization')));
    });
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show UserId;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show Kernel, SocketUserReader;
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:test/test.dart';

import 'start_driver.dart';

final api = Origin.parse('https://api.example')!;
final bot = Account.parse('some-bot')!;
final token = Credential.parse(
  jsonEncode({
    'kind': 'bearer-token',
    'token': 't0ken',
    'origins': ['$api'],
    'created': 'id',
    'refusedBecause': 'error.code',
  }),
);

/// How a refusal before anything was sent starts on the wire.
const nothingRan = '{"kind":"nothingRan"';

typedef Sent = ({
  Method method,
  Uri url,
  String? authorization,
  ({String text, ContentType contentType})? body,
});

void main() {
  late File socket;
  late List<Sent> sent;

  setUp(() async {
    socket = await freshSocket();
    sent = [];
  });

  /// Answers every send with 201 and the request's path as what it made,
  /// or `/refuse` with 400 and why.
  Future<HttpResult> echo(OutgoingRequest request, int _) async {
    final url = request.url;
    sent.add(switch (request) {
      OutgoingGet() => (
        method: Method.get,
        url: url,
        authorization: request.authorization,
        body: null,
      ),
      OutgoingChange(:final method, :final body) => (
        method: method.method,
        url: url,
        authorization: request.authorization,
        body: body == null
            ? null
            : (text: utf8.decode(body.bytes), contentType: body.contentType),
      ),
    });
    final (status, answerJson) = url.path == '/refuse'
        ? (
            400,
            {
              'error': {'code': 'BadArgument'},
            },
          )
        : (201, {'id': url.path});
    return (
      status: status,
      body: utf8.encode(jsonEncode(answerJson)),
      location: null,
      contentType: null,
    );
  }

  Future<void> start({
    UserId? caller,
    void Function(String line)? log,
    SocketUserReader? socketUserReader,
  }) async {
    final driver = await WebRequestDriver.start(
      {bot: token},
      caller: caller ?? me,
      socket: socket,
      http: echo,
      log: log,
      socketUserReader: socketUserReader,
    );
    addTearDown(driver.close);
  }

  Future<String> rawBytes(List<int> request) async {
    final s = await Socket.connect(
      InternetAddress(socket.path, type: InternetAddressType.unix),
      0,
    );
    s.add(request);
    await s.close();
    return (await utf8.decoder.bind(s).join()).trim();
  }

  Future<String> raw(String request) => rawBytes(utf8.encode(request));

  test('carries out a request from its caller, and answers it', () async {
    await start();
    final out = await CallerOverSocket(socket).carryOutWebRequest(
      grantedWholeSite(
        ProposedRequest.change(
          api,
          method: ChangingMethod.post,
          path: WebPath.parse('/v3/things')!,
          account: bot,
          body: TextRequestBody.of('{"a":1}', ContentType.json)!,
        ),
      ),
    );
    final answer = (out as Ran<WebResponse>).output as SuccessfulResponse;
    expect(answer.status.code, 201);
    expect(answer.created, CreatedId.parse('/v3/things'));
    final r = sent.single;
    expect(r.method, Method.post);
    expect(r.url, Uri.parse('https://api.example/v3/things'));
    expect(r.authorization, 'Bearer t0ken');
    expect(r.body?.text, '{"a":1}');
    expect(r.body?.contentType, ContentType.json);
  });

  test('carries why a destination refused back across the socket', () async {
    await start();
    final out = await CallerOverSocket(socket).carryOutWebRequest(
      grantedWholeSite(
        ProposedRequest.get(api, path: WebPath.parse('/refuse')!, account: bot),
      ),
    );
    final answer = (out as Ran<WebResponse>).output as UnsuccessfulResponse;
    expect(answer.status.code, 400);
    expect(answer.refusedBecause?.text, 'BadArgument');
  });

  test('answers no one but its caller, and carries out nothing', () async {
    final lines = <String>[];
    await start(caller: UserId.parse(myUid + 1), log: lines.add);
    // Closed unanswered, so the caller hears no outcome; that nothing was
    // sent is what shows nothing ran.
    await expectLater(
      CallerOverSocket(socket)
          .carryOutWebRequest(grantedWholeSite(ProposedRequest.get(api))),
      throwsA(isA<NoAnswer>()),
    );
    expect(sent, isEmpty);
    expect(lines, [
      'refused a caller: not allowed: user $myUid is not one of {${myUid + 1}}',
    ]);
  });

  test('refuses a caller whose user it cannot read, and says why', () async {
    final lines = <String>[];
    await start(
      log: lines.add,
      socketUserReader: SocketUserReader(kernel: Kernel.other),
    );
    await expectLater(
      CallerOverSocket(socket)
          .carryOutWebRequest(grantedWholeSite(ProposedRequest.get(api))),
      throwsA(isA<NoAnswer>()),
    );
    expect(sent, isEmpty);
    expect(lines, [
      'refused a caller: unread: '
          'peer credentials are only read on Linux and macOS',
    ]);
  });

  /// A granted GET of the whole of api.example, as the wire carries one.
  Map<String, Object?> wire([Map<String, Object?> change = const {}]) => {
    'origin': 'https://api.example',
    'method': 'get',
    'path': '',
    'redirects': {'rule': 'none'},
    'keeps': {'rule': 'wholeBody'},
    ...change,
  };

  // A request has no headers to carry: one that names any, a credential
  // among them, is not a request.
  test('refuses a request carrying headers, never repeating them', () async {
    await start();
    final answer = await raw(
      jsonEncode(
        wire({
          'headers': {'Authorization': 'Bearer stolen'},
        }),
      ),
    );
    expect(answer, startsWith(nothingRan));
    expect(answer, isNot(contains('stolen')));
    expect(sent, isEmpty);
  });

  // The answer's reason is kept for good, and a sender could paste a token
  // where an account's name goes.
  test('refuses an account that does not parse, never repeating it', () async {
    await start();
    final answer = await raw(jsonEncode(wire({'account': 'Bearer stolen'})));
    expect(answer, startsWith(nothingRan));
    expect(answer, contains('not an account'));
    expect(answer, isNot(contains('stolen')));
    expect(sent, isEmpty);
  });

  // A request with no grant is refused rather than read as following none.
  test('refuses a request carrying no grant', () async {
    await start();
    final answer = await raw(jsonEncode(wire()..remove('redirects')));
    expect(answer, startsWith(nothingRan));
    expect(answer, contains('`redirects` is not present'));
    expect(sent, isEmpty);
  });

  // A grant with no body rule is refused rather than read as keeping all.
  test('refuses a request carrying no body rule', () async {
    await start();
    final answer = await raw(jsonEncode(wire()..remove('keeps')));
    expect(answer, startsWith(nothingRan));
    expect(answer, contains('`keeps` is not present'));
    expect(sent, isEmpty);
  });

  // The answer names what it made (`id`); a grant keeping only another
  // field must withhold it, as the logbook path does.
  test('applies a grant that keeps only named JSON fields', () async {
    await start();
    final out = await CallerOverSocket(socket).carryOutWebRequest(
      granted(
        ProposedRequest.get(
          api,
          path: WebPath.parse('/v3/things')!,
          account: bot,
          keep: BodyToKeep.text,
        ),
        RedirectsStayUnder(AddressPrefix.of(api, wholeSite)),
        keeps: KeepsJsonFields(
          JsonFieldsToKeep.of({
            JsonFieldName.parse('name')!: const KeptScalar(),
          })!,
        ),
      ),
    );
    final answer = (out as Ran<WebResponse>).output as SuccessfulResponse;
    expect(answer.created, isNull);
    expect(
      answer.body,
      isNot(
        isA<TextBody>().having((b) => b.text, 'text', contains('/v3/things')),
      ),
    );
  });

  test('refuses a request whose path its grant does not cover', () async {
    await start();
    final answer = await raw(
      jsonEncode(
        wire({
          'path': '/b/x',
          'redirects': {
            'rule': 'stayUnder',
            'under': {'origin': 'https://api.example', 'pathPrefix': '/a/'},
          },
        }),
      ),
    );
    expect(answer, startsWith(nothingRan));
    expect(
      answer,
      contains('`redirects` is not a rule this request can be granted under'),
    );
    expect(sent, isEmpty);
  });

  test('refuses what is not a request', () async {
    await start();
    for (final bad in ['nope', '{}', '{"origin":"ftp://x","method":"get"}']) {
      expect(await raw(bad), startsWith(nothingRan));
    }
    expect(sent, isEmpty);
  });

  // A path cannot be built that names another site, but the socket carries
  // text, which never went through WebPath.
  test('refuses a path that would name another site', () async {
    await start();
    for (final path in ['@evil.example/x', '//evil.example/x', '/a/../b']) {
      final answer = await raw(
        jsonEncode(wire({'path': path, 'account': 'some-bot'})),
      );
      expect(answer, startsWith(nothingRan));
    }
    expect(sent, isEmpty);
  });

  // dart:io throws on these as it sets the header, after the connection
  // is open; uncaught, that ended the driver.
  test('refuses a content type HTTP cannot carry, sending nothing', () async {
    await start();
    for (final type in ['café', 'one\r\nx-b: two', ' text/plain']) {
      final answer = await raw(
        jsonEncode(
          wire({
            'method': 'post',
            'account': 'some-bot',
            'body': {'text': '{}', 'contentType': type},
          }),
        ),
      );
      expect(answer, startsWith(nothingRan));
      expect(answer, contains('not a media type'));
      expect(answer, isNot(contains('x-b')));
    }
    expect(sent, isEmpty);
  });

  test('refuses a request that is not UTF-8', () async {
    await start();
    final answer = await rawBytes([
      ...utf8.encode(
        '{"origin":"https://api.example","method":"post","path":"",'
        '"redirects":{"rule":"none"},"keeps":{"rule":"wholeBody"},'
        '"body":{"contentType":"text/plain","text":"',
      ),
      0xff,
      ...utf8.encode('"}}'),
    ]);
    // Refused as unreadable, not as the body a lenient decode would have
    // made of the byte.
    expect(answer, startsWith(nothingRan));
    expect(answer, contains('not a request'));
    expect(sent, isEmpty);
  });

  test('answers an error it did not foresee, and keeps serving', () async {
    final lines = <String>[];
    var calls = 0;
    final driver = await WebRequestDriver.start(
      {bot: token},
      caller: me,
      socket: socket,
      log: lines.add,
      http: (request, maxBytes) async {
        if (calls++ == 0) throw StateError('saw ${request.authorization}');
        return echo(request, maxBytes);
      },
    );
    addTearDown(driver.close);
    final caller = CallerOverSocket(socket);
    final request = grantedWholeSite(
      ProposedRequest.get(api, path: WebPath.parse('/x')!, account: bot),
    );
    final failed = await caller.carryOutWebRequest(request);
    // It may have gone out before the error, so what it did is not known.
    expect((failed as StoppedPartway<WebResponse>).done, isNull);
    expect(failed.why, isNot(contains('t0ken')));
    expect(lines.join('\n'), contains('StateError'));
    expect(lines.join('\n'), isNot(contains('t0ken')));
    expect(await caller.carryOutWebRequest(request), isA<Ran<WebResponse>>());
  });

  test('a log that throws changes no answer', () async {
    await start(log: (_) => throw StateError('log closed'));
    final caller = CallerOverSocket(socket);
    // A 2xx writes a log line; so does a refusal from the site.
    for (final path in ['/x', '/refuse']) {
      final out = await caller.carryOutWebRequest(
        grantedWholeSite(
          ProposedRequest.get(api, path: WebPath.parse(path)!, account: bot),
        ),
      );
      expect(out, isA<Ran<WebResponse>>());
    }
  });

  test('refuses a request too large to be one', () async {
    await start();
    final answer = await raw('x' * (WebRequestDriver.maxRequest + 1));
    expect(answer, startsWith(nothingRan));
    expect(answer, contains('request too large'));
    expect(sent, isEmpty);
  });

  test('replaces a socket file nothing listens on', () async {
    socket.writeAsStringSync('');
    await start();
    expect(
      await CallerOverSocket(socket)
          .carryOutWebRequest(grantedWholeSite(ProposedRequest.get(api))),
      isA<Ran<WebResponse>>(),
    );
  });

  test('will not start where a driver already listens', () async {
    await start();
    await expectLater(start(), throwsStateError);
  });
}

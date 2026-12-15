import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonValue;
import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show PostedMessage, PostedUnderWebAddress, ReplyContent, ReplyText;
import 'package:is_driver_version_check/is_driver_version_check.dart'
    show DriverVersion;
import 'package:is_logbook/is_logbook.dart';
import 'package:is_logbook/service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_shapes/is_shapes.dart' show EntryId;
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'decisions_for_tests.dart';
import 'start_driver.dart';

/// The driver against a real logbook service: the loop's trajectory and
/// proposal, the airlock's allow, then the driver's serving entry, take and
/// outcome, each written and read over the sockets, the request sent to a
/// fake site under a real sign-in.
void main() {
  final user = Process.runSync('id', ['-un']).stdout.toString().trim();
  final run = UnitRun.parse('0123456789abcdef0123456789abcdef')!;
  final api = Origin.parse('https://api.example')!;
  final cam = SignIn.parse('cam-graph')!;
  final chat = SignIn.parse('chat-for-tests')!;
  final signIns = {
    cam: Credential.parse(
      jsonEncode({
        'kind': 'bearer-token',
        'token': 'the-secret',
        'origins': ['$api'],
      }),
    ),
    // As the Bot Connector answers a posted activity: {"id": ...}.
    chat: Credential.parse(
      jsonEncode({
        'kind': 'bearer-token',
        'token': 'the-chat-secret',
        'origins': ['https://chat.example'],
        'created': 'id',
      }),
    ),
  };

  late Directory dir;
  late LogbookService service;
  late LogbookWriter writer;
  late LogbookReader reader;
  final asked = <({Method method, Uri url, Map<String, String> headers})>[];

  // The version every connection's process reads as running, which the
  // logbook is told to expect before any take.
  final sha = 'a' * 40, digest = 'c' * 12;
  final unit = 'intersyntactic-web-driver.service';
  final running = DriverVersion.parse(
    '0::/system.slice/system-version_${sha}_$digest.slice/$unit',
  )!;

  setUp(() async {
    asked.clear();
    // Unix socket paths are short (about 104 bytes on macOS).
    dir = Directory('/tmp').createTempSync('wdl');
    service = await LogbookService.start(
      Logbook.open(Directory('${dir.path}/j')..createSync())!,
      SenderTable.parse(
        utf8.encode(
          '$user users-assigned-to-trajectory '
          'action-proposed-by-agent-loop airlock-decision-on-action take '
          'outcome-of-proposed-action driver-process-serving '
          'driver-version-expected\n'
          'reads: $user *\n'
          'driver: ${WebDriver.web.name} $user=$unit\n',
        ),
      ),
      File('${dir.path}/w.sock'),
      readSocket: File('${dir.path}/r.sock'),
      // This test's own process stands in for the driver's, in its unit.
      readDriverProcess: (_) =>
          DriverProcessRead.of(const _ThisProcess(), running)!,
    );
    writer = LogbookWriter('${dir.path}/w.sock');
    reader = LogbookReader('${dir.path}/r.sock');
    final expected = await writer.write(
      Kind.parse('driver-version-expected')!,
      utf8.encode('driver ${WebDriver.web.name}\nversion $sha-$digest\n'),
    );
    expect(expected, isA<Written>());
  });

  tearDown(() async {
    await service.close();
    dir.deleteSync(recursive: true);
  });

  Future<ObjectId> write(String kind, List<int> body, {ObjectId? after}) async {
    final result = await writer.write(Kind.parse(kind)!, body, previous: after);
    return switch (result) {
      Written(:final entry) => entry,
      final other => throw StateError('$kind: $other'),
    };
  }

  /// The first entry of [kind] in the logbook, waiting for one if need be.
  Future<Entry> firstOf(Kind kind) async {
    await for (final item in reader.subscribe(kinds: {kind})) {
      if (item case final Entry entry) return entry;
    }
    throw StateError('the subscription to $kind ended');
  }

  /// The trajectory, the loop's proposal of [program] on [input], and the
  /// airlock's allow of it, in order on one chain. Returns the proposal.
  Future<ObjectId> allowed<I, O extends Object>(
    Program<I, O> program,
    I input, {
    ResponseBodyRule keeps = const KeepsWholeBody(),
  }) async {
    final trajectory = await write(
      'users-assigned-to-trajectory',
      utf8.encode(
        '{"trajectory":"${trajectoryForTests.hex}","mission":"${'b1' * 32}",'
        '"loopUser":"$myUid","suit":"5004"}',
      ),
    );
    final proposal = await write(
      ActionProposedByAgentLoop.kind,
      utf8.encode(program.proposal(input, at: ProposedForTheModelCall.at(0))),
      after: trajectory,
    );
    final allow = decided(program, input, keeps: keeps, previous: trajectory);
    expect(allow.proposed, EntryId.parse(proposal.hex));
    await write(AirlockDecisionOnAction.kind, allow.body);
    return proposal;
  }

  /// Runs the take loop until the first outcome lands, and returns it read
  /// back with what the driver logged.
  Future<({EntryId proposed, JsonValue result, Entry outcome})> takeOne(
    FakeSite site,
  ) async {
    final logged = <String>[];
    final takeLoop = takeLoopOfAllowedWebActions(
      entries: WebRequestTakeEntries(run, me, logged.add, replyingAs: {chat}),
      subscribe: reader.subscribe,
      write: writer.write,
      web: WebRequestSender(signIns, http: callingFake(site)),
      onProblem: (p) => fail('$p'),
    );
    final running = takeLoop.run();
    final outcome = await firstOf(Kind.outcomeOfProposedAction)
        .timeout(const Duration(seconds: 10));
    await takeLoop.close();
    await running;
    expect(logged, isEmpty);
    final read = readOutcomeOfProposedAction(utf8.decode(outcome.body))!;
    return (proposed: read.proposed, result: read.result, outcome: outcome);
  }

  Future<HttpResult> answering(
    int status,
    String body,
    Method method,
    Uri url,
    Map<String, String> headers,
  ) async {
    asked.add((method: method, url: url, headers: headers));
    return (
      status: status,
      body: Uint8List.fromList(utf8.encode(body)),
      location: null,
    );
  }

  test('takes an allowed fetch, sends it signed, and records the response '
      'after its take', () async {
    final proposal = await allowed(
      Program.fetch,
      WebFetch(
        api,
        path: WebPath.parse('/me/drive')!,
        signIn: cam,
        keep: BodyToKeep.text,
      ),
    );
    final taken = await takeOne(
      (method, url, headers, body, maxBytes) =>
          answering(200, '{"id":"drive-1"}', method, url, headers),
    );

    expect(taken.proposed, EntryId.parse(proposal.hex));
    final out = Program.fetch.outcomeFromJson(taken.result);
    final response = (out as Ran<WebResponse>).output as SuccessfulResponse;
    expect((response.body as TextBody).text, '{"id":"drive-1"}');
    expect(asked.single.method, Method.get);
    expect('${asked.single.url}', 'https://api.example/me/drive');
    expect(asked.single.headers['authorization'], 'Bearer the-secret');
    // The secret is in no entry the logbook holds.
    final secret = utf8.encode('the-secret');
    for (final file in Directory('${dir.path}/j').listSync(recursive: true)) {
      if (file is File) {
        expect(
          _contains(file.readAsBytesSync(), secret),
          isFalse,
          reason: file.path,
        );
      }
    }

    // Its previous is this driver's take, which extends the decision.
    final take = (await reader.get(taken.outcome.previous!)) as GotEntry;
    expect(take.entry.kind, Kind.take);
    expect(
      WebRequestTakeEntries(
        run,
        me,
        (_) {},
        replyingAs: {},
      ).readTake(take.entry)!.byThisUnit,
      isTrue,
    );

    // The driver's serving entry came first, naming this run.
    final serving = await firstOf(Kind.driverProcessServing)
        .timeout(const Duration(seconds: 5));
    expect(DriverProcessServing.fromEntryBody(serving.body).run, run);
  });

  test('records only the fields a fetch\'s grant keeps', () async {
    await allowed(
      Program.fetch,
      WebFetch(
        api,
        path: WebPath.parse('/me/drive')!,
        signIn: cam,
        keep: BodyToKeep.text,
      ),
      keeps: KeepsJsonFields(
        JsonFieldsToKeep.of({JsonFieldName.parse('id')!: const KeptScalar()})!,
      ),
    );
    final taken = await takeOne(
      (method, url, headers, body, maxBytes) => answering(
        200,
        '{"id":"drive-1","@microsoft.graph.downloadUrl":"https://dl.example/x"}',
        method,
        url,
        headers,
      ),
    );

    final out = Program.fetch.outcomeFromJson(taken.result);
    final response = (out as Ran<WebResponse>).output as SuccessfulResponse;
    expect(jsonDecode((response.body as TextBody).text), {'id': 'drive-1'});
    expect(utf8.decode(taken.outcome.body), isNot(contains('dl.example')));
  });

  test('takes allowed web requests and sends them in order, stopping at '
      'a refusal', () async {
    ProposedRequest post(String path) => ProposedRequest.change(
      api,
      method: ChangingMethod.post,
      path: WebPath.parse(path)!,
      signIn: cam,
      body: RequestBody('{}', ContentType.json),
    );
    await allowed(
      Program.makeWebRequests,
      ChangingRequests.of([post('/one'), post('/two'), post('/three')])!,
    );
    final taken = await takeOne(
      // wire-ok: the fake answers by the path it was asked for.
      (method, url, headers, body, maxBytes) => url.path == '/two'
          ? answering(403, '', method, url, headers)
          : answering(201, '', method, url, headers),
    );

    expect([for (final a in asked) a.url.path], ['/one', '/two']);
    final out = Program.makeWebRequests.outcomeFromJson(taken.result);
    final stopped = out as StoppedPartway<List<WebResponse>>;
    expect(stopped.why, startsWith('request 2 of 3: 403'));
    expect(
      [for (final r in stopped.done!) r.runtimeType],
      [SuccessfulResponse, UnsuccessfulResponse],
    );
  });

  test('takes an allowed reply, posts each message as its sign-in, and '
      'records what each posted', () async {
    final proposal = await allowed(
      Program.replyToOwnConversation,
      ReplyContent(text: ReplyText.parse('first\nsecond')!),
    );
    var n = 0;
    final taken = await takeOne(
      (method, url, headers, body, maxBytes) =>
          answering(201, '{"id":"msg-${++n}"}', method, url, headers),
    );

    expect(taken.proposed, EntryId.parse(proposal.hex));
    expect({for (final a in asked) a.method}, {Method.post});
    expect(
      [for (final a in asked) '${a.url}'],
      [
        'https://chat.example/chats/1/messages',
        'https://chat.example/chats/1/messages',
      ],
    );
    expect(
      {for (final a in asked) a.headers['authorization']},
      {'Bearer the-chat-secret'},
    );
    final out = Program.replyToOwnConversation.outcomeFromJson(taken.result);
    expect(
      [
        for (final m in (out as Ran<List<PostedMessage>>).output)
          '${(m as PostedUnderWebAddress).id}',
      ],
      ['msg-1', 'msg-2'],
    );
  });

  test(
    'a reply answered 2xx with a body that is not JSON may have posted',
    () async {
      await allowed(
        Program.replyToOwnConversation,
        ReplyContent(text: ReplyText.parse('only')!),
      );
      final taken = await takeOne(
        (method, url, headers, body, maxBytes) =>
            answering(200, 'ok', method, url, headers),
      );
      final out = Program.replyToOwnConversation.outcomeFromJson(taken.result);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(stopped.why, contains('no message id; it may have posted'));
      expect(stopped.done, isNull);
    },
  );
}

/// Whether [needle] appears anywhere in [haystack].
bool _contains(List<int> haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var j = 0;
    while (j < needle.length && haystack[i + j] == needle[j]) {
      j++;
    }
    if (j == needle.length) return true;
  }
  return false;
}

/// This test's own process, always running.
final class _ThisProcess implements DriverProcess {
  const _ThisProcess();

  @override
  ProcessLife life() => Alive(pid);

  @override
  void close() {}
}

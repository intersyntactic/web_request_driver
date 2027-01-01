import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonValue;
import 'package:is_action_vocabulary/is_action_vocabulary.dart'
    show Action, FetchAction;
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show
        ActionProposedByAgentLoop,
        ProposalOfAction,
        ProposedForTheModelCall,
        RefusalNoticeAsked;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show PostSentAsWebRequests, PostedMessage;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show
        DriverProcessServing,
        PreparingDriverUnitTakeLoop,
        UnitRun,
        WritesEntry;
import 'package:is_driver_vocabulary/is_driver_vocabulary.dart' show WebDriver;
import 'package:is_driver_version_check/is_driver_version_check.dart'
    show DriverVersion, DriverVersionExpectedBody;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_service/is_logbook_service.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show Kind, SenderWritableKind;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show EntryId;
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Agency, NumberedSuit;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'decisions_for_tests.dart';
import 'sender_for_tests.dart';
import 'test_certificates.dart';

/// A driver process as the logbook sees it: this test's own, until [ended].
final class _DriverProcess implements DriverProcess {
  bool ended = false;

  @override
  ProcessLife life() => ended ? const Ended() : Alive(pid);

  @override
  void close() {}
}

/// The driver against a real logbook service: the loop's trajectory and
/// proposal, the flight director's allow, then the driver's serving entry, take and
/// outcome, each written and read over the sockets, the request sent to a
/// fake site under a real account.
void main() {
  final user = Process.runSync('id', ['-un']).stdout.toString().trim();
  final run = UnitRun.parse('0123456789abcdef0123456789abcdef')!;
  // Where systemd runs the driver, which neither CI nor a Mac does.
  final version = DriverVersion.parse(
    '0::/system.slice/system-version_${'a' * 40}_${'b' * 12}.slice/'
    'intersyntactic-web-driver.service',
  )!;
  final api = Origin.parse('https://api.example')!;
  final cam = Account.parse('cam-graph')!;
  final chat = Account.parse('chat-for-tests')!;
  final accounts = {
    cam: Credential.parse(
      jsonEncode({
        'kind': 'bearer-token',
        'token': 'the-secret',
        'origins': ['$api'],
      }),
    ),
    chat: Credential.parse(
      jsonEncode({
        'kind': 'bearer-token',
        'token': 'the-chat-secret',
        'origins': ['https://chat.example'],
      }),
    ),
  };

  late Directory dir;
  late LogbookService service;
  late LogbookWriter writer;
  late LogbookReader reader;
  late _DriverProcess driverProcess;
  final requested = <({Method method, Uri url, Map<String, String> headers})>[];

  setUp(() async {
    requested.clear();
    driverProcess = _DriverProcess();
    // Unix socket paths are short (about 104 bytes on macOS).
    dir = Directory('/tmp').createTempSync('wdl');
    service = await LogbookService.start(
      Directory('${dir.path}/j')..createSync(),
      SenderTable.parse(
        utf8.encode(
          '$user users-assigned-to-trajectory '
          'action-proposed-by-agent-loop refusal-notice-asked '
          'flight-director-decision-on-action take '
          'outcome-of-proposed-action driver-process-serving '
          'driver-version-expected\n'
          'reads: $user *\n'
          'driver: web-driver $user=intersyntactic-web-driver.service\n',
        ),
      ),
      File('${dir.path}/w.sock'),
      readSocket: File('${dir.path}/r.sock'),
      readDriverProcess: (_) => DriverProcessRead.of(driverProcess, version)!,
    );
    writer = LogbookWriter('${dir.path}/w.sock');
    reader = LogbookReader('${dir.path}/r.sock');
    // As a deploy writes it: a take from any other version is refused.
    final expected = await writer.write(
      Kind.driverVersionExpected,
      DriverVersionExpectedBody(WebDriver.web.name, version).encode(),
      previous: null,
    );
    expect(expected, isA<Written>());
  });

  tearDown(() async {
    await service.close();
    dir.deleteSync(recursive: true);
  });

  Future<ObjectId> write(
    SenderWritableKind kind,
    List<int> body, {
    ObjectId? after,
  }) async {
    final result = await writer.write(kind, body, previous: after);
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

  /// The trajectory these tests' actions are on, its users assigned.
  Future<ObjectId> writeTrajectory() => write(
    Kind.usersAssignedToTrajectory,
    utf8.encode(
      '{"trajectory":"${trajectoryForTests.hex}","mission":"${'b1' * 32}",'
      '"loopUser":"$myUid","suit":"5004"}',
    ),
  );

  /// The trajectory, the loop's proposal of [action], and the flight
  /// director's allow of it, in order on one chain. Returns the proposal.
  Future<ObjectId> allowed(
    Action<Object> action, {
    CardChangeForTests changeAs = CardChangeForTests.putToTheMessage,
    ResponseBodyRule keeps = const KeepsWholeBody(),
    ({SavesBodyToFile consent, NumberedSuit suit})? saves,
    ({SendsBuiltFile consent, NumberedSuit suit})? sends,
  }) async {
    final trajectory = await writeTrajectory();
    final proposal = await write(
      ActionProposedByAgentLoop.kind,
      utf8.encode(action.proposal(at: ProposedForTheModelCall.at(0))),
      after: trajectory,
    );
    final allow = decided(
      action,
      changeAs: changeAs,
      keeps: keeps,
      previous: trajectory,
      saves: saves,
      sends: sends,
    );
    expect(allow.proposed, EntryId.parse(proposal.hex));
    await write(Kind.flightDirectorDecisionOnAction, allow.body);
    return proposal;
  }

  /// Runs the take loop until the first outcome lands, and returns it read
  /// back with what the driver logged.
  ///
  /// [whenTaking] runs as the take is written, before it lands.
  Future<({EntryId proposed, JsonValue result, Entry outcome})> takeOne(
    FakeSite site, {
    SuitFiles? files,
    void Function()? whenTaking,
    void Function(Uint8List bytes)? sentBytes,
  }) async {
    final logged = <String>[];
    final takeLoop = takeLoopOfAllowedWebActions(
      entries: WebRequestTakeEntries(run, me, logged.add),
      subscribe: reader.subscribe,
      write: (kind, body, {previous}) {
        if (kind == Kind.take) whenTaking?.call();
        return writer.write(kind, body, previous: previous);
      },
      web: WebRequestSender(
        accounts,
        http: callingFake(site, sentBytes: sentBytes),
        files: files,
      ),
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
    requested.add((method: method, url: url, headers: headers));
    return (
      status: status,
      body: Uint8List.fromList(utf8.encode(body)),
      location: null,
      contentType: null,
    );
  }

  test('takes an allowed fetch, sends it signed, and records the response '
      'after its take', () async {
    final proposal = await allowed(
      fetchOf(api, path: WebPath.parse('/me/drive')!, account: cam),
    );
    final taken = await takeOne(
      (method, url, headers, body, maxBytes) =>
          answering(200, '{"id":"drive-1"}', method, url, headers),
    );

    expect(taken.proposed, EntryId.parse(proposal.hex));
    final out = fetchOf(api).outcomeFromJson(taken.result);
    final response = (out as Ran<WebResponse>).output as SuccessfulResponse;
    expect((response.body as TextBody).text, '{"id":"drive-1"}');
    expect(requested.single.method, Method.get);
    expect('${requested.single.url}', 'https://api.example/me/drive');
    expect(requested.single.headers['authorization'], 'Bearer the-secret');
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
      WebRequestTakeEntries(run, me, (_) {}).readTake(take.entry)!.byThisUnit,
      isTrue,
    );

    // The driver's serving entry came first, naming this run.
    final serving = await firstOf(Kind.driverProcessServing)
        .timeout(const Duration(seconds: 5));
    expect(DriverProcessServing.fromEntryBody(serving.body).run, run);
  });

  test('records the outcome of a response holding a noncharacter, with '
      'U+FFFD in its place', () async {
    await allowed(
      fetchOf(api, path: WebPath.parse('/me/drive')!, account: cam),
    );
    final taken = await takeOne(
      (method, url, headers, body, maxBytes) =>
          answering(200, 'a\u{FDD0}b', method, url, headers),
    );
    final out = fetchOf(api).outcomeFromJson(taken.result);
    final response = (out as Ran<WebResponse>).output as SuccessfulResponse;
    expect((response.body as TextBody).text, 'a\u{FFFD}b');
  });

  test('records only the fields a fetch\'s grant keeps', () async {
    await allowed(
      fetchOf(api, path: WebPath.parse('/me/drive')!, account: cam),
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

    final out = fetchOf(api).outcomeFromJson(taken.result);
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
      account: cam,
      body: TextRequestBody.of('{}', ContentType.json)!,
    );
    final requests = webRequestsOf([
      post('/one'),
      post('/two'),
      post('/three'),
    ]);
    await allowed(requests);
    final taken = await takeOne(
      // wire-ok: the fake answers by the path it was asked for.
      (method, url, headers, body, maxBytes) => url.path == '/two'
          ? answering(403, '', method, url, headers)
          : answering(201, '', method, url, headers),
    );

    expect([for (final a in requested) a.url.path], ['/one', '/two']);
    final out = requests.outcomeFromJson(taken.result);
    final stopped = out as StoppedPartway<List<WebResponse>>;
    expect(stopped.why, startsWith('request 2 of 3: 403'));
    expect(
      [for (final r in stopped.done!) r.runtimeType],
      [SuccessfulResponse, UnsuccessfulResponse],
    );
  });

  test('takes an allowed post, posts each message as its account, and '
      'records what each posted', () async {
    final post = postOf('first\nsecond');
    final proposal = await allowed(post);
    var n = 0;
    final taken = await takeOne(
      (method, url, headers, body, maxBytes) =>
          answering(201, '{"id":"msg-${++n}"}', method, url, headers),
    );

    expect(taken.proposed, EntryId.parse(proposal.hex));
    expect({for (final a in requested) a.method}, {Method.post});
    expect(
      [for (final a in requested) '${a.url}'],
      [
        'https://chat.example/chats/1/messages',
        'https://chat.example/chats/1/messages',
      ],
    );
    expect(
      {for (final a in requested) a.headers['authorization']},
      {'Bearer the-chat-secret'},
    );
    final out = post.outcomeFromJson(taken.result);
    expect(
      [for (final m in (out as Ran<List<PostedMessage>>).output) m.id.value],
      ['msg-1', 'msg-2'],
    );
  });

  test(
    'a post answered 2xx with a body that is not JSON may have posted',
    () async {
      final post = postOf('only');
      await allowed(post);
      final taken = await takeOne(
        (method, url, headers, body, maxBytes) =>
            answering(200, 'ok', method, url, headers),
      );
      final out = post.outcomeFromJson(taken.result);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(stopped.why, contains('200 with no body kept as text'));
      expect(stopped.done, isNull);
    },
  );

  test('takes leave to post a notice of a refusal, posts it once as its '
      'account, and names the entry that asked for it', () async {
    final trajectory = await writeTrajectory();
    final asked = await write(
      RefusalNoticeAsked.kind,
      RefusalNoticeAsked(EntryId.parse('d5' * 32)!).encode(),
      after: trajectory,
    );
    final notice = noticeForTests(EntryId.parse(asked.hex)!);
    await write(Kind.flightDirectorDecisionOnAction, notice.toEntryBody());
    final sent = <Uint8List>[];
    final taken = await takeOne(
      (method, url, headers, body, maxBytes) =>
          answering(200, '{"ok":true,"ts":"17.1"}', method, url, headers),
      sentBytes: sent.add,
    );

    expect(taken.proposed, EntryId.parse(asked.hex));
    expect(requested.single.method, Method.post);
    expect('${requested.single.url}', 'https://chat.example/api/post');
    expect(requested.single.headers['authorization'], 'Bearer the-chat-secret');
    expect(jsonDecode(utf8.decode(sent.single)), {
      'channel': 'C1',
      'text': noticeSentence,
    });
    final out = postOf(noticeSentence).outcomeFromJson(taken.result);
    expect(
      [for (final m in (out as Ran<List<PostedMessage>>).output) m.id.value],
      ['17.1'],
    );
  });

  group('a change to an answered card, over TLS to a site on this machine', () {
    late TestCertificates certificates;
    late HttpServer site;
    late List<({String line, String? authorization, String body})> received;

    /// What the site answers, or null to keep the driver waiting.
    late ({int status, String body})? answer;

    setUpAll(() async {
      certificates = await TestCertificates.make('chat.example');
    });
    tearDownAll(() => certificates.delete());

    setUp(() async {
      received = [];
      site = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain(certificates.leafCertificate)
          ..usePrivateKey(certificates.leafKey),
      );
      site.listen((r) async {
        received.add((
          line: '${r.method} ${r.uri}',
          authorization: r.headers.value('authorization'),
          body: await utf8.decoder.bind(r).join(),
        ));
        if (answer case (:final status, :final body)) {
          r.response
            ..statusCode = status
            ..write(body);
          await r.response.close();
        }
      });
    });
    tearDown(() => site.close(force: true));

    /// The driver's own [httpCall], finding chat.example at [site].
    Future<HttpResult> toSite(OutgoingRequest request, int maxBytes) {
      final url = request.url.replace(port: site.port);
      return httpCall(
        switch (request) {
          OutgoingGet(:final authorization) => OutgoingGet(
            url,
            authorization: authorization,
          ),
          OutgoingChange(:final method, :final authorization, :final body) =>
            OutgoingChange(
              method,
              url,
              authorization: authorization,
              body: body,
            ),
        },
        maxBytes,
        lookUp: (_) async => [InternetAddress.loopbackIPv4],
        isNotPublic: (_) => false,
        trusted: SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificates(certificates.caCertificate),
      );
    }

    PreparingDriverUnitTakeLoop<WebActionToTake, WebOutput, HeldSuitFolders>
    driverProcessOf(UnitRun run, {WritesEntry? write}) =>
        takeLoopOfAllowedWebActions(
          entries: WebRequestTakeEntries(run, me, (line) => fail(line)),
          subscribe: reader.subscribe,
          write: write ?? writer.write,
          web: WebRequestSender(accounts, http: toSite),
          onProblem: (p) => fail('$p'),
        );

    Future<Outcome<List<PostedMessage>>> firstOutcome() async {
      final entry = await firstOf(Kind.outcomeOfProposedAction)
          .timeout(const Duration(seconds: 10));
      return changeCardAction.outcomeFromJson(
        readOutcomeOfProposedAction(utf8.decode(entry.body))!.result,
      );
    }

    /// The change allowed, taken and sent to a site that answers [status]
    /// and [body]: the outcome its entry holds.
    Future<Outcome<List<PostedMessage>>> changed(
      CardChangeForTests as,
      int status,
      String body,
    ) async {
      answer = (status: status, body: body);
      await allowed(changeCardAction, changeAs: as);
      final driver = driverProcessOf(run);
      final running = driver.run();
      final outcome = await firstOutcome();
      await driver.close();
      await running;
      return outcome;
    }

    void isDone(Outcome<List<PostedMessage>> outcome, CardChangeForTests as) =>
        expect(
          [for (final m in (outcome as Ran<List<PostedMessage>>).output) m.id],
          [as.grant.changedMessage],
        );

    const put = CardChangeForTests.putToTheMessage;
    const post = CardChangeForTests.postNamingTheMessage;

    for (final (what, body) in [
      ('its id', '{"id":"1712345678901"}'),
      ('an empty body', ''),
    ]) {
      test('goes as a PUT to the message, and is done when a 200 gives '
          '$what', () async {
        isDone(await changed(put, 200, body), put);
        final sent = received.single;
        expect(sent.line, 'PUT /v3/activities/1712345678901');
        expect(sent.authorization, 'Bearer the-chat-secret');
        expect(sent.body, contains('Approved by Nick'));
      });
    }

    test('may have been done when a PUT is answered with another message\'s '
        'id', () async {
      final outcome = await changed(put, 200, '{"id":"9"}');
      expect(outcome, isA<StoppedPartway<List<PostedMessage>>>());
    });

    test('is not done when a PUT is refused with a 404', () async {
      final outcome = await changed(put, 404, '{}');
      expect((outcome as NothingRan).why, 'refused: 404');
    });

    test('goes as a POST naming the message in its body, and is done when '
        'ok is true', () async {
      isDone(
        await changed(post, 200, '{"ok":true,"ts":"1712345678.000100"}'),
        post,
      );
      expect(received.single.line, 'POST /api/chat.update');
      expect(
        jsonDecode(received.single.body),
        containsPair('ts', '1712345678.000100'),
      );
    });

    test('is not done when a 200 says ok is false for a reason the rule names '
        'a refusal', () async {
      final outcome = await changed(
        post,
        200,
        '{"ok":false,"error":"channel_not_found"}',
      );
      expect((outcome as NothingRan).why, contains('channel_not_found'));
    });

    test('may have been done when a 200 says ok is false for any other '
        'reason', () async {
      final outcome = await changed(
        post,
        200,
        '{"ok":false,"error":"internal_error"}',
      );
      final stopped = outcome as StoppedPartway<List<PostedMessage>>;
      expect(stopped.why, contains('internal_error'));
      expect(stopped.done, isNull);
    });

    for (final as in CardChangeForTests.values) {
      test('is sent once, and recorded as maybe done, when the driver ends '
          'before saying what a ${as.name} did', () async {
        answer = (status: 200, body: '{"ok":true,"id":"1712345678901"}');
        final proposal = await allowed(changeCardAction, changeAs: as);
        // The first process sends the change and ends as it writes the
        // outcome, which never reaches the logbook.
        final writingOutcome = Completer<void>();
        final lost = Completer<WriteResult>();
        final first = driverProcessOf(
          run,
          write: (kind, body, {previous}) {
            if (kind != Kind.outcomeOfProposedAction) {
              return writer.write(kind, body, previous: previous);
            }
            writingOutcome.complete();
            return lost.future;
          },
        );
        final firstRunning = first.run();
        await writingOutcome.future.timeout(const Duration(seconds: 10));
        driverProcess.ended = true;

        driverProcess = _DriverProcess();
        final second = driverProcessOf(UnitRun.parse('f' * 32)!);
        final secondRunning = second.run();
        final outcome = await firstOutcome();
        final stopped = outcome as StoppedPartway<List<PostedMessage>>;
        expect(stopped.why, contains('it may have run'));
        expect(stopped.done, isNull);
        expect(received, hasLength(1));

        await second.close();
        await secondRunning;
        final firstClosed = first.close();
        lost.complete(NotTip(proposal));
        await firstClosed;
        await firstRunning;
      });

      test('sends the same request again when a ${as.name} is allowed '
          'again', () async {
        answer = (status: 200, body: '');
        final sender = WebRequestSender(accounts, http: toSite);
        for (var i = 0; i < 2; i++) {
          final sending = as.grant.sending as PostSentAsWebRequests;
          await PostToTake(EntryId.parse('d4' * 32)!, sending).carryOut(sender);
        }
        expect(received, hasLength(2));
        expect(received.first, received.last);
      });
    }
  });

  group('suit files, held from before the take', () {
    final suit = NumberedSuit.of(Agency.parse('ens')!, 2)!;
    final docx = ContentType.parse('application/octet-stream')!;
    late Directory root;
    late SuitFiles files;

    setUp(() {
      root = Directory.systemTemp.createTempSync('wdl_files_');
      files = SuitFiles(root: root.path);
      files.fetchedFolder(suit).createSync(recursive: true);
      files.builtFolder(suit).createSync(recursive: true);
    });
    tearDown(() => root.deleteSync(recursive: true));

    List<String> namesIn(Directory d) => [
      for (final e in d.listSync()) e.uri.pathSegments.last,
    ];

    FetchAction toFile() =>
        FetchAction(WebFetch.toFile(api, path: WebPath.parse('/doc')!));

    final saves = (consent: SavesBodyToFile.upTo(1024)!, suit: suit);

    test('saves a fetched body into the suit\'s folder', () async {
      await allowed(toFile(), saves: saves);
      final taken = await takeOne(
        (method, url, headers, body, maxBytes) =>
            answering(200, 'the document', method, url, headers),
        files: files,
      );
      final out = toFile().outcomeFromJson(taken.result);
      expect(out, isA<Ran<WebResponse>>());
      expect(namesIn(files.fetchedFolder(suit)), [
        ObjectId.of(utf8.encode('the document')).hex,
      ]);
    });

    test('saves nothing into a fetched folder made again for the suit\'s '
        'next trajectory as the take is written', () async {
      await allowed(toFile(), saves: saves);
      final fetched = files.fetchedFolder(suit);
      final taken = await takeOne(
        (method, url, headers, body, maxBytes) =>
            answering(200, 'the last one\'s', method, url, headers),
        files: files,
        whenTaking: () => fetched
          ..deleteSync(recursive: true)
          ..createSync(),
      );
      final out = toFile().outcomeFromJson(taken.result);
      expect(out, isA<StoppedPartway<WebResponse>>());
      expect(namesIn(fetched), isEmpty);
    });

    test(
      'sends nothing from a built folder made again for the suit\'s next '
      'trajectory as the take is written, even a file that hashes right',
      () async {
        final bytes = utf8.encode('the next one\'s');
        final id = ObjectId.of(bytes);
        final put = webRequestsOf([
          ProposedRequest.change(
            api,
            method: ChangingMethod.put,
            path: WebPath.parse('/items/r.docx:/content')!,
            body: BuiltFile(id, docx),
          ),
        ]);
        await allowed(
          put,
          sends: (consent: SendsBuiltFile.upTo(1024)!, suit: suit),
        );
        final built = files.builtFolder(suit);
        final sent = <Uint8List>[];
        final taken = await takeOne(
          (method, url, headers, body, maxBytes) =>
              answering(201, '{}', method, url, headers),
          files: files,
          sentBytes: sent.add,
          whenTaking: () {
            built
              ..deleteSync(recursive: true)
              ..createSync();
            File('${built.path}/${id.hex}').writeAsBytesSync(bytes);
          },
        );
        expect(put.outcomeFromJson(taken.result), isA<NothingRan>());
        expect(requested, isEmpty);
        expect(sent, isEmpty);
      },
    );

    test('refuses before its take, sending nothing, when the suit\'s folder '
        'is not there', () async {
      files.fetchedFolder(suit).deleteSync();
      await allowed(toFile(), saves: saves);
      final taken = await takeOne(
        (method, url, headers, body, maxBytes) =>
            answering(200, 'x', method, url, headers),
        files: files,
      );
      final out = toFile().outcomeFromJson(taken.result);
      expect(out, isA<NothingRan>());
      expect((out as NothingRan).why, contains('fetched folder'));
      expect(requested, isEmpty);
    });
  });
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

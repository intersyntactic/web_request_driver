import 'dart:convert';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonValue;

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        PostedMessage,
        PostedUnderWebAddress,
        ReplyContent,
        ReplyText,
        ServerAssignedMessageId;
import 'package:is_driver_version_check/is_driver_version_check.dart'
    show TakeBody, TakeNonce;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_shapes/is_shapes.dart' show EntryId;
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart' show SignIn;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'decisions_for_tests.dart';

Entry entryOf(Kind kind, List<int> body, {ObjectId? previous}) {
  final recorded = Uint8List.fromList([
    ...utf8.encode('$kind\n${previous?.hex ?? '-'}\n'),
    ...body,
  ]);
  return Entry(
    id: ObjectId.of(recorded),
    kind: kind,
    previous: previous,
    trajectory: trajectoryForTests,
    recorded: recorded,
  );
}

Entry decisionEntry(Uint8List body) =>
    entryOf(Kind.airlockDecisionOnAction, body);

/// The sign-in every reply in these tests goes as.
final chat = SignIn.parse('chat-for-tests')!;
final api = Origin.parse('https://api.example')!;
final drive = WebPath.parse('/drive/items')!;
final ok = ResponseStatus.parse(200)! as SuccessfulStatus;
final created = ResponseStatus.parse(201)! as SuccessfulStatus;
final forbidden = ResponseStatus.parse(403)! as UnsuccessfulStatus;
final moved = ResponseStatus.parse(302)! as RedirectStatus;

ProposedRequest post(String path) => ProposedRequest.change(
  api,
  method: ChangingMethod.post,
  path: WebPath.parse(path)!,
  body: RequestBody('{}', ContentType.json),
);

/// Answers each request with the next of [answers], recording what it was
/// asked.
final class AnswersInTurn implements CarriesOutWebRequests {
  AnswersInTurn(this.answers);

  final List<Outcome<WebResponse>> answers;
  final asked = <GrantedRequest>[];

  @override
  Future<Outcome<WebResponse>> carryOutWebRequest(
    GrantedRequest request,
  ) async {
    asked.add(request);
    return answers[asked.length - 1];
  }
}

void main() {
  final logged = <String>[];
  WebActionToTake? read(Entry entry) =>
      WebActionToTake.read(entry, replyingAs: {chat}, log: logged.add);
  setUp(logged.clear);

  group('reading a decision', () {
    test('an allowed fetch is the GET the airlock granted, rule and all', () {
      final rule = RedirectsTo.of([
        HttpsOrigin.parse('https://files.example')!,
      ])!;
      final allow = decided(
        Program.fetch,
        WebFetch(api, path: drive, keep: BodyToKeep.text),
        rule: rule,
      );
      final action = read(decisionEntry(allow.body));
      expect(action, isA<FetchToTake>());
      final fetch = action! as FetchToTake;
      expect(fetch.proposed, allow.proposed);
      expect(fetch.request.proposed.method, Method.get);
      expect(fetch.request.proposed.origin, api);
      expect(fetch.request.proposed.path, drive);
      expect(fetch.request.proposed.keep, BodyToKeep.text);
      expect(fetch.request.redirects, rule);
      expect(logged, isEmpty);
    });

    test('allowed web requests are each granted request, in order', () {
      final allow = decided(
        Program.makeWebRequests,
        ChangingRequests.of([post('/one'), post('/two')])!,
      );
      final action = read(decisionEntry(allow.body))! as WebRequestsToTake;
      expect(action.proposed, allow.proposed);
      expect(
        [for (final r in action.requests) r.proposed.path.value],
        ['/one', '/two'],
      );
      expect(logged, isEmpty);
    });

    test('a deny is not taken, and says nothing', () {
      final deny = decided(
        Program.fetch,
        WebFetch(api, keep: BodyToKeep.none),
        refused: const RefusedByRules('no'),
      );
      expect(read(decisionEntry(deny.body)), isNull);
      expect(logged, isEmpty);
    });

    test('an allow to another driver is not taken, and says nothing', () {
      final read_ = decided(Program.read, RelativePath.parse('notes.md')!);
      expect(read(decisionEntry(read_.body)), isNull);
      expect(logged, isEmpty);
    });

    test('an allowed reply under a web address is its granted requests, '
        'in order', () {
      final reply = decided(
        Program.replyToOwnConversation,
        ReplyContent(text: ReplyText.parse('one\ntwo')!),
      );
      final action = read(decisionEntry(reply.body))! as ReplyToTake;
      expect(action.proposed, reply.proposed);
      expect(
        [for (final r in action.granted.requests) r.proposed.body?.text],
        ['one', 'two'],
      );
      expect(
        {for (final r in action.granted.requests) '${r.proposed.signIn}'},
        {'chat-for-tests'},
      );
      expect(logged, isEmpty);
    });

    test('a reply as a sign-in that names no created field is not taken, and '
        'is logged', () {
      final reply = decided(
        Program.replyToOwnConversation,
        ReplyContent(text: ReplyText.parse('Done.')!),
      );
      expect(
        WebActionToTake.read(
          decisionEntry(reply.body),
          replyingAs: {},
          log: logged.add,
        ),
        isNull,
      );
      expect(logged, [
        'decision ${reply.proposed.hex}: a reply as chat-for-tests, not '
            'taken: it is not one of the sign-ins this driver replies as',
      ]);
    });

    test('a caller that names no replying sign-in takes no reply', () {
      final reply = decided(
        Program.replyToOwnConversation,
        ReplyContent(text: ReplyText.parse('Done.')!),
      );
      expect(
        WebActionToTake.read(decisionEntry(reply.body), log: logged.add),
        isNull,
      );
      expect(logged, [
        'decision ${reply.proposed.hex}: a reply as chat-for-tests, not '
            'taken: it is not one of the sign-ins this driver replies as',
      ]);
    });

    test('a reply is taken as a sign-in whose credential names created, and '
        'not as one whose credential names none', () {
      Credential credential({String? created}) => Credential.parse(
        jsonEncode({
          'kind': 'bearer-token',
          'token': 'secret',
          'origins': ['https://chat.example'],
          'created': ?created,
        }),
      );
      final reply = decided(
        Program.replyToOwnConversation,
        ReplyContent(text: ReplyText.parse('Done.')!),
      );
      WebActionToTake? readAs(Credential c) => WebActionToTake.read(
        decisionEntry(reply.body),
        replyingAs: signInsThatCanReply({chat: c}),
        log: logged.add,
      );
      expect(readAs(credential(created: 'id')), isA<ReplyToTake>());
      expect(readAs(credential()), isNull);
    });

    test('an allowed reply with a pinned body is not taken, and is logged', () {
      final reply = decided(
        Program.replyToOwnConversation,
        ReplyContent(text: ReplyText.parse('Done.')!),
        replyTo: pinnedReplyForTests,
      );
      expect(read(decisionEntry(reply.body)), isNull);
      expect(logged.single, contains('a pinned-body reply, not taken'));
    });

    test('an unreadable decision is not taken, and is logged', () {
      expect(
        read(decisionEntry(Uint8List.fromList(utf8.encode('nonsense')))),
        isNull,
      );
      expect(logged.single, contains('unreadable'));
    });

    test('an entry of another kind is not a decision', () {
      expect(read(entryOf(Kind.take, utf8.encode('x'))), isNull);
      expect(logged, isEmpty);
    });
  });

  group('posting a reply in order', () {
    final granted =
        (read(
                  decisionEntry(
                    decided(
                      Program.replyToOwnConversation,
                      ReplyContent(text: ReplyText.parse('one\ntwo\nthree')!),
                    ).body,
                  ),
                )!
                as ReplyToTake)
            .granted;
    final [one, two, three] = granted.requests;
    PostedMessage postedAs(String id) => PostedUnderWebAddress.answering(
      granted.to,
      ServerAssignedMessageId.parse(id)!,
    );
    Outcome<WebResponse> answeredWith(String? id, {int status = 200}) => Ran(
      SuccessfulResponse(
        ResponseStatus.parse(status)! as SuccessfulStatus,
        created: id == null ? null : CreatedId.parse(id),
      ),
    );
    Outcome<WebResponse> failedWith(int status) => Ran(
      UnsuccessfulResponse(ResponseStatus.parse(status)! as UnsuccessfulStatus),
    );

    test(
      'each message it posted, in order, when each answers with an id',
      () async {
        final web = AnswersInTurn([
          answeredWith('m1'),
          answeredWith('m2', status: 201),
          answeredWith('m3'),
        ]);
        final out = await postInOrder(web, granted);
        expect(web.asked, [one, two, three]);
        expect((out as Ran<List<PostedMessage>>).output, [
          postedAs('m1'),
          postedAs('m2'),
          postedAs('m3'),
        ]);
      },
    );

    test('nothing ran when the first sent nothing', () async {
      final web = AnswersInTurn([const NothingRan('no address')]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one]);
      expect((out as NothingRan).why, 'message 1 of 3: no address');
    });

    test('nothing ran when the first was refused with a 4xx', () async {
      final web = AnswersInTurn([failedWith(403)]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one]);
      expect((out as NothingRan).why, 'message 1 of 3: 403');
    });

    test(
      'stops partway with the ones posted when a later one sent nothing',
      () async {
        final web = AnswersInTurn([
          answeredWith('m1'),
          const NothingRan('gone'),
        ]);
        final out = await postInOrder(web, granted);
        expect(web.asked, [one, two]);
        final stopped = out as StoppedPartway<List<PostedMessage>>;
        expect(stopped.why, 'message 2 of 3: gone');
        expect(stopped.done, [postedAs('m1')]);
      },
    );

    test(
      'stops partway with the ones posted when a later one is refused',
      () async {
        final web = AnswersInTurn([answeredWith('m1'), failedWith(429)]);
        final out = await postInOrder(web, granted);
        final stopped = out as StoppedPartway<List<PostedMessage>>;
        expect(stopped.why, 'message 2 of 3: 429');
        expect(stopped.done, [postedAs('m1')]);
      },
    );

    test('a 5xx may have posted, even first', () async {
      final web = AnswersInTurn([failedWith(503)]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one]);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(stopped.why, 'message 1 of 3: 503; it may have posted');
      expect(stopped.done, isNull);
    });

    test('a 5xx after an id keeps only the confirmed one', () async {
      final web = AnswersInTurn([answeredWith('m1'), failedWith(500)]);
      final out = await postInOrder(web, granted);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(stopped.why, 'message 2 of 3: 500; it may have posted');
      expect(stopped.done, [postedAs('m1')]);
    });

    test('a redirect not followed may have posted', () async {
      final web = AnswersInTurn([
        Ran(
          RedirectNotFollowedResponse(moved, const NoHop(WhyNoHop.noLocation)),
        ),
      ]);
      final out = await postInOrder(web, granted);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(
        stopped.why,
        'message 1 of 3: 302 not followed; it may have posted',
      );
      expect(stopped.done, isNull);
    });

    test('a 2xx with no id may have posted, and stops the reply', () async {
      final web = AnswersInTurn([answeredWith('m1'), answeredWith(null)]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one, two]);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(
        stopped.why,
        'message 2 of 3 answered 200 with no message id; it may have posted',
      );
      expect(stopped.done, [postedAs('m1')]);
    });

    test('a 2xx whose id is no message id may have posted', () async {
      final web = AnswersInTurn([answeredWith('has a space')]);
      final out = await postInOrder(web, granted);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(
        stopped.why,
        'message 1 of 3 answered 200 with id has a space, which is no '
        'message id; it may have posted',
      );
      expect(stopped.done, isNull);
    });

    test(
      'a message that went out unanswered may have posted, even first',
      () async {
        final web = AnswersInTurn([
          const StoppedPartway(why: 'timed out', done: null),
        ]);
        final out = await postInOrder(web, granted);
        final stopped = out as StoppedPartway<List<PostedMessage>>;
        expect(stopped.why, 'message 1 of 3: timed out; it may have posted');
        expect(stopped.done, isNull);
      },
    );

    Outcome<WebResponse> bodyNotKept(String id) => StoppedPartway(
      why: 'body is not UTF-8',
      done: SuccessfulResponse(ok, created: CreatedId.parse(id)),
    );

    test('a 2xx whose body didn\'t read counts its clean id as posted, and '
        'the reply carries on', () async {
      final web = AnswersInTurn([
        answeredWith('m1'),
        bodyNotKept('m2'),
        answeredWith('m3'),
      ]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one, two, three]);
      expect((out as Ran<List<PostedMessage>>).output, [
        postedAs('m1'),
        postedAs('m2'),
        postedAs('m3'),
      ]);
    });

    test(
      'a reply whose last answer\'s body didn\'t read ran in full',
      () async {
        final web = AnswersInTurn([
          answeredWith('m1'),
          answeredWith('m2'),
          bodyNotKept('m3'),
        ]);
        final out = await postInOrder(web, granted);
        expect((out as Ran<List<PostedMessage>>).output, [
          postedAs('m1'),
          postedAs('m2'),
          postedAs('m3'),
        ]);
      },
    );

    test('a 2xx whose body didn\'t read names an id read across a bad byte '
        'but never counts it', () async {
      final web = AnswersInTurn([bodyNotKept('m\u{FFFD}2')]);
      final out = await postInOrder(web, granted);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(
        stopped.why,
        'message 1 of 3 answered 200 with id m\u{FFFD}2, which is no message '
        'id, and its body didn\'t read; it may have posted: body is not '
        'UTF-8',
      );
      expect(stopped.done, isNull);
    });

    test(
      'its outcome reads back as reply-to-own-conversation writes it',
      () async {
        final action = ReplyToTake(EntryId.parse('d1' * 32)!, granted);
        final out = await action.carryOut(
          AnswersInTurn([
            answeredWith('m1'),
            answeredWith('m2'),
            answeredWith('m3'),
          ]),
        );
        final json = JsonValue.decode(
          jsonEncode(out.toJson((output) => output.toJson())),
        );
        final back = Program.replyToOwnConversation.outcomeFromJson(json);
        expect((back as Ran<List<PostedMessage>>).output, [
          postedAs('m1'),
          postedAs('m2'),
          postedAs('m3'),
        ]);
      },
    );
  });

  group('sending in order', () {
    GrantedRequest posted(String path) => GrantedRequest.under(
      post(path),
      const FollowsNoRedirect(),
      keeps: const KeepsWholeBody(),
    )!;
    final one = posted('/one');
    final two = posted('/two');
    final three = posted('/three');
    final createdOne = SuccessfulResponse(created);
    final createdTwo = SuccessfulResponse(ok);

    test('every response, in order, when each succeeds', () async {
      final web = AnswersInTurn([Ran(createdOne), Ran(createdTwo)]);
      final out = await sendInOrder(web, [one, two]);
      expect(web.asked, [one, two]);
      expect((out as Ran<List<WebResponse>>).output, [createdOne, createdTwo]);
    });

    test('nothing ran when the first sent nothing', () async {
      final web = AnswersInTurn([const NothingRan('no address')]);
      final out = await sendInOrder(web, [one, two]);
      expect(web.asked, [one]);
      expect((out as NothingRan).why, 'request 1 of 2: no address');
    });

    test('stops partway, keeping what was done, when a later one sent '
        'nothing', () async {
      final web = AnswersInTurn([Ran(createdOne), const NothingRan('gone')]);
      final out = await sendInOrder(web, [one, two, three]);
      expect(web.asked, [one, two]);
      final stopped = out as StoppedPartway<List<WebResponse>>;
      expect(stopped.why, 'request 2 of 3: gone');
      expect(stopped.done, [createdOne]);
    });

    test('stops at a refusal, the refusal included', () async {
      final refused = UnsuccessfulResponse(
        forbidden,
        refusedBecause: 'accessDenied',
      );
      final web = AnswersInTurn([Ran(createdOne), Ran(refused)]);
      final out = await sendInOrder(web, [one, two, three]);
      expect(web.asked, [one, two]);
      final stopped = out as StoppedPartway<List<WebResponse>>;
      expect(stopped.why, 'request 2 of 3: 403 accessDenied');
      expect(stopped.done, [createdOne, refused]);
    });

    test('stops at a redirect not followed, it included', () async {
      final notFollowed = RedirectNotFollowedResponse(
        moved,
        const NoHop(WhyNoHop.noLocation),
      );
      final web = AnswersInTurn([Ran(notFollowed)]);
      final out = await sendInOrder(web, [one, two]);
      final stopped = out as StoppedPartway<List<WebResponse>>;
      expect(stopped.why, 'request 1 of 2: 302 not followed');
      expect(stopped.done, [notFollowed]);
    });

    test('a request that went out unanswered keeps the ones before', () async {
      final web = AnswersInTurn([
        Ran(createdOne),
        const StoppedPartway(why: 'dropped', done: null),
      ]);
      final out = await sendInOrder(web, [one, two]);
      final stopped = out as StoppedPartway<List<WebResponse>>;
      expect(stopped.why, 'request 2 of 2 went out with no response: dropped');
      expect(stopped.done, [createdOne]);
    });

    test(
      'a first request that went out unanswered leaves nothing known',
      () async {
        final web = AnswersInTurn([
          const StoppedPartway(why: 'dropped', done: null),
        ]);
        final out = await sendInOrder(web, [one, two]);
        final stopped = out as StoppedPartway<List<WebResponse>>;
        expect(
          stopped.why,
          'request 1 of 2 went out with no response: dropped',
        );
        expect(stopped.done, isNull);
      },
    );

    test('a request that stopped after its answer keeps that answer', () async {
      final web = AnswersInTurn([
        StoppedPartway(why: 'body over', done: createdOne),
      ]);
      final out = await sendInOrder(web, [one]);
      final stopped = out as StoppedPartway<List<WebResponse>>;
      expect(stopped.done, [createdOne]);
    });
  });

  group('the entries it writes', () {
    final run = UnitRun.parse('0123456789abcdef0123456789abcdef')!;
    final me = UserId.parse(4242)!;
    final other = UserId.parse(4343)!;
    final entries = WebRequestTakeEntries(run, me, logged.add, replyingAs: {});

    test('serves the web driver, as this run', () {
      final serving = entries.serving;
      expect(serving.kind, Kind.driverProcessServing);
      expect(
        utf8.decode(serving.body),
        utf8.decode(
          OtherDriverProcessServing.of(WebDriver.web.name, run)!.toEntryBody(),
        ),
      );
    });

    test('its take names this unit\'s user; another\'s is not this '
        'unit\'s', () {
      final nonce = TakeNonce.generate();
      final take = entries.take(nonce);
      expect(entries.readTake(entryOf(take.kind, take.body)), (
        byThisUnit: true,
        nonce: nonce,
      ));
      final theirs = TakeBody(other, nonce).encode();
      expect(entries.readTake(entryOf(Kind.take, theirs))?.byThisUnit, false);
    });

    test('nothing it takes only reads', () {
      final fetch = FetchToTake(
        EntryId.parse('d1' * 32)!,
        GrantedRequest.under(
          ProposedRequest.get(api),
          const FollowsNoRedirect(),
          keeps: const KeepsWholeBody(),
        )!,
      );
      expect(entries.onlyReads(fetch), isFalse);
    });

    test('a fetch\'s outcome reads back with the fetch program', () {
      final proposed = EntryId.parse('d1' * 32)!;
      final fetch = FetchToTake(
        proposed,
        GrantedRequest.under(
          ProposedRequest.get(api),
          const FollowsNoRedirect(),
          keeps: const KeepsWholeBody(),
        )!,
      );
      final response = SuccessfulResponse(ok, body: const TextBody('hi'));
      final entry = entries.outcome(fetch, Ran(Fetched(response)));
      expect(entry.kind, Kind.outcomeOfProposedAction);
      final read = readOutcomeOfProposedAction(utf8.decode(entry.body))!;
      expect(read.proposed, proposed);
      final out = Program.fetch.outcomeFromJson(read.result);
      expect(
        encodeWebResponse((out as Ran<WebResponse>).output),
        encodeWebResponse(response),
      );
    });

    test('web requests\' outcome reads back with make-web-requests, '
        'partway too', () {
      final proposed = EntryId.parse('d2' * 32)!;
      final requests = WebRequestsToTake(proposed, const []);
      final response = SuccessfulResponse(created);
      final entry = entries.outcome(
        requests,
        StoppedPartway(
          why: 'request 2 of 2: gone',
          done: SentInOrder([response]),
        ),
      );
      final read = readOutcomeOfProposedAction(utf8.decode(entry.body))!;
      final out = Program.makeWebRequests.outcomeFromJson(read.result);
      final stopped = out as StoppedPartway<List<WebResponse>>;
      expect(stopped.why, 'request 2 of 2: gone');
      expect(
        [for (final r in stopped.done!) encodeWebResponse(r)],
        [encodeWebResponse(response)],
      );
    });

    test('a may-have-run stop with nothing done reads back as one', () {
      final requests = WebRequestsToTake(EntryId.parse('d3' * 32)!, const []);
      final entry = entries.outcome(
        requests,
        const StoppedPartway(why: 'it may have run', done: null),
      );
      final read = readOutcomeOfProposedAction(utf8.decode(entry.body))!;
      final out = Program.makeWebRequests.outcomeFromJson(read.result);
      expect((out as StoppedPartway<List<WebResponse>>).done, isNull);
    });
  });
}

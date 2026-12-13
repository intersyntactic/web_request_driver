import 'dart:convert';
import 'dart:typed_data';

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show ReplyContent, ReplyText;
import 'package:is_driver_version_check/is_driver_version_check.dart'
    show TakeBody, TakeNonce;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_shapes/is_shapes.dart' show EntryId;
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
      WebActionToTake.read(entry, log: logged.add);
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

    test('an allowed reply is not taken, and is logged', () {
      final reply = decided(
        Program.replyToOwnConversation,
        ReplyContent(text: ReplyText.parse('Done.')!),
      );
      expect(read(decisionEntry(reply.body)), isNull);
      expect(logged.single, contains('a reply, not taken'));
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
    final entries = WebRequestTakeEntries(run, me, logged.add);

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

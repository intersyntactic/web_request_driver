import 'dart:convert';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonValue;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show PostedMessage, encodePostedMessage;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show OtherDriverProcessServing, UnitRun;
import 'package:is_driver_vocabulary/is_driver_vocabulary.dart' show WebDriver;
import 'package:is_flight_rules/is_flight_rules.dart' show RefusedByRules;
import 'package:is_flight_director_entries/is_flight_director_entries.dart'
    show NoNoticeBecause, NoRefusalNotice;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show Kind, TakeBody, TakeNonce, UserId;
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show EntryId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_action_vocabulary/is_action_vocabulary.dart'
    show FetchAction, ReadAction;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Agency, NumberedSuit;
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
    entryOf(Kind.flightDirectorDecisionOnAction, body);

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
  body: TextRequestBody.of('{}', ContentType.json)!,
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
    test('an allowed fetch is the GET the flight director granted, rule and '
        'all', () {
      final rule = RedirectsTo.of([
        HttpsOrigin.parse('https://files.example')!,
      ])!;
      final allow = decided(fetchOf(api, path: drive), rule: rule);
      final action = read(decisionEntry(allow.body));
      expect(action, isA<FetchToTake>());
      final fetch = action! as FetchToTake;
      expect(fetch.asked, allow.proposed);
      expect(fetch.request.proposed.method, Method.get);
      expect(fetch.request.proposed.origin, api);
      expect(fetch.request.proposed.path, drive);
      expect(fetch.request.proposed.keep, BodyToKeep.text);
      expect(fetch.request.redirects, rule);
      expect(logged, isEmpty);
    });

    test('an allowed fetch to a file keeps its cap and its suit', () {
      final suit = NumberedSuit.of(Agency.parse('ens')!, 2)!;
      final allow = decided(
        FetchAction(WebFetch.toFile(api, path: drive)),
        saves: (consent: SavesBodyToFile.upTo(4096)!, suit: suit),
      );
      final fetch = read(decisionEntry(allow.body))! as FetchToTake;
      expect(fetch.request.savesToFile!.consent.mostBytes, 4096);
      expect(fetch.request.savesToFile!.suit, suit);
      expect(fetch.request.proposed.keepTo, const FileByHash());
      expect(logged, isEmpty);
    });

    test('an allowed built file keeps its name, its cap and its suit', () {
      final suit = NumberedSuit.of(Agency.parse('ens')!, 2)!;
      final docx = ContentType.parse(
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      )!;
      final id = ObjectId.of(utf8.encode('built'));
      final put = ProposedRequest.change(
        api,
        method: ChangingMethod.put,
        path: WebPath.parse('/items/folder:/r.docx:/content')!,
        body: BuiltFile(id, docx),
        keep: BodyToKeep.text,
      );
      final allow = decided(
        webRequestsOf([put]),
        keeps: KeepsJsonFields(
          JsonFieldsToKeep.of({
            JsonFieldName.parse('name')!: const KeptScalar(),
          })!,
        ),
        sends: (consent: SendsBuiltFile.upTo(1024)!, suit: suit),
      );
      final action = read(decisionEntry(allow.body))! as WebRequestsToTake;
      final granted = action.requests.single;
      expect(granted.sendsBuiltFile!.consent.mostBytes, 1024);
      expect(granted.sendsBuiltFile!.suit, suit);
      expect(granted.proposed.body, isA<BuiltFile>());
      expect((granted.proposed.body! as BuiltFile).sha256, id);
      expect(granted.redirects, const FollowsNoRedirect());
      expect(logged, isEmpty);
    });

    test('allowed web requests are each granted request, in order', () {
      final allow = decided(webRequestsOf([post('/one'), post('/two')]));
      final action = read(decisionEntry(allow.body))! as WebRequestsToTake;
      expect(action.asked, allow.proposed);
      expect(
        [for (final r in action.requests) r.proposed.path.value],
        ['/one', '/two'],
      );
      expect(logged, isEmpty);
    });

    test('a deny is not taken, and says nothing', () {
      final deny = decided(
        fetchOf(api, keep: BodyToKeep.none),
        refused: const RefusedByRules('no'),
      );
      expect(read(decisionEntry(deny.body)), isNull);
      expect(logged, isEmpty);
    });

    test('an allow to another driver is not taken, and says nothing', () {
      final read_ = decided(ReadAction(RelativePath.parse('notes.md')!));
      expect(read(decisionEntry(read_.body)), isNull);
      expect(logged, isEmpty);
    });

    test('an allowed post under a web address is its granted requests, in '
        'order, with the reading rule the grant carries', () {
      final post = decided(postOf('one\ntwo'));
      final action = read(decisionEntry(post.body))! as PostToTake;
      expect(action.asked, post.proposed);
      expect(
        [
          for (final r in action.sending.requests)
            switch (r.proposed.body) {
              final TextRequestBody body => body.text,
              _ => null,
            },
        ],
        ['{"text":"one"}', '{"text":"two"}'],
      );
      expect(
        {for (final r in action.sending.requests) r.proposed.account},
        {postingAs},
      );
      expect(action.sending.readingRule.toJson(), chatReadingRule.toJson());
      expect(logged, isEmpty);
    });

    test('an allowed post with a pinned body is taken, read by its own '
        'rule', () {
      final post = decided(postOf('Done.'), postTo: pinnedPostForTests);
      final action = read(decisionEntry(post.body))! as PostToTake;
      expect(action.sending.readingRule.toJson(), pinnedReadingRule.toJson());
      expect(logged, isEmpty);
    });

    group('leave to post a notice of a refusal', () {
      final asked = EntryId.parse('f1' * 32)!;

      test('is its granted request, answering the entry that asked', () {
        final notice = noticeForTests(asked);
        final action = read(decisionEntry(notice.toEntryBody()))! as PostToTake;
        expect(action.asked, asked);
        final request = action.requests.single.proposed;
        expect('${request.origin}${request.path}', endsWith('/api/post'));
        expect(request.account, postingAs);
        expect(jsonDecode((request.body! as TextRequestBody).text), {
          'channel': 'C1',
          'text': noticeSentence,
        });
        expect(logged, isEmpty);
      });

      test('is not taken when it is another driver\'s, and says nothing', () {
        final notice = noticeForTests(asked, driver: 'xflow-driver');
        expect(read(decisionEntry(notice.toEntryBody())), isNull);
        expect(logged, isEmpty);
      });

      test('is not there when nobody is to be told, and says nothing', () {
        final none = NoRefusalNotice(asked, because: NoNoticeBecause.noRow);
        expect(read(decisionEntry(none.toEntryBody())), isNull);
        expect(logged, isEmpty);
      });

      test('is not taken when its line has been added to, and is logged', () {
        final body = utf8.decode(noticeForTests(asked).toEntryBody());
        final more = body.replaceFirst('{"by"', '{"more":1,"by"');
        expect(more, isNot(body));
        expect(read(decisionEntry(utf8.encode(more))), isNull);
        expect(logged.single, contains('unreadable'));
      });
    });

    test('an unreadable decision is not taken, and is logged', () {
      expect(
        read(decisionEntry(Uint8List.fromList(utf8.encode('nonsense')))),
        isNull,
      );
      expect(logged.single, contains('unreadable'));
    });

    group('an allowed fetch is not taken, and is logged,', () {
      final whole = utf8.decode(decided(fetchOf(api)).body);

      /// The allow with [from], which it holds once, written as [to].
      Uint8List changed(String from, String to) {
        expect(from.allMatches(whole), hasLength(1), reason: whole);
        return utf8.encode(whole.replaceFirst(from, to));
      }

      void refuses(String what, String why, Uint8List Function() body) =>
          test(what, () {
            expect(read(decisionEntry(body())), isNull);
            expect(logged.single, contains(why));
            expect(logged.single, isNot(contains('stolen')));
          });

      test('unless it is as the flight director wrote it', () {
        expect(read(decisionEntry(utf8.encode(whole))), isA<FetchToTake>());
      });
      refuses(
        'when its request names headers',
        'fetch.request: not limited to the fields its decoder reads',
        () => changed(
          '"origin":',
          '"headers":{"authorization":"Bearer stolen"},"origin":',
        ),
      );
      refuses(
        'when it has no redirect rule',
        'fetch.redirects: not present',
        () => changed('"redirects":{"rule":"none"},', ''),
      );
      refuses(
        'when it has no body rule',
        'fetch.keeps: not present',
        () => changed('"keeps":{"rule":"wholeBody"},', ''),
      );
      refuses('when it is not UTF-8', 'not UTF-8', () {
        final bytes = utf8.encode(whole);
        return bytes..[whole.indexOf('api.example')] = 0xff;
      });
    });

    test('an entry of another kind is not a decision', () {
      expect(read(entryOf(Kind.take, utf8.encode('x'))), isNull);
      expect(logged, isEmpty);
    });
  });

  group('posting in order', () {
    final granted =
        (read(decisionEntry(decided(postOf('one\ntwo\nthree')).body))!
                as PostToTake)
            .sending;
    final [one, two, three] = granted.requests;
    List<String> idsOf(List<PostedMessage>? posted) => [
      for (final m in posted ?? const <PostedMessage>[]) m.id.value,
    ];
    Outcome<WebResponse> answeredWith(String? id, {int status = 200}) => Ran(
      SuccessfulResponse(
        ResponseStatus.parse(status)! as SuccessfulStatus,
        body: TextBody(id == null ? '{}' : jsonEncode({'id': id})),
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
        expect(idsOf((out as Ran<List<PostedMessage>>).output), [
          'm1',
          'm2',
          'm3',
        ]);
      },
    );

    test('nothing ran when the first sent nothing', () async {
      final web = AnswersInTurn([const NothingRan('no address')]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one]);
      expect(out, isA<NothingRan>());
      expect((out as NothingRan).why, contains('no address'));
    });

    test('nothing ran when the first was refused with a 4xx the rule '
        'names', () async {
      final web = AnswersInTurn([failedWith(403)]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one]);
      expect((out as NothingRan).why, contains('403'));
    });

    test('stops at the first not read as posted, keeping the ones that '
        'were', () async {
      final web = AnswersInTurn([answeredWith('m1'), failedWith(429)]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one, two]);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(idsOf(stopped.done), ['m1']);
      expect(stopped.why, contains('429'));
      expect(stopped.why, contains('request 3 of 3 has no outcome'));
    });

    test('a 5xx may have posted, even first, and nothing after it is '
        'sent', () async {
      final web = AnswersInTurn([failedWith(503)]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one]);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(stopped.why, contains('503'));
      expect(stopped.done, isNull);
    });

    test('an id the grant can\'t take as a message stops the post', () async {
      final web = AnswersInTurn([answeredWith('has a space')]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one]);
      expect(out, isA<StoppedPartway<List<PostedMessage>>>());
      expect((out as StoppedPartway<List<PostedMessage>>).done, isNull);
    });

    test('a 2xx with no id may have posted, and stops the post', () async {
      final web = AnswersInTurn([answeredWith('m1'), answeredWith(null)]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one, two]);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(idsOf(stopped.done), ['m1']);
    });

    test('a message that went out unanswered may have posted, even '
        'first', () async {
      final web = AnswersInTurn([
        const StoppedPartway(why: 'timed out', done: null),
      ]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one]);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(stopped.why, contains('timed out'));
    });

    test('a 2xx whose body then failed to keep may have posted, and stops '
        'the post', () async {
      final web = AnswersInTurn([
        answeredWith('m1'),
        // As the sender gives one: the 2xx, without the body it couldn't
        // keep.
        StoppedPartway(why: 'body is not UTF-8', done: SuccessfulResponse(ok)),
      ]);
      final out = await postInOrder(web, granted);
      expect(web.asked, [one, two]);
      final stopped = out as StoppedPartway<List<PostedMessage>>;
      expect(idsOf(stopped.done), ['m1']);
    });

    test('its outcome is the grant\'s own reading of what was sent', () async {
      final answers = [answeredWith('m1'), failedWith(500)];
      final out = await postInOrder(AnswersInTurn(answers), granted);
      final expected = granted.outcomeOf(answers);
      expect(
        out.toJson((o) => [for (final m in o) encodePostedMessage(m)]),
        expected.toJson((o) => [for (final m in o) encodePostedMessage(m)]),
      );
    });

    test('its outcome reads back as post writes it', () async {
      final proposed = EntryId.parse('d1' * 32)!;
      final action = PostToTake(proposed, granted);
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
      final back = postOf('x').outcomeFromJson(json);
      expect(idsOf((back as Ran<List<PostedMessage>>).output), [
        'm1',
        'm2',
        'm3',
      ]);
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
        refusedBecause: SiteReason.parse('accessDenied'),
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
      final out = fetchOf(api).outcomeFromJson(read.result);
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
      final out = webRequestsOf([post('/one')]).outcomeFromJson(read.result);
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
      final out = webRequestsOf([post('/one')]).outcomeFromJson(read.result);
      expect((out as StoppedPartway<List<WebResponse>>).done, isNull);
    });
  });
}

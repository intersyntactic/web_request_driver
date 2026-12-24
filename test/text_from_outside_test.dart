import 'dart:convert';

import 'package:checked_json/checked_json.dart' show JsonValue;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show UnitRun;
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show EntryId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'decisions_for_tests.dart';
import 'start_driver.dart';

/// A site's text holding what no JSON a logbook entry holds may: a
/// noncharacter sent as UTF-8, and a lone surrogate written as a JSON
/// escape, which UTF-8 can't carry. The driver keeps the text with U+FFFD
/// in place of each, so the outcome is recorded and the driver stays up.
void main() {
  final api = Origin.parse('https://api.example')!;
  final bot = Account.parse('some-bot')!;
  final accounts = {
    bot: Credential.parse(
      jsonEncode({
        'kind': 'bearer-token',
        'token': 'secret',
        'origins': ['$api'],
        'created': 'id',
        'refusedBecause': 'error.code',
      }),
    ),
  };
  const nonCharacter = '\u{FDD0}';
  final ok200 = ResponseStatus.parse(200)! as SuccessfulStatus;
  // Six ASCII characters on the wire; a lone surrogate once decoded.
  const escapedSurrogate = r'\uDEAD';

  late int status;
  late String body;
  late CarriesOutWebRequests driver;

  setUp(() async {
    status = 200;
    body = '';
    driver = await startDriver(
      accounts,
      http: (method, url, headers, sent, _) async => (
        status: status,
        body: utf8.encode(body),
        location: null,
        contentType: null,
      ),
    );
  });

  GrantedRequest fetch({
    BodyToKeep keep = BodyToKeep.text,
    ResponseBodyRule keeps = const KeepsWholeBody(),
  }) => granted(
    ProposedRequest.get(api, account: bot, keep: keep),
    const FollowsNoRedirect(),
    keeps: keeps,
  );

  /// [fetch] carried out over the socket, then a plain one, which answers
  /// only when the driver is still up.
  Future<Outcome<WebResponse>> carriedOutThenStillUp(
    GrantedRequest request,
  ) async {
    final out = await driver.carryOutWebRequest(request);
    status = 200;
    body = 'still here';
    final next = await driver.carryOutWebRequest(fetch());
    expect(
      ((next as Ran<WebResponse>).output as SuccessfulResponse).body,
      isA<TextBody>().having((b) => b.text, 'text', 'still here'),
    );
    return out;
  }

  SuccessfulResponse successful(Outcome<WebResponse> out) =>
      (out as Ran<WebResponse>).output as SuccessfulResponse;

  test('a text body keeps its text, a noncharacter replaced', () async {
    body = 'a${nonCharacter}b';
    final out = successful(await carriedOutThenStillUp(fetch()));
    expect((out.body as TextBody).text, 'a\u{FFFD}b');
  });

  test('a created id keeps its text, a noncharacter replaced', () async {
    body = jsonEncode({'id': 'm$nonCharacter'});
    final out = successful(await carriedOutThenStillUp(fetch()));
    expect(out.created, CreatedId.parse('m\u{FFFD}'));
  });

  test('a created id written with an escaped lone surrogate keeps U+FFFD in '
      'its place', () async {
    body = '{"id":"m$escapedSurrogate"}';
    final out = successful(await carriedOutThenStillUp(fetch()));
    expect(out.created, CreatedId.parse('m\u{FFFD}'));
  });

  test('a refusal\'s reason keeps its text, each bad character '
      'replaced', () async {
    status = 403;
    body = '{"error":{"code":"no$nonCharacter$escapedSurrogate"}}';
    final out = await carriedOutThenStillUp(fetch());
    final refused = (out as Ran<WebResponse>).output as UnsuccessfulResponse;
    expect(refused.refusedBecause, 'no\u{FFFD}\u{FFFD}');
  });

  test('a reason cut at its length never keeps half a character', () async {
    status = 400;
    body = jsonEncode({
      'error': {'code': '${'a' * 199}\u{1F600}tail'},
    });
    final out = await carriedOutThenStillUp(fetch());
    final refused = (out as Ran<WebResponse>).output as UnsuccessfulResponse;
    expect(refused.refusedBecause, '${'a' * 199}\u{FFFD}…');
  });

  test('fields kept from a JSON body keep their text, each bad character '
      'replaced', () async {
    body = '{"id":"a$nonCharacter$escapedSurrogate","other":1}';
    final out = successful(
      await carriedOutThenStillUp(
        fetch(
          keeps: KeepsJsonFields(
            JsonFieldsToKeep.of({
              JsonFieldName.parse('id')!: const KeptScalar(),
            })!,
          ),
        ),
      ),
    );
    final kept = JsonValue.decode((out.body as TextBody).text);
    expect(kept.toJson(), {'id': 'a\u{FFFD}\u{FFFD}'});
  });

  test('a kept whole number from 2^53 up does not fit, and the driver stays '
      'up', () async {
    body = '{"id":9007199254740993,"other":1}';
    final out = successful(
      await carriedOutThenStillUp(
        fetch(
          keeps: KeepsJsonFields(
            JsonFieldsToKeep.of({
              JsonFieldName.parse('id')!: const KeptScalar(),
            })!,
          ),
        ),
      ),
    );
    expect(
      (out.body as BodyDoesNotFitFields).at,
      JsonPath([JsonKey(JsonFieldName.parse('id')!)]),
    );
  });

  test('a reason is read only from a body short enough to read '
      'quickly', () async {
    status = 400;
    final padding = 'x' * ResponseField.longestBodyRead;
    body = jsonEncode({
      'error': {'code': 'tooLong'},
      'padding': padding,
    });
    var out = await carriedOutThenStillUp(fetch());
    expect(
      ((out as Ran<WebResponse>).output as UnsuccessfulResponse).refusedBecause,
      isNull,
    );
    status = 400;
    body = jsonEncode({
      'error': {'code': 'short'},
    });
    out = await driver.carryOutWebRequest(fetch());
    expect(
      ((out as Ran<WebResponse>).output as UnsuccessfulResponse).refusedBecause,
      'short',
    );
  });

  test('bytes are kept exactly as they came', () async {
    body = 'a${nonCharacter}b';
    final out = successful(
      await carriedOutThenStillUp(fetch(keep: BodyToKeep.bytes)),
    );
    expect((out.body as BytesBody).bytes, utf8.encode('a${nonCharacter}b'));
  });

  group('an outcome that can\'t be written as it is', () {
    final entries = WebRequestTakeEntries(
      UnitRun.parse('0123456789abcdef0123456789abcdef')!,
      me,
      (_) {},
    );
    final proposed = EntryId.parse('d1' * 32)!;
    final action = FetchToTake(proposed, fetch());

    test('one that ran is recorded as stopped partway, saying it could not '
        'be recorded', () {
      final entry = entries.outcome(
        action,
        Ran(
          Fetched(
            SuccessfulResponse(ok200, body: const TextBody(nonCharacter)),
          ),
        ),
      );
      final read = readOutcomeOfProposedAction(utf8.decode(entry.body))!;
      expect(read.proposed, proposed);
      final out = fetchOf(api).outcomeFromJson(read.result);
      expect(
        (out as StoppedPartway<WebResponse>).why,
        startsWith('its outcome could not be recorded'),
      );
      expect(out.done, isNull);
    });

    test('one where nothing ran stays nothing ran, its why cleaned, on the '
        'socket too', () {
      final logged = <String>[];
      final json = recordable<WebResponse>(
        const NothingRan('a why with a $nonCharacter in it'),
        encodeWebResponse,
        logged.add,
      );
      final out = Outcome.fromJson(JsonValue.parse(json), decodeWebResponse);
      expect((out as NothingRan).why, 'a why with a \u{FFFD} in it');
      expect(logged.single, startsWith('outcome not recordable as it was'));
    });
  });
}

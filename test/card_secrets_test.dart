import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show CardButton;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show UnitRun;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show Kind;
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:test/test.dart';

import 'decisions_for_tests.dart';
import 'sender_for_tests.dart' show me;

/// An approval card's buttons carry secrets, which may be only in the allow
/// and in the request sent. Neither the driver's log nor the outcome entry holds
/// one when a site sends the card back, or puts a secret where its reason is
/// read. A secret where the message's id is read is not stopped.
void main() {
  final secrets = [
    for (final button in CardButton.values) cardSecretsForTests[button].hex,
  ];

  Credential account({String? refusedBecause}) => Credential.parse(
    jsonEncode({
      'kind': 'bearer-token',
      'token': 'the-chat-secret',
      'origins': ['https://chat.example'],
      'refusedBecause': ?refusedBecause,
    }),
  );

  /// The card allowed, taken from its decision entry and sent to a site that
  /// answers as [site] does: every line logged, and the outcome entry's body.
  Future<({List<String> logged, String outcome, String sent})> carriedOut(
    Future<HttpResult> Function(String sent) site, {
    String? refusedBecause,
  }) async {
    final logged = <String>[];
    final sent = <String>[];
    final body = decided(cardAction).body;
    final recorded = Uint8List.fromList([
      ...utf8.encode('${Kind.flightDirectorDecisionOnAction}\n-\n'),
      ...body,
    ]);
    final entries = WebRequestTakeEntries(
      UnitRun.parse('0123456789abcdef0123456789abcdef')!,
      me,
      logged.add,
    );
    final action = entries.allowed(
      Entry(
        id: ObjectId.of(recorded),
        kind: Kind.flightDirectorDecisionOnAction,
        previous: null,
        trajectory: trajectoryForTests,
        recorded: recorded,
      ),
    )!;
    final outcome = await action.carryOut(
      WebRequestSender(
        <Account, Credential>{
          postingAs: account(refusedBecause: refusedBecause),
        },
        log: logged.add,
        http: (request, _) {
          final text = switch (request) {
            OutgoingChange(:final body?) => utf8.decode(body.bytes),
            _ => fail('the card is a request with a body'),
          };
          sent.add(text);
          return site(text);
        },
      ),
    );
    return (
      logged: logged,
      outcome: utf8.decode(entries.outcome(action, outcome).body),
      sent: sent.single,
    );
  }

  Future<HttpResult> answer(int status, String body) async => (
    status: status,
    body: utf8.encode(body),
    location: null,
    contentType: null,
  );

  void holdsNoSecret(({List<String> logged, String outcome, String sent}) ran) {
    for (final secret in secrets) {
      expect(ran.sent, contains(secret), reason: 'the card was sent with it');
      expect(ran.logged.join('\n'), isNot(contains(secret)));
      expect(ran.outcome, isNot(contains(secret)));
    }
  }

  final answers = <String, Future<HttpResult> Function(String sent)>{
    'posted': (sent) => answer(200, '{"ok":true,"ts":"17.1","message":$sent}'),
    'refused with a 200': (sent) =>
        answer(200, '{"ok":false,"error":"channel_not_found","message":$sent}'),
    'a 200 with no id': (sent) => answer(200, '{"ok":true,"message":$sent}'),
    'the card alone': (sent) => answer(200, sent),
    'a 200 that is not JSON': (sent) => answer(200, 'got $sent'),
    'a 302': (sent) async => (
      status: 302,
      body: utf8.encode(sent),
      location: Uri.https('chat.example', '/', {'sent': sent}),
      contentType: null,
    ),
    for (final status in [400, 403, 429, 500, 503])
      'a $status': (sent) => answer(
        status,
        '{"error":{"code":"BadCard","message":${jsonEncode(sent)}}}',
      ),
    'a 400 that is not JSON': (sent) => answer(400, 'bad card: $sent'),
    'a dropped connection': (_) =>
        throw const SocketException('Connection reset by peer'),
    'an error it did not foresee': (sent) =>
        throw FormatException('unexpected', sent),
  };
  for (final MapEntry(key: what, value: site) in answers.entries) {
    test('neither the log nor the outcome holds a card\'s secret when the '
        'site answers $what', () async {
      holdsNoSecret(await carriedOut(site, refusedBecause: 'error.code'));
    });
  }

  test('the log keeps the site\'s code word for a refused card', () async {
    final ran = await carriedOut(
      answers['a 403']!,
      refusedBecause: 'error.code',
    );
    expect(
      ran.logged.single,
      'POST https://chat.example as chat-for-tests 403: BadCard',
    );
  });

  group('a secret where the site\'s reason is read', () {
    for (final status in [403, 429]) {
      test('is dropped from the log and the outcome of a $status', () async {
        final ran = await carriedOut(
          (_) => answer(status, jsonEncode({'error': secrets.first})),
          refusedBecause: 'error',
        );
        holdsNoSecret(ran);
        expect(
          ran.logged.single,
          endsWith('$status: a reason that is no code word, not logged'),
        );
      });
    }

    test('is dropped from the outcome of a 200 that says it refused', () async {
      holdsNoSecret(
        await carriedOut(
          (_) => answer(200, jsonEncode({'ok': false, 'error': secrets.first})),
        ),
      );
    });
  });
}

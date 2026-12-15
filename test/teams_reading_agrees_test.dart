import 'dart:convert';
import 'dart:typed_data';

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show PostedMessage, PostedUnderWebAddress, ReplyContent, ReplyText;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart';
import 'package:is_teams_module/is_teams_module.dart' show TeamsReplyRequests;
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'decisions_for_tests.dart';
import 'logbook_web_requests_test.dart' show decisionEntry;
import 'start_driver.dart';

/// Records the response each request came back with, as it was sent on.
final class _Recording implements CarriesOutWebRequests {
  _Recording(this._web);

  final CarriesOutWebRequests _web;
  WebResponse? response;

  @override
  Future<Outcome<WebResponse>> carryOutWebRequest(
    GrantedRequest request,
  ) async {
    final out = await _web.carryOutWebRequest(request);
    response = switch (out) {
      Ran(:final output) => output,
      StoppedPartway(:final done) => done,
      NothingRan() => null,
    };
    return out;
  }
}

/// The Teams reading rule exists twice until the grant carries it: in the
/// Teams module's `posted`, which the airlock held, and in a Teams
/// sign-in's `created: id`, which the web driver reads by. Each answer is
/// sent through the real sender once, and both readings of that one
/// response must agree on whether it posted, and on its id.
void main() {
  final chat = SignIn.parse('chat-for-tests')!;
  final granted =
      (WebActionToTake.read(
                decisionEntry(
                  decided(
                    Program.replyToOwnConversation,
                    ReplyContent(text: ReplyText.parse('one')!),
                  ).body,
                ),
                replyingAs: {chat},
                log: (_) {},
              )!
              as ReplyToTake)
          .granted;

  /// The real sender as `chat`, its site answering [status] and [body].
  _Recording recording(int status, List<int> body) => _Recording(
    WebRequestSender(
      {
        chat: Credential.parse(
          jsonEncode({
            'kind': 'bearer-token',
            'token': 'secret',
            'origins': ['https://chat.example'],
            'created': 'id',
          }),
        ),
      },
      http: callingFake(
        (method, url, headers, sent, maxBytes) async =>
            (status: status, body: Uint8List.fromList(body), location: null),
      ),
    ),
  );

  /// Each reading of [status] and [body] as `ran <id>`, `nothing ran` or
  /// `may have posted`: the driver's, then Teams'.
  Future<(String, String)> readings(int status, List<int> body) async {
    final web = recording(status, body);
    final driver = switch (await postInOrder(web, granted)) {
      Ran(output: [PostedUnderWebAddress(:final id)]) => 'ran $id',
      Ran<List<PostedMessage>>() => fail('not one message'),
      NothingRan() => 'nothing ran',
      StoppedPartway() => 'may have posted',
    };
    final teams = switch (const TeamsReplyRequests().posted(web.response!)) {
      Ran(:final output) => 'ran $output',
      NothingRan() => 'nothing ran',
      StoppedPartway() => 'may have posted',
    };
    return (driver, teams);
  }

  for (final (status, body, expected) in [
    (403, '{"error":{"code":"Forbidden"}}', 'nothing ran'),
    (404, '', 'nothing ran'),
    (408, '', 'nothing ran'),
    (409, '{"error":{"code":"Conflict"}}', 'nothing ran'),
    (429, '{"error":{"code":"Throttled"}}', 'nothing ran'),
    (302, '', 'may have posted'),
    (500, '', 'may have posted'),
    (502, '<html>bad gateway</html>', 'may have posted'),
    (200, '{"id":"1:abc"}', 'ran 1:abc'),
    (201, '{"id":"f:XyZ-123"}', 'ran f:XyZ-123'),
    (200, '{}', 'may have posted'),
    (200, '{"id":""}', 'may have posted'),
    (200, '{"id":"a b"}', 'may have posted'),
    (200, 'not json', 'may have posted'),
    (200, '', 'may have posted'),
  ]) {
    test('$status $body: both read "$expected"', () async {
      final (driver, teams) = await readings(status, utf8.encode(body));
      expect(driver, expected);
      expect(teams, expected);
    });
  }

  // The one known difference: the sign-in's field reads a whole number as
  // its digits, Teams' reader only a string. The Bot Connector answers a
  // string id, and the reading rule the grant will carry replaces both.
  test('a whole-number id: the driver reads it, Teams does not', () async {
    final (driver, teams) = await readings(200, utf8.encode('{"id":7}'));
    expect(driver, 'ran 7');
    expect(teams, 'may have posted');
  });

  // The other: a 2xx whose body isn't UTF-8 posted, and the driver counts
  // the clean id it read before the body failed; Teams' reader, given no
  // kept body, names none.
  test('a 2xx id beside a byte that isn\'t UTF-8: the driver reads it, '
      'Teams does not', () async {
    final (driver, teams) = await readings(200, [
      ...utf8.encode('{"id":"1:abc","x":"'),
      0xff,
      ...utf8.encode('"}'),
    ]);
    expect(driver, 'ran 1:abc');
    expect(teams, 'may have posted');
  });

  // A byte that isn't UTF-8 inside the id decodes to U+FFFD, which no
  // message id parses; a decoder that dropped it would count `1:abc`.
  test('a 2xx id with a byte that isn\'t UTF-8 inside it: both read '
      '"may have posted"', () async {
    final (driver, teams) = await readings(200, [
      ...utf8.encode('{"id":"1:a'),
      0xff,
      ...utf8.encode('bc"}'),
    ]);
    expect(driver, 'may have posted');
    expect(teams, 'may have posted');
  });
}

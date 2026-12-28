import 'dart:convert';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonObject, JsonValue;
import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_driver_vocabulary/is_driver_vocabulary.dart' show FileDriver;
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, RuleName, TrajectoryId;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Agency, FileDriverUser, NumberedSuit;
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';

final _suit = NumberedSuit.of(Agency.parse('tests')!, 1)!;

final trajectoryForTests = TrajectoryId.parse('a1' * 32)!;

/// The row these tests' grants name.
final byRow = AllowedByRow(
  RuleName.parse('web-for-tests')!,
  rules: EntryId.parse('c1' * 32)!,
);

/// The account these tests' posts are granted as.
final postingAs = Account.parse('chat-for-tests')!;

/// The flight director's decision on a proposal of [action], built as it
/// builds one: each allow through its case's `of`, then answering the
/// bytes the logbook stores for the proposal, after [previous]. A fetch or
/// web requests are granted [rule] and [keeps], or denied with [refused]
/// when given; a read is allowed to the suit's file driver, and a post to
/// the trajectory's conversation, as [chatPostForTests] grants it unless
/// [postTo] says otherwise; an approval card is allowed as
/// [cardPostForTests] grants it; anything else is denied. `proposed` is the proposal's entry
/// id.
({Uint8List body, EntryId proposed}) decided(
  Action<Object> action, {
  RedirectRule rule = const FollowsNoRedirect(),
  ResponseBodyRule keeps = const KeepsWholeBody(),
  DenialReason? refused,
  ObjectId? previous,
  PostGrantForTests? postTo,
  ({SavesBodyToFile consent, NumberedSuit suit})? saves,
  ({SendsBuiltFile consent, NumberedSuit suit})? sends,
}) {
  final stored = utf8.encode(
    '${ActionProposedByAgentLoop.kind}\n${previous?.hex ?? '-'}\n'
    '${action.proposal(at: ProposedForTheModelCall.at(0))}',
  );
  final validUntil = DateTime.utc(2099);
  const reliedOn = <EntryId>[];
  final Decision decision = switch ((action, refused)) {
    (_, final reason?) => Deny.of(action, reason, reliedOn),
    (FetchAction(:final fetch), null) => AllowedFetch.of(
      (switch (saves) {
        null => GrantedFetch.of(fetch, rule, keeps, byRow),
        (:final consent, :final suit) => GrantedFetch.savingToFile(
          fetch,
          rule,
          consent,
          suit,
          byRow,
        ),
      })!,
      validUntil: validUntil,
      reliedOn: reliedOn,
    ),
    (MakeWebRequestsAction(:final requests), null) => AllowedWebRequests.of(
      GrantedWebRequests.of([
        for (final r in requests.requests)
          (
            request: r,
            rule: rule,
            keeps: keeps,
            sendsBuiltFile: r.body is BuiltFile ? sends : null,
            by: byRow,
          ),
      ])!,
      validUntil: validUntil,
      reliedOn: reliedOn,
    ),
    (ReadAction(:final path), null) => AllowedRead.of(
      path,
      by: null,
      driver: FileDriver(FileDriverUser.of(_suit)),
      validUntil: validUntil,
      reliedOn: reliedOn,
    ),
    (PostAction(:final content), null) => AllowedPost.of(
      (postTo ?? chatPostForTests)(content),
      by: byRow,
      validUntil: validUntil,
      reliedOn: reliedOn,
    )!,
    (PostApprovalCardAction(:final why), null) => AllowedPost.of(
      cardPostForTests(why),
      by: byRow,
      validUntil: validUntil,
      reliedOn: reliedOn,
    )!,
    _ => Deny.of(action, const RefusedByRules('not in these tests'), reliedOn),
  };
  final entry = FlightDirectorDecisionOnAction.answering(
    stored,
    trajectory: trajectoryForTests,
    place: ProposedForTheModelCall.at(0),
    decision: decision,
  );
  return (body: entry.toEntryBody(), proposed: entry.proposed);
}

/// A post's content granted to go to one endpoint as [postingAs].
typedef PostGrantForTests = GrantToPost Function(PostContent content);

/// A post of [text] to the trajectory's own conversation.
PostAction postOf(String text) =>
    PostAction(PostContent(text: PostText.parse(text)!));

/// A fetch of [path] on [origin], keeping [keep] of the body.
FetchAction fetchOf(
  Origin origin, {
  WebPath path = WebPath.root,
  BodyToKeep keep = BodyToKeep.text,
  Account? account,
}) => FetchAction(WebFetch(origin, path: path, keep: keep, account: account));

/// [requests], none a GET, as one proposal.
MakeWebRequestsAction webRequestsOf(List<ProposedRequest> requests) =>
    MakeWebRequestsAction(ChangingRequests.of(requests)!);

/// [steps] as a JSON path: a string a key, an int a position.
JsonPath jsonPathOf(List<Object> steps) => JsonPath([
  for (final step in steps)
    switch (step) {
      final String name => JsonKey(JsonFieldName.parse(name)!),
      final int index => JsonIndex.of(index)!,
      _ => throw ArgumentError.value(step, 'step'),
    },
]);

/// How the chat service's posts are read: every 4xx a refusal, the id at
/// `id`.
final chatReadingRule = CreationReadingRule.of(
  refusingStatuses: [
    for (var code = 400; code < 500; code++) RefusingStatus.parse(code)!,
  ],
  createdAt: jsonPathOf(['id']),
)!;

/// How the pinned-body service's posts are read: only 429 a refusal, a 2xx
/// `"ok": false` a refusal only for `channel_not_found`, the id at `ts`.
final pinnedReadingRule = CreationReadingRule.of(
  refusingStatuses: [RefusingStatus.parse(429)!],
  okField: OkField(
    jsonPathOf(['ok']),
    reason: ReasonField(
      jsonPathOf(['error']),
      refusedWhen: [SiteReason.parse('channel_not_found')!],
    ),
  ),
  createdAt: jsonPathOf(['ts']),
)!;

/// The channel, as each shape here pins it.
final _channel = PinName.parse('channel')!;

/// The address and reading of a post, as a shape's JSON writes them.
Map<String, Object?> _webRequests(
  String base,
  List<Map<String, Object?>> segments,
  CreationReadingRule response,
) => {
  'address': {
    'base': {'literal': base},
    'segments': segments,
  },
  'response': response.toJson(),
};

/// A text slot cut from [source], escaping nothing.
Map<String, Object?> _text(TextSource source) => {
  'text': {
    'escape': 'none',
    'maxLength': 4000,
    'nonEmpty': true,
    'source': source.wire,
  },
};

/// A shape of [platform] carried by the web driver, whose body is an object
/// of [fields].
PostShape _shapeOf({
  required String platform,
  required Map<String, Object?> webRequests,
  required Map<String, Object?> fields,
  required int maxRequestsPerPost,
}) => PostShape.fromJson(
  JsonValue.parse({
    'platform': platform,
    'driver': 'web-driver',
    'webRequests': webRequests,
    'escapeTables': {'none': <String, Object?>{}},
    'templates': {
      'message': {'object': fields},
    },
    'body': 'message',
    'maxRequestsPerPost': maxRequestsPerPost,
  }),
);

/// [content] granted under [shape] to the channel [pinned], drawn as
/// [bodies].
GrantToPost _granted(
  PostShape shape, {
  required String pinned,
  required ApprovedText content,
  required List<Map<String, Object?>> bodies,
  ApprovalCardSecrets? cardSecrets,
}) => GrantToPost.of(
  shape: shape,
  to: PostEndpoint.of(shape.platform, {_channel: pinned})!,
  asAccount: postingAs,
  trajectory: trajectoryForTests,
  content: content,
  drawn: DrawnPost.of(
    trajectory: trajectoryForTests,
    post: EntryId.parse('e1' * 32)!,
    bodies: [for (final body in bodies) JsonObject.of(body)],
  )!,
  cardSecrets: cardSecrets,
)!;

/// A post to a chat whose address pins the channel, each line of it one
/// request.
GrantToPost chatPostForTests(PostContent content) => _granted(
  _shapeOf(
    platform: 'chat',
    webRequests: _webRequests('https://chat.example/chats/', [
      {'pinned': 'channel'},
      {'literal': 'messages'},
    ], chatReadingRule),
    fields: {'text': _text(TextSource.post)},
    maxRequestsPerPost: 10,
  ),
  pinned: '1',
  content: content,
  bodies: [
    for (final line in content.text.value.split('\n')) {'text': line},
  ],
);

final _pinnedInBody = _webRequests('https://chat.example/api/', [
  {'literal': 'post'},
], pinnedReadingRule);

/// A post to a chat whose body pins the channel, the whole text as one
/// message.
GrantToPost pinnedPostForTests(PostContent content) => _granted(
  _shapeOf(
    platform: 'pinned',
    webRequests: _pinnedInBody,
    fields: {
      'channel': {'pinned': 'channel'},
      'text': _text(TextSource.post),
    },
    maxRequestsPerPost: 1,
  ),
  pinned: 'C1',
  content: content,
  bodies: [
    {'channel': 'C1', 'text': content.text.value},
  ],
);

/// The secrets every card here carries in its buttons.
final cardSecretsForTests = ApprovalCardSecrets.of(
  approve: ApprovalCardSecret.parse('5ec1' * 16)!,
  refuse: ApprovalCardSecret.parse('5ec2' * 16)!,
)!;

/// An approval card asking for [why], its buttons carrying
/// [cardSecretsForTests].
GrantToPost cardPostForTests(PostText why) {
  final whatItDoes = PostText.parse('reads one file')!;
  final change = PostText.parse('read notes.txt')!;
  return _granted(
    _shapeOf(
      platform: 'pinned',
      webRequests: _pinnedInBody,
      fields: {
        'channel': {'pinned': 'channel'},
        for (final source in TextSource.values)
          if (source != TextSource.post) source.wire: _text(source),
        for (final button in CardButton.values)
          button.wire: {'cardSecret': button.wire},
      },
      maxRequestsPerPost: 1,
    ),
    pinned: 'C1',
    content: ApprovalCardContent.showing(
      why: why,
      whatItDoes: whatItDoes,
      change: change,
    ),
    bodies: [
      {
        'channel': 'C1',
        'why': why.value,
        'whatItDoes': whatItDoes.value,
        'change': change.value,
        for (final button in CardButton.values)
          button.wire: {'cardSecret': button.wire},
      },
    ],
    cardSecrets: cardSecretsForTests,
  );
}

/// An approval card for a proposal denied earlier.
final cardAction = PostApprovalCardAction(
  deniedProposal: EntryId.parse('d2' * 32)!,
  why: PostText.parse('to answer the customer')!,
);

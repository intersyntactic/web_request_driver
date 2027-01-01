import 'dart:convert';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonValue;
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
/// [cardPostForTests] grants it, and a change to one as [changeAs] makes it;
/// anything else is denied. `proposed` is the proposal's entry id.
({Uint8List body, EntryId proposed}) decided(
  Action<Object> action, {
  RedirectRule rule = const FollowsNoRedirect(),
  ResponseBodyRule keeps = const KeepsWholeBody(),
  DenialReason? refused,
  ObjectId? previous,
  PostGrantForTests? postTo,
  CardChangeForTests changeAs = CardChangeForTests.putToTheMessage,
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
    (ChangeClosedApprovalCardAction(), null) => AllowedPost.of(
      changeAs.grant,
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

/// A place for a post's text, which its connector fills in.
const _textPlace = {
  'place': {'name': 'text', 'takes': 'text', 'mayBeLeftOut': false},
};

/// How a card's texts are written: escaping nothing.
const _asWritten = {'escape': 'none', 'maxLength': 4000};

/// The place of the changed message's id, in a body or an address.
const _changedMessage = {'changedMessage': <String, Object?>{}};

/// What a card says: [first], each field of what it does and of the change,
/// its label and then its value, and the agent's reason.
Map<String, Object?> _cardWords({List<Object?> first = const []}) => {
  'list': [
    ...first,
    for (final of in ['whatItDoes', 'change'])
      {
        'eachField': {
          'of': of,
          'show': [
            {'fieldLabel': <String, Object?>{}},
            {'fieldValue': _asWritten},
          ],
        },
      },
    {'why': _asWritten},
  ],
};

/// The shape of [platform] carried by the web driver as [webRequests], with
/// [kind] saying which kind of message it is and what is in it.
PostShape _shapeOf({
  required String platform,
  required Map<String, Object?> webRequests,
  required Map<String, Object?> kind,
}) => PostShape.fromJson(
  JsonValue.parse({
    'platform': platform,
    'driver': 'web-driver',
    'webRequests': webRequests,
    ...kind,
  }),
);

/// An ordinary post granted to the channel [pinned], its shape's body
/// [fields], each of [texts] one message.
GrantToPost _grantedPost({
  required String platform,
  required Map<String, Object?> webRequests,
  required Map<String, Object?> fields,
  required int maxRequestsPerPost,
  required String pinned,
  required List<String> texts,
}) => switch (_shapeOf(
  platform: platform,
  webRequests: webRequests,
  kind: {
    'post': {
      'body': {'object': fields},
      'maxRequestsPerPost': maxRequestsPerPost,
    },
  },
)) {
  final OrdinaryPostShape shape => OrdinaryPostGrant.of(
    shape: shape,
    to: PostEndpoint.of(shape.platform, {_channel: pinned})!,
    asAccount: postingAs,
    trajectory: trajectoryForTests,
    drawn: DrawnPost.of(
      trajectory: trajectoryForTests,
      drawingRequest: EntryId.parse('e1' * 32)!,
      contents: [
        for (final text in texts)
          MessageContents({PlaceName.parse('text')!: JsonValue.parse(text)}),
      ],
    )!,
  )!,
  final other => throw StateError('$other is not a post'),
};

/// A post to a chat whose address pins the channel, each line of it one
/// request.
GrantToPost chatPostForTests(PostContent content) => _grantedPost(
  platform: 'chat',
  webRequests: _webRequests('https://chat.example/chats/', [
    {'pinned': 'channel'},
    {'literal': 'messages'},
  ], chatReadingRule),
  fields: {'text': _textPlace},
  maxRequestsPerPost: 10,
  pinned: '1',
  texts: content.text.value.split('\n'),
);

final _pinnedInBody = _webRequests('https://chat.example/api/', [
  {'literal': 'post'},
], pinnedReadingRule);

/// A post to a chat whose body pins the channel, the whole text as one
/// message.
GrantToPost pinnedPostForTests(PostContent content) => _grantedPost(
  platform: 'pinned',
  webRequests: _pinnedInBody,
  fields: {
    'channel': {'pinned': 'channel'},
    'text': _textPlace,
  },
  maxRequestsPerPost: 1,
  pinned: 'C1',
  texts: [content.text.value],
);

/// The secrets every card here carries in its buttons.
final cardSecretsForTests = ApprovalCardSecrets.of(
  approve: ApprovalCardSecret.parse('5ec1' * 16)!,
  refuse: ApprovalCardSecret.parse('5ec2' * 16)!,
)!;

List<CardField> _field(String label, String value) => [
  CardField.of(CardLabel.parse(label)!, value)!,
];

/// An approval card asking for [why], its buttons carrying
/// [cardSecretsForTests].
ApprovalCardGrant cardPostForTests(PostText why) {
  final shape = switch (_shapeOf(
    platform: 'pinned',
    webRequests: _pinnedInBody,
    kind: {
      'approvalCard': {
        'escapeTables': {'none': <String, Object?>{}},
        'body': {
          'object': {
            'channel': {'pinned': 'channel'},
            'says': _cardWords(),
            for (final button in CardButton.values)
              button.wire: {'cardSecret': button.wire},
          },
        },
      },
    },
  )) {
    final ApprovalCardShape shape => shape,
    final other => throw StateError('$other is not a card'),
  };
  return switch (ApprovalCardGrant.of(
    shape: shape,
    to: PostEndpoint.of(shape.platform, {_channel: 'C1'})!,
    asAccount: postingAs,
    trajectory: trajectoryForTests,
    content: ApprovalCardContent.showing(
      why: why,
      whatItDoes: _field('Effect', 'reads one file'),
      change: _field('File', 'notes.txt'),
    )!,
    cardSecrets: cardSecretsForTests,
  )) {
    CardGranted(:final grant) => grant,
    CardNotGranted(:final why) => throw StateError('not granted: $why'),
  };
}

/// How a card posted as a message is changed once it is answered.
enum CardChangeForTests {
  /// As Teams does: a PUT to an address that ends in the message's id, where
  /// a 2xx alone says it was done.
  putToTheMessage(messageId: '1712345678901'),

  /// As Slack does: a POST that names the message in its body, where a 2xx's
  /// `ok` says whether it was done.
  postNamingTheMessage(messageId: '1712345678.000100');

  const CardChangeForTests({required this.messageId});

  /// The id the site gave the card when it was posted.
  final String messageId;

  Map<String, Object?> get _requests => switch (this) {
    putToTheMessage => {
      'method': 'put',
      ..._webRequests('https://chat.example/v3/', [
        {'literal': 'activities'},
        _changedMessage,
      ], chatReadingRule),
    },
    postNamingTheMessage => _webRequests('https://chat.example/api/', [
      {'literal': 'chat.update'},
    ], pinnedReadingRule),
  };

  /// The card [cardPostForTests] grants, changed to say Nick approved it.
  AnsweredCardGrant get grant {
    final card = cardPostForTests(cardAction.why);
    final shape = switch (_shapeOf(
      platform: 'pinned',
      webRequests: _requests,
      kind: {
        'answeredCard': {
          'escapeTables': {'none': <String, Object?>{}},
          'body': {
            'object': {
              'channel': {'pinned': 'channel'},
              if (this == postNamingTheMessage) 'ts': _changedMessage,
              'says': _cardWords(
                first: [
                  {'result': _asWritten},
                ],
              ),
            },
          },
        },
      },
    )) {
      final AnsweredCardShape shape => shape,
      final other => throw StateError('$other is not an answered card'),
    };
    return switch (AnsweredCardGrant.of(
      shape: shape,
      card: card,
      posted: PostedMessage.answering(
        card.to,
        ServerAssignedMessageId.parse(messageId)!,
      ),
      result: CardApproved(CardPersonName.of('Nick')!),
    )) {
      AnsweredCardGranted(:final grant) => grant,
      AnsweredCardNotGranted(:final why) => throw StateError(
        'not granted: $why',
      ),
    };
  }
}

/// The words of [noticeForTests].
const noticeSentence = 'A reply was refused.';

/// The flight director's leave to post a notice that something was refused,
/// answering [asked], through the driver named [driver].
RefusalNoticePermission noticeForTests(
  EntryId asked, {
  String driver = 'web-driver',
}) {
  final shape = switch (PostShape.fromJson(
    JsonValue.parse({
      'platform': 'pinned',
      'driver': driver,
      if (driver == 'web-driver')
        'webRequests': _pinnedInBody
      else
        'toConversation': {'pinned': 'channel'},
      'notice': {
        'body': {
          'object': {
            'channel': {'pinned': 'channel'},
            'text': {
              'sentence': {'escape': <String, Object?>{}, 'maxLength': 200},
            },
          },
        },
      },
    }),
  )) {
    final NoticeShape shape => shape,
    final other => throw StateError('$other is not a notice'),
  };
  return RefusalNoticePermission.of(
    asked: asked,
    grant: NoticeGrant.of(
      shape: shape,
      to: PostEndpoint.of(shape.platform, {_channel: 'C1'})!,
      asAccount: postingAs,
      trajectory: trajectoryForTests,
      notice: RefusalNotice(
        sentence: PostText.parse(noticeSentence)!,
        turn: TurnAfterRefusal.ends,
      ),
    )!,
    by: byRow,
    validUntil: DateTime.utc(2099),
  )!;
}

/// A change to a card proposed earlier, once it closed.
final changeCardAction = ChangeClosedApprovalCardAction(
  cardProposal: EntryId.parse('d3' * 32)!,
);

/// An approval card for a proposal denied earlier.
final cardAction = PostApprovalCardAction(
  deniedProposal: EntryId.parse('d2' * 32)!,
  why: PostText.parse('to answer the customer')!,
);

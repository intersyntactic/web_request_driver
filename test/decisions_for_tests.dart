import 'dart:convert';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, RuleName, TrajectoryId;
import 'package:is_pool_user_vocabulary/is_pool_user_vocabulary.dart' show Suit;
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

final _suit = Suit.parse('suit-1')!;

final trajectoryForTests = TrajectoryId.parse('a1' * 32)!;

/// The row these tests' grants name.
final byRow = AllowedByRow(
  RuleName.parse('web-for-tests')!,
  rules: EntryId.parse('c1' * 32)!,
);

/// The sign-in these tests' posts are granted as.
final postingAs = SignIn.parse('chat-for-tests')!;

/// The flight director's decision on a proposal of [action], made as it
/// makes one: the proposal read from the bytes the logbook stores, after
/// [previous], then decided. A fetch or web requests are granted [rule]
/// and [keeps], or refused with [refused] when given; a read is allowed to
/// the suit's file driver, and a post to the trajectory's conversation,
/// under a web address unless [postTo] says otherwise; anything else is
/// refused. `proposed` is the proposal's entry id.
({Uint8List body, EntryId proposed}) decided(
  Action<Object> action, {
  RedirectRule rule = const FollowsNoRedirect(),
  ResponseBodyRule keeps = const KeepsWholeBody(),
  DenialReason? refused,
  ObjectId? previous,
  PostEndpointWithWriter? postTo,
}) {
  final stored = utf8.encode(
    '${ActionProposedByAgentLoop.kind}\n${previous?.hex ?? '-'}\n'
    '${action.proposal(at: ProposedForTheModelCall.at(0))}',
  );
  final proposal = switch (ProposalToDecide.read(stored, (
    id: trajectoryForTests,
    suit: _suit,
    post: postTo ?? underWebAddressForTests,
  ))) {
    final ProposalToDecide p => p,
    NotAProposalToDecide(:final why) => fail('not a proposal: $why'),
  };
  const notHere = Refuse(RefusedByRules('not in these tests'));
  final decision = proposal.decided(
    validUntil: DateTime.utc(2099),
    blocked: {},
    modelDriverOf: (_) => fail('no model call in these tests'),
    onRead: (_) => const GrantRead(by: null),
    onWrite: (_) => notHere,
    onRun: (_) => notHere,
    onWebRequests: (_) => switch (refused) {
      final reason? => Refuse(reason),
      null => GrantWebRequests(
        ruleFor: (_) => (rule: rule, keeps: keeps, by: byRow),
      ),
    },
    onFetch: (_) => switch (refused) {
      final reason? => Refuse(reason),
      null => GrantFetch(rule: rule, keeps: keeps, by: byRow),
    },
    onModelCall: (_) => notHere,
    onPost: (_) => GrantPost(signIn: postingAs, by: byRow),
  );
  return (body: decision.toEntryBody(), proposed: proposal.id);
}

/// A post of [text] to the trajectory's own conversation.
PostAction postOf(String text) =>
    PostAction(PostContent(text: PostText.parse(text)!));

/// A fetch of [path] on [origin], keeping [keep] of the body.
FetchAction fetchOf(
  Origin origin, {
  WebPath path = WebPath.root,
  BodyToKeep keep = BodyToKeep.text,
  SignIn? signIn,
}) => FetchAction(WebFetch(origin, path: path, keep: keep, signIn: signIn));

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

/// The trajectory's own conversation, under a web address, posting each
/// line of a post as one request.
final underWebAddressForTests = UnderWebAddressWithWriter(
  PostsUnderWebAddress(
    AddressPrefix.of(
      Origin.parse('https://chat.example')!,
      PathPrefix.parse('/chats/1/')!,
    ),
  ),
  const _PostsEachLine(),
);

final class _PostsEachLine implements WritesPostRequests<PostsUnderWebAddress> {
  const _PostsEachLine();

  @override
  List<ProposedRequest> draw(
    PostsUnderWebAddress to,
    TrajectoryId trajectory,
    PostContent content,
  ) => [
    for (final line in content.text.value.split('\n'))
      ProposedRequest.change(
        to.prefix.origin,
        method: ChangingMethod.post,
        path: WebPath.parse('/chats/1/messages')!,
        body: RequestBody(line, ContentType.textPlain),
        keep: BodyToKeep.text,
      ),
  ];

  @override
  CreationReadingRule get readingRule => chatReadingRule;
}

/// A conversation that pins its channel in the body, such as Slack's, and a
/// writer that posts the whole text as one message.
final pinnedPostForTests = PinnedBodyWithWriter(
  PostsWithPinnedBodyFields.at(
    origin: Origin.parse('https://pinned.example')!,
    path: WebPath.parse('/api/post')!,
    pinned: PinnedBodyFields.pinning({
      BodyFieldName.parse('channel')!: 'C1',
    }, textField: BodyFieldName.parse('text')!)!,
  )!,
  const _PinnedWholeText(),
);

final class _PinnedWholeText implements WritesPinnedBodyPostRequests {
  const _PinnedWholeText();

  @override
  Set<({Origin origin, WebPath path})> get addresses => {
    (
      origin: Origin.parse('https://pinned.example')!,
      path: WebPath.parse('/api/post')!,
    ),
  };

  @override
  List<PostText> draw(
    PostsWithPinnedBodyFields to,
    TrajectoryId trajectory,
    PostContent content,
  ) => [content.text];

  @override
  CreationReadingRule get readingRule => pinnedReadingRule;
}

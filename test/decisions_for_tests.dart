import 'dart:convert';
import 'dart:typed_data';

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_pool_user_vocabulary/is_pool_user_vocabulary.dart' show Suit;
import 'package:is_shapes/is_shapes.dart' show EntryId, RuleName, TrajectoryId;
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

/// The airlock's decision on a proposal to run [program] on [input], made
/// as the airlock makes it: the proposal read from the bytes the logbook
/// stores, after [previous], then decided. A fetch or web requests are
/// granted [rule] and [keeps], or refused with [refused] when given; a read
/// is allowed to the suit's file driver, and a reply to the trajectory's
/// conversation, under a web address unless [replyTo] says otherwise;
/// anything else is refused. `proposed` is the proposal's entry id.
({Uint8List body, EntryId proposed}) decided<I, O extends Object>(
  Program<I, O> program,
  I input, {
  RedirectRule rule = const FollowsNoRedirect(),
  ResponseBodyRule keeps = const KeepsWholeBody(),
  DenialReason? refused,
  ObjectId? previous,
  ReplyEndpointWithWriter? replyTo,
}) {
  final stored = utf8.encode(
    '${ActionProposedByAgentLoop.kind}\n${previous?.hex ?? '-'}\n'
    '${program.proposal(input, at: ProposedForTheModelCall.at(0))}',
  );
  final proposal = switch (ProposalToDecide.read(stored, (
    id: trajectoryForTests,
    suit: _suit,
    reply:
        replyTo ??
        UnderWebAddressWithWriter(_replyEndpoint, const _PostsEachText()),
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
    onStart: (_) => notHere,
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
    onReply: (_) =>
        GrantReply(signIn: SignIn.parse('chat-for-tests')!, by: byRow),
  );
  return (body: decision.toEntryBody(), proposed: proposal.id);
}

/// The trajectory's own conversation, under a web address.
final _replyEndpoint = RepliesUnderWebAddress(
  AddressPrefix.of(
    Origin.parse('https://chat.example')!,
    PathPrefix.parse('/chats/1/')!,
  ),
);

/// Posts each line of a reply's text as one request under the endpoint,
/// keeping its answer as text.
final class _PostsEachText
    implements WritesReplyRequests<RepliesUnderWebAddress> {
  const _PostsEachText();

  @override
  List<ProposedRequest> draw(
    RepliesUnderWebAddress to,
    TrajectoryId trajectory,
    ReplyContent content,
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
  Outcome<ServerAssignedMessageId> posted(WebResponse response) =>
      const NothingRan('not read in these tests');
}

/// A conversation that pins its channel in the body, such as Slack's, and a
/// writer that posts each line of a reply.
final pinnedReplyForTests = PinnedBodyWithWriter(
  RepliesWithPinnedBodyFields.at(
    origin: Origin.parse('https://pinned.example')!,
    path: WebPath.parse('/api/post')!,
    pinned: PinnedBodyFields.pinning({
      BodyFieldName.parse('channel')!: 'C1',
    }, textField: BodyFieldName.parse('text')!)!,
  )!,
  const _PinnedEachLine(),
);

final class _PinnedEachLine implements WritesPinnedBodyReplyRequests {
  const _PinnedEachLine();

  @override
  Set<({Origin origin, WebPath path})> get addresses => {
    (
      origin: Origin.parse('https://pinned.example')!,
      path: WebPath.parse('/api/post')!,
    ),
  };

  @override
  List<ReplyText> draw(
    RepliesWithPinnedBodyFields to,
    TrajectoryId trajectory,
    ReplyContent content,
  ) => [ReplyText.parse(content.text.value)!];

  @override
  Outcome<ServerAssignedMessageId> posted(WebResponse response) =>
      const NothingRan('not read in these tests');
}

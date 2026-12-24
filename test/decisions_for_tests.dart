import 'dart:convert';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show FileDriver;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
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
/// the trajectory's conversation, under a web address unless [postTo] says
/// otherwise; anything else is denied. `proposed` is the proposal's entry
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
      (postTo ?? underWebAddressForTests)(content),
      by: byRow,
      validUntil: validUntil,
      reliedOn: reliedOn,
    ),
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

/// A post's content granted to go to one endpoint as [postingAs], drawn by
/// that endpoint's writer.
typedef PostGrantForTests = GrantToPostAsWebRequests Function(
  PostContent content,
);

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

/// The trajectory's own conversation, under a web address, posting each
/// line of a post as one request.
PostGrantForTests get underWebAddressForTests => (content) {
  final to = PostsUnderWebAddress(
    AddressPrefix.of(
      Origin.parse('https://chat.example')!,
      PathPrefix.parse('/chats/1/')!,
    ),
  );
  const writer = _PostsEachLine();
  return GrantToPostUnderWebAddress.of(
    to,
    asAccount: postingAs,
    drawn: writer.draw(to, trajectoryForTests, content),
    readingRule: writer.readingRule,
  )!;
};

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
        body: TextRequestBody.of(line, ContentType.textPlain)!,
        keep: BodyToKeep.text,
      ),
  ];

  @override
  CreationReadingRule get readingRule => chatReadingRule;
}

/// A conversation that pins its channel in the body, such as Slack's, and a
/// writer that posts the whole text as one message.
PostGrantForTests get pinnedPostForTests => (content) {
  final to = PostsWithPinnedBodyFields.at(
    origin: Origin.parse('https://pinned.example')!,
    path: WebPath.parse('/api/post')!,
    pinned: PinnedBodyFields.pinning({
      BodyFieldName.parse('channel')!: 'C1',
    }, textField: BodyFieldName.parse('text')!)!,
  )!;
  const writer = _PinnedWholeText();
  return GrantToPostWithPinnedBody.of(
    to,
    asAccount: postingAs,
    pieces: writer.draw(to, trajectoryForTests, content),
    readingRule: writer.readingRule,
  )!;
};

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

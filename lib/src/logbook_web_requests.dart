import 'dart:convert';

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        PostedMessage,
        PostedUnderWebAddress,
        ServerAssignedMessageId,
        encodePostedMessage;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart';
import 'package:is_driver_version_check/is_driver_version_check.dart'
    show TakeBody, TakeNonce;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_shapes/is_shapes.dart' show EntryId;
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart' show SignIn;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show UserId;
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';

import 'web_request_sender.dart' show neverThrowing;

/// A web action the airlock allowed the web driver, as its decision entry
/// holds it: exactly the granted requests, each bound to its redirect rule,
/// never the proposal's.
sealed class WebActionToTake {
  const WebActionToTake(this.proposed);

  /// The proposal the decision answers, which the outcome names.
  final EntryId proposed;

  /// Sends this action's requests through [web].
  Future<Outcome<WebOutput>> carryOut(CarriesOutWebRequests web);

  /// [entry] read as a web action allowed to the web driver. Null when it
  /// is not a decision, is a deny, or is an allow to another driver, all of
  /// which are ordinary; also null, with why given to [log], when it is a
  /// decision that can't be read, or a reply this driver doesn't send: one
  /// with a pinned body, one through another driver, or one under a web
  /// address as a sign-in not in [replyingAs]. Those are never taken, and
  /// the airlock ends them at their valid-until.
  ///
  /// [replyingAs] are the sign-ins whose service is read by the one rule a
  /// reply under a web address is read by: a 4xx posted nothing, and a 2xx
  /// posted the message its `created` field names. None by default, so a
  /// caller that names none takes no reply.
  static WebActionToTake? read(
    Entry entry, {
    Set<SignIn> replyingAs = const {},
    required void Function(String line) log,
  }) {
    if (entry.kind != Kind.airlockDecisionOnAction) return null;
    final ReadForDriver decided;
    try {
      decided = AirlockDecisionOnAction.readForDriver(
        entry.body,
        WebDriver.web,
      );
    } on FormatException catch (e) {
      log('decision ${entry.id.hex}: unreadable: ${e.message}');
      return null;
    }
    switch (decided) {
      case NotForThisDriver():
        return null;
      case ForThisDriver(:final entry, :final allow):
        switch (allow) {
          case AllowedFetch(:final granted):
            return FetchToTake(entry.proposed, granted.request);
          case AllowedWebRequests(:final granted):
            return WebRequestsToTake(entry.proposed, [
              for (final r in granted.requests) r.request,
            ]);
          case AllowedReply(:final granted):
            switch (granted) {
              // Sent as a sign-in that doesn't declare the rule, its answers
              // could be misread as a refusal and the reply sent twice.
              case GrantedReplyUnderWebAddress(:final asSignIn)
                  when !replyingAs.contains(asSignIn):
                log(
                  'decision ${entry.proposed.hex}: a reply as $asSignIn, not '
                  'taken: it is not one of the sign-ins this driver replies '
                  'as',
                );
                return null;
              case GrantedReplyUnderWebAddress():
                return ReplyToTake(entry.proposed, granted);
              // A pinned-body service such as Slack answers 200 with ok:false
              // both for a refused message and, with internal_error, for one
              // that may have posted; no field read can tell them apart.
              case GrantedReplyWithPinnedBody():
                log(
                  'decision ${entry.proposed.hex}: a pinned-body reply, not '
                  'taken: its answer can\'t be read safely yet',
                );
                return null;
              case GrantedReplyThroughDriver():
                log(
                  'decision ${entry.proposed.hex}: a reply sent through a '
                  'driver, which the web driver doesn\'t send',
                );
                return null;
            }
          case AllowedRead() ||
              AllowedReadBytes() ||
              AllowedWrite() ||
              AllowedStart() ||
              AllowedModelCall():
            log(
              'decision ${entry.proposed.hex}: an allow to the web driver '
              'that is not a web action',
            );
            return null;
        }
    }
  }
}

/// A fetch: one GET.
final class FetchToTake extends WebActionToTake {
  const FetchToTake(super.proposed, this.request);

  final GrantedRequest request;

  @override
  Future<Outcome<WebOutput>> carryOut(CarriesOutWebRequests web) async =>
      _mapped(await web.carryOutWebRequest(request), Fetched.new);
}

/// Requests that change something, sent in order ([sendInOrder]).
final class WebRequestsToTake extends WebActionToTake {
  WebRequestsToTake(super.proposed, List<GrantedRequest> requests)
    : requests = List.unmodifiable(requests);

  final List<GrantedRequest> requests;

  @override
  Future<Outcome<WebOutput>> carryOut(CarriesOutWebRequests web) async =>
      _mapped(await sendInOrder(web, requests), SentInOrder.new);
}

/// A reply under its conversation's web address, such as Teams': exactly
/// the granted requests, sent in order, each read back as the message it
/// posted ([postInOrder]).
final class ReplyToTake extends WebActionToTake {
  const ReplyToTake(super.proposed, this.granted);

  final GrantedReplyUnderWebAddress granted;

  @override
  Future<Outcome<WebOutput>> carryOut(CarriesOutWebRequests web) async =>
      _mapped(await postInOrder(web, granted), Replied.new);
}

/// What a [WebActionToTake] gave back, written by its own program's codec.
sealed class WebOutput {
  const WebOutput();

  /// As the outcome entry holds it.
  Object? toJson();
}

/// A fetch's one response, as `fetch` writes it.
final class Fetched extends WebOutput {
  const Fetched(this.response);

  final WebResponse response;

  @override
  Object? toJson() => encodeWebResponse(response);
}

/// Each response, in order, as `make-web-requests` writes them.
final class SentInOrder extends WebOutput {
  SentInOrder(List<WebResponse> responses)
    : responses = List.unmodifiable(responses);

  final List<WebResponse> responses;

  @override
  Object? toJson() => [for (final r in responses) encodeWebResponse(r)];
}

/// Each message a reply posted, in order, as `reply-to-own-conversation`
/// writes them.
final class Replied extends WebOutput {
  Replied(List<PostedMessage> posted) : posted = List.unmodifiable(posted);

  final List<PostedMessage> posted;

  @override
  Object? toJson() => [for (final m in posted) encodePostedMessage(m)];
}

Outcome<B> _mapped<A extends Object, B extends Object>(
  Outcome<A> outcome,
  B Function(A output) to,
) => switch (outcome) {
  Ran(:final output) => Ran(to(output)),
  NothingRan() => outcome,
  StoppedPartway(:final why, :final done) => StoppedPartway(
    why: why,
    done: done == null ? null : to(done),
  ),
};

/// Exactly [requests], in order, through [web], stopping at the first that
/// doesn't succeed: [NothingRan] when the first sent nothing, and otherwise
/// [StoppedPartway] with every response so far, the one it stopped at
/// included when there was one. A 3xx not followed, a 4xx and a 5xx all
/// stop it, since what comes after may depend on it.
Future<Outcome<List<WebResponse>>> sendInOrder(
  CarriesOutWebRequests web,
  List<GrantedRequest> requests,
) async {
  final responses = <WebResponse>[];
  for (final request in requests) {
    final at = 'request ${responses.length + 1} of ${requests.length}';
    switch (await web.carryOutWebRequest(request)) {
      case NothingRan(:final why) when responses.isEmpty:
        return NothingRan('$at: $why');
      case NothingRan(:final why):
        return StoppedPartway(why: '$at: $why', done: responses);
      // Nothing known of the first request stays unknown: an empty list
      // would say it is known that nothing came back.
      case StoppedPartway(:final why, done: null):
        return StoppedPartway(
          why: '$at went out with no response: $why',
          done: responses.isEmpty ? null : responses,
        );
      case StoppedPartway(:final why, done: final response?):
        return StoppedPartway(why: '$at: $why', done: [...responses, response]);
      case Ran(output: final SuccessfulResponse response):
        responses.add(response);
      case Ran(output: final UnsuccessfulResponse response):
        return StoppedPartway(
          why: '$at: ${response.status} ${response.refusedBecause ?? ''}'
              .trimRight(),
          done: [...responses, response],
        );
      case Ran(output: final RedirectNotFollowedResponse response):
        return StoppedPartway(
          why: '$at: ${response.status} not followed',
          done: [...responses, response],
        );
    }
  }
  return Ran(responses);
}

/// [reply]'s requests, in order, through [web], each read as the message it
/// posted by the id its sign-in's `created` field reads from a 2xx. It
/// stops at the first request not known to have posted, or whose answer
/// didn't read in full, though its id did. [NothingRan] only
/// while none has posted and the stop says nothing did: nothing was sent,
/// or a 4xx refused it. Any other stop is [StoppedPartway], whose `done`
/// holds only the messages known to have posted, null when there are none,
/// since an empty list would say it is known that nothing posted.
Future<Outcome<List<PostedMessage>>> postInOrder(
  CarriesOutWebRequests web,
  GrantedReplyUnderWebAddress reply,
) async {
  final posted = <PostedMessage>[];
  final requests = reply.requests;
  Outcome<List<PostedMessage>> stopped(String why) =>
      StoppedPartway(why: why, done: posted.isEmpty ? null : [...posted]);
  for (final request in requests) {
    final at = 'message ${posted.length + 1} of ${requests.length}';
    switch (await web.carryOutWebRequest(request)) {
      case NothingRan(:final why) when posted.isEmpty:
        return NothingRan('$at: $why');
      case NothingRan(:final why):
        return stopped('$at: $why');
      // A 2xx whose body then failed to keep posted all the same: its id
      // was read before the keep failed. An id read across a byte that
      // isn't UTF-8 holds U+FFFD, which no message id parses, so only a
      // clean id is counted. The rest of the reply is still not sent.
      case StoppedPartway(
        :final why,
        done: SuccessfulResponse(:final status, created: final created?),
      ):
        final id = ServerAssignedMessageId.parse(created.value);
        if (id == null) {
          return stopped(
            '$at answered $status with id ${created.value}, which is no '
            'message id, and its body didn\'t read; it may have posted: $why',
          );
        }
        posted.add(PostedUnderWebAddress.answering(reply.to, id));
        return stopped(
          '$at posted as ${created.value}, but its body didn\'t read: $why',
        );
      case StoppedPartway(:final why):
        return stopped('$at: $why; it may have posted');
      case Ran(output: SuccessfulResponse(:final status, created: null)):
        return stopped(
          '$at answered $status with no message id; it may have posted',
        );
      case Ran(output: SuccessfulResponse(:final status, created: final c?)):
        final id = ServerAssignedMessageId.parse(c.value);
        if (id == null) {
          return stopped(
            '$at answered $status with id ${c.value}, which is no message '
            'id; it may have posted',
          );
        }
        posted.add(PostedUnderWebAddress.answering(reply.to, id));
      case Ran(
        output: UnsuccessfulResponse(:final status, :final refusedBecause),
      ):
        final why = '$at: $status ${refusedBecause ?? ''}'.trimRight();
        final refused = status.code >= 400 && status.code < 500;
        if (refused && posted.isEmpty) return NothingRan(why);
        return stopped(refused ? why : '$why; it may have posted');
      case Ran(output: RedirectNotFollowedResponse(:final status)):
        return stopped('$at: $status not followed; it may have posted');
    }
  }
  return Ran(posted);
}

/// The decision, take, serving and outcome entries of one web driver
/// process: [run] of the web driver's one unit, running as [user].
final class WebRequestTakeEntries
    implements ReadsAndWritesTakeEntries<WebActionToTake, WebOutput> {
  /// [log] gets why a decision couldn't be read, or wasn't taken. A reply
  /// under a web address is taken only as one of [replyingAs] (see
  /// [WebActionToTake.read]).
  WebRequestTakeEntries(
    UnitRun run,
    this.user,
    void Function(String line) log, {
    Set<SignIn> replyingAs = const {},
  }) : _replyingAs = Set.unmodifiable(replyingAs),
       _log = neverThrowing(log),
       _serving = OtherDriverProcessServing.of(
         WebDriver.web.name,
         run,
       )!; // the web driver is no program driver

  final OtherDriverProcessServing _serving;

  /// The user this process runs as, which every take names.
  final UserId user;

  final Set<SignIn> _replyingAs;

  final void Function(String line) _log;

  @override
  EntryToWrite get serving =>
      (kind: Kind.driverProcessServing, body: _serving.toEntryBody());

  @override
  Set<Kind> get kinds => {
    Kind.airlockDecisionOnAction,
    Kind.take,
    Kind.outcomeOfProposedAction,
  };

  @override
  WebActionToTake? allowed(Entry entry) =>
      WebActionToTake.read(entry, replyingAs: _replyingAs, log: _log);

  /// Never: a GET is not assumed safe to send twice, so an earlier
  /// process's unfinished take is recorded as one that may have run.
  @override
  bool onlyReads(WebActionToTake action) => false;

  @override
  EntryToWrite take(TakeNonce nonce) =>
      (kind: Kind.take, body: TakeBody(user, nonce).encode());

  @override
  ({bool byThisUnit, TakeNonce nonce})? readTake(Entry entry) {
    if (entry.kind != Kind.take) return null;
    final take = TakeBody.parse(entry.body);
    if (take == null) return null;
    return (byThisUnit: take.user == user, nonce: take.nonce);
  }

  @override
  EntryToWrite outcome(WebActionToTake action, Outcome<WebOutput> outcome) => (
    kind: Kind.outcomeOfProposedAction,
    body: utf8.encode(
      jsonEncode(
        outcomeOfProposedActionToJson(
          action.proposed,
          outcome.toJson((output) => output.toJson()),
        ),
      ),
    ),
  );
}

/// The take loop that carries out every web action the airlock allows the
/// web driver, through [web].
DriverUnitTakeLoop<WebActionToTake, WebOutput> takeLoopOfAllowedWebActions({
  required WebRequestTakeEntries entries,
  required SubscribesToEntries subscribe,
  required WritesEntry write,
  required CarriesOutWebRequests web,
  void Function(TakeLoopProblem problem) onProblem = writeProblemToStderr,
}) => DriverUnitTakeLoop(
  entries: entries,
  subscribe: subscribe,
  write: write,
  perform: (action) => action.carryOut(web),
  onProblem: onProblem,
);

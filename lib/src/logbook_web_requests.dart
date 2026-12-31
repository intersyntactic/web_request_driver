import 'dart:convert';

import 'package:checked_json/checked_json.dart'
    show replaceNonInterchangeCharacters;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        PostBodiesToConversation,
        PostSending,
        PostSentAsWebRequests,
        PostedMessage,
        encodePostedMessage;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart';
import 'package:is_driver_vocabulary/is_driver_vocabulary.dart' show WebDriver;
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show Kind, TakeBody, TakeNonce, UserId;
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show EntryId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';

import 'suit_files.dart';
import 'web_request_sender.dart' show WebRequestSender, neverThrowing;

/// A web action the flight director allowed the web driver, as its
/// decision entry holds it: exactly the granted requests, each bound to its
/// redirect rule, never the proposal's.
sealed class WebActionToTake {
  const WebActionToTake(this.asked);

  /// The entry the decision answers, which the outcome names: the proposal of
  /// the action, or for a notice of a refusal the entry that asked for one.
  final EntryId asked;

  /// Sends this action's requests through [web].
  Future<Outcome<WebOutput>> carryOut(CarriesOutWebRequests web);

  /// Every request this action may send.
  List<GrantedRequest> get requests;

  /// [entry] read as a web action allowed to the web driver. Null when it
  /// is not a decision, is a deny, or is an allow to another driver, all of
  /// which are ordinary; also null, with why given to [log], when it is a
  /// decision that can't be read. Those are never taken, and the flight
  /// director ends them at their valid-until.
  static WebActionToTake? read(
    Entry entry, {
    required void Function(String line) log,
  }) {
    if (entry.kind != Kind.flightDirectorDecisionOnAction) return null;
    final ReadForDriver decided;
    final RefusalNoticePermission? notice;
    try {
      decided = FlightDirectorDecisionOnAction.readForDriver(
        entry.body,
        WebDriver.web,
      );
      notice = switch (decided) {
        NotForThisDriver() => RefusalNoticePermission.readForDriver(
          entry.body,
          WebDriver.web,
        ),
        ForThisDriver() => null,
      };
    } on FormatException catch (e) {
      log('decision ${entry.id.hex}: unreadable: ${e.message}');
      return null;
    }
    switch (decided) {
      case NotForThisDriver():
        return switch (notice) {
          null => null,
          RefusalNoticePermission(:final asked, :final grant) => _post(
            asked,
            grant.sending,
            log: log,
          ),
        };
      case ForThisDriver(:final entry, :final allow):
        switch (allow) {
          case AllowedFetch(:final granted):
            return FetchToTake(entry.proposed, granted.request);
          case AllowedWebRequests(:final granted):
            return WebRequestsToTake(entry.proposed, [
              for (final r in granted.requests) r.request,
            ]);
          case AllowedPost(:final granted):
            return _post(entry.proposed, granted.sending, log: log);
          case AllowedRead() ||
              AllowedReadBytes() ||
              AllowedWrite() ||
              AllowedRun() ||
              AllowedModelCall():
            log(
              'decision ${entry.proposed.hex}: an allow to the web driver '
              'that is not a web action',
            );
            return null;
        }
    }
  }

  /// The post the decision answering [asked] lets out as [sending]; null, with
  /// why given to [log], when it isn't web requests.
  static WebActionToTake? _post(
    EntryId asked,
    PostSending sending, {
    required void Function(String line) log,
  }) {
    switch (sending) {
      case final PostSentAsWebRequests sending:
        return PostToTake(asked, sending);
      case PostBodiesToConversation():
        log(
          'decision ${asked.hex}: a post to the web driver '
          'that is not web requests',
        );
        return null;
    }
  }
}

/// A fetch: one GET.
final class FetchToTake extends WebActionToTake {
  const FetchToTake(super.asked, this.request);

  final GrantedRequest request;

  @override
  List<GrantedRequest> get requests => [request];

  @override
  Future<Outcome<WebOutput>> carryOut(CarriesOutWebRequests web) async =>
      _mapped(await web.carryOutWebRequest(request), Fetched.new);
}

/// Requests that change something, sent in order ([sendInOrder]).
final class WebRequestsToTake extends WebActionToTake {
  WebRequestsToTake(super.asked, List<GrantedRequest> requests)
    : requests = List.unmodifiable(requests);

  @override
  final List<GrantedRequest> requests;

  @override
  Future<Outcome<WebOutput>> carryOut(CarriesOutWebRequests web) async =>
      _mapped(await sendInOrder(web, requests), SentInOrder.new);
}

/// A post into the trajectory's own conversation, or our own notice there
/// that something was refused: exactly the granted
/// requests, sent in order, read back as the messages they posted by the
/// shape's own reading rule ([postInOrder]).
final class PostToTake extends WebActionToTake {
  const PostToTake(super.asked, this.sending);

  final PostSentAsWebRequests sending;

  @override
  List<GrantedRequest> get requests => sending.requests;

  @override
  Future<Outcome<WebOutput>> carryOut(CarriesOutWebRequests web) async =>
      _mapped(await postInOrder(web, sending), Posted.new);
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

/// Each message a post posted, in order, as `post-to-own-conversation`
/// writes them.
final class Posted extends WebOutput {
  Posted(List<PostedMessage> posted) : posted = List.unmodifiable(posted);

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
  StoppedPartway(:final why, :final done, :final whatWouldFixIt) =>
    StoppedPartway(
      why: why,
      done: done == null ? null : to(done),
      whatWouldFixIt: whatWouldFixIt,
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
      case NothingRan(:final why, :final whatWouldFixIt) when responses.isEmpty:
        return NothingRan('$at: $why', whatWouldFixIt: whatWouldFixIt);
      case NothingRan(:final why, :final whatWouldFixIt):
        return StoppedPartway(
          why: '$at: $why',
          done: responses,
          whatWouldFixIt: whatWouldFixIt,
        );
      // Nothing known of the first request stays unknown: an empty list
      // would say it is known that nothing came back.
      case StoppedPartway(:final why, done: null, :final whatWouldFixIt):
        return StoppedPartway(
          why: '$at went out with no response: $why',
          done: responses.isEmpty ? null : responses,
          whatWouldFixIt: whatWouldFixIt,
        );
      case StoppedPartway(
        :final why,
        done: final response?,
        :final whatWouldFixIt,
      ):
        return StoppedPartway(
          why: '$at: $why',
          done: [...responses, response],
          whatWouldFixIt: whatWouldFixIt,
        );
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

/// [post]'s requests, in order, through [web], read as the messages they
/// posted by the grant's own reading. It stops at the first request not
/// read as a message the grant takes, since what comes after may depend on
/// it; the requests not sent are named in the outcome. A stop with no
/// message known to have posted has `done` null, since an empty list would
/// say it is known that none did.
Future<Outcome<List<PostedMessage>>> postInOrder(
  CarriesOutWebRequests web,
  PostSentAsWebRequests post,
) async {
  final sent = <Outcome<WebResponse>>[];
  for (final request in post.requests) {
    final outcome = await web.carryOutWebRequest(request);
    sent.add(outcome);
    final posted = switch (post.outcomeOf(sent)) {
      Ran(:final output) => output.length,
      StoppedPartway(:final done) => done?.length ?? 0,
      NothingRan() => 0,
    };
    final created = post.readingRule.outcomeOf([outcome]) is Ran;
    if (!created || posted != sent.length) break;
  }
  return switch (post.outcomeOf(sent)) {
    StoppedPartway(:final why, done: [], :final whatWouldFixIt) =>
      StoppedPartway(why: why, done: null, whatWouldFixIt: whatWouldFixIt),
    final outcome && (Ran() || NothingRan() || StoppedPartway()) => outcome,
  };
}

/// The decision, take, serving and outcome entries of one web driver
/// process: [run] of the web driver's one unit, running as [user].
final class WebRequestTakeEntries
    implements ReadsAndWritesTakeEntries<WebActionToTake, WebOutput> {
  /// [log] gets why a decision couldn't be read or wasn't taken, and why
  /// an outcome couldn't be recorded as it was.
  WebRequestTakeEntries(UnitRun run, this.user, void Function(String line) log)
    : _log = neverThrowing(log),
      _serving = OtherDriverProcessServing.of(
        WebDriver.web.name,
        run,
      )!; // the web driver is no program driver

  final OtherDriverProcessServing _serving;

  /// The user this process runs as, which every take names.
  final UserId user;

  final void Function(String line) _log;

  @override
  EntryToWrite get serving =>
      (kind: Kind.driverProcessServing, body: _serving.toEntryBody());

  @override
  Set<Kind> get kinds => {
    Kind.flightDirectorDecisionOnAction,
    Kind.take,
    Kind.outcomeOfProposedAction,
  };

  @override
  WebActionToTake? allowed(Entry entry) =>
      WebActionToTake.read(entry, log: _log);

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
          action.asked,
          recordable(outcome, (output) => output.toJson(), _log),
        ),
      ),
    ),
  );
}

/// [outcome] as JSON, or, when it holds what JSON can't (text the driver
/// failed to clean), one that can always be written: a [NothingRan] with
/// its why cleaned, still safe to retry, and anything else a
/// [StoppedPartway] saying it couldn't be recorded, never claiming nothing
/// ran.
Object? recordable<O extends Object>(
  Outcome<O> outcome,
  Object? Function(O output) outputToJson,
  void Function(String line) log,
) {
  try {
    return outcome.toJson(outputToJson).toJson();
  } on FormatException catch (e) {
    final why = replaceNonInterchangeCharacters(e.message);
    log('outcome not recordable as it was: $why');
    final Outcome<O> recordable = switch (outcome) {
      NothingRan(why: final nothing, :final whatWouldFixIt) => NothingRan(
        replaceNonInterchangeCharacters(nothing),
        whatWouldFixIt: whatWouldFixIt,
      ),
      Ran() || StoppedPartway() => StoppedPartway<O>(
        why: 'its outcome could not be recorded: $why',
        done: null,
      ),
    };
    return recordable.toJson(outputToJson).toJson();
  }
}

/// Holds the suit folders a web action's requests use before its take is
/// sent. The logbook refuses a take once the allow's trajectory has closed,
/// and a closed trajectory stays closed, so a take that lands shows the
/// folders held are the trajectory's own, not ones made again under the
/// same paths for its suit's next trajectory. A folder that can't be held
/// is a refusal.
final class HoldsWebActionFolders
    implements PreparesTakes<WebActionToTake, HeldSuitFolders> {
  const HoldsWebActionFolders(this.web);

  final WebRequestSender web;

  @override
  Future<Preparation<HeldSuitFolders>> prepare(WebActionToTake action) async =>
      switch (web.holdFoldersFor(action.requests)) {
        FoldersHeld(:final folders) => Ready(folders),
        FoldersNotHeld(:final why) => Refuse(why),
      };

  @override
  Future<void> release(HeldSuitFolders prepared) async => prepared.release();
}

/// The take loop that carries out every web action the flight director
/// allows the web driver, through [web], with the folders each action uses
/// held from before its take ([HoldsWebActionFolders]).
PreparingDriverUnitTakeLoop<WebActionToTake, WebOutput, HeldSuitFolders>
takeLoopOfAllowedWebActions({
  required WebRequestTakeEntries entries,
  required SubscribesToEntries subscribe,
  required WritesEntry write,
  required WebRequestSender web,
  void Function(TakeLoopProblem problem) onProblem = writeProblemToStderr,
}) => PreparingDriverUnitTakeLoop(
  entries: entries,
  subscribe: subscribe,
  write: write,
  preparer: HoldsWebActionFolders(web),
  perform: (action, taken) => switch (taken) {
    ThisProcessTook(:final prepared) => action.carryOut(web.holding(prepared)),
    // The loop reruns only what reads, and no web action is taken as one.
    EarlierProcessTook() => throw StateError(
      'the web driver reruns no action another process took',
    ),
  },
  onProblem: onProblem,
);

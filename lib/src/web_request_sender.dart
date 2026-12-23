import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart'
    show JsonValue, replaceNonInterchangeCharacters;
import 'package:crypto/crypto.dart' as crypto;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';

import 'body_programs.dart';
import 'credential.dart';
import 'web_request_driver.dart';

/// Carries out granted web requests under named accounts. It holds each
/// account's secret, so it runs only in the driver's own process; both the
/// socket ([WebRequestDriver]) and the logbook's take loop hand it what
/// the flight director granted.
final class WebRequestSender implements CarriesOutWebRequests {
  /// Sends under [accounts]. [http], [now] and [log] are `dart:io`'s, the
  /// clock's and silence by default. [readers] cut windows of a fetched
  /// body's text and [builders] build a body's bytes, each under the
  /// program release a grant names; a grant naming one this driver doesn't
  /// have is refused before anything is sent.
  WebRequestSender(
    Map<Account, Credential> accounts, {
    HttpCall? http,
    DateTime Function()? now,
    void Function(String line)? log,
    Map<ProgramRelease, ReadsBodyText> readers = const {},
    Map<ProgramRelease, BuildsBodyBytes> builders = const {},
    this.maxBodyBytes = defaultMaxBodyBytes,
  }) : _accounts = Map.unmodifiable(accounts),
       _http = http ?? httpCall,
       _now = now ?? DateTime.now,
       _log = neverThrowing(log ?? _silent),
       _readers = Map.unmodifiable(readers),
       _builders = Map.unmodifiable(builders);

  final Map<Account, Credential> _accounts;
  final HttpCall _http;
  final DateTime Function() _now;
  final Map<ProgramRelease, ReadsBodyText> _readers;
  final Map<ProgramRelease, BuildsBodyBytes> _builders;

  /// The largest body read from a site. A body kept for the logbook that is
  /// larger is [StoppedPartway].
  final int maxBodyBytes;

  static const defaultMaxBodyBytes = 16 * 1024 * 1024;

  /// A token response is a few hundred bytes; anything near this is not one.
  static const _maxTokenBytes = 64 * 1024;

  /// For whoever runs the driver, not the logbook: one line per 2xx (site,
  /// status, created id), and a refusal's reason when only its body says
  /// it, from a non-2xx response or a token the account service would not issue.
  final void Function(String line) _log;

  static void _silent(String _) {}

  /// Enough of a body to say why; an error page can run to megabytes.
  static String _clip(String body) =>
      body.length <= 2000 ? body : '${body.substring(0, 2000)}…';

  /// Each account's token, once issued. Only an issued token is kept, so a
  /// fetch that failed is never what a later request finds.
  final _tokens = <Account, _Token>{};

  /// A token fetch under way, shared by concurrent web requests so a burst
  /// asks for one token, not many; gone once it completes, however it does.
  final _fetching = <Account, Future<_Token>>{};

  @override
  Future<Outcome<WebResponse>> carryOutWebRequest(GrantedRequest request) =>
      _carryOutAnswering(request);

  /// [_carryOut], or for an error it did not foresee, a stop whose effect
  /// is unknown. Only the error's type is logged: its message can hold a
  /// header's value, the account's among them.
  Future<Outcome<WebResponse>> _carryOutAnswering(
    GrantedRequest granted,
  ) async {
    try {
      return await _carryOut(granted);
    } on Object catch (e, stack) {
      _log('failed carrying out a request: ${e.runtimeType}\n$stack');
      return StoppedPartway(
        why: 'the driver failed: ${e.runtimeType}',
        done: null,
      );
    }
  }

  Future<Outcome<WebResponse>> _carryOut(GrantedRequest granted) async {
    final request = granted.proposed;
    if (granted.savesToFile != null) {
      return const NothingRan('this driver saves no files');
    }
    final window = request.readAs;
    ReadsBodyText? reader;
    if (granted.readsText case final reading?) {
      if (window == null) {
        return const NothingRan('a grant to read text with no window');
      }
      reader = _readers[reading.reader];
      if (reader == null) {
        return NothingRan('this driver has no reader ${reading.reader}');
      }
    }
    final SentBody? body;
    final BuiltBody? built;
    switch (_body(granted)) {
      case _BodyRefused(:final why):
        return NothingRan(why);
      case _BodyReady(:final sent, :final record):
        body = sent;
        built = record;
    }
    final url = _url(request);
    if (url == null) return NothingRan('path leaves ${request.origin}');
    final account = request.account;
    final credential = account == null ? null : _accounts[account];
    if (account != null && credential == null) {
      return NothingRan('no account $account');
    }
    // The flight director decides who may go where by name alone; only here is it
    // known that a secret would ride along to a site that never issued it.
    if (credential != null && !credential.origins.contains(request.origin)) {
      return NothingRan('$account is not for ${request.origin}');
    }
    if (credential != null &&
        !credential.reaches(request.origin, request.path)) {
      return NothingRan(
        '$account reaches only ${_pins(credential, request.origin)} '
        'on ${request.origin}',
      );
    }

    String? authorization;
    if (credential != null) {
      try {
        authorization = await _authorization(account!, credential);
      } on _TokenRefused catch (e) {
        return NothingRan('$account: $e');
      } on Object catch (e, stack) {
        // Before the request itself, so nothing of it was sent. Only the
        // type is logged, as in _carryOutAnswering.
        _log('failed getting a token: ${e.runtimeType}\n$stack');
        return NothingRan('$account: token: failed (${e.runtimeType})');
      }
    }

    final method = request.method;
    // Every site the request reached, for the log and the response: a site
    // only, since a path can carry a token however it is encoded.
    final redirects = <Origin>[];
    var at = request.origin;
    // A host fetched without the account is not one the account describes,
    // and its error can repeat the signed address it was sent, token and
    // all, so nothing of its body is read or logged.
    var withoutAccount = false;
    final changing = method.changing;
    OutgoingRequest send = changing == null
        ? OutgoingGet(url, authorization: authorization)
        : OutgoingChange(
            changing,
            url,
            authorization: authorization,
            body: body,
          );
    // From here on the request has gone out, so a stop is partway. Its
    // done is null: before an answer nothing is known, and after a
    // followed redirect, which only a GET makes, nothing was changed.
    // The 3xx that sent the request to [at], once a redirect is followed.
    RedirectStatus? redirectedBy;
    while (true) {
      final HttpResult r;
      try {
        r = await _http(send, maxBodyBytes);
      } on NothingSent catch (e) {
        // Before a redirect it is the request itself that never left, so
        // it is safe to try again.
        if (redirectedBy == null) {
          _log('${method.http} $at: nothing sent: $e');
          return NothingRan('$e');
        }
        switch (e) {
          case NotPublicAddressRefused():
            _log('${method.http} $at: hop refused, no public address');
            return Ran(
              RedirectNotFollowedResponse(
                redirectedBy,
                HopRefused(WhyHopRefused.notPublicAddress, to: at),
                redirects: redirects.sublist(0, redirects.length - 1),
              ),
            );
          // The request before the hop was sent and answered.
          case NotConnected():
            _log('${method.http} $at: $e');
            return StoppedPartway(why: '$e', done: null);
        }
      } on IOException catch (e) {
        _log('${method.http} $at: ${_failure(e)}');
        return StoppedPartway(why: '$at: ${_failure(e)}', done: null);
      } on TimeoutException {
        return StoppedPartway(why: '$at: timed out', done: null);
      }
      final status = ResponseStatus.parse(r.status);
      switch (status) {
        case null:
          return StoppedPartway(
            why: '$at answered ${r.status}, not an HTTP status',
            done: null,
          );
        case SuccessfulStatus() when window != null && reader != null:
          return _cutFromBody(
            request,
            window,
            reader,
            at,
            status,
            r.body,
            redirects,
          );
        case SuccessfulStatus():
          return _successful(
            request,
            granted.keeps,
            at,
            status,
            r.body,
            redirects,
            withoutAccount: withoutAccount,
            built: built,
          );
        case UnsuccessfulStatus():
          return _unsuccessful(
            request,
            status,
            r.body,
            redirects,
            withoutAccount: withoutAccount,
            built: built,
          );
        case RedirectStatus():
          final decision = switch (r.location) {
            null => const NoHop(WhyNoHop.noLocation),
            final location => _decide(
              granted,
              credential,
              send.url.resolveUri(location),
              redirects.length,
            ),
          };
          switch (decision) {
            case RedirectNotFollowed():
              return Ran(
                RedirectNotFollowedResponse(
                  status,
                  decision,
                  redirects: redirects,
                  builtBody: built,
                ),
              );
            case FollowRedirect(:final fetch, :final goesAsAccount):
              redirects.add(fetch.site);
              at = fetch.site;
              redirectedBy = status;
              withoutAccount = !goesAsAccount;
              send = OutgoingGet(
                fetch.uri,
                authorization: goesAsAccount ? authorization : null,
              );
          }
      }
    }
  }

  /// Whether to follow [hop], the absolute address a 3xx named, after
  /// [followed] redirects: the grant's rule, and for a hop that carries the
  /// account, the account's own sites and pins too, which only the driver
  /// holds. A hop that doesn't carry it is bounded by the rule alone.
  static RedirectDecision _decide(
    GrantedRequest granted,
    Credential? credential,
    Uri hop,
    int followed,
  ) {
    final decision = granted.decide(hop, alreadyFollowed: followed);
    if (decision case FollowRedirect(goesAsAccount: true, :final fetch)
        when credential != null) {
      final site = fetch.site;
      if (!credential.origins.contains(site)) {
        return HopRefused(WhyHopRefused.accountNotForOrigin, to: site);
      }
      final path = WebPath.parse(fetch.uri.path);
      if (path == null || !credential.reaches(site, path)) {
        return HopRefused(WhyHopRefused.outsideAccountPins, to: site);
      }
    }
    return decision;
  }

  /// A 2xx from [at]: its created id, and its body as [request] asked and
  /// [keeps] lets through. A body that can't be kept still leaves the
  /// status and created id, since those are what was done. A host fetched
  /// [withoutAccount] is not the one the account's `created` field
  /// describes, so none is read from it. Under [KeepsJsonFields] the
  /// created id is read from the fields kept, so it is there only when the
  /// grant names its field.
  Outcome<WebResponse> _successful(
    ProposedRequest request,
    ResponseBodyRule keeps,
    Origin at,
    SuccessfulStatus status,
    Uint8List? bytes,
    List<Origin> redirects, {
    required bool withoutAccount,
    required BuiltBody? built,
  }) {
    final account = request.account;
    final kept = _keep(request.keep, keeps, bytes);
    final text = withoutAccount
        ? null
        : switch ((keeps, kept)) {
            (KeepsWholeBody(), _) when bytes != null => utf8.decode(
              bytes,
              allowMalformed: true,
            ),
            (KeepsWholeBody(), _) => null,
            (KeepsJsonFields(), Ran(output: TextBody(:final text))) => text,
            (KeepsJsonFields(), _) => null,
          };
    final created = switch (text) {
      null => null,
      final text => switch (_accounts[account]?.created?.read(text)) {
        null => null,
        final raw => CreatedId.parse(raw),
      },
    };
    // Site and created id only: a path holds conversation ids, a body
    // whatever the site sent.
    _log(
      '${_logStart(request, redirects)}'
      '$status${created == null ? '' : ' created $created'}',
    );
    SuccessfulResponse response(ResponseBody body) => SuccessfulResponse(
      status,
      created: created,
      body: body,
      redirects: redirects,
      builtBody: built,
    );
    switch (kept) {
      case Ran(output: final kept):
        return Ran(response(kept));
      case NothingRan(:final why) || StoppedPartway(:final why):
        _log('${_logStart(request, redirects)}$status: body not kept: $why');
        return StoppedPartway(why: '$at: $why', done: response(const NoBody()));
    }
  }

  /// A 2xx from [at] under a grant to read text: [window] of the body's
  /// text, cut by [reader] from [bytes], in place of any body. The bytes
  /// are never kept; their sha256 is. A window the reader didn't give, for
  /// whatever reason, stops partway, since the fetch itself was done.
  Future<Outcome<WebResponse>> _cutFromBody(
    ProposedRequest request,
    TextWindow window,
    ReadsBodyText reader,
    Origin at,
    SuccessfulStatus status,
    Uint8List? bytes,
    List<Origin> redirects,
  ) async {
    Outcome<WebResponse> notRead(String why) {
      _log('${_logStart(request, redirects)}$status: no text: $why');
      return StoppedPartway(
        why: '$at: $why',
        done: SuccessfulResponse(status, redirects: redirects),
      );
    }

    if (bytes == null) return notRead('body over $maxBodyBytes bytes');
    final sha256 = Sha256.parse(crypto.sha256.convert(bytes).toString())!;
    switch (await reader(
      bytes,
      offset: window.offset,
      maxChars: window.maxChars,
    )) {
      case TextNotRead(:final why):
        return notRead('${window.reader}: $why');
      case TextWindowRead(:final text, :final start, :final total):
        final chars = text.runes.length;
        final cut = TextCut.of(sha256: sha256, totalChars: total, start: start);
        // Whatever reader cut it: it starts at the offset, or one past it,
        // or at the end when the offset is past it, and keeps no more than
        // was asked, inside the text.
        final offset = window.offset;
        final startsRight = offset < total
            ? start == offset || start == offset + 1
            : start == total;
        if (cut == null ||
            !startsRight ||
            chars > window.maxChars ||
            start + chars > total) {
          return notRead(
            '${window.reader} answered a window the grant did not ask for',
          );
        }
        final changed = window.cutFrom != null && window.cutFrom != sha256;
        _log(
          '${_logStart(request, redirects)}$status '
          '${changed ? 'a changed body, no text' : 'characters $start to ${start + chars}'} '
          'of $total, read by ${window.reader}',
        );
        return Ran(
          SuccessfulResponse.cutFromBody(
            status,
            cut,
            text: changed
                ? null
                : TextBody(replaceNonInterchangeCharacters(text)),
            redirects: redirects,
          ),
        );
    }
  }

  /// What [granted]'s body sends: its text, or for a body built by a
  /// program, the bytes that program builds from its text, which only a
  /// grant to build it lets through, with the builder the grant names. A
  /// builder this driver doesn't have, or one that refuses the text, is
  /// refused here, before anything is sent.
  _BodyToSend _body(GrantedRequest granted) {
    final body = granted.proposed.body;
    final builds = granted.buildsBody;
    final builder = body?.builtBy;
    if (body == null || builder == null) {
      if (builds != null) {
        return const _BodyRefused('a grant to build a body with no built body');
      }
      return _BodyReady(body == null ? null : sentText(body), null);
    }
    if (builds == null || builds.builder != builder) {
      return _BodyRefused('a body built by $builder with no grant to build it');
    }
    final build = _builders[builder];
    if (build == null) {
      return _BodyRefused('this driver has no builder $builder');
    }
    final BodyBuild made;
    try {
      made = build(body.text);
    } on Object catch (e, stack) {
      // Nothing has been sent, so the outcome must say so: a builder's
      // failure is no reason to record a request as maybe sent. Only the
      // type is logged, as in _carryOutAnswering.
      _log('builder $builder failed: ${e.runtimeType}\n$stack');
      return _BodyRefused('$builder: failed (${e.runtimeType})');
    }
    switch (made) {
      case BodyNotBuilt(:final why):
        return _BodyRefused('$builder: $why');
      case BodyBuilt(:final bytes):
        final record = BuiltBody.of(
          sha256: Sha256.parse(crypto.sha256.convert(bytes).toString())!,
          sizeInBytes: bytes.length,
          builder: builder,
        )!;
        return _BodyReady((
          bytes: bytes,
          contentType: body.contentType,
        ), record);
    }
  }

  /// What every line about a response starts with: the method, the origin
  /// first sent to, the account and the origins it was redirected through.
  static String _logStart(ProposedRequest request, List<Origin> redirects) =>
      '${request.method.http} ${request.origin} '
      '${request.account == null ? '' : 'as ${request.account} '}'
      '${redirects.isEmpty ? '' : 'via ${redirects.join(' ')} '}';

  /// A 1xx, 4xx or 5xx, with the site's reason when the account says where
  /// its response keeps one. The body is logged for whoever runs the driver,
  /// by site alone. A host fetched [withoutAccount] gives neither: its error
  /// can repeat the signed address it was sent, token and all.
  Outcome<WebResponse> _unsuccessful(
    ProposedRequest request,
    UnsuccessfulStatus status,
    Uint8List? bytes,
    List<Origin> redirects, {
    required bool withoutAccount,
    required BuiltBody? built,
  }) {
    final account = request.account;
    final text = bytes == null || withoutAccount
        ? null
        : utf8.decode(bytes, allowMalformed: true);
    final body = switch ((withoutAccount, text)) {
      (true, _) => 'body not read from a host sent no account',
      (false, null) => 'body over $maxBodyBytes bytes',
      (false, final text?) => _clip(text),
    };
    _log('${_logStart(request, redirects)}$status: $body');
    return Ran(
      UnsuccessfulResponse(
        status,
        refusedBecause: text == null
            ? null
            : _word(_accounts[account]?.refusedBecause?.read(text)),
        redirects: redirects,
        builtBody: built,
      ),
    );
  }

  /// What of [bytes] to keep, as [keep] asks and [keeps] lets through;
  /// [bytes] is null when the body ran past [maxBodyBytes].
  Outcome<ResponseBody> _keep(
    BodyToKeep keep,
    ResponseBodyRule keeps,
    Uint8List? bytes,
  ) => switch ((keep, keeps, bytes)) {
    (BodyToKeep.none, _, _) => const Ran(NoBody()),
    (_, _, null) => StoppedPartway(
      why: 'body over $maxBodyBytes bytes',
      done: null,
    ),
    (BodyToKeep.text, final KeepsJsonFields rule, final kept?) => Ran(
      switch (rule.keepFrom(kept)) {
        TextBody(:final text) => TextBody(_interchangeJson(text)),
        final body &&
            (NoBody() ||
                BytesBody() ||
                BodyNotKept() ||
                BodyTooLargeToRecord()) =>
          body,
      },
    ),
    // GrantedRequest.under refuses this pairing; said here too, so a
    // request for bytes never gets text back.
    (BodyToKeep.bytes, KeepsJsonFields(), _?) => const NothingRan(
      'a grant keeping JSON fields cannot keep bytes',
    ),
    (BodyToKeep.text, KeepsWholeBody(), final kept?) => _utf8(kept),
    (BodyToKeep.bytes, KeepsWholeBody(), final kept?) => Ran(BytesBody(kept)),
  };

  /// [json], fields kept from a body, with U+FFFD for each lone surrogate
  /// and noncharacter, written plainly or as a `\u` escape, so whoever reads
  /// it through checked_json can. Text that no longer reads as JSON once
  /// replaced (two keys made the same) keeps its escapes, replaced only
  /// where written plainly.
  static String _interchangeJson(String json) {
    try {
      return jsonEncode(
        JsonValue.decodeReplacingNonInterchangeCharacters(json).toJson(),
      );
    } on FormatException {
      return replaceNonInterchangeCharacters(json);
    }
  }

  /// [bytes] as text; `utf8.decode` drops a leading byte order mark, so it
  /// is put back to keep the exact text.
  static Outcome<ResponseBody> _utf8(Uint8List bytes) {
    final bom =
        bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf;
    try {
      final text = '${bom ? '\u{feff}' : ''}${utf8.decode(bytes)}';
      return Ran(TextBody(replaceNonInterchangeCharacters(text)));
    } on FormatException {
      return const StoppedPartway(why: 'body is not UTF-8', done: null);
    }
  }

  /// What went wrong, without the address: an [HttpException] prints its
  /// uri, query and all, and a redirect's query can be a download's token.
  static String _failure(IOException e) => switch (e) {
    HttpException(:final message) ||
    SocketException(:final message) ||
    TlsException(:final message) => message,
    _ => '${e.runtimeType}',
  };

  /// The path prefixes [credential] is pinned to on [origin], for a refusal.
  static String _pins(Credential credential, Origin origin) =>
      credential.pathPrefixes[origin]?.join(' ') ?? '/';

  /// The authorization header's value for [credential]; throws
  /// [_TokenRefused] when the account service will not issue a token.
  Future<String> _authorization(Account account, Credential credential) async {
    switch (credential) {
      case BearerToken(:final authorization):
        return authorization;
      case ClientCredentials():
        if (_tokens[account] case final token?
            when _now().isBefore(token.until)) {
          return 'Bearer ${token.value}';
        }
        final token = await (_fetching[account] ??= _fetch(
          account,
          credential,
        ));
        return 'Bearer ${token.value}';
    }
  }

  /// [app]'s token, kept for [account] once issued.
  Future<_Token> _fetch(Account account, ClientCredentials app) async {
    try {
      return _tokens[account] = await _clientCredentialsToken(app);
    } finally {
      _fetching.remove(account);
    }
  }

  /// Fetched again five minutes before it would expire, so a call never
  /// carries one that lapses in flight.
  Future<_Token> _clientCredentialsToken(ClientCredentials app) async {
    final HttpResult r;
    try {
      r = await _http(
        OutgoingChange(
          ChangingMethod.post,
          app.tokenUrl,
          body: sentText(
            RequestBody(app.tokenForm, ContentType.formUrlEncoded),
          ),
        ),
        _maxTokenBytes,
      );
    } on NothingSent catch (e) {
      throw _TokenRefused('token: $e');
    } on IOException catch (e) {
      throw _TokenRefused('token: ${_failure(e)}');
    } on TimeoutException {
      throw _TokenRefused('token: timed out');
    }
    final bytes = r.body;
    if (bytes == null) throw _TokenRefused('token: response too large');
    final body = utf8.decode(bytes, allowMalformed: true);
    if (r.status != 200) {
      // A refusal's body is the service's error, never the token: a 200's
      // body is not logged, since that is where the token is.
      _log('token from ${app.tokenUrl.host} ${r.status}: ${_clip(body)}');
      final error = _word(_oauthError.read(body));
      throw _TokenRefused(
        'token: ${r.status}${error == null ? '' : ' $error'}',
      );
    }
    return switch (_json(body)) {
      {'access_token': final String value, 'expires_in': final int seconds}
          when isSendableToken(value) && seconds > 0 =>
        _Token(
          value,
          _now().add(
            Duration(seconds: min(seconds, _longestTokenLife)) -
                const Duration(minutes: 5),
          ),
        ),
      _ => throw _TokenRefused('token: unreadable response'),
    };
  }

  /// Longer than any token service issues, and short enough that
  /// `DateTime.add` can't overflow on a lifetime from 1 second up to it.
  static const _longestTokenLife = 24 * 60 * 60;

  /// OAuth 2's error code (RFC 6749, 5.2), such as `invalid_client`: the
  /// protocol's own, so every token service gives it.
  static final _oauthError = ResponseField.parse('error')!;

  /// A reason short enough to keep for good; a field that holds more than a
  /// word or two was named by mistake. A cut between the two halves of a
  /// surrogate pair leaves U+FFFD, never half a character.
  static String? _word(String? reason) => reason == null
      ? null
      : reason.length <= 200
      ? reason
      : '${replaceNonInterchangeCharacters(reason.substring(0, 200))}…';

  /// [ProposedRequest.path] appended to its origin, or null when the result
  /// names another site. [WebPath] already cannot, so this is the backstop
  /// for the one place a secret would follow the request somewhere it was
  /// not decided to go.
  static Uri? _url(ProposedRequest request) {
    final url = Uri.tryParse('${request.origin}${request.path.value}');
    if (url == null || Origin.parse(url.origin) != request.origin) return null;
    return url;
  }

  static Object? _json(String body) {
    try {
      return jsonDecode(body);
    } on FormatException {
      return null;
    }
  }
}

/// A request's body made ready to send, or why it can't be.
sealed class _BodyToSend {
  const _BodyToSend();
}

/// [sent], and [record] when a program built it.
final class _BodyReady extends _BodyToSend {
  const _BodyReady(this.sent, this.record);

  final SentBody? sent;
  final BuiltBody? record;
}

final class _BodyRefused extends _BodyToSend {
  const _BodyRefused(this.why);

  final String why;
}

final class _Token {
  _Token(this.value, this.until);
  final String value;
  final DateTime until;
}

final class _TokenRefused implements Exception {
  _TokenRefused(this.why);
  final String why;

  @override
  String toString() => why;
}

/// [log], unable to throw: a line that can't be written must not change
/// what a caller is answered, nor end the driver.
void Function(String line) neverThrowing(void Function(String line) log) =>
    (line) {
      try {
        log(line);
      } on Object {
        // Dropped: a log that can't be written has nowhere to say so.
      }
    };

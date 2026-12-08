import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart';
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';

import 'credential.dart';
import 'socket_over_raw_socket.dart';

/// One HTTP response: its [status], its [body] or null when the body ran
/// past the call's limit, and the address a redirect names in [location].
typedef HttpResult = ({int status, Uint8List? body, Uri? location});

/// Sends [request], reading at most [maxBytes] of the body and never
/// following a redirect, and connecting only to an address for which
/// [isNotPublicAddress] is false: with none, it throws
/// [NotPublicAddressRefused] before any byte is sent. When it knows no
/// byte was sent for another reason, it throws [NotConnected]. Injected, so
/// the driver is testable without a network.
typedef HttpCall = Future<HttpResult> Function(
  OutgoingRequest request,
  int maxBytes,
);

/// One HTTP request as the driver sends it: to [url], with [authorization]
/// as its `authorization` header when there is one. It carries no other
/// header but its body's content type, so nothing can name another site
/// behind a shared front end. [url] is sent and never written down: its
/// path or query can carry a token.
sealed class OutgoingRequest {
  const OutgoingRequest(this.url, {this.authorization});

  final Uri url;

  /// A field value HTTP can carry: it comes only from a parsed credential
  /// or a token service's reply, and both refuse one that isn't.
  final String? authorization;
}

/// A GET, which carries no body.
final class OutgoingGet extends OutgoingRequest {
  const OutgoingGet(super.url, {super.authorization});
}

/// A request that changes something, carrying [body] when there is one.
final class OutgoingChange extends OutgoingRequest {
  const OutgoingChange(
    this.method,
    super.url, {
    super.authorization,
    this.body,
  });

  final ChangingMethod method;
  final RequestBody? body;
}

/// Not one byte of the request was sent to [host], so trying it again can
/// do nothing twice.
sealed class NothingSent implements Exception {
  const NothingSent(this.host);

  final String host;
}

/// Every address [host] resolved to is outside the public internet.
final class NotPublicAddressRefused extends NothingSent {
  const NotPublicAddressRefused(super.host);

  @override
  String toString() => '$host resolves to no public address';
}

/// No connection to [host] was made: its name didn't resolve, no address
/// answered, or TLS failed before the request, as [why] says.
final class NotConnected extends NothingSent {
  const NotConnected(super.host, this.why);

  final String why;

  @override
  String toString() => '$host: not connected: $why';
}

/// The web request driver: a service on a Unix socket that only the
/// airlock's user may call. It runs as its own user, so a sign-in's secret
/// is readable by this process and no other: not the airlock, not another
/// driver.
///
/// A caller connects, writes one [GrantedRequest] as JSON
/// ([encodeGrantedRequest]) and closes its side; the driver answers one line, the
/// `Outcome<WebResponse>` (`Outcome.toJson`), and closes. Who is calling is
/// read from the socket as the kernel reports it, never from the request.
///
/// Each request is signed with the secret of the sign-in it names, and sent
/// only to the sites that sign-in is for.
final class WebRequestDriver {
  WebRequestDriver._(
    Map<SignIn, Credential> signIns,
    this.maxBodyBytes,
    this._http,
    this._now,
    this._log,
    this._socketUserCheck,
    this._socket,
    this._server,
  ) : _signIns = Map.unmodifiable(signIns);

  /// Listens on [socket], carrying out requests under [signIns] for the
  /// user [caller] alone. A socket file nothing listens on is replaced.
  /// [http], [now], [log] and [socketUserReader] are `dart:io`'s, the
  /// clock's, silence and the running kernel's by default.
  static Future<WebRequestDriver> start(
    Map<SignIn, Credential> signIns, {
    required UserId caller,
    required File socket,
    HttpCall? http,
    DateTime Function()? now,
    void Function(String line)? log,
    SocketUserReader? socketUserReader,
    int maxBodyBytes = defaultMaxBodyBytes,
  }) async {
    final driver = WebRequestDriver._(
      signIns,
      maxBodyBytes,
      http ?? httpCall,
      now ?? DateTime.now,
      _neverThrowing(log ?? _silent),
      SocketUserCheck.only(caller, reader: socketUserReader),
      socket,
      await _bind(socket),
    );
    driver._server.listen(driver._serve);
    return driver;
  }

  final Map<SignIn, Credential> _signIns;
  final HttpCall _http;
  final DateTime Function() _now;
  final SocketUserCheck _socketUserCheck;
  final File _socket;
  final ServerSocket _server;

  /// The largest body read from a site. A body kept for the logbook that is
  /// larger is [StoppedPartway].
  final int maxBodyBytes;

  static const defaultMaxBodyBytes = 16 * 1024 * 1024;

  /// A request is a web request's address and body, so far smaller than this.
  static const maxRequest = 1 << 20;

  /// A token reply is a few hundred bytes; anything near this is not one.
  static const _maxTokenBytes = 64 * 1024;

  /// For whoever runs the driver, not the logbook: one line per 2xx (site,
  /// status, created id), and a refusal's reason when only its body says
  /// it, from a non-2xx reply or a token the sign-in service would not issue.
  final void Function(String line) _log;

  static void _silent(String _) {}

  /// [log], unable to throw: a line that can't be written must not change
  /// what a caller is answered, nor end the driver.
  static void Function(String line) _neverThrowing(
    void Function(String line) log,
  ) => (line) {
    try {
      log(line);
    } on Object {
      // Dropped: a log that can't be written has nowhere to say so.
    }
  };

  /// Enough of a body to say why; an error page can run to megabytes.
  static String _clip(String body) =>
      body.length <= 2000 ? body : '${body.substring(0, 2000)}…';

  /// Each sign-in's token, once issued. Only an issued token is kept, so a
  /// fetch that failed is never what a later request finds.
  final _tokens = <SignIn, _Token>{};

  /// A token fetch under way, shared by concurrent web requests so a burst
  /// asks for one token, not many; gone once it completes, however it does.
  final _fetching = <SignIn, Future<_Token>>{};

  static Future<ServerSocket> _bind(File socket) async {
    final address = InternetAddress(
      socket.path,
      type: InternetAddressType.unix,
    );
    if (socket.existsSync()) {
      try {
        (await Socket.connect(address, 0)).destroy();
        throw StateError('a service is already listening on ${socket.path}');
      } on SocketException {
        socket.deleteSync();
      }
    }
    return ServerSocket.bind(address, 0);
  }

  Future<void> close() async {
    await _server.close();
    if (_socket.existsSync()) _socket.deleteSync();
  }

  Future<void> _serve(Socket socket) async {
    try {
      final verdict = _socketUserCheck.decide(socket);
      if (verdict is! Allowed) {
        _log('refused a caller: $verdict');
        socket.destroy();
        return;
      }
      final request = BytesBuilder(copy: false);
      var tooLarge = false;
      await for (final chunk in socket) {
        if (request.length + chunk.length > maxRequest) {
          tooLarge = true;
          break;
        }
        request.add(chunk);
      }
      final Outcome<WebResponse> outcome;
      if (tooLarge) {
        outcome = const NothingRan('request too large');
      } else {
        final GrantedRequest decoded;
        try {
          // Strict: a request is carried out exactly as the airlock wrote
          // it, or not at all.
          decoded = decodeGrantedRequest(
            jsonDecode(utf8.decode(request.takeBytes())),
          );
        } on FormatException catch (e) {
          await _answer(socket, NothingRan('not a request: ${e.message}'));
          return;
        } on Object catch (e) {
          // Nothing is sent before a request is read, so any failure here
          // is answered as nothing ran.
          await _answer(socket, NothingRan('not a request: ${e.runtimeType}'));
          return;
        }
        outcome = await _carryOutAnswering(decoded);
      }
      await _answer(socket, outcome);
    } on SocketException {
      socket.destroy();
    } on Object catch (e, stack) {
      // Uncaught, one connection's error would end the process and every
      // request in flight with it.
      _log('dropped a connection: ${e.runtimeType}\n$stack');
      socket.destroy();
    }
  }

  /// [_carryOut], or for an error it did not foresee, a stop whose effect
  /// is unknown. Only the error's type is logged: its message can hold a
  /// header's value, the sign-in's among them.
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

  static Future<void> _answer(
    Socket socket,
    Outcome<WebResponse> outcome,
  ) async {
    try {
      socket.add(
        utf8.encode('${jsonEncode(outcome.toJson(encodeWebResponse))}\n'),
      );
      await socket.close();
    } on SocketException {
      socket.destroy();
    }
  }

  Future<Outcome<WebResponse>> _carryOut(GrantedRequest granted) async {
    final request = granted.proposed;
    final url = _url(request);
    if (url == null) return NothingRan('path leaves ${request.origin}');
    final signIn = request.signIn;
    final credential = signIn == null ? null : _signIns[signIn];
    if (signIn != null && credential == null) {
      return NothingRan('no sign-in $signIn');
    }
    // The airlock decides who may go where by name alone; only here is it
    // known that a secret would ride along to a site that never issued it.
    if (credential != null && !credential.origins.contains(request.origin)) {
      return NothingRan('$signIn is not for ${request.origin}');
    }
    if (credential != null &&
        !credential.reaches(request.origin, request.path)) {
      return NothingRan(
        '$signIn reaches only ${_pins(credential, request.origin)} '
        'on ${request.origin}',
      );
    }

    String? authorization;
    if (credential != null) {
      try {
        authorization = await _authorization(signIn!, credential);
      } on _TokenRefused catch (e) {
        return NothingRan('$signIn: $e');
      } on Object catch (e, stack) {
        // Before the request itself, so nothing of it was sent. Only the
        // type is logged, as in _carryOutAnswering.
        _log('failed getting a token: ${e.runtimeType}\n$stack');
        return NothingRan('$signIn: token: failed (${e.runtimeType})');
      }
    }

    final method = request.method;
    // Every site the request reached, for the log and the response: a site
    // only, since a path can carry a token however it is encoded.
    final redirects = <Origin>[];
    var at = request.origin;
    // A host fetched without the sign-in is not one the sign-in describes,
    // and its error can repeat the signed address it was sent, token and
    // all, so nothing of its body is read or logged.
    var withoutSignIn = false;
    final changing = method.changing;
    OutgoingRequest send = changing == null
        ? OutgoingGet(url, authorization: authorization)
        : OutgoingChange(
            changing,
            url,
            authorization: authorization,
            body: request.body,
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
                RedirectNotFollowed(WhyNotFollowed.notPublicAddress, to: at),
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
        case SuccessfulStatus():
          return _successful(
            request,
            at,
            status,
            r.body,
            redirects,
            withoutSignIn: withoutSignIn,
          );
        case UnsuccessfulStatus():
          return _unsuccessful(
            request,
            status,
            r.body,
            redirects,
            withoutSignIn: withoutSignIn,
          );
        case RedirectStatus():
          final decision = switch (r.location) {
            null => const RedirectNotFollowed(WhyNotFollowed.noLocation),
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
                ),
              );
            case FollowRedirect(:final fetch, :final sendsSignIn):
              redirects.add(fetch.site);
              at = fetch.site;
              redirectedBy = status;
              withoutSignIn = !sendsSignIn;
              send = OutgoingGet(
                fetch.uri,
                authorization: sendsSignIn ? authorization : null,
              );
          }
      }
    }
  }

  /// Whether to follow [hop], the absolute address a 3xx named, after
  /// [followed] redirects: the grant's rule, and for a hop that carries the
  /// sign-in, the sign-in's own sites and pins too, which only the driver
  /// holds. A hop that doesn't carry it is bounded by the rule alone.
  static RedirectDecision _decide(
    GrantedRequest granted,
    Credential? credential,
    Uri hop,
    int followed,
  ) {
    final decision = granted.decide(hop, alreadyFollowed: followed);
    if (decision case FollowRedirect(sendsSignIn: true, :final fetch)
        when credential != null) {
      final site = fetch.site;
      if (!credential.origins.contains(site)) {
        return RedirectNotFollowed(WhyNotFollowed.signInNotForOrigin, to: site);
      }
      final path = WebPath.parse(fetch.uri.path);
      if (path == null || !credential.reaches(site, path)) {
        return RedirectNotFollowed(WhyNotFollowed.outsideSignInPins, to: site);
      }
    }
    return decision;
  }

  /// A 2xx from [at]: its created id, and its body as [request] asked. A
  /// body that can't be kept still leaves the status and created id, since
  /// those are what was done. A host fetched [withoutSignIn] is not the one
  /// the sign-in's `created` field describes, so none is read from it.
  Outcome<WebResponse> _successful(
    ProposedRequest request,
    Origin at,
    SuccessfulStatus status,
    Uint8List? bytes,
    List<Origin> redirects, {
    required bool withoutSignIn,
  }) {
    final signIn = request.signIn;
    final text = bytes == null || withoutSignIn
        ? null
        : utf8.decode(bytes, allowMalformed: true);
    final created = switch (text) {
      null => null,
      final text => switch (_signIns[signIn]?.created?.read(text)) {
        null => null,
        final raw => CreatedId.parse(raw),
      },
    };
    // Site and created id only: a path holds conversation ids, a body
    // whatever the site sent.
    _log(
      '${request.method.http} ${request.origin} '
      '${signIn == null ? '' : 'as $signIn '}'
      '$status${created == null ? '' : ' created $created'}',
    );
    SuccessfulResponse response(ResponseBody body) => SuccessfulResponse(
      status,
      created: created,
      body: body,
      redirects: redirects,
    );
    return switch (_keep(request.keep, bytes)) {
      Ran(output: final kept) => Ran(response(kept)),
      NothingRan(:final why) || StoppedPartway(:final why) => StoppedPartway(
        why: '$at: $why',
        done: response(const NoBody()),
      ),
    };
  }

  /// A 1xx, 4xx or 5xx, with the site's reason when the sign-in says where
  /// its reply keeps one. The body is logged for whoever runs the driver,
  /// by site alone. A host fetched [withoutSignIn] gives neither: its error
  /// can repeat the signed address it was sent, token and all.
  Outcome<WebResponse> _unsuccessful(
    ProposedRequest request,
    UnsuccessfulStatus status,
    Uint8List? bytes,
    List<Origin> redirects, {
    required bool withoutSignIn,
  }) {
    final signIn = request.signIn;
    final text = bytes == null || withoutSignIn
        ? null
        : utf8.decode(bytes, allowMalformed: true);
    final body = switch ((withoutSignIn, text)) {
      (true, _) => 'body not read from a host sent no sign-in',
      (false, null) => 'body over $maxBodyBytes bytes',
      (false, final text?) => _clip(text),
    };
    _log(
      '${request.method.http} ${request.origin} '
      '${signIn == null ? '' : 'as $signIn '}'
      '${redirects.isEmpty ? '' : 'via ${redirects.join(' ')} '}'
      '$status: $body',
    );
    return Ran(
      UnsuccessfulResponse(
        status,
        refusedBecause: text == null
            ? null
            : _word(_signIns[signIn]?.refusedBecause?.read(text)),
        redirects: redirects,
      ),
    );
  }

  /// What of [bytes] to keep, as [keep] asks; [bytes] is null when the body
  /// ran past [maxBodyBytes].
  Outcome<ResponseBody> _keep(BodyToKeep keep, Uint8List? bytes) =>
      switch ((keep, bytes)) {
        (BodyToKeep.none, _) => const Ran(NoBody()),
        (_, null) => StoppedPartway(
          why: 'body over $maxBodyBytes bytes',
          done: null,
        ),
        (BodyToKeep.text, final kept?) => _utf8(kept),
        (BodyToKeep.bytes, final kept?) => Ran(BytesBody(kept)),
      };

  /// [bytes] as text; `utf8.decode` drops a leading byte order mark, so it
  /// is put back to keep the exact text.
  static Outcome<ResponseBody> _utf8(Uint8List bytes) {
    final bom =
        bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf;
    try {
      return Ran(TextBody('${bom ? '\u{feff}' : ''}${utf8.decode(bytes)}'));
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
  /// [_TokenRefused] when the sign-in service will not issue a token.
  Future<String> _authorization(SignIn signIn, Credential credential) async {
    switch (credential) {
      case BearerToken(:final authorization):
        return authorization;
      case ClientCredentials():
        if (_tokens[signIn] case final token?
            when _now().isBefore(token.until)) {
          return 'Bearer ${token.value}';
        }
        final token = await (_fetching[signIn] ??= _fetch(signIn, credential));
        return 'Bearer ${token.value}';
    }
  }

  /// [app]'s token, kept for [signIn] once issued.
  Future<_Token> _fetch(SignIn signIn, ClientCredentials app) async {
    try {
      return _tokens[signIn] = await _clientCredentialsToken(app);
    } finally {
      _fetching.remove(signIn);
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
          body: RequestBody(app.tokenForm, ContentType.formUrlEncoded),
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
    if (bytes == null) throw _TokenRefused('token: reply too large');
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
      _ => throw _TokenRefused('token: unreadable reply'),
    };
  }

  /// Longer than any token service issues, and short enough that
  /// `DateTime.add` can't overflow on a lifetime from 1 second up to it.
  static const _longestTokenLife = 24 * 60 * 60;

  /// OAuth 2's error code (RFC 6749, 5.2), such as `invalid_client`: the
  /// protocol's own, so every token service gives it.
  static final _oauthError = ReplyField.parse('error')!;

  /// A reason short enough to keep for good; a field that holds more than a
  /// word or two was named by mistake.
  static String? _word(String? reason) => reason == null
      ? null
      : reason.length <= 200
      ? reason
      : '${reason.substring(0, 200)}…';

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

extension on Method {
  /// The method as an HTTP request line spells it.
  String get http => name.toUpperCase();
}

/// [HttpCall] over `dart:io`, giving up when connecting, or sending the
/// request and waiting for the reply's headers, takes longer than [quiet]
/// (ten seconds), or when the reply's body goes [quiet] without a byte. An
/// upload slower than [quiet] in all is given up on too. A redirect is answered, not followed: the driver decides which
/// to follow, since `dart:io` would send the request to any site and the
/// logbook would not show it.
///
/// Every request resolves its host with [lookUp] and connects only to an
/// address [isNotPublic] is false for, verifying https against the host's name,
/// trusting what [trusted] does (the system's roots by default).
Future<HttpResult> httpCall(
  OutgoingRequest request,
  int maxBytes, {
  Future<List<InternetAddress>> Function(String host) lookUp =
      InternetAddress.lookup,
  bool Function(List<int> rawAddress) isNotPublic = isNotPublicAddress,
  SecurityContext? trusted,
  Duration quiet = const Duration(seconds: 10),
}) async {
  final (method, body) = switch (request) {
    OutgoingGet() => (Method.get, null),
    OutgoingChange(:final method, :final body) => (method.method, body),
  };
  final client = HttpClient()
    // The factory gives up on connecting at [quiet] itself, as NotConnected,
    // so this backstop must come later or a stall would read as sent.
    ..connectionTimeout = quiet * 2
    // Never a proxy the environment names (`https_proxy` and the like): a
    // route nobody decided. A deployment that needs one passes its own
    // HttpCall to the driver.
    ..findProxy = (_) => 'DIRECT';
  client.connectionFactory = (url, _, _) => _connectToPublicAddress(
    url,
    lookUp: lookUp,
    isNotPublic: isNotPublic,
    trusted: trusted,
    quiet: quiet,
  );
  try {
    final req = await client.openUrl(method.http, request.url)
      ..followRedirects = false;
    if (request.authorization case final authorization?) {
      req.headers.set(HttpHeaders.authorizationHeader, authorization);
    }
    if (body != null) {
      req.headers.set(HttpHeaders.contentTypeHeader, body.contentType.value);
      req.add(utf8.encode(body.text));
    }
    final res = await req.close().timeout(quiet);
    final location = res.headers.value(HttpHeaders.locationHeader);
    final read = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(quiet)) {
      read.add(chunk);
      if (read.length > maxBytes) {
        return (
          status: res.statusCode,
          body: null,
          location: location == null ? null : Uri.tryParse(location),
        );
      }
    }
    return (
      status: res.statusCode,
      body: read.takeBytes(),
      location: location == null ? null : Uri.tryParse(location),
    );
  } finally {
    client.close(force: true);
  }
}

/// How long a connection attempt runs alone before the next address is
/// tried alongside it, as `dart:io` does for a name with several addresses.
const _staggerAttempts = Duration(milliseconds: 250);

/// A connection to [url]'s host at an address [isNotPublic] is false for. The
/// addresses are tried in the order [lookUp] gave them, each starting
/// [_staggerAttempts] after the one before, and the first to connect wins,
/// so one that never answers can't use up the whole timeout. TLS runs here,
/// not in `dart:io`, which uses a factory's socket as it is:
/// [SecureSocket.secure] checks the certificate against the host's name,
/// never the address connected to. Every failure here is a [NothingSent].
Future<ConnectionTask<Socket>> _connectToPublicAddress(
  Uri url, {
  required Future<List<InternetAddress>> Function(String host) lookUp,
  required bool Function(List<int> rawAddress) isNotPublic,
  required SecurityContext? trusted,
  required Duration quiet,
}) async {
  final host = url.host;
  final List<InternetAddress> resolved;
  try {
    resolved = await lookUp(host).timeout(quiet);
  } on SocketException catch (e) {
    throw NotConnected(host, 'lookup: ${e.message}');
  } on TimeoutException {
    throw NotConnected(host, 'lookup timed out');
  }
  if (resolved.isEmpty) throw NotConnected(host, 'lookup found no address');
  final public = [
    for (final address in resolved)
      if (!isNotPublic(address.rawAddress)) address,
  ];
  if (public.isEmpty) throw NotPublicAddressRefused(host);

  // `dart:io` cancels this task when its connectionTimeout passes, which
  // must stop every attempt and close any socket that connects after.
  var cancelled = false;
  final attempts = <ConnectionTask<RawSocket>>[];
  final won = Completer<RawSocket>();
  ConnectionTask<RawSocket>? winner;
  // The connection between connecting and the end of TLS, kept so a stall
  // can close it: `dart:io`'s own sockets can't be closed mid-handshake.
  RawSocket? handshaking;
  var unfinished = public.length;
  String? lastFailure;

  Future<void> attempt(InternetAddress address) async {
    try {
      if (cancelled || won.isCompleted) return;
      final ConnectionTask<RawSocket> task;
      try {
        task = await RawSocket.startConnect(address, url.port);
      } on SocketException catch (e) {
        lastFailure = e.message;
        return;
      }
      attempts.add(task);
      if (cancelled) task.cancel();
      final RawSocket socket;
      try {
        socket = await task.socket.timeout(
          quiet,
          onTimeout: () {
            task.cancel();
            throw const SocketException('connection timed out');
          },
        );
      } on SocketException catch (e) {
        lastFailure = e.message;
        return;
      }
      if (cancelled || won.isCompleted) {
        socket.close().ignore();
      } else {
        winner = task;
        won.complete(socket);
      }
    } finally {
      unfinished--;
      if (unfinished == 0 && !won.isCompleted) {
        won.completeError(
          NotConnected(host, cancelled ? 'cancelled' : '$lastFailure'),
        );
      }
    }
  }

  for (final (i, address) in public.indexed) {
    // Anything an attempt throws besides a SocketException goes to whoever
    // waits on [won], so it is never left without a listener.
    unawaited(
      Future<void>.delayed(
        _staggerAttempts * i,
        () => attempt(address),
      ).then<void>(
        (_) {},
        onError: (Object e, StackTrace stack) {
          if (!won.isCompleted) won.completeError(e, stack);
        },
      ),
    );
  }

  void cancelAll() {
    cancelled = true;
    for (final task in attempts) {
      task.cancel();
    }
    // Ends the handshake as a HandshakeException, after which `dart:io`
    // closes the connection. Closing it here instead would leave the
    // handshake's future waiting for good.
    handshaking?.shutdown(SocketDirection.receive);
  }

  Future<Socket> secured() async {
    final raw = await won.future;
    for (final task in attempts) {
      if (!identical(task, winner)) task.cancel();
    }
    if (!url.isScheme('https')) return SocketOverRawSocket.plain(raw);
    handshaking = raw;
    try {
      final secure = await RawSecureSocket.secure(
        raw,
        host: host,
        context: trusted,
      );
      return SocketOverRawSocket.secure(secure, connection: raw);
    } on TlsException catch (e) {
      throw NotConnected(host, 'TLS: ${e.message}');
    } on SocketException catch (e) {
      // The site dropped the connection mid-handshake: still nothing sent.
      throw NotConnected(host, 'TLS: ${e.message}');
    } finally {
      handshaking = null;
    }
  }

  // Connecting, TLS included, gives up here rather than at `dart:io`'s
  // connectionTimeout, which would report the stall as an ordinary socket
  // error, indistinguishable from one after the request was sent.
  final connecting = secured();
  return ConnectionTask.fromSocket(
    connecting.timeout(
      quiet,
      onTimeout: () {
        cancelAll();
        // Its outcome is already this NotConnected: a socket that still
        // arrives is closed, and a later failure has nothing to add.
        connecting.then((late) => late.destroy()).ignore();
        throw NotConnected(host, 'timed out');
      },
    ),
    cancelAll,
  );
}

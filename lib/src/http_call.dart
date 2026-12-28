import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';

import 'socket_over_raw_socket.dart';

/// One HTTP response: its [status], its [body] or null when the body ran
/// past the call's limit, and the address a redirect names in [location].
typedef HttpResult = ({
  int status,
  Uint8List? body,
  Uri? location,
  ContentType? contentType,
});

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
  /// or a token service's response, and both refuse one that isn't.
  final String? authorization;
}

/// A GET, which carries no body.
final class OutgoingGet extends OutgoingRequest {
  const OutgoingGet(super.url, {super.authorization});
}

/// [raw]'s `type/subtype` alone, dropping every parameter, or null when it
/// is longer than 127 characters or no media type: a site's header is its
/// own text, and a saved file's record carries no more of it than its kind.
ContentType? mediaTypeOnly(String raw) {
  final essence = raw.split(';').first.trim().toLowerCase();
  return essence.length > 127 ? null : ContentType.parse(essence);
}

/// A body as it goes on the wire: its [bytes] and their [contentType].
typedef SentBody = ({Uint8List bytes, ContentType contentType});

/// [body]'s text as it goes on the wire, in UTF-8.
SentBody sentText(TextRequestBody body) =>
    (bytes: utf8.encode(body.text), contentType: body.contentType);

/// A request that changes something, carrying [body] when there is one.
final class OutgoingChange extends OutgoingRequest {
  const OutgoingChange(
    this.method,
    super.url, {
    super.authorization,
    this.body,
  });

  final ChangingMethod method;
  final SentBody? body;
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

/// A [Method] as an HTTP request line spells it.
extension MethodOnTheWire on Method {
  String get http => name.toUpperCase();
}

/// [HttpCall] over `dart:io`, giving up when connecting, or sending the
/// request and waiting for the response's headers, takes longer than [quiet]
/// (ten seconds), or when the response's body goes [quiet] without a byte. An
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
      req.add(body.bytes);
    }
    final res = await req.close().timeout(quiet);
    final location = res.headers.value(HttpHeaders.locationHeader);
    final contentType = switch (res.headers.value(
      HttpHeaders.contentTypeHeader,
    )) {
      null => null,
      final raw => mediaTypeOnly(raw),
    };
    final read = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(quiet)) {
      read.add(chunk);
      if (read.length > maxBytes) {
        return (
          status: res.statusCode,
          body: null,
          location: location == null ? null : Uri.tryParse(location),
          contentType: contentType,
        );
      }
    }
    return (
      status: res.statusCode,
      body: read.takeBytes(),
      location: location == null ? null : Uri.tryParse(location),
      contentType: contentType,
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

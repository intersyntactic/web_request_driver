import 'dart:convert';
import 'dart:io';

import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:test/test.dart';

final myUid = int.parse(
  (Process.runSync('id', ['-u']).stdout as String).trim(),
);
final me = UserId.parse(myUid)!;

final wholeSite = PathPrefix.parse('/')!;

/// [proposed] granted the whole of its site, following redirects that stay
/// on it, as a rule naming no path grants it.
GrantedRequest grantedWholeSite(ProposedRequest proposed) => granted(
  proposed,
  RedirectsStayUnder(AddressPrefix.of(proposed.origin, wholeSite)),
);

/// [proposed] granted under [rule], which the test means to be valid.
GrantedRequest granted(ProposedRequest proposed, RedirectRule rule) =>
    GrantedRequest.under(proposed, rule)!;

/// A Unix socket in a folder of its own, removed when the test ends. A
/// Unix socket's path is short on macOS, so not under the test's own temp
/// directory.
Future<File> freshSocket() async {
  final dir = await Directory('/tmp').createTemp('wd');
  addTearDown(() => dir.delete(recursive: true));
  return File('${dir.path}/s');
}

/// The caller's side of the socket, as the airlock holds its own: one
/// request as JSON, then one answer line.
final class CallerOverSocket implements CarriesOutWebRequests {
  CallerOverSocket(this.socket);

  final File socket;

  @override
  Future<Outcome<WebResponse>> carryOutWebRequest(
    GrantedRequest request,
  ) async {
    try {
      final s = await Socket.connect(
        InternetAddress(socket.path, type: InternetAddressType.unix),
        0,
      );
      s.add(utf8.encode(jsonEncode(encodeGrantedRequest(request))));
      await s.close();
      final answer = await utf8.decoder.bind(s).join();
      if (answer.isEmpty) throw const NoAnswer('closed unanswered');
      return Outcome.fromJson(jsonDecode(answer), decodeWebResponse);
    } on SocketException catch (e) {
      throw NoAnswer(e.message);
    }
  }
}

/// The driver ended the connection without an answer. That is no
/// [Outcome] at all: the caller can't know how far the request got.
final class NoAnswer implements Exception {
  const NoAnswer(this.why);

  final String why;

  @override
  String toString() => 'no answer: $why';
}

/// A fake site, written against one call's parts: its [method], [url], the
/// headers [httpCall] would set and its body, empty when it has none.
typedef FakeSite = Future<HttpResult> Function(
  Method method,
  Uri url,
  Map<String, String> headers,
  String body,
  int maxBytes,
);

/// [site] as the [HttpCall] the driver takes. A hop that must stay outside
/// the local network is refused, reaching nothing, when its host is one of
/// [localHosts], as if every address it resolved to were local.
HttpCall callingFake(FakeSite site, {Set<String> localHosts = const {}}) =>
    (request, maxBytes) => switch (request) {
      OutgoingGetOutsideLocalNetwork(:final url)
          when localHosts.contains(url.host) =>
        throw LocalNetworkAddressRefused(url.host),
      OutgoingGet() || OutgoingGetOutsideLocalNetwork() => site(
        Method.get,
        request.url,
        {'authorization': ?request.authorization},
        '',
        maxBytes,
      ),
      OutgoingChange(:final method, :final body) => site(
        method.method,
        request.url,
        {
          'authorization': ?request.authorization,
          'content-type': ?body?.contentType.value,
        },
        body?.text ?? '',
        maxBytes,
      ),
    };

/// Starts a [WebRequestDriver] for this process's user on a fresh socket,
/// closed when the test ends, and returns a caller of it, so every request
/// and answer crosses the wire. [localHosts] are as [callingFake] takes
/// them.
Future<CarriesOutWebRequests> startDriver(
  Map<SignIn, Credential> signIns, {
  FakeSite? http,
  Set<String> localHosts = const {},
  DateTime Function()? now,
  void Function(String line)? log,
  int maxBodyBytes = WebRequestDriver.defaultMaxBodyBytes,
}) async {
  final socket = await freshSocket();
  final driver = await WebRequestDriver.start(
    signIns,
    caller: me,
    socket: socket,
    http: http == null ? null : callingFake(http, localHosts: localHosts),
    now: now,
    log: log,
    maxBodyBytes: maxBodyBytes,
  );
  addTearDown(driver.close);
  return CallerOverSocket(socket);
}

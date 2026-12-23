import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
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

/// [proposed] granted under [rule], keeping what [keeps] lets through,
/// which the test means to be valid.
GrantedRequest granted(
  ProposedRequest proposed,
  RedirectRule rule, {
  ResponseBodyRule keeps = const KeepsWholeBody(),
}) => GrantedRequest.under(proposed, rule, keeps: keeps)!;

/// A Unix socket in a folder of its own, removed when the test ends. A
/// Unix socket's path is short on macOS, so not under the test's own temp
/// directory.
Future<File> freshSocket() async {
  final dir = await Directory('/tmp').createTemp('wd');
  addTearDown(() => dir.delete(recursive: true));
  return File('${dir.path}/s');
}

/// The caller's side of the socket, as the flight director holds its own: one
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
      return Outcome.fromJson(JsonValue.decode(answer), decodeWebResponse);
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

/// [site] as the [HttpCall] the driver takes. A request to one of
/// [notPublicHosts] is refused as if no address it resolved to were public,
/// and one to [unreachableHosts] as if no address answered. Either reaches
/// nothing, and is passed to [refused].
HttpCall callingFake(
  FakeSite site, {
  Set<String> notPublicHosts = const {},
  Set<String> unreachableHosts = const {},
  void Function(Uri url)? refused,
  void Function(Uint8List bytes)? sentBytes,
}) => (request, maxBytes) {
  if (request case OutgoingChange(:final body?)) sentBytes?.call(body.bytes);
  return switch (request) {
    _ when notPublicHosts.contains(request.url.host) => throw _refuse(
      request.url,
      NotPublicAddressRefused(request.url.host),
      refused,
    ),
    _ when unreachableHosts.contains(request.url.host) => throw _refuse(
      request.url,
      NotConnected(request.url.host, 'no address answered'),
      refused,
    ),
    OutgoingGet() => site(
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
      body == null ? '' : utf8.decode(body.bytes, allowMalformed: true),
      maxBytes,
    ),
  };
};

NothingSent _refuse(Uri url, NothingSent why, void Function(Uri)? refused) {
  refused?.call(url);
  return why;
}

/// Starts a [WebRequestDriver] for this process's user on a fresh socket,
/// closed when the test ends, and returns a caller of it, so every request
/// and answer crosses the wire. [notPublicHosts], [unreachableHosts] and
/// [refused] are as [callingFake] takes them, and need [http].
Future<CarriesOutWebRequests> startDriver(
  Map<Account, Credential> accounts, {
  FakeSite? http,
  Set<String> notPublicHosts = const {},
  Set<String> unreachableHosts = const {},
  void Function(Uri url)? refused,
  DateTime Function()? now,
  void Function(String line)? log,
  void Function(Uint8List bytes)? sentBytes,
  Map<ProgramRelease, ReadsBodyText> readers = const {},
  Map<ProgramRelease, BuildsBodyBytes> builders = const {},
  int maxBodyBytes = WebRequestDriver.defaultMaxBodyBytes,
}) async {
  if (http == null &&
      (notPublicHosts.isNotEmpty || unreachableHosts.isNotEmpty)) {
    throw ArgumentError('notPublicHosts and unreachableHosts need a fake http');
  }
  final socket = await freshSocket();
  final driver = await WebRequestDriver.start(
    accounts,
    caller: me,
    socket: socket,
    http: http == null
        ? null
        : callingFake(
            http,
            notPublicHosts: notPublicHosts,
            unreachableHosts: unreachableHosts,
            refused: refused,
            sentBytes: sentBytes,
          ),
    now: now,
    log: log,
    readers: readers,
    builders: builders,
    maxBodyBytes: maxBodyBytes,
  );
  addTearDown(driver.close);
  return CallerOverSocket(socket);
}

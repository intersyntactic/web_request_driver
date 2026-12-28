import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show UserId;
import 'package:is_web_request_driver/is_web_request_driver.dart';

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

/// A [WebRequestSender] under [accounts]. [notPublicHosts],
/// [unreachableHosts] and [refused] are as [callingFake] takes them, and need
/// [http].
WebRequestSender senderFor(
  Map<Account, Credential> accounts, {
  FakeSite? http,
  Set<String> notPublicHosts = const {},
  Set<String> unreachableHosts = const {},
  void Function(Uri url)? refused,
  DateTime Function()? now,
  void Function(String line)? log,
  void Function(Uint8List bytes)? sentBytes,
  SuitFiles? files,
  int maxBodyBytes = WebRequestSender.defaultMaxBodyBytes,
}) {
  if (http == null &&
      (notPublicHosts.isNotEmpty || unreachableHosts.isNotEmpty)) {
    throw ArgumentError('notPublicHosts and unreachableHosts need a fake http');
  }
  return WebRequestSender(
    accounts,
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
    files: files,
    maxBodyBytes: maxBodyBytes,
  );
}

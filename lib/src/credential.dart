import 'dart:io';

import 'package:checked_json/checked_json.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';

/// An account's secret, how it is shown, and where. Each kind is a way of
/// proving who you are, never a destination: what a destination is lives in
/// the account's file, not in this package.
sealed class Credential {
  /// Only [parse] makes one, so every rule it checks holds for every
  /// credential. The sets are copied, so no caller's set can widen them.
  Credential._({
    required Set<Origin> origins,
    required Map<Origin, Set<PathPrefix>> pathPrefixes,
    required this.created,
    required this.refusedBecause,
  }) : origins = Set.unmodifiable(origins),
       pathPrefixes = Map.unmodifiable({
         for (final MapEntry(:key, :value) in pathPrefixes.entries)
           key: Set<PathPrefix>.unmodifiable(value),
       });

  /// The only sites this account is ever shown to, each https.
  final Set<Origin> origins;

  /// For a site listed here, the only paths this account reaches there; a
  /// site of [origins] not listed is not bounded by path.
  final Map<Origin, Set<PathPrefix>> pathPrefixes;

  /// Whether this account may reach [path] on [origin], one of [origins].
  bool reaches(Origin origin, WebPath path) =>
      pathPrefixes[origin]?.any((p) => p.covers(path)) ?? true;

  /// Where a 2xx response names what the destination made, such as `id`; null
  /// when it makes nothing worth recording.
  final ResponseField? created;

  /// Where a non-2xx response names why, in a word, such as `error.code`; null
  /// when it doesn't. The rest of the body goes only to the driver's log,
  /// since the logbook keeps what it is given for good.
  final ResponseField? refusedBecause;

  /// [raw], an account's credential file, or a [FormatException] naming what
  /// is wrong with it but never its secret.
  static Credential parse(String raw) {
    final JsonObject json;
    try {
      json = JsonObject.decode(raw);
    } on FormatException {
      // Its message can quote the file, secret and all.
      throw const FormatException(
        'credential is not a JSON object checked_json reads (not JSON, not an '
        'object, a key twice, a number from 2^53 up, or a noncharacter)',
      );
    }
    final origins = switch (json['origins']) {
      final List<Object?> list when list.isNotEmpty => {
        for (final o in list)
          switch (o is String ? Origin.parse(o) : null) {
            // The secret is shown there, so never in the clear.
            final site? when site.value.isScheme('https') => site,
            // A site has no path or query to hold a secret, so it can be
            // named; text that isn't one is not repeated.
            final site? => throw FormatException('not an https origin: $site'),
            null => throw const FormatException('origins lists a non-origin'),
          },
      },
      _ => throw const FormatException('credential names no origins'),
    };
    final pathPrefixes = _pathPrefixes(json['pathPrefixes'], origins);
    final created = ResponseField._read(json, 'created');
    final refusedBecause = ResponseField._read(json, 'refusedBecause');
    return switch (json) {
      {
        'kind': 'client-credentials',
        'tokenUrl': final String tokenUrl,
        'clientId': final String clientId,
        'secret': final String secret,
      }
          when clientId.isNotEmpty && secret.isNotEmpty =>
        ClientCredentials._(
          tokenUrl: _https(tokenUrl),
          clientId: clientId,
          secret: secret,
          scope: switch (json['scope']) {
            null => null,
            final String scope => scope,
            _ => throw const FormatException('scope is not text'),
          },
          origins: origins,
          pathPrefixes: pathPrefixes,
          created: created,
          refusedBecause: refusedBecause,
        ),
      {'kind': 'bearer-token', 'token': final String token}
          when isSendableToken(token) =>
        BearerToken._(
          token: token,
          origins: origins,
          pathPrefixes: pathPrefixes,
          created: created,
          refusedBecause: refusedBecause,
        ),
      // A kind it knows is named; any other text is not repeated.
      {'kind': final String kind && ('client-credentials' || 'bearer-token')} =>
        throw FormatException('not a complete $kind credential'),
      {'kind': String()} => throw const FormatException(
        'credential names a kind it is not',
      ),
      _ => throw const FormatException('credential names no kind'),
    };
  }

  /// Every file in [directory], each a credential named for its account:
  /// what systemd's LoadCredential leaves in `$CREDENTIALS_DIRECTORY`.
  static Future<Map<Account, Credential>> load(Directory directory) async {
    final loaded = <Account, Credential>{};
    await for (final file in directory.list()) {
      if (file is! File) continue;
      final name = file.uri.pathSegments.last;
      final account =
          Account.parse(name) ??
          (throw FormatException('not an account name', name));
      try {
        loaded[account] = parse(await file.readAsString());
      } on FormatException catch (e) {
        throw FormatException('$account: ${e.message}');
      }
    }
    return loaded;
  }

  /// [raw], an object of site → path prefixes, each site one of [origins]
  /// with at least one prefix; empty when absent.
  static Map<Origin, Set<PathPrefix>> _pathPrefixes(
    Object? raw,
    Set<Origin> origins,
  ) => switch (JsonObject.parse(raw)) {
    _ when raw == null => const {},
    final bySite? => {
      for (final (site, value) in bySite.entries.map(
        (e) => (_pinnedSite(e.key, origins), e.value),
      ))
        site: _pinsOn(site, value),
    },
    _ => throw const FormatException('pathPrefixes is not an object'),
  };

  /// [raw] as one of [origins]. An error names only a site that parsed, so
  /// no other text from the file is repeated.
  static Origin _pinnedSite(String raw, Set<Origin> origins) =>
      switch (Origin.parse(raw)) {
        final site? when origins.contains(site) => site,
        final site? => throw FormatException(
          'pathPrefixes names $site, not one of origins',
        ),
        null => throw const FormatException('pathPrefixes names a non-origin'),
      };

  /// The prefixes [raw] lists for [site], at least one.
  static Set<PathPrefix> _pinsOn(Origin site, Object? raw) => switch (raw) {
    final List<Object?> list when list.isNotEmpty => {
      for (final p in list)
        (p is String ? PathPrefix.parse(p) : null) ??
            (throw FormatException(
              'pathPrefixes lists a non-prefix for $site',
            )),
    },
    _ => throw FormatException('pathPrefixes lists none for $site'),
  };

  /// The secret travels to it, so never in the clear.
  static Uri _https(String raw) {
    final uri = Uri.tryParse(raw);
    // wire-ok: the credential file's text, checked once as it becomes a Uri.
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      // Not repeated: its query can hold a key.
      throw const FormatException('tokenUrl is not an https url');
    }
    return uri;
  }
}

/// Whether [token] is one word of visible ASCII, so `Bearer <token>` goes
/// in an authorization header as it is. Looser than RFC 6750's form,
/// since real tokens such as Meta's `app-id|app-secret` fall outside it.
bool isSendableToken(String token) => _visibleAscii.hasMatch(token);

final _visibleAscii = RegExp(r'^[\x21-\x7e]+$');

/// OAuth 2's client-credentials grant: trades a client id and secret at
/// [tokenUrl] for a bearer token, kept until shortly before it expires.
final class ClientCredentials extends Credential {
  ClientCredentials._({
    required this.tokenUrl,
    required this.clientId,
    required this._secret,
    required this.scope,
    required super.origins,
    required super.pathPrefixes,
    required super.created,
    required super.refusedBecause,
  }) : super._();

  final Uri tokenUrl;
  final String clientId;
  final String _secret;
  final String? scope;

  String get tokenForm => Uri(
    queryParameters: {
      'grant_type': 'client_credentials',
      'client_id': clientId,
      'client_secret': _secret,
      'scope': ?scope,
    },
  ).query;
}

/// A bearer token issued ahead of time and kept as given, such as a Meta
/// system user's: nothing is fetched or refreshed.
final class BearerToken extends Credential {
  BearerToken._({
    required this._token,
    required super.origins,
    required super.pathPrefixes,
    required super.created,
    required super.refusedBecause,
  }) : super._();

  final String _token;

  String get authorization => 'Bearer $_token';
}

/// A text field in a JSON response body, by its path of keys: `id`, `error.code`
/// for `{"error": {"code": "…"}}`, or `messages.0.id`, where a number
/// indexes a list.
final class ResponseField {
  ResponseField._(this._keys);

  final List<String> _keys;

  /// [raw] as a path of keys separated by `.`, or null when a key is empty.
  static ResponseField? parse(String raw) {
    final keys = raw.split('.');
    return keys.any((k) => k.isEmpty) ? null : ResponseField._(keys);
  }

  static ResponseField? _read(Map<String, Object?> json, String name) =>
      switch (json[name]) {
        null => null,
        final String raw =>
          parse(raw) ?? (throw FormatException('$name is not a field path')),
        _ => throw FormatException('$name is not a field path'),
      };

  /// The most UTF-16 code units of a body [read] reads a field from: far
  /// more than an id or a reason needs, and small enough that no body this
  /// size can hold the driver up long.
  static const longestBodyRead = 64 * 1024;

  /// The non-empty text, or whole number as its digits, at this path in
  /// [body]; null when [body] is longer than [longestBodyRead], is not JSON
  /// checked_json reads, or has neither there. A lone surrogate or noncharacter in the text, written
  /// plainly or as a `\u` escape, is U+FFFD, so what the site said can
  /// always be recorded.
  String? read(String body) {
    // A body chosen to slow decoding (names that share one hash) costs time
    // with the square of its size, on the driver's one isolate.
    if (body.length > longestBodyRead) return null;
    JsonValue? at;
    try {
      at = JsonValue.decodeReplacingNonInterchangeCharacters(body);
    } on FormatException {
      return null;
    }
    for (final key in _keys) {
      at = switch (at) {
        final JsonObject object => object.valueAtKeyFromData(key),
        final JsonList list => switch (int.tryParse(key)) {
          final i? when i >= 0 && i < list.length => list[i],
          _ => null,
        },
        JsonString() ||
        JsonNumber() ||
        JsonBoolean() ||
        JsonNull() ||
        null => null,
      };
    }
    return switch (at) {
      final JsonString text when text.value.isNotEmpty => text.value,
      final JsonNumber number => switch (wholeNumber(number.value)) {
        final whole? => '$whole',
        null => null,
      },
      JsonString() ||
      JsonBoolean() ||
      JsonNull() ||
      JsonObject() ||
      JsonList() ||
      null => null,
    };
  }

  @override
  String toString() => _keys.join('.');
}

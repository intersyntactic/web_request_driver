import 'package:checked_json/checked_json.dart';

/// The errors OAuth 2 names for a token refused (RFC 6749, 4.1.2.1 and 5.2).
enum OAuthError {
  invalidRequest('invalid_request'),
  invalidClient('invalid_client'),
  invalidGrant('invalid_grant'),
  unauthorizedClient('unauthorized_client'),
  unsupportedGrantType('unsupported_grant_type'),
  invalidScope('invalid_scope'),
  serverError('server_error'),
  temporarilyUnavailable('temporarily_unavailable');

  const OAuthError(this.wire);

  /// The error as a token service writes it.
  final String wire;
}

/// Why a token service refused, in none of its own words. The request it
/// answers carries the account's secret and it can repeat what it was sent,
/// so this holds only names listed here and short numbers, never its text.
final class TokenRefusal {
  TokenRefusal._(this.error, this.hasOtherError, Iterable<int> codes)
    : codes = List.unmodifiable(codes);

  /// What [body] says. One that isn't a JSON object says nothing.
  factory TokenRefusal.read(String body) {
    final JsonObject? json;
    try {
      json = JsonObject.parse(
        JsonValue.decodeReplacingNonInterchangeCharacters(body),
      );
    } on FormatException {
      return TokenRefusal._(null, false, const []);
    }
    final named = json?.valueAtKeyFromData('error');
    final error = named is JsonString
        ? OAuthError.values.where((e) => e.wire == named.asString()).firstOrNull
        : null;
    final codes = json?.valueAtKeyFromData('error_codes');
    return TokenRefusal._(error, named != null && error == null, [
      if (codes is JsonList)
        for (final code in codes.take(_mostCodes))
          if (code is JsonNumber)
            if (wholeNumber(code.toJson()) case final whole?
                when whole > 0 && whole <= _largestCode)
              whole,
    ]);
  }

  static const _mostCodes = 5;

  /// Longer than Microsoft's codes, which have up to seven digits.
  static const _largestCode = 99999999;

  final OAuthError? error;

  /// Whether the service gave an error that is no [OAuthError].
  final bool hasOtherError;

  /// Microsoft's numbers for what was wrong, such as 7000215 for a wrong
  /// secret and 7000222 for an expired one. Other services give none.
  final List<int> codes;

  /// The error in words, for the logbook; null when the service gave none.
  String? get reason =>
      error?.wire ?? (hasOtherError ? 'an error not on the list' : null);

  /// The [reason] and [codes], for the log.
  @override
  String toString() => [
    reason ?? 'no error given',
    if (codes.isNotEmpty) 'codes ${codes.join(', ')}',
  ].join(', ');
}

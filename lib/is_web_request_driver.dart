/// Carries out web requests under its named accounts, each an
/// identity of its own. Holds each account's secret and applies it, so
/// neither a tool nor the logbook ever sees one.
library;

export 'src/credential.dart'
    show BearerToken, ClientCredentials, Credential, ResponseField;
export 'src/logbook_web_requests.dart';
export 'src/suit_files.dart';
export 'src/web_request_driver.dart' hide MethodOnTheWire;
export 'src/web_request_sender.dart' show WebRequestSender;

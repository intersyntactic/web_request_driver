/// Carries out web requests under its named accounts, each an
/// identity of its own. Holds each account's secret and applies it, so
/// neither a tool nor the logbook ever sees one.
library;

export 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show UserId;
export 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show Kernel, SocketUserReader;

export 'src/credential.dart'
    show BearerToken, ClientCredentials, Credential, ResponseField;
export 'src/logbook_web_requests.dart';
export 'src/web_request_driver.dart' hide MethodOnTheWire;
export 'src/web_request_sender.dart' show WebRequestSender;
export 'src/body_programs.dart';
export 'src/docx_programs.dart';

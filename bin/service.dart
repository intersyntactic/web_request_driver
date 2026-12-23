/// Runs the web request driver, which carries out web requests one of two
/// ways.
///
/// Today, as a service on a Unix socket for one user (see
/// `WebRequestDriver`):
///
///     WEB_REQUEST_DRIVER_SOCKET=/run/intersyntactic-web-driver/web-driver.sock \
///       WEB_REQUEST_DRIVER_CALLER=flight-director \
///       CREDENTIALS_DIRECTORY=... \
///       dart run is_web_request_driver:service
///
/// `WEB_REQUEST_DRIVER_CALLER` is the one user, by name or id, whose requests it
/// carries out.
///
/// From the cutover, as the one unit of the web driver, taking what the
/// flight director allows it from the logbook, when `DRIVER_NAME` names the driver:
///
///     DRIVER_NAME=web-driver \
///       LOGBOOK_READ_SOCKET=/run/intersyntactic-logbook-read/logbook.sock \
///       LOGBOOK_WRITE_SOCKET=/run/intersyntactic-logbook/logbook.sock \
///       CREDENTIALS_DIRECTORY=... \
///       dart run is_web_request_driver:service
///
/// Then it needs systemd's `INVOCATION_ID`, writes the driver's serving entry
/// once its start checks pass, and carries out each fetch and each set of
/// web requests the flight director allows the driver. The socket's variables must
/// be unset: a unit names one way. Only an unset `DRIVER_NAME` serves the
/// socket; set but empty or not the web driver's name, it exits.
///
/// Either way, systemd sets `CREDENTIALS_DIRECTORY` from `LoadCredential=`.
/// `DOCX_READER_SOCKET`, when set, is the docx reader's socket,
/// `/run/is-<agency>-docx-reader/reader.sock` and nowhere else: a grant to
/// read a Word document's text is carried out through it, and refused
/// before anything is sent when it is unset.
///
/// Exits 78 when it cannot start as configured, or when the logbook refuses
/// its serving entry or its subscription, which a restart would not change.
/// Closes cleanly on SIGTERM or SIGINT, after what is in flight.
library;

import 'dart:async';
import 'dart:io';

import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show ServingRefused, UnitRun, WebDriver;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName;
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_docx_module/is_docx_module.dart'
    show DocxProgram, docxModuleVersion;
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart'
    show ProgramRelease;
import 'package:is_web_request_driver/is_web_request_driver.dart';

Future<void> main() async {
  // Watched before anything starts, so a stop that arrives during start-up
  // closes cleanly instead of killing the process.
  final stop = _stopSignal();
  final env = Platform.environment;
  final credentials =
      env['CREDENTIALS_DIRECTORY'] ?? _fail('CREDENTIALS_DIRECTORY is not set');
  final Map<Account, Credential> accounts;
  try {
    accounts = await Credential.load(Directory(credentials));
  } on Exception catch (e) {
    _fail('$e');
  }
  final programs = _bodyPrograms(env);
  switch (env['DRIVER_NAME']) {
    case null:
      await _serveTheSocket(env, accounts, programs, stop);
    case final name:
      final driver = DriverName.parse(name);
      if (driver == null || WebDriver.named(driver) == null) {
        _fail('DRIVER_NAME "$name" is not ${WebDriver.web.name}');
      }
      await _takeFromTheLogbook(env, accounts, programs, stop);
  }
}

/// The programs this driver runs on a body, each under the release a
/// grant names: is_docx_module's builder of a `.docx` from Markdown, and its
/// reader of a `.docx`'s text when `DOCX_READER_SOCKET` names the reader's
/// socket. A release that doesn't parse stops the start here rather than
/// every request later.
typedef BodyPrograms = ({
  Map<ProgramRelease, ReadsBodyText> readers,
  Map<ProgramRelease, BuildsBodyBytes> builders,
});

BodyPrograms _bodyPrograms(Map<String, String> env) {
  ProgramRelease release(DocxProgram program) =>
      docxRelease(program) ??
      _fail(
        '${program.releaseName}@$docxModuleVersion is not a program release',
      );
  final builders = {release(DocxProgram.markdownToDocx): buildDocx};
  final socket = env['DOCX_READER_SOCKET'];
  if (socket == null) return (readers: const {}, builders: builders);
  if (!isDocxReaderSocketPath(socket)) {
    _fail(
      'DOCX_READER_SOCKET "$socket" is not '
      '/run/is-<agency>-docx-reader/reader.sock',
    );
  }
  return (
    readers: {
      release(DocxProgram.docxToText): DocxReaderOverSocket(File(socket)).read,
    },
    builders: builders,
  );
}

Future<void> _serveTheSocket(
  Map<String, String> env,
  Map<Account, Credential> accounts,
  BodyPrograms programs,
  Future<void> stop,
) async {
  final [socket, caller] = [
    for (final name in [
      'WEB_REQUEST_DRIVER_SOCKET',
      'WEB_REQUEST_DRIVER_CALLER',
    ])
      env[name] ?? _fail('$name is not set'),
  ];
  final number = _uidOf(caller) ?? _fail('no user $caller');
  final uid =
      UserId.parse(number) ??
      _fail('$caller is uid $number, which names no single user');
  final WebRequestDriver driver;
  try {
    driver = await WebRequestDriver.start(
      accounts,
      caller: uid,
      socket: File(socket),
      log: stdout.writeln,
      readers: programs.readers,
      builders: programs.builders,
    );
  } on Object catch (e) {
    _fail('$e');
  }
  stdout.writeln(
    'listening on $socket for $caller, '
    'accounts: ${accounts.keys.join(' ')}',
  );
  await stop;
  await driver.close();
  exit(0);
}

Future<void> _takeFromTheLogbook(
  Map<String, String> env,
  Map<Account, Credential> accounts,
  BodyPrograms programs,
  Future<void> stop,
) async {
  for (final name in [
    'WEB_REQUEST_DRIVER_SOCKET',
    'WEB_REQUEST_DRIVER_CALLER',
  ]) {
    if (env.containsKey(name)) {
      _fail('$name is set with DRIVER_NAME; a unit names one way');
    }
  }
  final run =
      UnitRun.fromEnvironment(env) ??
      _fail('INVOCATION_ID is not a run id (${env['INVOCATION_ID']})');
  final [readSocket, writeSocket] = [
    for (final name in ['LOGBOOK_READ_SOCKET', 'LOGBOOK_WRITE_SOCKET'])
      env[name] ?? _fail('$name is not set'),
  ];
  final number = _ownUid();
  final user =
      UserId.parse(number) ?? _fail('runs as uid $number, which names no one');
  final takeLoop = takeLoopOfAllowedWebActions(
    entries: WebRequestTakeEntries(run, user, stdout.writeln),
    subscribe: LogbookReader(readSocket).subscribe,
    write: LogbookWriter(writeSocket).write,
    web: WebRequestSender(
      accounts,
      log: stdout.writeln,
      readers: programs.readers,
      builders: programs.builders,
    ),
  );
  stdout.writeln(
    'taking web requests allowed to ${WebDriver.web.name} from the logbook '
    'as uid $number, run ${run.id}, accounts: ${accounts.keys.join(' ')}',
  );
  // close() waits for the requests already going out and their outcomes,
  // so a stop mid-request records what was done rather than leaving the
  // next process to say it may have run. run() can return before that, so
  // the exit waits on close(), not on run().
  final stopped = stop.then((_) => takeLoop.close());
  try {
    await takeLoop.run();
  } on ServingRefused catch (e) {
    _fail('$e');
  } on ReadRefused catch (e) {
    _fail('the logbook refused its subscription: ${e.why}');
  }
  await stopped;
  exit(0);
}

/// Completes on the first SIGTERM or SIGINT.
Future<void> _stopSignal() {
  final stop = Completer<void>();
  for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigint]) {
    signal.watch().listen((_) {
      if (!stop.isCompleted) stop.complete();
    });
  }
  return stop.future;
}

int _ownUid() =>
    int.tryParse(_id(['-u']).stdout.toString().trim()) ??
    _fail('id -u gave no uid');

int? _uidOf(String user) {
  if (int.tryParse(user) case final uid?) return uid;
  final r = _id(['-u', user]);
  return r.exitCode == 0 ? int.tryParse(r.stdout.toString().trim()) : null;
}

/// `id` with [arguments]; one that can't run is a misconfigured host, so
/// the service stops rather than restarting.
ProcessResult _id(List<String> arguments) {
  try {
    return Process.runSync('id', arguments);
  } on ProcessException catch (e) {
    _fail('id could not run: ${e.message}');
  }
}

Never _fail(String why) {
  stderr.writeln('is_web_request_driver service: $why');
  exit(78);
}

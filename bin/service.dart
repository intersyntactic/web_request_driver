/// Runs the web request driver as the one unit of the web driver, taking what
/// the flight director allows it from the logbook:
///
///     DRIVER_NAME=web-driver \
///       LOGBOOK_READ_SOCKET=/run/intersyntactic-logbook-read/logbook.sock \
///       LOGBOOK_WRITE_SOCKET=/run/intersyntactic-logbook/logbook.sock \
///       CREDENTIALS_DIRECTORY=... \
///       dart run is_web_request_driver:service
///
/// It needs systemd's `INVOCATION_ID`, writes the driver's serving entry once
/// its start checks pass, and carries out each web action the flight director
/// allows the driver. systemd sets `CREDENTIALS_DIRECTORY` from
/// `LoadCredential=`.
///
/// Exits 78 when it cannot start as configured, a suit's folder could not
/// be held open on this system, or when the logbook refuses
/// its serving entry or its subscription, which a restart would not change.
/// Closes cleanly on SIGTERM or SIGINT, after what is in flight.
library;

import 'dart:async';
import 'dart:io';

import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show ServingRefused, UnitRun;
import 'package:is_driver_vocabulary/is_driver_vocabulary.dart' show WebDriver;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName, UserId;
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';

Future<void> main() async {
  // Watched before anything starts, so a stop that arrives during start-up
  // closes cleanly instead of killing the process.
  final stop = _stopSignal();
  final env = Platform.environment;
  if (SuitFiles.whyNoFolderCanBeHeld() case final why?) _fail(why);
  final credentials =
      env['CREDENTIALS_DIRECTORY'] ?? _fail('CREDENTIALS_DIRECTORY is not set');
  final Map<Account, Credential> accounts;
  try {
    accounts = await Credential.load(Directory(credentials));
  } on Exception catch (e) {
    _fail('$e');
  }
  final name = env['DRIVER_NAME'] ?? _fail('DRIVER_NAME is not set');
  final driver = DriverName.parse(name);
  if (driver == null || WebDriver.named(driver) == null) {
    _fail('DRIVER_NAME "$name" is not ${WebDriver.web.name}');
  }
  await _takeFromTheLogbook(env, accounts, stop);
}

Future<void> _takeFromTheLogbook(
  Map<String, String> env,
  Map<Account, Credential> accounts,
  Future<void> stop,
) async {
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
    web: WebRequestSender(accounts, log: stdout.writeln),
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

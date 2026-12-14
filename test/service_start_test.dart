import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// The service's start checks, run as the real program: each configuration
/// it can't start under exits 78 and says why, before it serves anything.
void main() {
  late Directory credentials;

  setUpAll(() async {
    credentials = await Directory.systemTemp.createTemp('service-start');
  });

  tearDownAll(() => credentials.delete(recursive: true));

  Map<String, String> environment(Map<String, String> env) => {
    'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
    'HOME': Platform.environment['HOME'] ?? '/',
    'CREDENTIALS_DIRECTORY': credentials.path,
    ...env,
  };

  /// Runs the service with only [env] (and what it needs to find `id`).
  Future<ProcessResult> start(Map<String, String> env) => Process.run(
    Platform.resolvedExecutable,
    ['bin/service.dart'],
    environment: environment(env),
    includeParentEnvironment: false,
  ).timeout(const Duration(seconds: 60));

  const run = '0123456789abcdef0123456789abcdef';
  const sockets = {
    'LOGBOOK_READ_SOCKET': '/nonexistent/r.sock',
    'LOGBOOK_WRITE_SOCKET': '/nonexistent/w.sock',
  };

  void refuses(String what, Map<String, String> env, String why) =>
      test(what, () async {
        final result = await start(env);
        expect(result.exitCode, 78, reason: '${result.stderr}');
        expect('${result.stderr}', contains(why));
      });

  group('with DRIVER_NAME set, it will not start', () {
    refuses('empty', {
      'DRIVER_NAME': '',
      'INVOCATION_ID': run,
      ...sockets,
    }, 'DRIVER_NAME "" is not web-driver');
    refuses('naming another driver', {
      'DRIVER_NAME': 'chat-gpt-driver',
      'INVOCATION_ID': run,
      ...sockets,
    }, 'is not web-driver');
    refuses('naming no driver at all', {
      'DRIVER_NAME': 'Web Driver',
      'INVOCATION_ID': run,
      ...sockets,
    }, 'is not web-driver');
    refuses('without INVOCATION_ID', {
      'DRIVER_NAME': 'web-driver',
      ...sockets,
    }, 'INVOCATION_ID is not a run id');
    refuses('with a malformed INVOCATION_ID', {
      'DRIVER_NAME': 'web-driver',
      'INVOCATION_ID': 'not-a-run',
      ...sockets,
    }, 'INVOCATION_ID is not a run id');
    for (final name in [
      'WEB_REQUEST_DRIVER_SOCKET',
      'WEB_REQUEST_DRIVER_CALLER',
    ]) {
      refuses('with $name set too', {
        'DRIVER_NAME': 'web-driver',
        'INVOCATION_ID': run,
        name: 'x',
        ...sockets,
      }, '$name is set with DRIVER_NAME');
    }
    refuses('without a logbook socket', {
      'DRIVER_NAME': 'web-driver',
      'INVOCATION_ID': run,
      'LOGBOOK_READ_SOCKET': '/nonexistent/r.sock',
    }, 'LOGBOOK_WRITE_SOCKET is not set');
  });

  refuses('as web-driver, with no id command to find its own uid', {
    'DRIVER_NAME': 'web-driver',
    'INVOCATION_ID': run,
    ...sockets,
    'PATH': '/nonexistent',
  }, 'id could not run');

  refuses(
    'with DRIVER_NAME unset, it serves the socket, which needs its own '
        'variables',
    {...sockets, 'INVOCATION_ID': run},
    'WEB_REQUEST_DRIVER_SOCKET is not set',
  );

  /// The first line the service says when taking from the logbook under
  /// [env], after which it is stopped and must exit 0.
  Future<String> firstLineTaking(Map<String, String> env) async {
    final process = await Process.start(
      Platform.resolvedExecutable,
      ['bin/service.dart'],
      environment: environment({
        'DRIVER_NAME': 'web-driver',
        'INVOCATION_ID': run,
        ...sockets,
        ...env,
      }),
      includeParentEnvironment: false,
    );
    final said = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final first = await said.first.timeout(const Duration(seconds: 60));
    process.kill(ProcessSignal.sigterm);
    expect(await process.exitCode.timeout(const Duration(seconds: 10)), 0);
    return first;
  }

  test('as web-driver, it says it is taking from the logbook, and exits 0 '
      'on SIGTERM', () async {
    final first = await firstLineTaking({});
    expect(first, startsWith('taking web requests allowed to web-driver'));
    expect(first, endsWith('replying as: none'));
  });

  test('as web-driver, it names the sign-ins it replies as: those whose '
      'credential names created', () async {
    final signIns = await Directory.systemTemp.createTemp('service-replying');
    addTearDown(() => signIns.delete(recursive: true));
    for (final (name, created) in [('replier', 'id'), ('reader', null)]) {
      await File('${signIns.path}/$name').writeAsString(
        jsonEncode({
          'kind': 'bearer-token',
          'token': 'secret',
          'origins': ['https://chat.example'],
          'created': ?created,
        }),
      );
    }
    final first = await firstLineTaking({
      'CREDENTIALS_DIRECTORY': signIns.path,
    });
    expect(first, contains('reader'));
    expect(first, endsWith('replying as: replier'));
  });
}

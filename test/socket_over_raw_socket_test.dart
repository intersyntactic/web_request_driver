import 'dart:async';
import 'dart:io';

import 'package:is_web_request_driver/src/socket_over_raw_socket.dart';
import 'package:test/test.dart';

void main() {
  late ServerSocket server;
  late List<Socket> accepted;

  setUp(() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    accepted = [];
    server.listen(accepted.add);
  });

  tearDown(() async {
    for (final socket in accepted) {
      socket.destroy();
    }
    await server.close();
  });

  test(
    'ends a stream being written when destroyed between its chunks',
    () async {
      final socket = SocketOverRawSocket.plain(
        await RawSocket.connect(InternetAddress.loopbackIPv4, server.port),
      );
      final source = StreamController<List<int>>();
      addTearDown(source.close);
      final adding = socket.addStream(source.stream);
      source.add([1, 2, 3]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      socket.destroy();
      await expectLater(
        adding.timeout(const Duration(seconds: 2)),
        throwsA(isA<SocketException>()),
      );
      expect(source.hasListener, isFalse);
    },
  );
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_docx_module/is_docx_module.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:test/test.dart';

import 'start_driver.dart';

/// What a fake reader was sent on one connection: the request line, the
/// bytes after it, and whether the driver ended its side.
typedef Received = ({String line, Uint8List bytes, bool ended});

void main() {
  late File socket;
  late List<Received> received;

  final request = DocxReadRequest.of(length: 4, offset: 0, maxChars: 10)!;
  final document = Uint8List.fromList([1, 2, 3, 4]);

  /// A reader on [socket] that reads one request to the end of the stream
  /// and answers with [answer]'s bytes, or never answers when it is null.
  Future<void> fakeReader(List<int>? Function(Received got) answer) async {
    final server = await ServerSocket.bind(
      InternetAddress(socket.path, type: InternetAddressType.unix),
      0,
    );
    addTearDown(server.close);
    server.listen((connection) async {
      final all = BytesBuilder(copy: false);
      var ended = false;
      try {
        await for (final chunk in connection.timeout(
          const Duration(seconds: 2),
        )) {
          all.add(chunk);
        }
        ended = true;
      } on TimeoutException {
        // The driver never ended its side.
      }
      final bytes = all.takeBytes();
      final newline = bytes.indexOf(10);
      final got = (
        line: newline < 0 ? '' : utf8.decode(bytes.sublist(0, newline)),
        bytes: newline < 0 ? bytes : bytes.sublist(newline + 1),
        ended: ended,
      );
      received.add(got);
      final reply = answer(got);
      if (reply == null) return;
      connection.add(reply);
      await connection.close();
    });
  }

  /// [json] as the reader writes an answer: one line, naming [reader],
  /// this driver's release unless a test says otherwise.
  List<int> line(
    Map<String, Object?> json, {
    String? reader = docxModuleVersion,
  }) => utf8.encode('${jsonEncode({...json, 'reader': ?reader})}\n');

  DocxReaderOverSocket client({Duration? timeLimit}) => DocxReaderOverSocket(
    socket,
    owner: me,
    timeLimit: timeLimit ?? DocxReaderOverSocket.defaultTimeLimit,
  );

  String whyNot(TextRead read) => (read as TextNotRead).why;

  setUp(() async {
    socket = await freshSocket();
    received = [];
  });

  test('sends the request line and the bytes, ends its side, and takes a '
      'window that answers the request', () async {
    await fakeReader(
      (_) => line({
        'window': {'text': 'héllo 🙂', 'start': 0, 'end': 7, 'total': 20},
      }),
    );
    final read = await client().read(document, offset: 0, maxChars: 10);
    final window = read as TextWindowRead;
    expect(window.text, 'héllo 🙂');
    expect(window.start, 0);
    expect(window.total, 20);
    expect(received.single.line, jsonEncode(request.toJson()));
    expect(received.single.bytes, document);
    expect(received.single.ended, isTrue);
  });

  test('a window wider than the reader cuts asks for what it cuts', () async {
    await fakeReader((_) => line({'refused': 'timedOut'}));
    await client().read(document, offset: 0, maxChars: 500000);
    expect(jsonDecode(received.single.line), {
      'length': 4,
      'offset': 0,
      'maxChars': maxWindowChars,
    });
  });

  test('an empty body is not sent to the reader', () async {
    await fakeReader((_) => line({'refused': 'timedOut'}));
    expect(
      whyNot(await client().read(Uint8List(0), offset: 0, maxChars: 10)),
      'an empty body is no Word document',
    );
    expect(received, isEmpty);
  });

  test('an answer cut by another release is refused', () async {
    await fakeReader((_) => line({'refused': 'timedOut'}, reader: '0.4.9'));
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      'reader 0.4.9 answered; this driver reads with $docxModuleVersion',
    );
  });

  test('an answer naming no release says so', () async {
    await fakeReader((_) => line({'refused': 'timedOut'}, reader: null));
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      "the reader's answer names no module release",
    );
  });

  test('a refusal is its reason alone', () async {
    await fakeReader((_) => line({'refused': 'expansionRatioTooHigh'}));
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      'the reader refused: expansionRatioTooHigh',
    );
  });

  test('a window the request did not ask for is refused', () async {
    await fakeReader(
      (_) => line({
        'window': {'text': 'hello', 'start': 3, 'end': 8, 'total': 20},
      }),
    );
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      'the reader answered a window the request did not ask for',
    );
  });

  test('a window longer than asked is refused', () async {
    await fakeReader(
      (_) => line({
        'window': {'text': 'x' * 11, 'start': 0, 'end': 11, 'total': 20},
      }),
    );
    expect(
      await client().read(document, offset: 0, maxChars: 10),
      isA<TextNotRead>(),
    );
  });

  test('an answer past its cap is refused unread', () async {
    final cap = DocxReaderOverSocket.answerCap(request);
    await fakeReader((_) => List.filled(cap + 1, 0x20));
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      'the reader answered over $cap bytes',
    );
  });

  test('an answer that is not UTF-8 is refused', () async {
    await fakeReader((_) => [0xff, 0xfe, 10]);
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      'the reader answered bytes not UTF-8',
    );
  });

  test('more than one line is refused', () async {
    await fakeReader(
      (_) => [
        ...line({'refused': 'timedOut'}),
        ...line({'refused': 'timedOut'}),
      ],
    );
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      'the reader did not answer one line',
    );
  });

  test('an answer that is no answer is refused, without its text', () async {
    await fakeReader((_) => line({'refused': 'a stranger says hi'}));
    final why = whyNot(await client().read(document, offset: 0, maxChars: 10));
    expect(why, 'the reader answered no answer');
    expect(why, isNot(contains('stranger')));
  });

  test('no reader listening is no window', () async {
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      "the reader's socket is not a socket",
    );
  });

  test('a reader that never answers is given up on', () async {
    await fakeReader((_) => null);
    expect(
      whyNot(
        await client(timeLimit: const Duration(milliseconds: 300))
            .read(document, offset: 0, maxChars: 10),
      ),
      'the reader did not answer in time',
    );
  });

  test('a listener that is not the expected user is sent nothing', () async {
    await fakeReader((_) => null);
    final someoneElse = UserId.parse(myUid + 1)!;
    final read = await DocxReaderOverSocket(
      socket,
      owner: someoneElse,
      folderOwner: (_) async => someoneElse.number,
    ).read(document, offset: 0, maxChars: 10);
    expect(whyNot(read), startsWith("the reader's socket: "));
    // The fake reader sees the connection close with nothing on it.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(received.single.bytes, isEmpty);
    expect(received.single.line, isEmpty);
  });

  test('a socket folder others can write in is not connected to', () async {
    await fakeReader((_) => line({'refused': 'timedOut'}));
    await Process.run('chmod', ['0777', socket.parent.path]);
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      "the reader's socket folder is not uid $myUid's alone",
    );
    expect(received, isEmpty);
  });

  test('a socket folder someone else owns is not connected to', () async {
    await fakeReader((_) => line({'refused': 'timedOut'}));
    final read = await DocxReaderOverSocket(
      socket,
      owner: me,
      folderOwner: (_) async => myUid + 1,
    ).read(document, offset: 0, maxChars: 10);
    expect(
      whyNot(read),
      "the reader's socket folder is not uid $myUid's alone",
    );
    expect(received, isEmpty);
  });

  test('a link in place of the socket is not followed', () async {
    final elsewhere = await freshSocket();
    final server = await ServerSocket.bind(
      InternetAddress(elsewhere.path, type: InternetAddressType.unix),
      0,
    );
    addTearDown(server.close);
    var connected = false;
    server.listen((connection) {
      connected = true;
      connection.destroy();
    });
    await Link(socket.path).create(elsewhere.path);
    expect(
      whyNot(await client().read(document, offset: 0, maxChars: 10)),
      "the reader's socket is not a socket",
    );
    expect(connected, isFalse);
  });

  test('only the unit\'s path under /run is a reader socket path', () {
    for (final path in [
      '/run/is-enspyr-docx-reader/reader.sock',
      '/run/is-hart-docx-reader/reader.sock',
      '/run/is-two-part-docx-reader/reader.sock',
    ]) {
      expect(isDocxReaderSocketPath(path), isTrue, reason: path);
    }
    for (final path in [
      '/tmp/is-enspyr-docx-reader/reader.sock',
      '/run/is-enspyr-docx-reader/other.sock',
      '/run/is--docx-reader/reader.sock',
      '/run/is-Enspyr-docx-reader/reader.sock',
      '/run/is-enspyr-docx-reader/../x/reader.sock',
      '/run/is-enspyr-docx-reader/sub/reader.sock',
      '/run/is-enspyr-docx-reader/reader.sock/',
      'run/is-enspyr-docx-reader/reader.sock',
      '/run/is-enspyr-docx-reader/reader.sock\n',
    ]) {
      expect(isDocxReaderSocketPath(path), isFalse, reason: path);
    }
  });

  test("the folder's owner is read from ls", () async {
    expect(await folderOwnerByLs(socket.parent), myUid);
  });
}

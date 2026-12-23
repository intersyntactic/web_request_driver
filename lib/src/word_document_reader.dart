import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonObject;
import 'package:is_docx_module/is_docx_module.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show UserId;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';

/// What asking the docx reader for a window of a Word document's text came
/// to.
sealed class WordTextRead {
  const WordTextRead();
}

/// A window that answers the request it was read for
/// ([DocxWindowAnswer.answers]).
final class WordTextWindowRead extends WordTextRead {
  const WordTextWindowRead(this.window);

  final DocxWindowAnswer window;
}

/// No window, and [why]. [why] never holds text from the document or from
/// the reader: only a refusal's closed reason or what the driver saw.
final class WordTextNotRead extends WordTextRead {
  const WordTextNotRead(this.why);

  final String why;
}

/// Reads a window of [document]'s text as [request] asks.
typedef ReadsWordDocumentText = Future<WordTextRead> Function(
  DocxReadRequest request,
  Uint8List document,
);

/// The uid that owns [folder] itself, not what it links to; null when it
/// can't be read.
typedef ReadsFolderOwner = Future<int?> Function(Directory folder);

/// [ReadsFolderOwner] by `ls -nd`, whose third field is the numeric owner
/// on Linux and macOS alike; `dart:io`'s [FileStat] has no owner.
Future<int?> folderOwnerByLs(Directory folder) async {
  final ProcessResult r;
  try {
    r = await Process.run('ls', ['-nd', '--', folder.path]);
  } on ProcessException {
    return null;
  }
  if (r.exitCode != 0) return null;
  final fields = '${r.stdout}'.trim().split(RegExp(r'\s+'));
  return fields.length > 2 ? int.tryParse(fields[2]) : null;
}

/// Whether [path] is where a docx reader's unit puts its socket:
/// `/run/is-<agency>-docx-reader/reader.sock`. Every folder above the
/// socket's is then root's by construction, so no one else can move a
/// folder of their own into its place; the client checks the last one.
bool isDocxReaderSocketPath(String path) => _readerSocketPath.hasMatch(path);

final _readerSocketPath = RegExp(
  r'^/run/is-[a-z0-9]+(-[a-z0-9]+)*-docx-reader/reader\.sock$',
);

/// The docx reader's client, over the reader's Unix socket at [socket].
///
/// The reader parses a stranger's zip, so it runs as its own user with no
/// network and no secrets, and this process never parses one. Its answer
/// is untrusted: capped in size, timed, decoded as strict UTF-8 and checked
/// against the request.
///
/// Who is listening is checked before a byte is sent. systemd listens for
/// the reader (one process per connection), so the kernel names root as
/// the listener, never the reader's user. What proves it is root's is the
/// socket's folder: owned by root and writable by no one else, so no one
/// else could have put a listener or a link there; the socket is a socket,
/// not a link; and the listener the kernel names is root.
final class DocxReaderOverSocket {
  /// A client of the reader on [socket], whose folder's owner and
  /// listener must both be [owner] (root unless a test says otherwise),
  /// giving up after [timeLimit] in all. [_folderOwner] reads the folder's
  /// owner, by `ls` unless a test says otherwise.
  DocxReaderOverSocket(
    this.socket, {
    UserId? owner,
    SocketUserReader? socketUserReader,
    this._folderOwner = folderOwnerByLs,
    this.timeLimit = defaultTimeLimit,
  }) : _owner = owner ?? _root,
       _listenerCheck = SocketUserCheck.only(
         owner ?? _root,
         reader: socketUserReader,
       );

  final File socket;
  final UserId _owner;
  final SocketUserCheck _listenerCheck;
  final ReadsFolderOwner _folderOwner;

  /// Longer than the reader's own limit, so a slow read is answered by the
  /// reader's `timedOut` before this one fires.
  static const defaultTimeLimit = Duration(seconds: 15);
  final Duration timeLimit;

  static final _root = UserId.parse(0)!;

  /// Group and others' write bits.
  static const _writableByOthers = 0x12;

  /// The most bytes an answer to [request] can need: every character
  /// written as a six-byte `\u` escape, and a line's worth of fields.
  static int answerCap(DocxReadRequest request) => request.maxChars * 6 + 1024;

  /// A window of [document]'s text as [request] asks, or why there is
  /// none.
  Future<WordTextRead> read(DocxReadRequest request, Uint8List document) async {
    final folder = await socket.parent.stat();
    if (folder.type != FileSystemEntityType.directory ||
        folder.mode & _writableByOthers != 0 ||
        await _folderOwner(socket.parent) != _owner.number) {
      return WordTextNotRead(
        "the reader's socket folder is not uid ${_owner.number}'s alone",
      );
    }
    if (await FileSystemEntity.type(socket.path, followLinks: false) !=
        FileSystemEntityType.unixDomainSock) {
      return const WordTextNotRead("the reader's socket is not a socket");
    }
    final Socket connection;
    try {
      // The limit goes to connect itself, which cancels the attempt, so a
      // connection that opens late is never left open.
      connection = await Socket.connect(
        InternetAddress(socket.path, type: InternetAddressType.unix),
        0,
        timeout: timeLimit,
      );
    } on SocketException {
      return const WordTextNotRead('the reader could not be connected to');
    }
    try {
      return await _exchange(connection, request, document).timeout(timeLimit);
    } on TimeoutException {
      return const WordTextNotRead('the reader did not answer in time');
    } on SocketException {
      return const WordTextNotRead("the reader's connection failed");
    } finally {
      connection.destroy();
    }
  }

  Future<WordTextRead> _exchange(
    Socket connection,
    DocxReadRequest request,
    Uint8List document,
  ) async {
    if (_listenerCheck.decide(connection) case final verdict
        when verdict is! Allowed) {
      return WordTextNotRead("the reader's socket: $verdict");
    }
    connection
      ..add(utf8.encode('${jsonEncode(request.toJson())}\n'))
      ..add(document);
    // Ends this side, so the reader sees the end of the bytes; it refuses
    // any past `length`, and waits for this before answering.
    await connection.close();

    final cap = answerCap(request);
    final answer = BytesBuilder(copy: false);
    await for (final chunk in connection) {
      if (answer.length + chunk.length > cap) {
        return WordTextNotRead('the reader answered over $cap bytes');
      }
      answer.add(chunk);
    }
    final String line;
    try {
      line = utf8.decode(answer.takeBytes());
    } on FormatException {
      return const WordTextNotRead('the reader answered bytes not UTF-8');
    }
    if (line.indexOf('\n') != line.length - 1) {
      return const WordTextNotRead('the reader did not answer one line');
    }
    final DocxReadAnswer decoded;
    try {
      decoded = DocxReadAnswer.fromJson(
        JsonObject.decodeReplacingNonInterchangeCharacters(line),
      );
    } on FormatException {
      return const WordTextNotRead('the reader answered no answer');
    }
    return switch (decoded) {
      DocxRefusalAnswer(:final reason) => WordTextNotRead(
        'the reader refused: ${reason.name}',
      ),
      final DocxWindowAnswer window when window.answers(request) =>
        WordTextWindowRead(window),
      DocxWindowAnswer() => const WordTextNotRead(
        'the reader answered a window the request did not ask for',
      ),
    };
  }
}

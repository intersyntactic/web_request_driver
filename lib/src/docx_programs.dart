import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonObject;
import 'package:is_docx_module/is_docx_module.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show UserId;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart'
    show ProgramRelease;

import 'body_programs.dart';

/// [program] at the release of is_docx_module this driver links, as a
/// grant names it. Null only for a version string that doesn't parse,
/// which the service refuses to start with.
ProgramRelease? docxRelease(DocxProgram program) =>
    ProgramRelease.parse(name: program.releaseName, version: docxModuleVersion);

/// is_docx_module's builder of a `.docx` from Markdown, as this driver runs
/// it: in this process, since what it is given is text a flight rule
/// allowed, not a stranger's zip.
BodyBuild buildDocx(String markdown) =>
    switch (buildDocxFromMarkdown(markdown)) {
      DocxBuilt(:final bytes) => BodyBuilt(bytes),
      DocxBuildRefused(:final reason, :final line) => BodyNotBuilt(
        'refused: ${reason.name}${line == 0 ? '' : ' at line $line'}',
      ),
    };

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

  /// A window of [body]'s text, up to [maxChars] characters from [offset],
  /// or why there is none. The reader cuts at most [maxWindowChars] at
  /// once, so a wider window asks for that many: fewer than asked is a
  /// window the grant allows, as a window ending at a line break is.
  Future<TextRead> read(
    Uint8List body, {
    required int offset,
    required int maxChars,
  }) async {
    final request = DocxReadRequest.of(
      length: body.length,
      offset: offset,
      maxChars: maxChars < maxWindowChars ? maxChars : maxWindowChars,
    );
    if (request == null) {
      return const TextNotRead('an empty body is no Word document');
    }
    final document = body;
    final folder = await socket.parent.stat();
    if (folder.type != FileSystemEntityType.directory ||
        folder.mode & _writableByOthers != 0 ||
        await _folderOwner(socket.parent) != _owner.number) {
      return TextNotRead(
        "the reader's socket folder is not uid ${_owner.number}'s alone",
      );
    }
    if (await FileSystemEntity.type(socket.path, followLinks: false) !=
        FileSystemEntityType.unixDomainSock) {
      return const TextNotRead("the reader's socket is not a socket");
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
      return const TextNotRead('the reader could not be connected to');
    }
    try {
      return await _exchange(connection, request, document).timeout(timeLimit);
    } on TimeoutException {
      return const TextNotRead('the reader did not answer in time');
    } on SocketException {
      return const TextNotRead("the reader's connection failed");
    } finally {
      connection.destroy();
    }
  }

  Future<TextRead> _exchange(
    Socket connection,
    DocxReadRequest request,
    Uint8List document,
  ) async {
    if (_listenerCheck.decide(connection) case final verdict
        when verdict is! Allowed) {
      return TextNotRead("the reader's socket: $verdict");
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
        return TextNotRead('the reader answered over $cap bytes');
      }
      answer.add(chunk);
    }
    final String line;
    try {
      line = utf8.decode(answer.takeBytes());
    } on FormatException {
      return const TextNotRead('the reader answered bytes not UTF-8');
    }
    if (line.indexOf('\n') != line.length - 1) {
      return const TextNotRead('the reader did not answer one line');
    }
    final JsonObject json;
    try {
      json = JsonObject.decodeReplacingNonInterchangeCharacters(line);
    } on FormatException {
      return const TextNotRead('the reader answered no answer');
    }
    // A reader built before answers named their release (0.4.0) leaves
    // this out: a deploy mistake, said plainly rather than as no answer.
    if (!json.containsKey('reader')) {
      return const TextNotRead("the reader's answer names no module release");
    }
    final DocxReadAnswer decoded;
    try {
      decoded = DocxReadAnswer.fromJson(json);
    } on FormatException {
      return const TextNotRead('the reader answered no answer');
    }
    // The release that cut the window must be the one the grant names,
    // which is the one this driver links.
    if (!decoded.cutByThisRelease) {
      return TextNotRead(
        'reader ${decoded.reader} answered; '
        'this driver reads with $docxModuleVersion',
      );
    }
    return switch (decoded) {
      DocxRefusalAnswer(:final reason) => TextNotRead(
        'the reader refused: ${reason.name}',
      ),
      final DocxWindowAnswer window when window.answers(request) =>
        TextWindowRead(
          text: window.text,
          start: window.start,
          total: window.total,
        ),
      DocxWindowAnswer() => const TextNotRead(
        'the reader answered a window the request did not ask for',
      ),
    };
  }
}

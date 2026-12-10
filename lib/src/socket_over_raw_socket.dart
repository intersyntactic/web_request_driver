import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A [Socket] over a [RawSocket] the caller keeps, so the connection can be
/// closed at any moment, a TLS handshake included. `dart:io` builds a
/// [Socket] only from a connection it made itself, and once
/// [SecureSocket.secure] has one, nothing can close it before the
/// handshake ends, however long the other side takes.
///
/// Reading follows the listener: the raw socket reads only while someone
/// listens and isn't paused. Writing waits whenever the raw socket takes
/// less than it was given. The connection closes once both directions have
/// ended, or at once on [destroy].
///
/// Unlike `dart:io`'s own, [close] and [done] complete when sending has
/// ended, not when the connection has closed, and after [destroy] [done]
/// may never complete. `HttpClient` only ever destroys its connections.
final class SocketOverRawSocket extends Stream<Uint8List> implements Socket {
  /// Plain bytes straight over [connection].
  SocketOverRawSocket.plain(RawSocket connection)
    : this._(connection, connection);

  /// Bytes through [secure], which runs TLS over [connection]. [destroy]
  /// closes [connection] itself: TLS holds back closing it while it has
  /// bytes the other side isn't reading.
  SocketOverRawSocket.secure(
    RawSecureSocket secure, {
    required RawSocket connection,
  }) : this._(secure, connection);

  SocketOverRawSocket._(this._raw, this._connection) {
    _raw
      ..readEventsEnabled = false
      ..writeEventsEnabled = false;
    _raw.listen(
      _onEvent,
      onError: _onError,
      onDone: _onRawDone,
      cancelOnError: true,
    );
  }

  /// What the bytes go through.
  final RawSocket _raw;

  /// The connection under [_raw], the same socket when there is no TLS.
  final RawSocket _connection;
  var _readEnded = false;
  var _writeEnded = false;
  var _rawClosed = false;

  late final _incoming = StreamController<Uint8List>(
    onListen: _readWhileWanted,
    onPause: _readWhileWanted,
    onResume: _readWhileWanted,
    onCancel: _stopReading,
  );

  late final _writer = _RawSocketWriter(_raw, onClosed: _endWriting);
  late final IOSink _sink = IOSink(_writer);

  void _readWhileWanted() {
    if (_rawClosed || _readEnded) return;
    _raw.readEventsEnabled = _incoming.hasListener && !_incoming.isPaused;
  }

  /// The listener has gone, so no read-closed event would ever arrive to
  /// end reading: end it here, as `dart:io`'s own [Socket] does.
  void _stopReading() {
    if (!_rawClosed && !_readEnded) _raw.shutdown(SocketDirection.receive);
    _endReading();
  }

  void _onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        if (_raw.read() case final bytes? when !_incoming.isClosed) {
          _incoming.add(bytes);
        }
      case RawSocketEvent.write:
        _writer.writable();
      case RawSocketEvent.readClosed:
        _endReading();
      case RawSocketEvent.closed:
        _onRawDone();
    }
  }

  void _onError(Object error, StackTrace stack) {
    if (!_incoming.isClosed) _incoming.addError(error, stack);
    destroy();
  }

  void _onRawDone() {
    _rawClosed = true;
    _writer.fail(const SocketException.closed());
    _endReading();
  }

  void _endReading() {
    _readEnded = true;
    if (!_incoming.isClosed) _incoming.close().ignore();
    _closeOnceBothEnded();
  }

  void _endWriting() {
    _writeEnded = true;
    _closeOnceBothEnded();
  }

  void _closeOnceBothEnded() {
    if (_readEnded && _writeEnded) _closeRaw();
  }

  void _closeRaw() {
    if (_rawClosed) return;
    _rawClosed = true;
    _raw.close().ignore();
  }

  @override
  void destroy() {
    _closeRaw();
    _connection.close().ignore();
    _writer.fail(const SocketException.closed());
    _endReading();
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _incoming.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Encoding get encoding => _sink.encoding;

  @override
  set encoding(Encoding value) => _sink.encoding = value;

  @override
  void add(List<int> data) => _sink.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _sink.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<List<int>> stream) => _sink.addStream(stream);

  @override
  Future<void> close() => _sink.close();

  @override
  Future<void> get done => _sink.done;

  @override
  Future<void> flush() => _sink.flush();

  @override
  void write(Object? object) => _sink.write(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _sink.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _sink.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => _sink.writeln(object);

  @override
  int get port => _raw.port;

  @override
  int get remotePort => _raw.remotePort;

  @override
  InternetAddress get address => _raw.address;

  @override
  InternetAddress get remoteAddress => _raw.remoteAddress;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _raw.setOption(option, enabled);

  @override
  Uint8List getRawOption(RawSocketOption option) => _raw.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);
}

/// Writes each chunk to [_raw], waiting for the raw socket's write event
/// whenever it takes only part of one. The [IOSink] in front of it hands
/// over one stream at a time, and this waits on each chunk before taking
/// the next, so at most one is ever unwritten.
final class _RawSocketWriter implements StreamConsumer<List<int>> {
  _RawSocketWriter(this._raw, {required this.onClosed});

  final RawSocket _raw;
  final void Function() onClosed;

  List<int>? _unwritten;
  var _offset = 0;
  Completer<void>? _written;
  SocketException? _failure;

  /// The stream being written, kept so a failure ends it even while it is
  /// between chunks.
  StreamSubscription<List<int>>? _source;
  Completer<void>? _sourceDone;

  @override
  Future<void> addStream(Stream<List<int>> stream) {
    if (_failure case final failure?) return Future.error(failure);
    final done = _sourceDone = Completer<void>();
    _source = stream.listen(
      (chunk) {
        _source?.pause();
        _write(chunk).then((_) => _source?.resume(), onError: _endSource);
      },
      onError: _endSource,
      onDone: _endSource,
      cancelOnError: true,
    );
    return done.future;
  }

  void _endSource([Object? error, StackTrace? stack]) {
    final source = _source;
    final done = _sourceDone;
    _source = null;
    _sourceDone = null;
    source?.cancel().ignore();
    if (done == null || done.isCompleted) return;
    if (error == null) {
      done.complete();
    } else {
      done.completeError(error, stack);
    }
  }

  @override
  Future<void> close() async {
    if (_failure == null) _raw.shutdown(SocketDirection.send);
    onClosed();
    if (_failure case final failure?) throw failure;
  }

  Future<void> _write(List<int> chunk) {
    if (_failure case final failure?) return Future.error(failure);
    _unwritten = chunk;
    _offset = 0;
    try {
      if (_writeWhatFits()) return Future.value();
    } on SocketException catch (e) {
      fail(e);
      return Future.error(e);
    }
    return (_written = Completer<void>()).future;
  }

  /// Whether the whole of [_unwritten] has now gone to the raw socket.
  bool _writeWhatFits() {
    final chunk = _unwritten!;
    _offset += _raw.write(chunk, _offset);
    if (_offset < chunk.length) {
      _raw.writeEventsEnabled = true;
      return false;
    }
    _unwritten = null;
    return true;
  }

  /// The raw socket can take more.
  void writable() {
    if (_unwritten == null) return;
    try {
      if (!_writeWhatFits()) return;
    } on SocketException catch (e) {
      fail(e);
      return;
    }
    final written = _written;
    _written = null;
    written?.complete();
  }

  /// Ends writing with [error]: the chunk being written fails, the stream
  /// being written ends with it, and so does every write after.
  void fail(SocketException error) {
    _failure ??= error;
    _unwritten = null;
    final written = _written;
    _written = null;
    written?.completeError(error);
    _endSource(error);
  }
}

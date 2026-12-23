import 'dart:typed_data';

/// What a reader made of a body's text.
sealed class TextRead {
  const TextRead();
}

/// A window of a body's [text], starting at character [start] of [total],
/// already checked against what was asked: [start] is the offset asked for
/// or one past it (the length when the offset is past the end), and [text]
/// is no longer than asked. Characters are Unicode scalar values.
final class TextWindowRead extends TextRead {
  const TextWindowRead({
    required this.text,
    required this.start,
    required this.total,
  });

  final String text;
  final int start;
  final int total;
}

/// No window, and [why]. [why] never holds text from the body or from the
/// reader: only a refusal's closed reason or what the driver saw.
final class TextNotRead extends TextRead {
  const TextNotRead(this.why);

  final String why;
}

/// Reads a window of [body]'s text: up to [maxChars] characters from
/// [offset].
typedef ReadsBodyText = Future<TextRead> Function(
  Uint8List body, {
  required int offset,
  required int maxChars,
});

/// What a builder made of a body's source text.
sealed class BodyBuild {
  const BodyBuild();
}

/// The [bytes] to send.
final class BodyBuilt extends BodyBuild {
  const BodyBuilt(this.bytes);

  final Uint8List bytes;
}

/// No bytes, and [why], which never holds the source text.
final class BodyNotBuilt extends BodyBuild {
  const BodyNotBuilt(this.why);

  final String why;
}

/// Builds the bytes to send from a body's [source] text. It never throws on
/// what [source] holds: a refusal is [BodyNotBuilt].
typedef BuildsBodyBytes = BodyBuild Function(String source);

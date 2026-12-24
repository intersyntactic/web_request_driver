import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show NumberedSuit;

/// Sets [file]'s mode to read-only for its owner and group (0440); false
/// when it can't.
typedef SetsReadOnlyForGroup = Future<bool> Function(File file);

/// [SetsReadOnlyForGroup] by `chmod`, since `dart:io` sets no mode.
Future<bool> chmodReadOnlyForGroup(File file) async {
  try {
    final r = await Process.run('chmod', ['0440', '--', file.path]);
    return r.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// What came of saving a fetched body.
sealed class FileSave {
  const FileSave();
}

/// Saved as [id], [sizeInBytes] long.
final class FileSaved extends FileSave {
  const FileSaved(this.id, this.sizeInBytes);

  final ObjectId id;
  final int sizeInBytes;
}

/// Not saved, and [why]: nothing was left under the file's name.
final class FileNotSaved extends FileSave {
  const FileNotSaved(this.why);

  final String why;
}

/// What came of reading a built file to send.
sealed class FileRead {
  const FileRead();
}

/// The file's [bytes], whose sha256 was checked against its name.
final class FileReadChecked extends FileRead {
  const FileReadChecked(this.bytes);

  final Uint8List bytes;
}

/// No bytes, and [why].
final class FileNotRead extends FileRead {
  const FileNotRead(this.why);

  final String why;
}

/// A suit's two folders of files: the bodies this driver fetched for the
/// suit's trajectory, which it writes, and the files the program driver
/// built for it, which it reads. Under [root], `/run` unless a test says
/// otherwise: `is-<agency>-fetched/<suit>/` and `is-<agency>-built/<suit>/`.
///
/// Infra makes both folders when the suit's programs start and removes
/// them when they stop, so this never makes or removes one: a missing
/// folder is a refusal.
final class SuitFiles {
  SuitFiles({
    this.root = '/run',
    this.mostBytesFetchedPerSuit = defaultMostBytesFetchedPerSuit,
    this._setReadOnlyForGroup = chmodReadOnlyForGroup,
  });

  final String root;

  /// The most bytes a suit's fetched folder may hold at once.
  final int mostBytesFetchedPerSuit;

  static const defaultMostBytesFetchedPerSuit = 256 * 1024 * 1024;

  final SetsReadOnlyForGroup _setReadOnlyForGroup;

  static final _random = Random.secure();

  /// Each suit's saves under way, so one save's quota check and write run
  /// before the next one's check: concurrent saves can't all pass a check
  /// that counted none of them.
  final _saving = <NumberedSuit, Future<void>>{};

  Directory fetchedFolder(NumberedSuit suit) =>
      Directory('$root/is-${suit.agency.name}-fetched/${suit.name}');

  Directory builtFolder(NumberedSuit suit) =>
      Directory('$root/is-${suit.agency.name}-built/${suit.name}');

  /// Saves [bytes] in [suit]'s fetched folder, named by their sha256: first
  /// under a name no one else uses, synced and made 0440, then renamed, so
  /// a file under a sha256 name is always whole. A file already there
  /// under that name holds the same bytes, so it is kept.
  Future<FileSave> saveFetched(NumberedSuit suit, Uint8List bytes) {
    final before = _saving[suit] ?? Future<void>.value();
    final saved = before.then((_) => _save(suit, bytes));
    final done = saved.then<void>((_) {});
    _saving[suit] = done;
    // Forgotten once done, unless a later save has taken its place.
    done.whenComplete(() {
      if (identical(_saving[suit], done)) _saving.remove(suit);
    });
    return saved;
  }

  Future<FileSave> _save(NumberedSuit suit, Uint8List bytes) async {
    final folder = fetchedFolder(suit);
    if (await FileSystemEntity.type(folder.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return FileNotSaved("$suit's fetched folder is not there");
    }
    final id = ObjectId.of(bytes);
    final named = File('${folder.path}/${id.hex}');
    if (await FileSystemEntity.type(named.path, followLinks: false) ==
        FileSystemEntityType.file) {
      return FileSaved(id, bytes.length);
    }
    final int held;
    try {
      held = await _bytesIn(folder);
    } on FileSystemException catch (e) {
      return FileNotSaved(
        'could not count what is saved: ${e.osError?.message ?? e.message}',
      );
    }
    if (held + bytes.length > mostBytesFetchedPerSuit) {
      return FileNotSaved(
        "$suit's fetched files would pass $mostBytesFetchedPerSuit bytes",
      );
    }
    final temporary = File(
      '${folder.path}/.saving-${_random.nextInt(1 << 32).toRadixString(16)}',
    );
    try {
      // Made new, never an existing file or a link's target.
      await temporary.create(exclusive: true);
      final out = await temporary.open(mode: FileMode.writeOnly);
      try {
        await out.writeFrom(bytes);
        await out.flush();
      } finally {
        await out.close();
      }
      if (!await _setReadOnlyForGroup(temporary)) {
        await _remove(temporary);
        return const FileNotSaved('could not make the file read-only');
      }
      await temporary.rename(named.path);
      return FileSaved(id, bytes.length);
    } on FileSystemException catch (e) {
      await _remove(temporary);
      return FileNotSaved('could not save: ${e.osError?.message ?? e.message}');
    }
  }

  /// [suit]'s built file [id], read whole and at most [mostBytes] long,
  /// and only when its bytes hash to [id]. A link, a folder or anything
  /// else that isn't a plain file is refused, as is a missing folder.
  Future<FileRead> readBuilt(
    NumberedSuit suit,
    ObjectId id, {
    required int mostBytes,
  }) async {
    final folder = builtFolder(suit);
    if (await FileSystemEntity.type(folder.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return FileNotRead("$suit's built folder is not there");
    }
    final file = File('${folder.path}/${id.hex}');
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return FileNotRead('no built file ${id.hex}');
    }
    final Uint8List bytes;
    try {
      final input = await file.open();
      try {
        // One byte past the limit tells a file over it from one at it.
        bytes = await input.read(mostBytes + 1);
      } finally {
        await input.close();
      }
    } on FileSystemException catch (e) {
      return FileNotRead(
        'could not read ${id.hex}: ${e.osError?.message ?? e.message}',
      );
    }
    if (bytes.length > mostBytes) {
      return FileNotRead('built file ${id.hex} is over $mostBytes bytes');
    }
    if (ObjectId.of(bytes) != id) {
      return FileNotRead('built file ${id.hex} does not hash to its name');
    }
    return FileReadChecked(bytes);
  }

  static Future<int> _bytesIn(Directory folder) async {
    var total = 0;
    await for (final entry in folder.list(followLinks: false)) {
      if (entry is File) total += await entry.length();
    }
    return total;
  }

  static Future<void> _remove(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Already gone, or the folder went with the trajectory.
    }
  }
}

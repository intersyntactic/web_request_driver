import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_folder_held_open/is_folder_held_open.dart';
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show NumberedSuit;
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart'
    show GrantedRequest;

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

/// A suit's two folders, named as their paths spell them.
enum _SuitFolder { fetched, built }

/// What came of holding one of a suit's folders open.
sealed class FolderHold<F extends HeldSuitFolder> {
  const FolderHold();
}

/// [folder], held.
final class FolderHeld<F extends HeldSuitFolder> extends FolderHold<F> {
  const FolderHeld(this.folder);

  final F folder;
}

/// No folder held, and [why].
final class FolderNotHeld<F extends HeldSuitFolder> extends FolderHold<F> {
  const FolderNotHeld(this.why);

  final String why;
}

/// One of a suit's folders, held open from before the request that uses it
/// is taken until [release]. Its files are reached by its open descriptor,
/// never by its path: once the folder is removed, as it is when the suit
/// stops, a use fails, even after a new folder is made under the same path
/// for the suit's next trajectory.
sealed class HeldSuitFolder {
  HeldSuitFolder._(this.suit, this._held);

  final NumberedSuit suit;
  final OpenFolder _held;

  var _released = false;

  /// Closes the folder; a use after this fails. Only the first call closes
  /// it, since a closed descriptor's number can be another file's.
  void release() {
    if (_released) return;
    _released = true;
    _held.close();
  }
}

/// A suit's fetched folder, which fetched bodies are saved into.
final class FetchedFolder extends HeldSuitFolder {
  FetchedFolder._(super.suit, super.held, this._path) : super._();

  /// Where the folder was when it was opened; read only to count what the
  /// suit holds.
  final Directory _path;
}

/// A suit's built folder, which built files are sent from.
final class BuiltFolder extends HeldSuitFolder {
  BuiltFolder._(super.suit, super.held) : super._();
}

/// What came of holding the folders some requests use.
sealed class FoldersHold {
  const FoldersHold();
}

/// [folders], held.
final class FoldersHeld extends FoldersHold {
  const FoldersHeld(this.folders);

  final HeldSuitFolders folders;
}

/// None held, and [why].
final class FoldersNotHeld extends FoldersHold {
  const FoldersNotHeld(this.why);

  final String why;
}

/// The suit folders one web action's requests save into and send from,
/// each held open, at most one per suit and kind.
final class HeldSuitFolders {
  HeldSuitFolders._(this._fetched, this._built);

  /// Holds no folder, for requests that use none.
  HeldSuitFolders.none() : _fetched = const {}, _built = const {};

  final Map<NumberedSuit, FetchedFolder> _fetched;
  final Map<NumberedSuit, BuiltFolder> _built;

  /// [suit]'s fetched folder, when it is held.
  FetchedFolder? fetchedFor(NumberedSuit suit) => _fetched[suit];

  /// [suit]'s built folder, when it is held.
  BuiltFolder? builtFor(NumberedSuit suit) => _built[suit];

  /// Releases every folder held.
  void release() {
    for (final f in _fetched.values) {
      f.release();
    }
    for (final f in _built.values) {
      f.release();
    }
  }
}

/// A suit's two folders of files: the bodies this driver fetched for the
/// suit's trajectory, which it writes, and the files the program driver
/// built for it, which it reads. Under [root], `/run` unless a test says
/// otherwise: `is-<agency>-fetched/<suit>/` and `is-<agency>-built/<suit>/`.
///
/// Infra makes both folders when the suit's programs start and removes
/// them when they stop, so this never makes or removes one: a missing
/// folder is a refusal. A suit's folder is opened inside its agency's
/// without following a link, and a file in it the same way.
final class SuitFiles {
  SuitFiles({
    this.root = '/run',
    this.mostBytesFetchedPerSuit = defaultMostBytesFetchedPerSuit,
  });

  final String root;

  /// The most bytes a suit's fetched folder may hold at once.
  final int mostBytesFetchedPerSuit;

  static const defaultMostBytesFetchedPerSuit = 256 * 1024 * 1024;

  /// 0440: read-only, for the driver that saved it and the suit's program
  /// driver.
  static const _readOnlyForOwnerAndGroup = 0x120;

  static final _stagedPrefix = NameInFolder.parse('.saving-')!;

  /// Each suit's saves under way, so one save's quota check and write run
  /// before the next one's check: concurrent saves can't all pass a check
  /// that counted none of them.
  final _saving = <NumberedSuit, Future<void>>{};

  Directory fetchedFolder(NumberedSuit suit) => Directory(
    '${_agencyFolder(_SuitFolder.fetched, suit).path}/${suit.name}',
  );

  Directory builtFolder(NumberedSuit suit) =>
      Directory('${_agencyFolder(_SuitFolder.built, suit).path}/${suit.name}');

  /// The folder every suit of [suit]'s agency has its [kind] folder in.
  Directory _agencyFolder(_SuitFolder kind, NumberedSuit suit) =>
      Directory('$root/is-${suit.agency.name}-${kind.name}');

  /// Why no folder can be held open on this system, or null when one can:
  /// the folder calls must be known here, and the first folder opened
  /// ([probe], the system's temporary folder unless given) must open. For a
  /// process to check as it starts, so no action is the first to find out.
  ///
  /// That first open also has the kernel show it confines an open beneath a
  /// folder; a kernel that doesn't (a macOS older than
  /// `O_RESOLVE_BENEATH`, never Linux) throws [UnsupportedError], an Error,
  /// which is left to end the process.
  static String? whyNoFolderCanBeHeld({Directory? probe}) {
    if (!kernelCallsKnownHere) {
      return 'is_folder_held_open has no kernel calls for ${Abi.current()}';
    }
    final at = probe ?? Directory.systemTemp;
    try {
      OpenFolder.at(at).close();
      return null;
    } on FileSystemException catch (e) {
      return 'no folder can be held open (${at.path}): ${_reason(e)}';
    }
  }

  /// [suit]'s fetched folder held open, for a request whose body is to be
  /// saved there. Whoever holds it releases it.
  FolderHold<FetchedFolder> holdFetched(NumberedSuit suit) {
    try {
      return FolderHeld(
        FetchedFolder._(
          suit,
          _openSuitFolder(_SuitFolder.fetched, suit),
          fetchedFolder(suit),
        ),
      );
    } on FileSystemException catch (e) {
      return FolderNotHeld(
        "$suit's fetched folder could not be opened: ${_reason(e)}",
      );
    }
  }

  /// [suit]'s built folder held open, for a request that sends a file from
  /// there. Whoever holds it releases it.
  FolderHold<BuiltFolder> holdBuilt(NumberedSuit suit) {
    try {
      return FolderHeld(
        BuiltFolder._(suit, _openSuitFolder(_SuitFolder.built, suit)),
      );
    } on FileSystemException catch (e) {
      return FolderNotHeld(
        "$suit's built folder could not be opened: ${_reason(e)}",
      );
    }
  }

  /// Every folder [requests] save into or send from, held open; none when
  /// one can't be, those already held released.
  FoldersHold holdFor(Iterable<GrantedRequest> requests) {
    final fetched = <NumberedSuit, FetchedFolder>{};
    final built = <NumberedSuit, BuiltFolder>{};
    FoldersHold notHeld(String why) {
      HeldSuitFolders._(fetched, built).release();
      return FoldersNotHeld(why);
    }

    for (final request in requests) {
      if (request.savesToFile case final saves?
          when !fetched.containsKey(saves.suit)) {
        switch (holdFetched(saves.suit)) {
          case FolderHeld(:final folder):
            fetched[saves.suit] = folder;
          case FolderNotHeld(:final why):
            return notHeld(why);
        }
      }
      if (request.sendsBuiltFile case final sends?
          when !built.containsKey(sends.suit)) {
        switch (holdBuilt(sends.suit)) {
          case FolderHeld(:final folder):
            built[sends.suit] = folder;
          case FolderNotHeld(:final why):
            return notHeld(why);
        }
      }
    }
    return FoldersHeld(HeldSuitFolders._(fetched, built));
  }

  /// Saves [bytes] in [folder], named by their sha256: first under a name
  /// no one else uses, synced and made 0440, then renamed, so a file under
  /// a sha256 name is always whole. A file already there under that name
  /// holds the same bytes, so it is kept.
  Future<FileSave> saveFetched(FetchedFolder folder, Uint8List bytes) {
    final suit = folder.suit;
    final before = _saving[suit] ?? Future<void>.value();
    final saved = before.then((_) => _save(folder, bytes));
    final done = saved.then<void>((_) {});
    _saving[suit] = done;
    // Forgotten once done, unless a later save has taken its place.
    done.whenComplete(() {
      if (identical(_saving[suit], done)) _saving.remove(suit);
    });
    return saved;
  }

  Future<FileSave> _save(FetchedFolder folder, Uint8List bytes) async {
    final int heldBytes;
    try {
      // By path: once the folder is removed this counts whatever is there
      // now, and the save below fails anyway.
      heldBytes = await _bytesIn(folder._path);
    } on FileSystemException catch (e) {
      return FileNotSaved('could not count what is saved: ${_reason(e)}');
    }
    // Nothing from here on waits, so no release can close the folder, and
    // let its descriptor's number be reused, between this check and the
    // rename.
    if (folder._released) {
      return const FileNotSaved('the fetched folder was already released');
    }
    final held = folder._held;
    final id = ObjectId.of(bytes);
    final name = _nameOf(id);
    if (_isPlainFileHere(held, name)) return FileSaved(id, bytes.length);
    if (heldBytes + bytes.length > mostBytesFetchedPerSuit) {
      return FileNotSaved(
        "${folder.suit}'s fetched files would pass "
        '$mostBytesFetchedPerSuit bytes',
      );
    }
    final temporary = NameInFolder.staged(_stagedPrefix);
    OpenFile? out;
    try {
      // Made new, never an existing file or a link's target.
      out = held.createFileHere(temporary, _readOnlyForOwnerAndGroup);
      out.writeAll(bytes);
      // The mode given at creation passes through the umask; this sets it.
      out.setMode(_readOnlyForOwnerAndGroup);
      out.close();
      out = null;
      held.renameHere(temporary, name);
      return FileSaved(id, bytes.length);
    } on FileSystemException catch (e) {
      out?.close();
      _removeHere(held, temporary);
      return FileNotSaved(
        e is PathNotFoundException
            ? "${folder.suit}'s fetched folder was removed during the fetch"
            : 'could not save: ${_reason(e)}',
      );
    }
  }

  /// The built file [id] in [folder], read whole and at most [mostBytes]
  /// long, and only when its bytes hash to [id]. A link or a folder under
  /// that name is refused.
  Future<FileRead> readBuilt(
    BuiltFolder folder,
    ObjectId id, {
    required int mostBytes,
  }) async {
    if (folder._released) {
      return const FileNotRead('the built folder was already released');
    }
    final Uint8List bytes;
    try {
      // Never through a link, and a named pipe opens without waiting. A
      // folder fails to read; anything else gives only bytes that must
      // still hash to the name.
      final file = folder._held.fileHere(_nameOf(id), forWriting: false);
      try {
        // One byte past the limit tells a file over it from one at it.
        bytes = file.readUpTo(mostBytes + 1);
      } finally {
        file.close();
      }
    } on PathNotFoundException {
      return FileNotRead('no built file ${id.hex}');
    } on FileSystemException catch (e) {
      return FileNotRead('could not read ${id.hex}: ${_reason(e)}');
    }
    if (bytes.length > mostBytes) {
      return FileNotRead('built file ${id.hex} is over $mostBytes bytes');
    }
    if (ObjectId.of(bytes) != id) {
      return FileNotRead('built file ${id.hex} does not hash to its name');
    }
    return FileReadChecked(bytes);
  }

  /// [suit]'s [kind] folder, opened inside its agency's without following
  /// a link.
  OpenFolder _openSuitFolder(_SuitFolder kind, NumberedSuit suit) {
    final name = NameInFolder.parse(suit.name);
    if (name == null) {
      throw FileSystemException('not a folder name', suit.name);
    }
    // Infra's agency folder is root's and 0711: anyone may pass through it
    // to a suit's folder, but no one else may list it.
    final agency = FolderHeldOpen.passThrough(_agencyFolder(kind, suit));
    try {
      return agency.folderHere(name);
    } finally {
      agency.close();
    }
  }

  /// A sha256 in hex is always one name in a folder.
  static NameInFolder _nameOf(ObjectId id) => NameInFolder.parse(id.hex)!;

  static bool _isPlainFileHere(OpenFolder folder, NameInFolder name) {
    try {
      final file = folder.fileHere(name, forWriting: false);
      try {
        return file.stat().kind == OpenedKind.regularFile;
      } finally {
        file.close();
      }
    } on FileSystemException {
      // Nothing there, or a link or something else a save replaces.
      return false;
    }
  }

  static Future<int> _bytesIn(Directory folder) async {
    var total = 0;
    await for (final entry in folder.list(followLinks: false)) {
      if (entry is File) total += await entry.length();
    }
    return total;
  }

  static void _removeHere(OpenFolder folder, NameInFolder name) {
    try {
      folder.removeFileHere(name);
    } on FileSystemException {
      // Never made, or the folder went with the trajectory.
    }
  }

  static String _reason(FileSystemException e) =>
      e.osError?.message ?? e.message;
}

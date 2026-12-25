import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:test/test.dart';

void main() {
  final suit = NumberedSuit.of(Agency.parse('ens')!, 2)!;
  final other = NumberedSuit.of(Agency.parse('ens')!, 3)!;
  late Directory root;

  Uint8List bytes(String s) => utf8.encode(s);

  SuitFiles files({int mostBytes = 1024}) =>
      SuitFiles(root: root.path, mostBytesFetchedPerSuit: mostBytes);

  FetchedFolder hold(SuitFiles store) => switch (store.holdFetched(suit)) {
    FolderHeld(:final folder) => folder,
    FolderNotHeld(:final why) => fail(why),
  };

  /// The built file [id] of [of] (this test's suit unless given), read
  /// through a hold taken and released around it; a folder that can't be
  /// held is read as nothing.
  Future<FileRead> read(
    ObjectId id, {
    int mostBytes = 100,
    NumberedSuit? of,
  }) async {
    final store = files();
    switch (store.holdBuilt(of ?? suit)) {
      case FolderNotHeld(:final why):
        return FileNotRead(why);
      case FolderHeld(:final folder):
        try {
          return await store.readBuilt(folder, id, mostBytes: mostBytes);
        } finally {
          folder.release();
        }
    }
  }

  /// [content] saved through a hold taken and released around it.
  Future<FileSave> save(String content, {SuitFiles? store}) async {
    final held = hold(store ?? files());
    try {
      return await (store ?? files()).saveFetched(held, bytes(content));
    } finally {
      held.release();
    }
  }

  List<String> namesIn(Directory d) => [
    for (final e in d.listSync())
      e.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
  ]..sort();

  setUp(() {
    root = Directory.systemTemp.createTempSync('suit_files_');
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('says a folder can be held here, and why not when the one it '
      'tries is missing', () {
    expect(SuitFiles.whyNoFolderCanBeHeld(), isNull);
    expect(
      SuitFiles.whyNoFolderCanBeHeld(probe: Directory('${root.path}/absent')),
      contains('no folder can be held open'),
    );
  });

  group('an agency\'s folder that can be passed through but not listed', () {
    // 0311 denies its owner a listing, as infra's root-owned 0711 folder
    // denies the drivers, while still letting them through to a suit's.
    void chmod(String mode, Directory d) =>
        expect(Process.runSync('chmod', [mode, d.path]).exitCode, 0);

    late Directory fetchedRoot;
    late Directory builtRoot;
    setUp(() {
      final store = files();
      store.fetchedFolder(suit).createSync(recursive: true);
      store.builtFolder(suit).createSync(recursive: true);
      fetchedRoot = store.fetchedFolder(suit).parent;
      builtRoot = store.builtFolder(suit).parent;
      chmod('0311', fetchedRoot);
      chmod('0311', builtRoot);
    });
    tearDown(() {
      chmod('0755', fetchedRoot);
      chmod('0755', builtRoot);
    });

    test('still lets a body be saved in the suit\'s folder', () async {
      expect(await save('through'), isA<FileSaved>());
    });

    test('still lets a built file be read from the suit\'s folder', () async {
      final b = bytes('built through');
      final id = ObjectId.of(b);
      chmod('0755', builtRoot);
      File('${files().builtFolder(suit).path}/${id.hex}').writeAsBytesSync(b);
      chmod('0311', builtRoot);
      expect(await read(id), isA<FileReadChecked>());
    });
  });

  group('saving a fetched body', () {
    late Directory fetched;
    setUp(
      () => fetched = files().fetchedFolder(suit)..createSync(recursive: true),
    );

    test('is in the suit\'s own folder', () {
      expect(fetched.path, '${root.path}/is-ens-fetched/ens-suit-2');
      expect(files().fetchedFolder(other).path, isNot(fetched.path));
    });

    test('names the file by its sha256, made read-only, with no temporary '
        'left', () async {
      final saved = await save('a document');
      final id = ObjectId.of(bytes('a document'));
      expect(saved, isA<FileSaved>());
      expect((saved as FileSaved).id, id);
      expect(saved.sizeInBytes, bytes('a document').length);
      expect(namesIn(fetched), [id.hex]);
      final file = File('${fetched.path}/${id.hex}');
      expect(file.readAsBytesSync(), bytes('a document'));
      expect(file.statSync().mode & 0x1FF, 0x120);
    });

    test('keeps a file already saved under the same name', () async {
      await save('twice');
      expect(await save('twice'), isA<FileSaved>());
      expect(namesIn(fetched), [ObjectId.of(bytes('twice')).hex]);
    });

    test('holds nothing when the folder is not there, and makes none', () {
      fetched.deleteSync();
      expect(files().holdFetched(suit), isA<FolderNotHeld<FetchedFolder>>());
      expect(fetched.existsSync(), isFalse);
    });

    test('holds nothing when the folder is a link', () {
      final elsewhere = Directory('${root.path}/elsewhere')..createSync();
      fetched.deleteSync();
      Link(fetched.path).createSync(elsewhere.path);
      expect(files().holdFetched(suit), isA<FolderNotHeld<FetchedFolder>>());
      expect(elsewhere.listSync(), isEmpty);
    });

    test('saves nothing into a folder made again under the same path while '
        'held', () async {
      final store = files();
      final held = hold(store);
      fetched
        ..deleteSync()
        ..createSync();
      final saved = await store.saveFetched(held, bytes('the last one\'s'));
      held.release();
      expect(saved, isA<FileNotSaved>());
      expect(namesIn(fetched), isEmpty);
    });

    test('saves nothing when released while the save waits, even into a '
        'folder opened since under the same descriptor number', () async {
      final store = files();
      final held = hold(store);
      final saving = store.saveFetched(held, bytes('mid-save'));
      // Lets the save start and wait on its count of the folder.
      await Future<void>(() {});
      held.release();
      final otherFolder = store.fetchedFolder(other)
        ..createSync(recursive: true);
      final reopened = switch (store.holdFetched(other)) {
        FolderHeld(:final folder) => folder,
        FolderNotHeld(:final why) => fail(why),
      };
      final saved = await saving;
      reopened.release();
      expect(saved, isA<FileNotSaved>());
      expect(namesIn(otherFolder), isEmpty);
      expect(namesIn(fetched), isEmpty);
    });

    test('saves nothing once released', () async {
      final store = files();
      final held = hold(store)..release();
      expect(await store.saveFetched(held, bytes('x')), isA<FileNotSaved>());
      expect(namesIn(fetched), isEmpty);
    });

    test('refuses past the suit\'s limit, leaving what was there', () async {
      final store = files(mostBytes: 10);
      expect(await save('123456', store: store), isA<FileSaved>());
      expect(await save('abcdef', store: store), isA<FileNotSaved>());
      expect(namesIn(fetched), [ObjectId.of(bytes('123456')).hex]);
    });

    test('concurrent saves for one suit stay within its limit', () async {
      final store = files(mostBytes: 10);
      final held = hold(store);
      final saves = await Future.wait([
        for (final s in ['aaaaaa', 'bbbbbb', 'cccccc'])
          store.saveFetched(held, bytes(s)),
      ]);
      held.release();
      expect(saves.whereType<FileSaved>(), hasLength(1));
      expect(namesIn(fetched), hasLength(1));
    });
  });

  group('reading a built file', () {
    late Directory built;
    setUp(() => built = files().builtFolder(suit)..createSync(recursive: true));

    ObjectId put(String content, {String? as}) {
      final b = bytes(content);
      final id = as == null ? ObjectId.of(b) : ObjectId.parse(as)!;
      File('${built.path}/${id.hex}').writeAsBytesSync(b);
      return id;
    }

    test('is in the suit\'s own folder', () {
      expect(built.path, '${root.path}/is-ens-built/ens-suit-2');
    });

    test('gives the bytes when they hash to the name', () async {
      final id = put('a built document');
      final got = await read(id, mostBytes: 100);
      expect(got, isA<FileReadChecked>());
      expect((got as FileReadChecked).bytes, bytes('a built document'));
    });

    test('refuses bytes that do not hash to the name', () async {
      final id = put('swapped', as: ObjectId.of(bytes('original')).hex);
      expect(await read(id, mostBytes: 100), isA<FileNotRead>());
    });

    test(
      'refuses a file over the grant\'s limit, and takes one at it',
      () async {
        final id = put('12345');
        expect(await read(id, mostBytes: 4), isA<FileNotRead>());
        expect(await read(id, mostBytes: 5), isA<FileReadChecked>());
      },
    );

    test('refuses a link, even to a file that hashes right', () async {
      final b = bytes('linked');
      final id = ObjectId.of(b);
      final target = File('${root.path}/target')..writeAsBytesSync(b);
      Link('${built.path}/${id.hex}').createSync(target.path);
      expect(await read(id, mostBytes: 100), isA<FileNotRead>());
    });

    test('refuses a folder under the file\'s name', () async {
      final id = ObjectId.of(bytes('a folder'));
      Directory('${built.path}/${id.hex}').createSync();
      expect(await read(id, mostBytes: 100), isA<FileNotRead>());
    });

    test('refuses a missing file, and a missing folder', () async {
      final id = ObjectId.of(bytes('absent'));
      expect(await read(id, mostBytes: 100), isA<FileNotRead>());
      built.deleteSync();
      expect(await read(id, mostBytes: 100), isA<FileNotRead>());
    });

    test('reads nothing from a folder made again under the same path while '
        'held, even a file that hashes right', () async {
      final store = files();
      final held = switch (store.holdBuilt(suit)) {
        FolderHeld(:final folder) => folder,
        FolderNotHeld(:final why) => fail(why),
      };
      built
        ..deleteSync()
        ..createSync();
      final id = put('the next trajectory\'s');
      final got = await store.readBuilt(held, id, mostBytes: 100);
      held.release();
      expect(got, isA<FileNotRead>());
    });

    test('reads nothing once released', () async {
      final id = put('released');
      final store = files();
      final held = switch (store.holdBuilt(suit)) {
        FolderHeld(:final folder) => folder,
        FolderNotHeld(:final why) => fail(why),
      };
      held.release();
      expect(
        await store.readBuilt(held, id, mostBytes: 100),
        isA<FileNotRead>(),
      );
    });

    test('never reads another suit\'s folder', () async {
      final id = put('suit 2 only');
      files().builtFolder(other).createSync(recursive: true);
      expect(await read(id, mostBytes: 100, of: other), isA<FileNotRead>());
    });
  });
}

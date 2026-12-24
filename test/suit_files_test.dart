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
  late List<String> madeReadOnly;

  SuitFiles files({bool chmodWorks = true, int mostBytes = 1024}) => SuitFiles(
    root: root.path,
    mostBytesFetchedPerSuit: mostBytes,
    setReadOnlyForGroup: (file) async {
      madeReadOnly.add(file.path);
      return chmodWorks;
    },
  );

  Uint8List bytes(String s) => utf8.encode(s);

  List<String> namesIn(Directory d) => [
    for (final e in d.listSync())
      e.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
  ]..sort();

  setUp(() {
    root = Directory.systemTemp.createTempSync('suit_files_');
    madeReadOnly = [];
  });
  tearDown(() => root.deleteSync(recursive: true));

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
      final body = bytes('a document');
      final saved = await files().saveFetched(suit, body);
      final id = ObjectId.of(body);
      expect(saved, isA<FileSaved>());
      expect((saved as FileSaved).id, id);
      expect(saved.sizeInBytes, body.length);
      expect(namesIn(fetched), [id.hex]);
      expect(File('${fetched.path}/${id.hex}').readAsBytesSync(), body);
      expect(madeReadOnly, hasLength(1));
    });

    test('keeps a file already saved under the same name', () async {
      final body = bytes('twice');
      await files().saveFetched(suit, body);
      final again = await files().saveFetched(suit, body);
      expect(again, isA<FileSaved>());
      expect(namesIn(fetched), [ObjectId.of(body).hex]);
    });

    test('refuses when the folder is not there, and makes none', () async {
      fetched.deleteSync();
      final saved = await files().saveFetched(suit, bytes('x'));
      expect(saved, isA<FileNotSaved>());
      expect(fetched.existsSync(), isFalse);
    });

    test('refuses a folder that is a link', () async {
      final elsewhere = Directory('${root.path}/elsewhere')..createSync();
      fetched.deleteSync();
      Link(fetched.path).createSync(elsewhere.path);
      expect(await files().saveFetched(suit, bytes('x')), isA<FileNotSaved>());
      expect(elsewhere.listSync(), isEmpty);
    });

    test('refuses past the suit\'s limit, leaving what was there', () async {
      final store = files(mostBytes: 10);
      expect(await store.saveFetched(suit, bytes('123456')), isA<FileSaved>());
      expect(
        await store.saveFetched(suit, bytes('abcdef')),
        isA<FileNotSaved>(),
      );
      expect(namesIn(fetched), [ObjectId.of(bytes('123456')).hex]);
    });

    test('concurrent saves for one suit stay within its limit', () async {
      final store = files(mostBytes: 10);
      final saves = await Future.wait([
        for (final s in ['aaaaaa', 'bbbbbb', 'cccccc'])
          store.saveFetched(suit, bytes(s)),
      ]);
      expect(saves.whereType<FileSaved>(), hasLength(1));
      expect(namesIn(fetched), hasLength(1));
    });

    test('leaves nothing when the mode can\'t be set', () async {
      final saved = await files(chmodWorks: false)
          .saveFetched(suit, bytes('x'));
      expect(saved, isA<FileNotSaved>());
      expect(namesIn(fetched), isEmpty);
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
      final read = await files().readBuilt(suit, id, mostBytes: 100);
      expect(read, isA<FileReadChecked>());
      expect((read as FileReadChecked).bytes, bytes('a built document'));
    });

    test('refuses bytes that do not hash to the name', () async {
      final id = put('swapped', as: ObjectId.of(bytes('original')).hex);
      expect(
        await files().readBuilt(suit, id, mostBytes: 100),
        isA<FileNotRead>(),
      );
    });

    test(
      'refuses a file over the grant\'s limit, and takes one at it',
      () async {
        final id = put('12345');
        expect(
          await files().readBuilt(suit, id, mostBytes: 4),
          isA<FileNotRead>(),
        );
        expect(
          await files().readBuilt(suit, id, mostBytes: 5),
          isA<FileReadChecked>(),
        );
      },
    );

    test('refuses a link, even to a file that hashes right', () async {
      final b = bytes('linked');
      final id = ObjectId.of(b);
      final target = File('${root.path}/target')..writeAsBytesSync(b);
      Link('${built.path}/${id.hex}').createSync(target.path);
      expect(
        await files().readBuilt(suit, id, mostBytes: 100),
        isA<FileNotRead>(),
      );
    });

    test('refuses a missing file, and a missing folder', () async {
      final id = ObjectId.of(bytes('absent'));
      expect(
        await files().readBuilt(suit, id, mostBytes: 100),
        isA<FileNotRead>(),
      );
      built.deleteSync();
      expect(
        await files().readBuilt(suit, id, mostBytes: 100),
        isA<FileNotRead>(),
      );
    });

    test('never reads another suit\'s folder', () async {
      final id = put('suit 2 only');
      files().builtFolder(other).createSync(recursive: true);
      expect(
        await files().readBuilt(other, id, mostBytes: 100),
        isA<FileNotRead>(),
      );
    });
  });
}

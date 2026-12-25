@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:test/test.dart';

/// Runs only where SUIT_FILES_BOX_ROOT names a folder laid out as infra lays
/// out a box, by root, with this test running as the agency's web driver
/// (`dart run tool/test_on_box_layout.dart` makes one in a container):
///
/// - `is-ens-fetched/` and `is-ens-built/`: root's, 0711;
/// - `is-ens-fetched/ens-suit-2/`: the web driver's, group the suit's
///   program driver, 2750;
/// - `is-ens-built/ens-suit-2/`: the program driver's, group the web
///   driver, 2750, holding `built` (0640) under its sha256.
final _boxRoot = Platform.environment['SUIT_FILES_BOX_ROOT'];

void main() {
  final suit = NumberedSuit.of(Agency.parse('ens')!, 2)!;
  final files = SuitFiles(root: _boxRoot ?? '/nowhere');
  final skip = _boxRoot == null
      ? 'needs SUIT_FILES_BOX_ROOT: dart run tool/test_on_box_layout.dart'
      : false;

  test('this user can pass through the agency folders but not list them', () {
    // Root can list anything: this fails rather than passing for the
    // wrong reason when the test runs as root.
    for (final kind in ['fetched', 'built']) {
      expect(
        () => Directory('$_boxRoot/is-ens-$kind').listSync(),
        throwsA(isA<FileSystemException>()),
        reason: 'is-ens-$kind must not be listable by this user',
      );
    }
  }, skip: skip);

  test('saves a fetched body in the suit\'s folder', () async {
    final held = switch (files.holdFetched(suit)) {
      FolderNotHeld(:final why) => fail(why),
      FolderHeld(:final folder) => folder,
    };
    try {
      expect(
        await files.saveFetched(held, utf8.encode('on the box')),
        isA<FileSaved>(),
      );
    } finally {
      held.release();
    }
  }, skip: skip);

  test('reads a built file from the suit\'s folder', () async {
    final id = ObjectId.of(utf8.encode('built'));
    final held = switch (files.holdBuilt(suit)) {
      FolderNotHeld(:final why) => fail(why),
      FolderHeld(:final folder) => folder,
    };
    try {
      expect(
        await files.readBuilt(held, id, mostBytes: 100),
        isA<FileReadChecked>(),
      );
    } finally {
      held.release();
    }
  }, skip: skip);
}

/// Runs test/suit_files_box_layout_test.dart in a linux/arm64 container, as
/// a box runs the web driver: root lays out an agency's fetched and built
/// folders with infra's owners and modes (intersyntactic-suits/
/// suit-files@.service and its 0711 tmpfs mounts), then the test runs as
/// the web driver's own user, never as root, which no mode stops.
///
/// Needs Docker. Exits with the test's exit code.
library;

import 'dart:io';

Future<void> main() async {
  const setUp = r'''
set -e
groupadd is-ens-web-driver
groupadd ens-program-driver-suit-2
useradd -m -g is-ens-web-driver is-ens-web-driver
useradd -m -g ens-program-driver-suit-2 ens-program-driver-suit-2
R=/run/box
install -d -o root -g root -m 0711 $R/is-ens-fetched $R/is-ens-built
install -d -o is-ens-web-driver -g ens-program-driver-suit-2 -m 2750 $R/is-ens-fetched/ens-suit-2
install -d -o ens-program-driver-suit-2 -g is-ens-web-driver -m 2750 $R/is-ens-built/ens-suit-2
B=$(printf built | sha256sum | cut -d' ' -f1)
printf built > $R/is-ens-built/ens-suit-2/$B
chown ens-program-driver-suit-2:is-ens-web-driver $R/is-ens-built/ens-suit-2/$B
chmod 0640 $R/is-ens-built/ens-suit-2/$B
cp -r /src /home/is-ens-web-driver/w
rm -rf /home/is-ens-web-driver/w/.dart_tool
chown -R is-ens-web-driver: /home/is-ens-web-driver/w
su is-ens-web-driver -c 'cd ~/w && id && dart pub get >/dev/null && SUIT_FILES_BOX_ROOT=/run/box dart test test/suit_files_box_layout_test.dart'
''';
  final docker = await Process.start('docker', [
    'run',
    '--rm',
    '--platform',
    'linux/arm64',
    '-v',
    '${Directory.current.path}:/src:ro',
    'dart:3.14.0',
    'bash',
    '-c',
    setUp,
  ], mode: ProcessStartMode.inheritStdio);
  exitCode = await docker.exitCode;
}

import 'dart:io';

/// A test CA and a leaf certificate it signs for [name], made with
/// `openssl` in a temporary folder deleted when [delete] runs. Made fresh
/// each run: macOS refuses a TLS leaf valid for more than 825 days, so a
/// committed one would stop working.
final class TestCertificates {
  TestCertificates._(this._folder, this.name);

  final Directory _folder;

  /// The name the leaf is for.
  final String name;

  String get caCertificate => '${_folder.path}/ca_cert.pem';
  String get leafCertificate => '${_folder.path}/leaf_cert.pem';
  String get leafKey => '${_folder.path}/leaf_key.pem';

  static Future<TestCertificates> make(String name) async {
    final folder = await Directory.systemTemp.createTemp('test_certificates');
    final made = TestCertificates._(folder, name);
    final caKey = '${folder.path}/ca_key.pem';
    final request = '${folder.path}/leaf.csr';
    final extensions = File('${folder.path}/leaf.ext');
    await extensions.writeAsString(
      'subjectAltName=DNS:$name\n'
      'basicConstraints=CA:FALSE\n'
      'extendedKeyUsage=serverAuth\n',
    );
    await _openssl([
      'req', '-x509', '-newkey', 'rsa:2048', '-nodes', //
      '-keyout', caKey, '-out', made.caCertificate, '-days', '30',
      '-subj', '/CN=test CA',
      '-addext', 'basicConstraints=critical,CA:TRUE',
      '-addext', 'keyUsage=critical,keyCertSign',
    ]);
    await _openssl([
      'req', '-newkey', 'rsa:2048', '-nodes', //
      '-keyout', made.leafKey, '-out', request, '-subj', '/CN=$name',
    ]);
    await _openssl([
      'x509', '-req', '-in', request, //
      '-CA', made.caCertificate, '-CAkey', caKey, '-set_serial', '1',
      '-days', '30', '-extfile', extensions.path, '-out', made.leafCertificate,
    ]);
    return made;
  }

  Future<void> delete() => _folder.delete(recursive: true);

  static Future<void> _openssl(List<String> arguments) async {
    final r = await Process.run('openssl', arguments);
    if (r.exitCode != 0) {
      throw StateError('openssl ${arguments.first}: ${r.stderr}');
    }
  }
}

import 'dart:convert';

import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

/// A request goes to its origin with its path exactly as written.
void main() {
  for (final origin in [
    'https://api.example',
    'https://api.example:8443',
    'http://api.example',
    'https://[2001:db8::1]:8443',
  ]) {
    for (final path in [
      '',
      '/',
      '/a/b',
      '/a/',
      '/?',
      '/a?',
      '/a?b=c&d=%2F',
      '/a?b?c',
      '/a?//evil.example/x',
      '/a//evil.example/x',
      '/19%3Aabc%40thread.v2/x',
      '/a:b/c',
      '/50%25.docx',
      '/a%2Fb',
      "/sites('x')/items(1)",
      r'/a?$filter=x%20eq%201&@odata',
      '/a+b?c+d',
      '/%C3%A9',
    ]) {
      final parsed = WebPath.parse(path);
      if (parsed == null) continue;
      test('$origin and "$path"', () async {
        final asked = <Uri>[];
        final sender = WebRequestSender(
          const {},
          http: (request, _) async {
            asked.add(request.url);
            return (
              status: 200,
              body: utf8.encode(''),
              location: null,
              contentType: null,
            );
          },
        );
        await sender.carryOutWebRequest(
          GrantedRequest.under(
            ProposedRequest.get(Origin.parse(origin)!, path: parsed),
            const FollowsNoRedirect(),
            keeps: const KeepsWholeBody(),
          )!,
        );
        expect('${asked.single}', '$origin$path');
        expect(asked.single, Uri.parse('$origin$path'));
      });
    }
  }
}

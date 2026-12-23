import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_docx_module/is_docx_module.dart'
    show DocxProgram, docxMediaType;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'start_driver.dart';

final graph = Origin.parse('https://graph.example')!;
final sharePoint = Origin.parse('https://tenant.sharepoint.example')!;
final docs = Account.parse('docx-account')!;
final docsAccount = Credential.parse(
  jsonEncode({
    'kind': 'bearer-token',
    'token': 'GRAPH-TOKEN',
    'origins': ['$graph'],
  }),
);

/// The bytes a site serves as the document: what the reader is handed,
/// never what is kept.
final documentBytes = Uint8List.fromList(utf8.encode('PK-DOCUMENT-BYTES'));
Sha256 sha256Of(List<int> bytes) =>
    Sha256.parse(crypto.sha256.convert(bytes).toString())!;
final documentSha256 = sha256Of(documentBytes);

final docxReader = docxRelease(DocxProgram.docxToText)!;
final docxBuilder = docxRelease(DocxProgram.markdownToDocx)!;
final docxType = ContentType.parse(docxMediaType)!;

HttpResult answer(int status, List<int> body, [Uri? location]) =>
    (status: status, body: Uint8List.fromList(body), location: location);

SuccessfulResponse successful(Outcome<WebResponse> out) =>
    (out as Ran<WebResponse>).output as SuccessfulResponse;

/// A text read of [path] on [graph] as [docs] by [reader], granted
/// [mostChars], following redirects by [redirects].
GrantedRequest readGrant({
  String path = '/items/1/content',
  int offset = 0,
  int maxChars = 50,
  int mostChars = 100,
  Sha256? cutFrom,
  ProgramRelease? reader,
  RedirectRule? redirects,
}) {
  final named = reader ?? docxReader;
  return GrantedRequest.readingText(
    ProposedRequest.readingText(
      graph,
      window: TextWindow.of(
        offset: offset,
        maxChars: maxChars,
        reader: named,
        cutFrom: cutFrom,
      )!,
      path: WebPath.parse(path)!,
      account: docs,
    ),
    redirects ?? const FollowsNoRedirect(),
    reads: ReadsText.upTo(mostChars, reader: named)!,
  )!;
}

/// Graph's answer to a file created by PUT, with the fields a grant must
/// never let through: a download link that works with no sign-in, ids and
/// who made it.
final graphCreated = jsonEncode({
  '@odata.context': 'https://graph.example/\$metadata#items/\$entity',
  '@microsoft.graph.downloadUrl': 'https://dl.example/f?SIGNED-DOWNLOAD',
  'id': '01ABCDEF',
  'eTag': '"{ETAG},1"',
  'cTag': '"c:{CTAG},1"',
  'name': 'report.docx',
  'size': 9876,
  'webUrl': 'https://tenant.sharepoint.example/docs/report.docx',
  'createdBy': {
    'user': {'displayName': 'Someone', 'email': 'someone@example.com'},
  },
  'parentReference': {'driveId': 'b!DRIVE', 'id': '01PARENT'},
});

/// Only a created file's name, size and web address.
final nameSizeWebUrl = KeepsJsonFields(
  JsonFieldsToKeep.of({
    for (final field in ['name', 'size', 'webUrl'])
      JsonFieldName.parse(field)!: const KeptScalar(),
  })!,
);

/// A PUT of [markdown], built into a `.docx` by [builder], to [path] on
/// [graph] as [docs], keeping what [keeps] lets through.
GrantedRequest writeGrant(
  String markdown, {
  String path = '/items/folder:/report.docx:/content',
  ProgramRelease? builder,
  ProgramRelease? granted,
}) {
  final named = builder ?? docxBuilder;
  return GrantedRequest.sendingBuiltBody(
    ProposedRequest.change(
      graph,
      method: ChangingMethod.put,
      path: WebPath.parse(path)!,
      account: docs,
      body: RequestBody.builtFrom(
        markdown,
        builder: named,
        contentType: docxType,
      ),
      keep: BodyToKeep.text,
    ),
    const FollowsNoRedirect(),
    builds: BuildsBody.of(
      builder: granted ?? named,
      sends: docxType,
      method: ChangingMethod.put,
      mostSourceBytes: 64 * 1024,
    )!,
    keeps: nameSizeWebUrl,
  )!;
}

void main() {
  late List<Uri> fetched;
  late List<Map<String, String>> headersSent;
  late List<Uint8List> bytesSent;
  late List<(Uint8List, int, int)> asked;
  late List<String> log;
  late Map<String, HttpResult> site;

  /// A reader that answers every request with [text], starting [shift]
  /// past the offset asked for.
  ReadsBodyText readerAnswering(String text, {int total = 40, int shift = 0}) =>
      (body, {required offset, required maxChars}) async {
        asked.add((body, offset, maxChars));
        final start = offset < total ? offset + shift : total;
        return TextWindowRead(text: text, start: start, total: total);
      };

  Future<CarriesOutWebRequests> driver({
    Map<ProgramRelease, ReadsBodyText> readers = const {},
    Map<ProgramRelease, BuildsBodyBytes> builders = const {},
  }) => startDriver(
    {docs: docsAccount},
    log: log.add,
    readers: readers,
    builders: builders,
    sentBytes: bytesSent.add,
    unreachableHosts: {'gone.sharepoint.example'},
    http: (method, url, headers, body, maxBytes) async {
      fetched.add(url);
      headersSent.add(headers);
      return site['${method.name.toUpperCase()} $url'] ??
          answer(404, utf8.encode('{}'));
    },
  );

  setUp(() {
    fetched = [];
    headersSent = [];
    bytesSent = [];
    asked = [];
    log = [];
    site = {
      'GET https://graph.example/items/1/content': answer(200, documentBytes),
    };
  });

  String everythingRecorded(Outcome<WebResponse> out) =>
      '${jsonEncode(out.toJson(encodeWebResponse))}\n${log.join('\n')}';

  group('reading a body\'s text', () {
    test('hands the body to the reader the grant names and keeps the '
        'window, the sha256, the length and where it starts, never the '
        'bytes', () async {
      final out = await (await driver(
        readers: {docxReader: readerAnswering('Héllo 🙂 world')},
      )).carryOutWebRequest(readGrant(offset: 3, maxChars: 50));
      final r = successful(out);
      expect((r.body as TextBody).text, 'Héllo 🙂 world');
      expect(r.textCut!.sha256, documentSha256);
      expect(r.textCut!.totalChars, 40);
      expect(r.textCut!.start, 3);
      final (bytes, offset, maxChars) = asked.single;
      expect(bytes, documentBytes);
      expect(offset, 3);
      expect(maxChars, 50);
      final recorded = everythingRecorded(out);
      expect(recorded, isNot(contains('PK-DOCUMENT-BYTES')));
      expect(recorded, isNot(contains(base64.encode(documentBytes))));
      expect(log.join('\n'), isNot(contains('Héllo')));
    });

    test('a window the reader starts one past the offset is recorded where '
        'it starts', () async {
      final r = successful(
        await (await driver(
          readers: {docxReader: readerAnswering('omment c1]', shift: 1)},
        )).carryOutWebRequest(readGrant(offset: 14)),
      );
      expect(r.textCut!.start, 15);
    });

    for (final (what, shift, text) in [
      ('starts two past the offset', 2, 'x'),
      ('starts before the offset', -1, 'x'),
      ('is longer than asked', 0, 'x' * 51),
    ]) {
      test('a window that $what is refused, whatever reader cut it', () async {
        final out = await (await driver(
          readers: {
            docxReader: readerAnswering(text, total: 400, shift: shift),
          },
        )).carryOutWebRequest(readGrant(offset: 10));
        expect(
          (out as StoppedPartway<WebResponse>).why,
          contains('answered a window the grant did not ask for'),
        );
      });
    }

    test('a window cut from the same body keeps its text', () async {
      final r = successful(
        await (await driver(readers: {docxReader: readerAnswering('more')}))
            .carryOutWebRequest(readGrant(offset: 10, cutFrom: documentSha256)),
      );
      expect((r.body as TextBody).text, 'more');
    });

    test('a body that changed since the last window keeps no text, and its '
        'new sha256 says so', () async {
      final r = successful(
        await (await driver(readers: {docxReader: readerAnswering('more')}))
            .carryOutWebRequest(
              readGrant(offset: 10, cutFrom: Sha256.parse('0' * 64)!),
            ),
      );
      expect(r.body, isA<NoBody>());
      expect(r.textCut!.sha256, documentSha256);
    });

    test('a reader that refuses stops partway, the fetch done', () async {
      final out = await (await driver(
        readers: {
          docxReader: (body, {required offset, required maxChars}) async =>
              const TextNotRead('the reader refused: notWordDocument'),
        },
      )).carryOutWebRequest(readGrant());
      final stopped = out as StoppedPartway<WebResponse>;
      expect(stopped.why, contains('the reader refused: notWordDocument'));
      expect((stopped.done! as SuccessfulResponse).body, isA<NoBody>());
    });

    test('a grant naming a reader this driver doesn\'t have is refused '
        'before anything is sent', () async {
      final other = ProgramRelease.parse(
        name: DocxProgram.docxToText.releaseName,
        version: '9.9.9',
      )!;
      final out = await (await driver(
        readers: {docxReader: readerAnswering('x')},
      )).carryOutWebRequest(readGrant(reader: other));
      expect((out as NothingRan).why, contains('9.9.9'));
      expect(fetched, isEmpty);
    });

    test('with no reader at all, a grant to read is refused before '
        'anything is sent', () async {
      final out = await (await driver()).carryOutWebRequest(readGrant());
      expect(out, isA<NothingRan>());
      expect(fetched, isEmpty);
    });

    test('a grant to save a file is refused before anything is '
        'sent', () async {
      final save = GrantedRequest.savingToFile(
        ProposedRequest.fetchingToFile(
          graph,
          path: WebPath.parse('/items/1/content')!,
          account: docs,
        ),
        const FollowsNoRedirect(),
        saves: SavesBodyToFile.upTo(1024)!,
      )!;
      final out = await (await driver(
        readers: {docxReader: readerAnswering('x')},
      )).carryOutWebRequest(save);
      expect((out as NothingRan).why, 'this driver saves no files');
      expect(fetched, isEmpty);
    });

    group('the signed download a read is redirected to', () {
      final toSharePoint = RedirectsTo.of([HttpsOrigin.of(sharePoint)!])!;
      const secret = 'tempauth=SIGNED-SECRET';

      test('is fetched without the account, and its address is recorded '
          'nowhere but as its site', () async {
        site['GET https://graph.example/items/1/content'] = answer(
          302,
          [],
          Uri.parse('https://tenant.sharepoint.example/dl/f.docx?$secret'),
        );
        site['GET https://tenant.sharepoint.example/dl/f.docx?$secret'] =
            answer(200, documentBytes);
        final out = await (await driver(
          readers: {docxReader: readerAnswering('text')},
        )).carryOutWebRequest(readGrant(redirects: toSharePoint));
        final r = successful(out);
        expect(r.redirects, [sharePoint]);
        expect(asked.single.$1, documentBytes);
        expect(fetched.last.host, 'tenant.sharepoint.example');
        expect(headersSent.first['authorization'], 'Bearer GRAPH-TOKEN');
        expect(headersSent.last, isEmpty);
        final recorded = everythingRecorded(out);
        expect(recorded, isNot(contains('SIGNED-SECRET')));
        expect(recorded, isNot(contains('/dl/f.docx')));
        expect(recorded, isNot(contains('GRAPH-TOKEN')));
      });

      test('that fails records nothing of its address', () async {
        site['GET https://graph.example/items/1/content'] = answer(
          302,
          [],
          Uri.parse('https://gone.sharepoint.example/dl/f.docx?$secret'),
        );
        final out =
            await (await driver(readers: {docxReader: readerAnswering('text')}))
                .carryOutWebRequest(
                  readGrant(
                    redirects: RedirectsTo.of([
                      HttpsOrigin.of(
                        Origin.parse('https://gone.sharepoint.example')!,
                      )!,
                    ])!,
                  ),
                );
        expect(out, isA<StoppedPartway<WebResponse>>());
        expect(everythingRecorded(out), isNot(contains('SIGNED-SECRET')));
        expect(asked, isEmpty);
      });

      test('that refuses records nothing of its address', () async {
        site['GET https://graph.example/items/1/content'] = answer(
          302,
          [],
          Uri.parse('https://tenant.sharepoint.example/dl/f.docx?$secret'),
        );
        site['GET https://tenant.sharepoint.example/dl/f.docx?$secret'] =
            answer(403, utf8.encode('{"error":"$secret expired"}'));
        final out = await (await driver(
          readers: {docxReader: readerAnswering('text')},
        )).carryOutWebRequest(readGrant(redirects: toSharePoint));
        expect(everythingRecorded(out), isNot(contains('SIGNED-SECRET')));
        expect(asked, isEmpty);
      });
    });
  });

  group('sending a built body', () {
    const markdown = '# Report\n\nThe MARKDOWN-SOURCE text.\n';
    final put = 'PUT https://graph.example/items/folder:/report.docx:/content';

    test('sends the bytes the named builder builds, as the grant\'s media '
        'type, and records their sha256, size and builder', () async {
      site[put] = answer(201, utf8.encode(graphCreated));
      final out = await (await driver(builders: {docxBuilder: buildDocx}))
          .carryOutWebRequest(writeGrant(markdown));
      final r = successful(out);
      final sent = bytesSent.single;
      expect(sent.sublist(0, 2), utf8.encode('PK'));
      expect(headersSent.single['content-type'], docxMediaType);
      expect(headersSent.single['authorization'], 'Bearer GRAPH-TOKEN');
      expect(r.builtBody!.sha256, sha256Of(sent));
      expect(r.builtBody!.sizeInBytes, sent.length);
      expect(r.builtBody!.builder, docxBuilder);
      final again = buildDocx(markdown) as BodyBuilt;
      expect(again.bytes, sent);
      expect(utf8.decode(sent, allowMalformed: true), isNot(startsWith('#')));
    });

    test('keeps only the created file\'s name, size and web address: the '
        'download link reaches no outcome and no log line', () async {
      site[put] = answer(201, utf8.encode(graphCreated));
      final out = await (await driver(builders: {docxBuilder: buildDocx}))
          .carryOutWebRequest(writeGrant(markdown));
      expect(jsonDecode((successful(out).body as TextBody).text), {
        'name': 'report.docx',
        'size': 9876,
        'webUrl': 'https://tenant.sharepoint.example/docs/report.docx',
      });
      final recorded = everythingRecorded(out);
      for (final secret in [
        'downloadUrl',
        'SIGNED-DOWNLOAD',
        '01ABCDEF',
        'ETAG',
        'CTAG',
        'someone@example.com',
        'b!DRIVE',
      ]) {
        expect(recorded, isNot(contains(secret)), reason: secret);
      }
    });

    test('a refusal still records the bytes it was sent', () async {
      site[put] = answer(
        409,
        utf8.encode('{"error":{"code":"nameAlreadyExists"}}'),
      );
      final out = await (await driver(builders: {docxBuilder: buildDocx}))
          .carryOutWebRequest(writeGrant(markdown));
      final r = (out as Ran<WebResponse>).output as UnsuccessfulResponse;
      expect(r.status.code, 409);
      expect(r.builtBody!.sha256, sha256Of(bytesSent.single));
    });

    test('a redirect still records the bytes it was sent, and is not '
        'followed', () async {
      site[put] = answer(
        307,
        [],
        Uri.parse('https://elsewhere.example/upload'),
      );
      final out = await (await driver(builders: {docxBuilder: buildDocx}))
          .carryOutWebRequest(writeGrant(markdown));
      final r = (out as Ran<WebResponse>).output as RedirectNotFollowedResponse;
      expect(r.builtBody!.sha256, sha256Of(bytesSent.single));
      expect(fetched, hasLength(1));
    });

    test('text the builder refuses sends nothing', () async {
      final out = await (await driver(
        builders: {
          docxBuilder: (source) => const BodyNotBuilt('refused: tooLarge'),
        },
      )).carryOutWebRequest(writeGrant(markdown));
      expect((out as NothingRan).why, contains('refused: tooLarge'));
      expect(fetched, isEmpty);
    });

    test('a builder that throws sends nothing, and says so', () async {
      final out = await (await driver(
        builders: {
          docxBuilder: (source) =>
              throw const FormatException('the builder broke'),
        },
      )).carryOutWebRequest(writeGrant(markdown));
      expect((out as NothingRan).why, contains('failed (FormatException)'));
      expect(fetched, isEmpty);
    });

    test('a builder this driver doesn\'t have sends nothing', () async {
      final out = await (await driver()).carryOutWebRequest(
        writeGrant(markdown),
      );
      expect((out as NothingRan).why, contains('no builder'));
      expect(fetched, isEmpty);
    });

    test('a grant naming another release of the builder sends '
        'nothing', () async {
      final other = ProgramRelease.parse(
        name: DocxProgram.markdownToDocx.releaseName,
        version: '9.9.9',
      )!;
      final out = await (await driver(builders: {docxBuilder: buildDocx}))
          .carryOutWebRequest(writeGrant(markdown, builder: other));
      expect((out as NothingRan).why, contains('9.9.9'));
      expect(fetched, isEmpty);
    });

    test('the source text itself is never sent', () async {
      site[put] = answer(201, utf8.encode(graphCreated));
      await (await driver(builders: {docxBuilder: buildDocx}))
          .carryOutWebRequest(writeGrant(markdown));
      expect(
        utf8.decode(bytesSent.single, allowMalformed: true),
        isNot(equals(markdown)),
      );
    });
  });
}

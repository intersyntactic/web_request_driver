import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:is_account_vocabulary/is_account_vocabulary.dart';
import 'package:is_docx_module/is_docx_module.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'start_driver.dart';

final graph = Origin.parse('https://graph.example')!;
final sharePoint = Origin.parse('https://tenant.sharepoint.example')!;
final reader = Account.parse('docx-reader')!;
final readerAccount = Credential.parse(
  jsonEncode({
    'kind': 'bearer-token',
    'token': 'GRAPH-TOKEN',
    'origins': ['$graph'],
  }),
);

/// The bytes a site serves as the document: what the reader is handed,
/// never what is kept.
final documentBytes = Uint8List.fromList(utf8.encode('PK-DOCUMENT-BYTES'));
final documentSha256 = Sha256.parse(
  crypto.sha256.convert(documentBytes).toString(),
)!;

final thisReader = WebRequestSender.readerVersion!;

HttpResult answer(int status, List<int> body, [Uri? location]) =>
    (status: status, body: Uint8List.fromList(body), location: location);

/// A Word text read of [path] on [graph] as [reader], granted [mostChars]
/// cut by [version], following redirects by [redirects].
GrantedRequest readGrant({
  String path = '/items/1/content',
  int offset = 0,
  int maxChars = 50,
  int mostChars = 100,
  Sha256? cutFrom,
  DocxModuleVersion? version,
  RedirectRule? redirects,
}) {
  final readerVersion = version ?? thisReader;
  return GrantedRequest.readingWordText(
    ProposedRequest.readingWordText(
      graph,
      window: WordTextWindow.of(
        offset: offset,
        maxChars: maxChars,
        readerVersion: readerVersion,
        cutFrom: cutFrom,
      )!,
      path: WebPath.parse(path)!,
      account: reader,
    ),
    redirects ?? const FollowsNoRedirect(),
    reads: ReadsWordText.upTo(mostChars, readerVersion: readerVersion)!,
  )!;
}

void main() {
  late List<Uri> fetched;
  late List<Map<String, String>> headersSent;
  late List<(DocxReadRequest, Uint8List)> asked;
  late List<String> log;
  late Map<String, HttpResult> site;

  /// A reader that answers every request with [text] from its offset.
  ReadsWordDocumentText readerAnswering(String text, {int total = 40}) =>
      (request, document) async {
        asked.add((request, document));
        final start = request.offset < total ? request.offset : total;
        return WordTextWindowRead(
          DocxWindowAnswer(
            text: text,
            start: start,
            end: start + text.runes.length,
            total: total,
          ),
        );
      };

  Future<CarriesOutWebRequests> driver({ReadsWordDocumentText? readWith}) =>
      startDriver(
        {reader: readerAccount},
        log: log.add,
        readWordText: readWith,
        unreachableHosts: {'gone.sharepoint.example'},
        http: (method, url, headers, body, maxBytes) async {
          fetched.add(url);
          headersSent.add(headers);
          return site['$url'] ?? answer(404, utf8.encode('{}'));
        },
      );

  setUp(() {
    fetched = [];
    headersSent = [];
    asked = [];
    log = [];
    site = {
      'https://graph.example/items/1/content': answer(200, documentBytes),
    };
  });

  SuccessfulResponse successful(Outcome<WebResponse> out) =>
      (out as Ran<WebResponse>).output as SuccessfulResponse;

  test('hands the body to the reader and keeps the window, the sha256 and '
      'the length, never the bytes', () async {
    final out = await (await driver(
      readWith: readerAnswering('Héllo 🙂 world'),
    )).carryOutWebRequest(readGrant(offset: 3, maxChars: 50));
    final r = successful(out);
    expect((r.body as TextBody).text, 'Héllo 🙂 world');
    expect(r.wordTextCut!.sha256, documentSha256);
    expect(r.wordTextCut!.totalChars, 40);
    final (request, bytes) = asked.single;
    expect(bytes, documentBytes);
    expect(request.offset, 3);
    expect(request.maxChars, 50);
    expect(request.length, documentBytes.length);
    final recorded = jsonEncode(out.toJson(encodeWebResponse));
    expect(recorded, isNot(contains('PK-DOCUMENT-BYTES')));
    expect(recorded, isNot(contains(base64.encode(documentBytes))));
    expect(log.join('\n'), isNot(contains('Héllo')));
  });

  test('a window wider than the reader cuts asks for what it cuts', () async {
    await (await driver(readWith: readerAnswering('x')))
        .carryOutWebRequest(readGrant(maxChars: 500000, mostChars: 500000));
    expect(asked.single.$1.maxChars, maxWindowChars);
  });

  test('a window cut from the same document keeps its text', () async {
    final r = successful(
      await (await driver(readWith: readerAnswering('more')))
          .carryOutWebRequest(readGrant(offset: 10, cutFrom: documentSha256)),
    );
    expect((r.body as TextBody).text, 'more');
  });

  test('a document that changed since the last window keeps no text, and '
      'its new sha256 says so', () async {
    final earlier = Sha256.parse('0' * 64)!;
    final r = successful(
      await (await driver(readWith: readerAnswering('more')))
          .carryOutWebRequest(readGrant(offset: 10, cutFrom: earlier)),
    );
    expect(r.body, isA<NoBody>());
    expect(r.wordTextCut!.sha256, documentSha256);
  });

  test('a reader that refuses stops partway, the fetch done', () async {
    final out = await (await driver(
      readWith: (request, document) async =>
          const WordTextNotRead('the reader refused: notWordDocument'),
    )).carryOutWebRequest(readGrant());
    final stopped = out as StoppedPartway<WebResponse>;
    expect(stopped.why, contains('the reader refused: notWordDocument'));
    expect((stopped.done! as SuccessfulResponse).body, isA<NoBody>());
  });

  test('an empty body is not handed to the reader', () async {
    site['https://graph.example/items/1/content'] = answer(200, []);
    final out = await (await driver(readWith: readerAnswering('x')))
        .carryOutWebRequest(readGrant());
    expect(out, isA<StoppedPartway<WebResponse>>());
    expect(asked, isEmpty);
  });

  test('a grant naming another reader is refused before anything is '
      'sent', () async {
    final other = DocxModuleVersion.parse('9.9.9')!;
    final out = await (await driver(readWith: readerAnswering('x')))
        .carryOutWebRequest(readGrant(version: other));
    expect((out as NothingRan).why, contains('9.9.9'));
    expect(fetched, isEmpty);
  });

  test('with no reader, a grant to read is refused before anything is '
      'sent', () async {
    final out = await (await driver()).carryOutWebRequest(readGrant());
    expect(out, isA<NothingRan>());
    expect(fetched, isEmpty);
  });

  test('a grant to save a file is refused before anything is sent', () async {
    final save = GrantedRequest.savingToFile(
      ProposedRequest.fetchingToFile(
        graph,
        path: WebPath.parse('/items/1/content')!,
        account: reader,
      ),
      const FollowsNoRedirect(),
      saves: SavesBodyToFile.upTo(1024)!,
    )!;
    final out = await (await driver(readWith: readerAnswering('x')))
        .carryOutWebRequest(save);
    expect((out as NothingRan).why, 'this driver saves no files');
    expect(fetched, isEmpty);
  });

  group('the signed download a read is redirected to', () {
    final toSharePoint = RedirectsTo.of([HttpsOrigin.of(sharePoint)!])!;
    const secret = 'tempauth=SIGNED-SECRET';

    String everythingRecorded(Outcome<WebResponse> out) =>
        '${jsonEncode(out.toJson(encodeWebResponse))}\n${log.join('\n')}';

    test('is fetched without the account, and its address is recorded '
        'nowhere but as its site', () async {
      site['https://graph.example/items/1/content'] = answer(
        302,
        [],
        Uri.parse('https://tenant.sharepoint.example/dl/f.docx?$secret'),
      );
      site['https://tenant.sharepoint.example/dl/f.docx?$secret'] = answer(
        200,
        documentBytes,
      );
      final out = await (await driver(readWith: readerAnswering('text')))
          .carryOutWebRequest(readGrant(redirects: toSharePoint));
      final r = successful(out);
      expect(r.redirects, [sharePoint]);
      expect(asked.single.$2, documentBytes);
      expect(fetched.last.host, 'tenant.sharepoint.example');
      expect(headersSent.first['authorization'], 'Bearer GRAPH-TOKEN');
      expect(headersSent.last, isEmpty);
      final recorded = everythingRecorded(out);
      expect(recorded, isNot(contains('SIGNED-SECRET')));
      expect(recorded, isNot(contains('/dl/f.docx')));
      expect(recorded, isNot(contains('GRAPH-TOKEN')));
    });

    test('that fails records nothing of its address', () async {
      site['https://graph.example/items/1/content'] = answer(
        302,
        [],
        Uri.parse('https://gone.sharepoint.example/dl/f.docx?$secret'),
      );
      final out = await (await driver(readWith: readerAnswering('text')))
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
      site['https://graph.example/items/1/content'] = answer(
        302,
        [],
        Uri.parse('https://tenant.sharepoint.example/dl/f.docx?$secret'),
      );
      site['https://tenant.sharepoint.example/dl/f.docx?$secret'] = answer(
        403,
        utf8.encode('{"error":"$secret expired"}'),
      );
      final out = await (await driver(readWith: readerAnswering('text')))
          .carryOutWebRequest(readGrant(redirects: toSharePoint));
      expect(everythingRecorded(out), isNot(contains('SIGNED-SECRET')));
      expect(asked, isEmpty);
    });
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gs_note/data/note_repository.dart';
import 'package:gs_note/data/schema.dart';
import 'package:gs_note/data/settings_store.dart';
import 'package:gs_note/share/nearby_share.dart';
import 'package:gs_note/share/note_html.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ink = '{"v":1,"w":1000,"s":[{"id":"a","t":"p","c":4278190080,"w":4,'
    '"pts":[10,10,0.5,50,60,0.5]}]}';

const _note = SharedNote(
  title: '회의 <메모>',
  content: '[{"insert":"굵게","attributes":{"bold":true,"color":"#FFE53935"}},'
      '{"insert":" 보통\\n<script>alert(1)</script>\\n"}]',
  plainText: '굵게 보통\n<script>alert(1)</script>',
  ink: _ink,
);

Future<(int, String)> _get(Uri uri) async {
  final client = HttpClient();
  try {
    final res = await (await client.getUrl(uri)).close();
    return (res.statusCode, await res.transform(utf8.decoder).join());
  } finally {
    client.close(force: true);
  }
}

void main() {
  late NearbyShareServer server;
  late NearbyShareLink link;

  setUp(() async {
    server = NearbyShareServer(_note);
    await server.start(bindAddress: InternetAddress.loopbackIPv4);
    link = server.linkFor('127.0.0.1')!;
  });
  tearDown(() => server.stop());

  test('the app gets the whole note, sealed with the key in the QR', () async {
    final parsed = NearbyShareLink.tryParse(link.encode())!;
    final got = await fetchSharedNote(parsed);
    expect(got.title, _note.title);
    expect(got.content, _note.content);
    expect(got.plainText, _note.plainText);
    expect(got.ink, _ink);
    expect(server.opened, 1);
  });

  test('the raw download is encrypted, and a wrong key cannot open it', () async {
    final client = HttpClient();
    final res = await (await client.getUrl(link.sealedUri)).close();
    final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
    client.close(force: true);
    expect(latin1.decode(bytes).contains('"t"'), isFalse);
    expect(String.fromCharCodes(bytes).contains('bold'), isFalse);
    final wrong = NearbyShareLink(
        host: link.host, port: link.port, token: link.token, key: List.filled(32, 7));
    await expectLater(fetchSharedNote(wrong), throwsA(isA<NearbyShareException>()));
  });

  test('a phone without the app sees an escaped web page', () async {
    final (status, html) = await _get(link.pageUri);
    expect(status, 200);
    expect(html, contains('<b><span style="color:#e53935">굵게</span></b>'));
    expect(html, contains('회의 &lt;메모&gt;'));
    expect(html, contains('&lt;script&gt;'));
    expect(html.contains('<script>'), isFalse);
    expect(html, contains('<svg class="ink"'));
    final (_, text) = await _get(Uri.parse('${link.pageUri}/note.txt'));
    expect(text, startsWith('회의 <메모>\n\n굵게 보통'));
  });

  test('other paths and a stopped share answer nothing', () async {
    final port = link.port;
    final (status, _) =
        await _get(Uri.parse('http://127.0.0.1:$port/n/AAAAAAAAAAAAAAAAAAAAAAAA'));
    expect(status, 404);
    await server.stop();
    await expectLater(
        fetchSharedNote(link, timeout: const Duration(seconds: 3)),
        throwsA(isA<NearbyShareException>()));
  });

  test('share links are recognised, other codes are not', () {
    expect(NearbyShareLink.tryParse(link.encode())!.token, link.token);
    expect(NearbyShareLink.tryParse('GSNOTE1:abc'), isNull);
    expect(NearbyShareLink.tryParse('https://example.com/n/abc'), isNull);
    expect(NearbyShareLink.tryParse(link.pageUri.toString()), isNull);
    expect(NearbyShareLink.tryParse('그냥 메모'), isNull);
  });

  test('short notes fit a text QR code, long ones do not', () {
    expect(fitsTextQr(_note), isTrue);
    expect(fitsTextQr(SharedNote(title: '', content: '', plainText: '가' * 400)),
        isFalse);
  });

  test('HTML keeps lists and headings and drops unsafe values', () {
    final html = NoteHtml.deltaToHtml([
      {'insert': '제목'},
      {'insert': '\n', 'attributes': {'header': 1}},
      {'insert': '하나'},
      {'insert': '\n', 'attributes': {'list': 'bullet'}},
      {'insert': '둘'},
      {'insert': '\n', 'attributes': {'list': 'bullet'}},
      {
        'insert': '링크',
        'attributes': {'link': 'javascript:alert(1)', 'color': 'red;x:url(a)'}
      },
      {'insert': '\n'},
    ]);
    expect(html,
        '<h2>제목</h2><ul><li>하나</li><li>둘</li></ul><p>링크</p>');
  });

  test('a received note is saved with its handwriting', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(
            version: schemaVersion, onCreate: createSchema, singleInstance: false));
    final settings = await SettingsStore.load(db);
    final repo = await NoteRepository.load(db, settings);
    final saved = await repo.importNote(
        title: _note.title,
        content: _note.content,
        plainText: _note.plainText,
        ink: _note.ink);
    expect(repo.note(saved.id)!.ink, _ink);
    await db.close();
  });
}

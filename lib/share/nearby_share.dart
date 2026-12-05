import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../data/models.dart';
import '../sync/crypto.dart';
import '../sync/transport.dart';
import 'note_html.dart';

/// One note, as it travels to someone else's phone.
///
/// Only the note itself: no folder, no sync stamps, no device ids. The
/// receiving phone saves it as a brand-new note of its own, and never joins
/// the sender's sync group.
class SharedNote {
  const SharedNote({
    required this.title,
    required this.content,
    required this.plainText,
    this.ink = '',
  });

  factory SharedNote.of(Note note) => SharedNote(
        title: note.title,
        content: note.content,
        plainText: note.plainText,
        ink: note.ink,
      );

  final String title;

  /// Quill Delta JSON, or '' for a note without rich text.
  final String content;
  final String plainText;
  final String ink;

  bool get isEmpty =>
      title.trim().isEmpty && plainText.trim().isEmpty && ink.isEmpty;

  Map<String, Object?> toJson() => {
        'v': 1,
        't': title,
        'c': content,
        'p': plainText,
        if (ink.isNotEmpty) 'i': ink,
      };

  factory SharedNote.fromJson(Map<String, Object?> json) {
    if (json['v'] != 1) throw const FormatException('지원하지 않는 메모 형식입니다.');
    return SharedNote(
      title: json['t'] as String? ?? '',
      content: json['c'] as String? ?? '',
      plainText: json['p'] as String? ?? '',
      ink: json['i'] as String? ?? '',
    );
  }

  /// Title and text as one plain-text block (for the text QR code and the
  /// .txt download).
  String get asText {
    final t = title.trim();
    final body = plainText.trim();
    if (t.isEmpty) return body;
    if (body.isEmpty) return t;
    return '$t\n\n$body';
  }
}

/// What the share QR code carries:
/// `http://<address>:<port>/n/<token>#<key>`.
///
/// * A phone without this app opens it in its browser and sees the note as
///   a web page served straight from the sender's phone. The `#key` part is
///   never sent to the sender by a browser.
/// * This app reads the `#key` and downloads the note sealed with AES-256-GCM
///   under that one-time key, so it keeps all formatting and handwriting.
class NearbyShareLink {
  const NearbyShareLink({
    required this.host,
    required this.port,
    required this.token,
    required this.key,
  });

  final String host;
  final int port;
  final String token;
  final List<int> key;

  Uri get pageUri => Uri(scheme: 'http', host: host, port: port, path: '/n/$token');
  Uri get sealedUri =>
      Uri(scheme: 'http', host: host, port: port, path: '/n/$token/note');

  String encode() => '$pageUri#${encodeKey(key)}';

  static final _path = RegExp(r'^/n/([A-Za-z0-9_-]{16,64})/?$');

  /// Null when [text] is not a share link from this app.
  static NearbyShareLink? tryParse(String text) {
    final uri = Uri.tryParse(text.trim());
    if (uri == null || uri.scheme != 'http' || uri.host.isEmpty) return null;
    final m = _path.firstMatch(uri.path);
    if (m == null || uri.fragment.isEmpty) return null;
    final List<int> key;
    try {
      key = decodeKey(uri.fragment);
    } catch (_) {
      return null;
    }
    if (key.length != 32) return null;
    return NearbyShareLink(
        host: uri.host, port: uri.port, token: m.group(1)!, key: key);
  }
}

/// Largest text that still makes a QR code a phone camera reads easily.
const textQrMaxBytes = 1000;

/// Whether [note] fits in a QR code as plain text (works with no network at
/// all, on any phone camera, but keeps no formatting or handwriting).
bool fitsTextQr(SharedNote note) =>
    note.asText.isNotEmpty && utf8.encode(note.asText).length <= textQrMaxBytes;

/// A tiny web server that hands out one note while the share screen is open.
///
/// It listens on every local address (Wi-Fi, or this phone's own hotspot,
/// which needs no mobile data), answers only the random path in the QR code,
/// and stops when the screen closes or after [lifetime].
class NearbyShareServer extends ChangeNotifier {
  NearbyShareServer(this.note, {this.lifetime = const Duration(minutes: 10)});

  final SharedNote note;
  final Duration lifetime;

  HttpServer? _server;
  Timer? _expiry;
  late final String _token = _randomToken();
  late final List<int> _key = randomKey();
  Uint8List? _sealed;

  /// Addresses other phones might reach, best first.
  List<String> addresses = const [];

  /// How many times the note was opened in a browser or saved by the app.
  int get opened => _opened;
  int _opened = 0;

  bool get running => _server != null;
  bool get expired => _expired;
  bool _expired = false;

  int? get port => _server?.port;

  NearbyShareLink? linkFor(String host) => _server == null
      ? null
      : NearbyShareLink(host: host, port: _server!.port, token: _token, key: _key);

  /// Starts serving. [bindAddress] is for tests.
  Future<void> start({Object? bindAddress}) async {
    if (_server != null) return;
    _sealed = await SyncCipher(_key).sealJson(note.toJson());
    final server =
        await HttpServer.bind(bindAddress ?? InternetAddress.anyIPv4, 0);
    _server = server;
    server.listen(_handle, onError: (_) {});
    _expiry = Timer(lifetime, () {
      _expired = true;
      stop();
    });
    await refreshAddresses();
  }

  Future<void> refreshAddresses() async {
    addresses = await localAddresses();
    notifyListeners();
  }

  Future<void> stop() async {
    _expiry?.cancel();
    final server = _server;
    _server = null;
    await server?.close(force: true);
    notifyListeners();
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }

  Future<void> _handle(HttpRequest request) async {
    final res = request.response;
    res.headers
      ..set(HttpHeaders.cacheControlHeader, 'no-store')
      ..set('Referrer-Policy', 'no-referrer')
      ..set('X-Content-Type-Options', 'nosniff');
    try {
      final path = request.uri.path;
      final base = '/n/$_token';
      if (request.method != 'GET' && request.method != 'HEAD') {
        res.statusCode = HttpStatus.methodNotAllowed;
      } else if (path == base || path == '$base/') {
        res.headers
          ..contentType = ContentType.html
          ..set('Content-Security-Policy',
              "default-src 'none'; style-src 'unsafe-inline'; img-src data:");
        res.write(NoteHtml.page(
          title: note.title,
          content: note.content,
          plainText: note.plainText,
          ink: note.ink,
          textDownloadPath: '$base/note.txt',
        ));
        _count();
      } else if (path == '$base/note.txt') {
        res.headers
          ..contentType = ContentType('text', 'plain', charset: 'utf-8')
          ..set('Content-Disposition',
              "attachment; filename*=UTF-8''${Uri.encodeComponent(_fileName())}");
        res.write(note.asText);
      } else if (path == '$base/note') {
        res.headers.contentType = ContentType.binary;
        res.add(_sealed!);
        _count();
      } else {
        res.statusCode = HttpStatus.notFound;
      }
    } catch (_) {
      res.statusCode = HttpStatus.internalServerError;
    } finally {
      await res.close().catchError((_) {});
    }
  }

  void _count() {
    _opened++;
    notifyListeners();
  }

  String _fileName() {
    final t = note.title.trim().replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), ' ');
    return '${t.isEmpty ? '메모' : t}.txt';
  }

  static String _randomToken() {
    final r = Random.secure();
    return base64Url
        .encode(List<int>.generate(18, (_) => r.nextInt(256)))
        .replaceAll('=', '');
  }
}

class NearbyShareException implements Exception {
  const NearbyShareException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Downloads and opens a note from a scanned share link.
Future<SharedNote> fetchSharedNote(
  NearbyShareLink link, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final request = await client.getUrl(link.sealedUri).timeout(timeout);
    final response = await request.close().timeout(timeout);
    if (response.statusCode == HttpStatus.notFound) {
      throw const NearbyShareException(
          '보낸 쪽에서 공유 화면을 닫았거나 시간이 지났습니다. 다시 QR코드를 띄워 달라고 해 주세요.');
    }
    if (response.statusCode != HttpStatus.ok) {
      throw const NearbyShareException('메모를 받지 못했습니다. 다시 시도해 주세요.');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(timeout)) {
      bytes.add(chunk);
      if (bytes.length > maxFrameBytes) {
        throw const NearbyShareException('메모가 너무 큽니다.');
      }
    }
    try {
      return SharedNote.fromJson(
          await SyncCipher(link.key).openJson(bytes.takeBytes()));
    } catch (_) {
      throw const NearbyShareException('메모를 열 수 없습니다. QR코드를 다시 스캔해 주세요.');
    }
  } on NearbyShareException {
    rethrow;
  } on TimeoutException {
    throw const NearbyShareException(
        '보낸 휴대폰에 연결하지 못했습니다. 두 휴대폰이 같은 Wi-Fi(또는 보내는 휴대폰의 핫스팟)에 '
        '연결되어 있는지 확인해 주세요.');
  } on SocketException {
    throw const NearbyShareException(
        '보낸 휴대폰에 연결하지 못했습니다. 두 휴대폰이 같은 Wi-Fi(또는 보내는 휴대폰의 핫스팟)에 '
        '연결되어 있는지 확인해 주세요.');
  } on HttpException {
    throw const NearbyShareException('메모를 받지 못했습니다. 다시 시도해 주세요.');
  } finally {
    client.close(force: true);
  }
}

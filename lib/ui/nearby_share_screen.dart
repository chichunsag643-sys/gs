import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_scope.dart';
import '../import/note_import.dart';
import '../share/nearby_share.dart';
import '../sync/transport.dart';

enum _Mode { link, text }

/// 메모 → 근처로 보내기: shows a QR code another phone scans to get this one
/// note, without internet or any server, and without becoming one of the
/// user's synced devices.
class NearbyShareScreen extends StatefulWidget {
  const NearbyShareScreen({super.key, required this.note});
  final SharedNote note;

  @override
  State<NearbyShareScreen> createState() => _NearbyShareScreenState();
}

class _NearbyShareScreenState extends State<NearbyShareScreen> {
  late final NearbyShareServer _server = NearbyShareServer(widget.note);
  late final bool _fitsText = fitsTextQr(widget.note);
  _Mode _mode = _Mode.link;
  String? _host;
  bool _starting = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _server.addListener(_onServer);
    _server.start().then((_) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        // Nothing to connect over: a short note can still go as a text QR.
        if (_hosts.isEmpty && _fitsText) _mode = _Mode.text;
      });
    }, onError: (Object _) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _error = '보내기를 시작하지 못했습니다.';
        if (_fitsText) _mode = _Mode.text;
      });
    });
  }

  void _onServer() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _server.removeListener(_onServer);
    _server.dispose();
    super.dispose();
  }

  /// Wi-Fi and hotspot addresses. Tailscale addresses are left out: the
  /// other person's phone is not on the user's own Tailscale network.
  List<String> get _hosts =>
      [for (final a in _server.addresses) if (!isTailscaleAddress(a)) a];

  String? get _currentHost {
    final hosts = _hosts;
    if (hosts.isEmpty) return null;
    return hosts.contains(_host) ? _host : hosts.first;
  }

  String? get _qrData {
    if (_mode == _Mode.text) return _fitsText ? widget.note.asText : null;
    final host = _currentHost;
    if (host == null || !_server.running) return null;
    return _server.linkFor(host)!.encode();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final data = _qrData;
    final hosts = _hosts;
    return Scaffold(
      appBar: AppBar(title: const Text('근처로 보내기')),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          SegmentedButton<_Mode>(
            segments: [
              const ButtonSegment(
                value: _Mode.link,
                icon: Icon(Icons.wifi_tethering),
                label: Text('Wi-Fi·핫스팟'),
              ),
              ButtonSegment(
                value: _Mode.text,
                icon: const Icon(Icons.text_fields),
                label: const Text('QR에 글자만'),
                enabled: _fitsText,
              ),
            ],
            selected: {_mode},
            onSelectionChanged: (s) => setState(() => _mode = s.single),
          ),
          const SizedBox(height: 20),
          Text(
            _mode == _Mode.link
                ? '받는 휴대폰의 카메라로 QR코드를 찍으면 이 메모가 열립니다.\n'
                    '메모 앱이 있으면 메모 앱에서 "메모 받기"로 찍어 서식·손글씨까지 받을 수 있습니다.'
                : '받는 휴대폰의 카메라로 찍으면 글자가 바로 보입니다. '
                    '네트워크가 전혀 없어도 됩니다 (서식·손글씨는 빠집니다).',
            textAlign: TextAlign.center,
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: 20),
          Center(child: _qr(theme, data)),
          if (_mode == _Mode.link && hosts.length > 1) ...[
            const SizedBox(height: 12),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              children: [
                for (final h in hosts)
                  ChoiceChip(
                    label: Text(h),
                    selected: h == _currentHost,
                    onSelected: (_) => setState(() => _host = h),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text('잘 안 열리면 다른 주소를 눌러 보세요.',
                textAlign: TextAlign.center, style: theme.textTheme.bodySmall),
          ],
          const SizedBox(height: 16),
          if (_mode == _Mode.link) ..._linkNotes(theme),
          if (!_fitsText)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                  '메모가 길어서 QR에 글자를 바로 담을 수는 없습니다 '
                  '(약 300자까지).',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall),
            ),
        ],
      ),
    );
  }

  Widget _qr(ThemeData theme, String? data) {
    if (_starting && _mode == _Mode.link) {
      return const SizedBox.square(
          dimension: 260, child: Center(child: CircularProgressIndicator()));
    }
    if (data == null) {
      return SizedBox(
        width: 280,
        child: Text(
          _error ??
              (_server.expired
                  ? '10분이 지나 보내기를 멈췄습니다. 다시 보내려면 이 화면을 닫고 다시 여세요.'
                  : '이 휴대폰이 Wi-Fi에 연결되어 있지 않습니다.\n'
                      'Wi-Fi에 연결하거나, 휴대폰의 모바일 핫스팟을 켜고 받는 휴대폰을 '
                      '그 핫스팟에 연결한 뒤 아래를 눌러 주세요. (데이터는 쓰지 않습니다)'),
          textAlign: TextAlign.center,
          style: TextStyle(color: theme.colorScheme.error),
        ),
      );
    }
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.all(12),
      child: QrImageView(data: data, size: 260),
    );
  }

  List<Widget> _linkNotes(ThemeData theme) => [
        if (_server.opened > 0)
          ListTile(
            leading: const Icon(Icons.check_circle, color: Colors.green),
            title: Text(_server.opened == 1
                ? '상대 휴대폰에서 메모를 열었습니다'
                : '메모를 ${_server.opened}번 열었습니다'),
          ),
        if (_currentHost == null && !_starting && !_server.expired)
          Center(
            child: OutlinedButton.icon(
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('네트워크 다시 찾기'),
              onPressed: _server.refreshAddresses,
            ),
          ),
        const SizedBox(height: 8),
        Text(
          '두 휴대폰이 같은 Wi-Fi에 있어야 합니다. Wi-Fi가 없으면 이 휴대폰의 모바일 핫스팟을 '
          '켜고 받는 휴대폰을 연결하세요. 인터넷이나 서버를 거치지 않고 이 휴대폰에서 직접 '
          '보냅니다.\n'
          '이 화면이 열려 있는 동안만 받을 수 있고(최대 10분), 상대 휴대폰은 내 동기화 기기로 '
          '추가되지 않습니다.\n'
          '메모 앱으로 받으면 암호화되어 전송되고, 브라우저로 열면 같은 Wi-Fi 안에서 '
          '암호화 없이 전송됩니다.',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall,
        ),
      ];
}

/// 불러오기 → 근처에서 메모 받기: scans a share QR code from another phone
/// and saves that note here as a new note.
Future<void> receiveNearbyNote(
  BuildContext context, {
  String? folderId,
  required Future<void> Function(BuildContext context, String noteId) openNote,
}) async {
  final code = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const ScanShareQrScreen()));
  if (code == null || !context.mounted) return;
  final repo = AppScope.of(context).repo;
  final messenger = ScaffoldMessenger.of(context);

  SharedNote note;
  final link = NearbyShareLink.tryParse(code);
  if (link != null) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(children: [
            CircularProgressIndicator(),
            SizedBox(width: 20),
            Expanded(child: Text('메모를 받는 중…')),
          ]),
        ),
      ),
    );
    try {
      note = await fetchSharedNote(link);
    } on NearbyShareException catch (e) {
      if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
      return;
    }
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
  } else if (code.startsWith('GSNOTE1:')) {
    messenger.showSnackBar(const SnackBar(
        content: Text('내 기기 추가용 QR코드입니다. 설정 → 기기 동기화에서 스캔해 주세요.')));
    return;
  } else {
    // A text QR code (from "QR에 글자만", or any other app).
    final n = NoteImporter.fromSharedText(code);
    note = SharedNote(title: n.title, content: n.content, plainText: n.plainText);
  }
  if (note.isEmpty) {
    messenger.showSnackBar(const SnackBar(content: Text('빈 메모입니다.')));
    return;
  }
  final saved = await repo.importNote(
    title: note.title,
    content: note.content,
    plainText: note.plainText,
    ink: note.ink,
    folderId: folderId,
  );
  if (!context.mounted) return;
  messenger.showSnackBar(const SnackBar(content: Text('받은 메모를 저장했습니다.')));
  await openNote(context, saved.id);
}

/// Camera view that returns the first QR code it reads.
class ScanShareQrScreen extends StatefulWidget {
  const ScanShareQrScreen({super.key});

  @override
  State<ScanShareQrScreen> createState() => _ScanShareQrScreenState();
}

class _ScanShareQrScreenState extends State<ScanShareQrScreen> {
  final _controller =
      MobileScannerController(formats: const [BarcodeFormat.qrCode]);
  bool _done = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('메모 받기')),
      body: Stack(
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: (capture) {
              if (_done) return;
              for (final b in capture.barcodes) {
                final v = b.rawValue;
                if (v != null && v.trim().isNotEmpty) {
                  _done = true;
                  Navigator.of(context).pop(v);
                  return;
                }
              }
            },
            errorBuilder: (context, error) => const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text('카메라를 열 수 없습니다. 카메라 권한을 허용해 주세요.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white)),
              ),
            ),
          ),
          const Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text('보내는 휴대폰의 "근처로 보내기" QR코드를 비춰 주세요',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white, fontSize: 16)),
            ),
          ),
        ],
      ),
    );
  }
}

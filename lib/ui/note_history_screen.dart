import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart';

import '../app_scope.dart';
import '../data/ink.dart';
import '../data/models.dart';
import '../data/note_history.dart';
import 'ink_canvas.dart';

/// The "메모 타임머신": drag the slider to rewind a note through its past
/// versions, see which device made each change, and go back to one.
///
/// Pops with the restored [Note] when the user goes back to a version.
class NoteHistoryScreen extends StatefulWidget {
  const NoteHistoryScreen({super.key, required this.noteId});
  final String noteId;

  @override
  State<NoteHistoryScreen> createState() => _NoteHistoryScreenState();
}

class _NoteHistoryScreenState extends State<NoteHistoryScreen> {
  List<NoteVersion>? _versions;
  Map<String, String> _deviceNames = const {};
  late String _myDeviceId;
  late String _myDeviceName;
  int _index = 0;
  bool _showInk = false;
  bool _restoring = false;
  QuillController? _quill;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    final scope = AppScope.of(context);
    _myDeviceId = scope.settings.deviceId;
    _myDeviceName = scope.settings.deviceName;
    _load();
  }

  Future<void> _load() async {
    final history = AppScope.of(context).repo.history;
    final versions = await history.versions(widget.noteId);
    final names = await history.deviceNames();
    if (!mounted) return;
    setState(() {
      _versions = versions;
      _deviceNames = names;
      _index = versions.isEmpty ? 0 : versions.length - 1;
    });
    _showVersion();
  }

  @override
  void dispose() {
    _quill?.dispose();
    super.dispose();
  }

  NoteVersion? get _current {
    final v = _versions;
    return v == null || v.isEmpty ? null : v[_index];
  }

  void _select(int i) {
    if (i == _index) return;
    setState(() => _index = i);
    _showVersion();
  }

  void _showVersion() {
    final v = _current;
    if (v == null) return;
    final old = _quill;
    setState(() {
      _quill = QuillController(
        document: _document(v.content),
        selection: const TextSelection.collapsed(offset: 0),
        readOnly: true,
      );
      if (v.plainText.trim().isEmpty && v.ink.isNotEmpty) _showInk = true;
      if (v.ink.isEmpty) _showInk = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
  }

  static Document _document(String content) {
    if (content.isEmpty) return Document();
    try {
      return Document.fromJson(jsonDecode(content) as List<dynamic>);
    } catch (_) {
      return Document()..insert(0, content);
    }
  }

  String _deviceName(String id) {
    if (id == _myDeviceId) return '$_myDeviceName (이 기기)';
    return _deviceNames[id] ?? '다른 기기';
  }

  /// Stable colour per device, so the same device always looks the same.
  Color _deviceColor(String id, ColorScheme scheme) {
    if (id == _myDeviceId) return scheme.primary;
    const palette = [
      Color(0xFF3D7BD9),
      Color(0xFF2E9E6A),
      Color(0xFFC2539A),
      Color(0xFF8A63D2),
      Color(0xFFD9703D),
      Color(0xFF1F9AA8),
    ];
    var h = 0;
    for (final c in id.codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return palette[h % palette.length];
  }

  Future<void> _restore() async {
    final v = _current;
    if (v == null || _restoring) return;
    setState(() => _restoring = true);
    final note = await AppScope.of(context).repo.restoreVersion(v);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
      content: Text('이 버전으로 되돌렸어요. 바로 전 내용도 기록에 남아 있어요.'),
    ));
    Navigator.of(context).pop<Note>(note);
  }

  @override
  Widget build(BuildContext context) {
    final versions = _versions;
    return Scaffold(
      appBar: AppBar(title: const Text('메모 타임머신')),
      body: SafeArea(
        child: versions == null
            ? const Center(child: CircularProgressIndicator())
            : versions.isEmpty
                ? const _Empty()
                : _body(context, versions),
      ),
    );
  }

  Widget _body(BuildContext context, List<NoteVersion> versions) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final v = versions[_index];
    final isLatest = _index == versions.length - 1;
    final color = _deviceColor(v.deviceId, scheme);
    final before = _index == 0 ? null : versions[_index - 1];
    final change = before == null
        ? null
        : textChange(
            '${before.title}\n${before.plainText}', '${v.title}\n${v.plainText}');
    final inkChanged = before != null && before.ink != v.ink;
    final restoredFrom = v.restoredFrom == null
        ? null
        : versions.indexWhere((x) => x.id == v.restoredFrom);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ---- Which version, when, and from which device ---------------------
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Row(
            children: [
              Text(
                isLatest ? '지금' : '${_index + 1} / ${versions.length}',
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  formatVersionTime(v.updatedAt),
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 16, 0),
          child: Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Chip(
                avatar: Icon(Icons.devices_other, size: 16, color: color),
                label: Text('${_deviceName(v.deviceId)}에서 수정'),
                side: BorderSide(color: color),
                visualDensity: VisualDensity.compact,
              ),
              if (change != null)
                Text(
                  [
                    if (change.added > 0) '+${change.added}자',
                    if (change.removed > 0) '−${change.removed}자',
                    if (inkChanged) '손글씨 변경',
                    if (change.added == 0 && change.removed == 0 && !inkChanged)
                      '서식 변경',
                  ].join(' · '),
                  style: theme.textTheme.bodySmall,
                ),
              if (before == null)
                Text('처음 기록', style: theme.textTheme.bodySmall),
              if (restoredFrom != null && restoredFrom >= 0)
                Text('${restoredFrom + 1}번 버전으로 되돌림',
                    style: theme.textTheme.bodySmall),
            ],
          ),
        ),
        // ---- Timeline: one coloured tick per version, then the slider -------
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
          child: _DeviceStrip(
            colors: [for (final x in versions) _deviceColor(x.deviceId, scheme)],
            selected: _index,
            onTap: _select,
          ),
        ),
        if (versions.length > 1)
          Slider(
            value: _index.toDouble(),
            min: 0,
            max: (versions.length - 1).toDouble(),
            divisions: versions.length - 1,
            label: formatVersionTime(v.updatedAt),
            onChanged: (x) => _select(x.round()),
          )
        else
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text('아직 지난 버전이 없어요. 메모를 고치면 여기에 쌓여요.',
                style: theme.textTheme.bodySmall),
          ),
        _Legend(
          entries: {
            for (final x in versions)
              x.deviceId: (_deviceName(x.deviceId), _deviceColor(x.deviceId, scheme)),
          },
        ),
        const Divider(height: 1),
        // ---- The note as it was ----------------------------------------------
        if (v.ink.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('글자'), icon: Icon(Icons.notes)),
                ButtonSegment(value: true, label: Text('손글씨'), icon: Icon(Icons.draw_outlined)),
              ],
              selected: {_showInk},
              onSelectionChanged: (s) => setState(() => _showInk = s.first),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(
            v.title.isEmpty ? '(제목 없음)' : v.title,
            style: theme.textTheme.titleLarge,
          ),
        ),
        Expanded(
          child: _showInk
              ? InkPreview(drawing: InkDrawing.decode(v.ink))
              : Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: _quill == null
                      ? const SizedBox()
                      : QuillEditor.basic(
                          controller: _quill!,
                          config: const QuillEditorConfig(
                            showCursor: false,
                            padding: EdgeInsets.only(top: 8, bottom: 24),
                            placeholder: '(내용 없음)',
                          ),
                        ),
                ),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.all(12),
          child: FilledButton.icon(
            icon: const Icon(Icons.history),
            label: Text(isLatest ? '지금 버전이에요' : '이 버전으로 되돌리기'),
            onPressed: isLatest || _restoring ? null : _restore,
          ),
        ),
      ],
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty();

  @override
  Widget build(BuildContext context) => const Center(
        child: Padding(
          padding: EdgeInsets.all(32),
          child: Text(
            '아직 기록이 없어요.\n메모를 고치면 이 기기와 다른 기기에서 바뀐 내용이 여기에 차례로 쌓여요.',
            textAlign: TextAlign.center,
          ),
        ),
      );
}

/// A row of small bars, one per version, coloured by the device that made it.
class _DeviceStrip extends StatelessWidget {
  const _DeviceStrip(
      {required this.colors, required this.selected, required this.onTap});
  final List<Color> colors;
  final int selected;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 18,
      child: Row(
        children: [
          for (var i = 0; i < colors.length; i++)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onTap(i),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1),
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      height: i == selected ? 18 : 8,
                      decoration: BoxDecoration(
                        color: i <= selected
                            ? colors[i]
                            : colors[i].withAlpha(70),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Legend extends StatelessWidget {
  const _Legend({required this.entries});
  final Map<String, (String, Color)> entries;

  @override
  Widget build(BuildContext context) {
    if (entries.length < 2) return const SizedBox(height: 4);
    final style = Theme.of(context).textTheme.bodySmall;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
      child: Wrap(
        spacing: 12,
        runSpacing: 4,
        children: [
          for (final (name, color) in entries.values)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 10,
                  height: 10,
                  decoration:
                      BoxDecoration(color: color, shape: BoxShape.circle),
                ),
                const SizedBox(width: 4),
                Text(name, style: style),
              ],
            ),
        ],
      ),
    );
  }
}

/// "오늘 14:05", "어제 09:30", "3월 2일 18:00", "2025. 3. 2. 18:00".
String formatVersionTime(DateTime d, {DateTime? now}) {
  now ??= DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final time = '${two(d.hour)}:${two(d.minute)}';
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(d.year, d.month, d.day);
  final days = today.difference(day).inDays;
  if (days == 0) return '오늘 $time';
  if (days == 1) return '어제 $time';
  if (d.year == now.year) return '${d.month}월 ${d.day}일 $time';
  return '${d.year}. ${d.month}. ${d.day}. $time';
}

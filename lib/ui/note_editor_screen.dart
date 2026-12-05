import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart';

import '../app_scope.dart';
import '../audio/transcriber.dart';
import '../audio/voice_playback.dart';
import '../capsule/capsule_ui.dart';
import '../data/attachment_repository.dart';
import '../data/ink.dart';
import '../data/models.dart';
import '../data/note_repository.dart';
import '../data/related_notes.dart';
import '../data/settings_store.dart';
import '../share/nearby_share.dart';
import 'folder_dialogs.dart';
import 'ink_canvas.dart';
import 'nearby_share_screen.dart';
import 'note_history_screen.dart';
import 'note_links.dart';
import 'related_notes_bar.dart';
import 'rich_text_toolbar.dart';
import 'stylus_text_selection.dart';
import 'voice_memo_list.dart';
import 'voice_recorder_bar.dart';

/// Shared across editors so each note's words are only counted once.
final _relatedFinder = RelatedNoteFinder();

class NoteEditorScreen extends StatefulWidget {
  const NoteEditorScreen(
      {super.key, required this.noteId, this.startInHandwriting = false});
  final String noteId;

  /// Open on the S Pen handwriting page instead of the text page.
  final bool startInHandwriting;

  @override
  State<NoteEditorScreen> createState() => _NoteEditorScreenState();
}

class _NoteEditorScreenState extends State<NoteEditorScreen> {
  late final NoteRepository _repo;
  late final AttachmentRepository _attachments;
  late final Transcriber _voice;
  late final QuillController _quill;
  late final TextEditingController _title;
  late final InkController _ink;
  final _playback = VoicePlayback();
  VoiceRecording? _recording;
  final _editorKey = GlobalKey<EditorState>();
  final _editorFocus = FocusNode();
  bool _handwriting = false;
  final _editorScroll = ScrollController();
  StreamSubscription<DocChange>? _docSub;
  Timer? _saveTimer;
  bool _initialized = false;
  bool _deleted = false;

  /// Stamp of the version shown in the editor. A different stamp from
  /// another device means the note was edited there (sync).
  String _shownHlc = '';
  late final String _myDeviceId;
  bool _applyingRemote = false;

  late final SettingsStore _settings;
  Timer? _relatedTimer;
  List<RelatedNote> _related = const [];
  bool _relatedDismissed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final scope = AppScope.of(context);
    _repo = scope.repo;
    _attachments = scope.attachments;
    _voice = scope.voice;
    _myDeviceId = scope.settings.deviceId;
    _settings = scope.settings;
    final note = _repo.note(widget.noteId)!;
    _settings.markNoteOpened(widget.noteId,
        liveIds: _repo.notes().map((n) => n.id));
    _title = TextEditingController(text: note.title)
      ..addListener(_scheduleSave);
    _quill = QuillController(
      document: _loadDocument(note.content),
      selection: const TextSelection.collapsed(offset: 0),
    );
    _docSub = _quill.document.changes.listen((_) => _onDocChanged());
    _shownHlc = note.hlc;
    _repo.addListener(_onRepoChanged);
    _ink = InkController(InkDrawing.decode(note.ink))
      ..addListener(_onInkChanged)
      ..audioStamp = _audioStamp;
    // A note that only has handwriting opens on the handwriting page.
    _handwriting = widget.startInHandwriting ||
        (note.ink.isNotEmpty && note.plainText.trim().isEmpty);
    _title.addListener(_scheduleRelated);
    _scheduleRelated();
    if (note.isEmpty && !_handwriting) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _editorFocus.requestFocus();
      });
    }
  }

  static Document _loadDocument(String content) {
    if (content.isEmpty) return Document();
    Document doc;
    try {
      doc = Document.fromJson(jsonDecode(content) as List<dynamic>);
    } catch (_) {
      // Corrupt or legacy content: show it as plain text rather than lose it.
      doc = Document()..insert(0, content);
    }
    // Addresses in older or imported notes become tappable too.
    linkifyDocument(doc);
    return doc;
  }

  int _savedInkRevision = 0;

  void _onDocChanged() {
    if (!_applyingRemote) _scheduleSave();
    _scheduleRelated();
  }

  // ---- 잊힌 메모 다시 보기 ----------------------------------------------------

  /// Looks for similar old notes once typing pauses.
  void _scheduleRelated() {
    if (_relatedDismissed) return;
    _relatedTimer?.cancel();
    _relatedTimer = Timer(const Duration(milliseconds: 1500), _refreshRelated);
  }

  void _refreshRelated() {
    if (!mounted || _relatedDismissed) return;
    final found = _settings.recallEnabled
        ? _relatedFinder.find(
            title: _title.text,
            text: _quill.document.toPlainText(),
            notes: _repo.notes(),
            lastOpened: _settings.noteOpenedAt,
            excludeId: widget.noteId,
          )
        : const <RelatedNote>[];
    final sameIds = found.length == _related.length &&
        [for (var i = 0; i < found.length; i++) found[i].note.id == _related[i].note.id]
            .every((same) => same);
    if (!sameIds) setState(() => _related = found);
  }

  Future<void> _openRelated(RelatedNote r) async {
    await _save();
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => NoteEditorScreen(noteId: r.note.id)),
    );
    // That note was just opened, so it is no longer forgotten.
    _refreshRelated();
  }

  /// Shows an edit that arrived from another device, unless the user is in
  /// the middle of typing here (then their save wins as the newer edit).
  void _onRepoChanged() {
    final note = _repo.note(widget.noteId);
    if (note == null || note.hlc == _shownHlc) return;
    if (note.deviceId == _myDeviceId) return;
    if (_saveTimer?.isActive ?? false) return;
    _showNote(note);
  }

  /// Replaces what the editor shows with [note], keeping the cursor nearby.
  void _showNote(Note note) {
    _shownHlc = note.hlc;
    _applyingRemote = true;
    try {
      if (_title.text != note.title) {
        _title.removeListener(_scheduleSave);
        _title.text = note.title;
        _title.addListener(_scheduleSave);
      }
      final shown = _quill.document.toPlainText().trim();
      final current =
          shown.isEmpty ? '' : jsonEncode(_quill.document.toDelta().toJson());
      if (current != note.content) {
        final offset = _quill.selection.baseOffset;
        _docSub?.cancel();
        _quill.document = _loadDocument(note.content);
        _docSub = _quill.document.changes.listen((_) => _onDocChanged());
        final len = _quill.document.length - 1;
        _quill.updateSelection(
          TextSelection.collapsed(offset: offset.clamp(0, len < 0 ? 0 : len)),
          ChangeSource.silent,
        );
      }
      if (_ink.drawing.encode() != note.ink) {
        _ink.replaceDrawing(InkDrawing.decode(note.ink));
        _savedInkRevision = _ink.revision;
      }
    } finally {
      _applyingRemote = false;
    }
  }

  /// Opens the time machine; a version picked there replaces the editor's
  /// contents.
  Future<void> _openHistory() async {
    _editorFocus.unfocus();
    await _save();
    if (!mounted) return;
    final restored = await Navigator.of(context).push<Note>(MaterialPageRoute(
      builder: (_) => NoteHistoryScreen(noteId: widget.noteId),
    ));
    if (restored != null && mounted) _showNote(restored);
  }

  void _onInkChanged() {
    // Tool/colour changes also notify; only strokes need saving.
    if (_ink.revision == _savedInkRevision) return;
    _savedInkRevision = _ink.revision;
    if (!_applyingRemote) _scheduleSave();
  }

  void _setHandwriting(bool on) {
    if (on) _editorFocus.unfocus();
    setState(() => _handwriting = on);
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 600), _save);
  }

  Future<void> _save() async {
    _saveTimer?.cancel();
    if (_deleted) return;
    // Turn newly typed addresses (e.g. "www.naver.com") into links.
    linkifyDocument(_quill.document);
    final plain = _quill.document.toPlainText().trim();
    final saved = await _repo.updateNote(
      widget.noteId,
      title: _title.text,
      content: plain.isEmpty ? '' : jsonEncode(_quill.document.toDelta().toJson()),
      plainText: plain,
      ink: _ink.drawing.encode(),
    );
    if (saved != null) _shownHlc = saved.hlc;
  }

  /// Saves on leave, and drops the note if it was left empty.
  Future<void> _finish() async {
    await _save();
    final note = _repo.note(widget.noteId);
    if (note != null && note.isEmpty && !_attachments.hasAny(widget.noteId)) {
      _deleted = true;
      await _repo.deleteNote(widget.noteId);
    }
  }

  /// Saves pending edits, then shows the "근처로 보내기" QR code.
  Future<void> _shareNearby() async {
    _editorFocus.unfocus();
    await _save();
    final note = _repo.note(widget.noteId);
    if (note == null || !mounted) return;
    final shared = SharedNote.of(note);
    if (shared.isEmpty) {
      _snack('빈 메모는 보낼 수 없습니다.');
      return;
    }
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => NearbyShareScreen(note: shared)));
  }

  // ---- Voice memos ----------------------------------------------------------

  String? _transcribingId;

  /// Strokes drawn while recording remember where in the recording they
  /// were written.
  ({String id, int ms})? _audioStamp() {
    final r = _recording;
    return r == null ? null : (id: r.id, ms: r.elapsed.inMilliseconds);
  }

  /// Starts recording in a bar at the top, leaving the note usable so the
  /// S Pen can write along.
  Future<void> _recordVoice() async {
    if (_recording != null) return;
    _editorFocus.unfocus();
    await _playback.stop();
    final r = await VoiceRecording.start(
      dir: _attachments.dir,
      voice: _voice,
      onError: _snack,
    );
    if (r == null) return;
    if (!mounted) {
      await r.finish(keep: false);
      r.dispose();
      return;
    }
    setState(() => _recording = r);
  }

  /// Ends the recording and attaches it. Returns the attachment, if kept.
  Future<Attachment?> _stopRecording({required bool keep}) async {
    final r = _recording;
    if (r == null) return null;
    if (mounted) setState(() => _recording = null);
    final recorded = await r.finish(keep: keep);
    r.dispose();
    if (recorded == null) {
      // Cancelled or too short: keep the writing, drop its link.
      _ink.unlinkAudio(r.id);
      return null;
    }
    return _attachments.addRecording(widget.noteId, recorded.path,
        duration: recorded.duration, id: recorded.id);
  }

  Future<void> _finishRecording() async {
    final attachment = await _stopRecording(keep: true);
    if (attachment == null || !mounted) return;
    if (AppScope.of(context).settings.autoTranscribe) {
      await _transcribe(attachment);
    }
  }

  /// A finger tap on handwriting written while recording plays the
  /// recording from just before that stroke.
  void _playFromStroke(InkStroke s) {
    if (_recording != null) return;
    final a = _attachments.attachment(s.audioId!);
    if (a == null) {
      _snack('이 필기와 연결된 음성 메모가 삭제되었습니다.');
      return;
    }
    if (!_attachments.isLocal(a.id)) {
      _snack('이 필기의 음성은 다른 기기에 저장되어 있습니다.');
      return;
    }
    _playback.seek(a.id, _attachments.audioPath(a.id), a.mime,
        Duration(milliseconds: s.audioMs! - 1500));
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// Turns [a] into text on this device and adds it to the end of the note.
  Future<void> _transcribe(Attachment a) async {
    if (_transcribingId != null || !_attachments.isLocal(a.id)) return;
    final availability = await _voice.availability();
    if (availability != TranscribeAvailability.ok) {
      _snack(availability.message);
      return;
    }
    if (!mounted) return;
    setState(() => _transcribingId = a.id);
    final soFar = ValueNotifier<String>('');
    final dialog = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (d) => AlertDialog(
        title: const Text('받아쓰는 중'),
        content: ValueListenableBuilder<String>(
          valueListenable: soFar,
          builder: (_, text, _) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const LinearProgressIndicator(),
              const SizedBox(height: 12),
              Text(text.isEmpty ? '기기 안에서 글자로 바꾸고 있습니다. 인터넷은 쓰지 않습니다.' : text,
                  maxLines: 8, overflow: TextOverflow.ellipsis),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: _voice.cancel, child: const Text('취소')),
        ],
      ),
    );
    String? text;
    try {
      text = await _voice.transcribe(_attachments.audioPath(a.id),
          onSegment: (t) => soFar.value = t);
    } on TranscribeException catch (e) {
      if (e.code != 'cancelled') _snack(e.message);
    } finally {
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        setState(() => _transcribingId = null);
      }
      await dialog;
      soFar.dispose();
    }
    if (text == null || !mounted) return;
    if (text.isEmpty) {
      _snack('녹음에서 알아들을 수 있는 말이 없었습니다.');
      return;
    }
    _appendText('🎙 음성 메모 (${formatDuration(a.duration)})\n$text');
  }

  void _appendText(String text) {
    final doc = _quill.document;
    final end = doc.length - 1; // before the document's final newline
    final insert = doc.toPlainText().trim().isEmpty ? text : '\n$text';
    _quill.replaceText(end, 0, insert,
        TextSelection.collapsed(offset: end + insert.length));
    _scheduleSave();
  }

  // ---- Time capsule ---------------------------------------------------------

  /// Saves, seals the note until a date/place, and leaves the editor.
  Future<void> _sealAsCapsule() async {
    _editorFocus.unfocus();
    await _save();
    if (!mounted) return;
    final note = _repo.note(widget.noteId);
    if (note == null ||
        (note.isEmpty && !_attachments.hasAny(widget.noteId))) {
      _snack('빈 메모는 봉인할 수 없습니다. 먼저 내용을 적어 주세요.');
      return;
    }
    if (await showSealCapsuleSheet(context, widget.noteId) && mounted) {
      Navigator.of(context).pop();
      _snack('봉인했어요. 열릴 때까지 모든 기기에서 내용이 가려집니다.');
    }
  }

  Future<void> _onEditorAction(_EditorAction action, Note? note) async {
    switch (action) {
      case _EditorAction.shareNearby:
        await _shareNearby();
      case _EditorAction.history:
        await _openHistory();
      case _EditorAction.pin:
        if (note != null) {
          await _repo.updateNote(widget.noteId, pinned: !note.pinned);
        }
      case _EditorAction.capsule:
        await _sealAsCapsule();
      case _EditorAction.delete:
        if (!await confirmDeleteNote(context)) return;
        _deleted = true;
        _saveTimer?.cancel();
        await _attachments.deleteForNote(widget.noteId);
        await _repo.deleteNote(widget.noteId);
        if (mounted) Navigator.of(context).pop();
    }
  }

  @override
  void dispose() {
    _repo.removeListener(_onRepoChanged);
    _relatedTimer?.cancel();
    if (_recording != null) {
      // Left without stopping (e.g. app locked): keep the recording, then
      // save. The repositories outlive this screen.
      _stopRecording(keep: true).whenComplete(_finish);
    } else {
      _finish();
    }
    _playback.dispose();
    _docSub?.cancel();
    _quill.dispose();
    _ink.dispose();
    _title.dispose();
    _editorFocus.dispose();
    _editorScroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([scope.repo, scope.settings]),
      builder: (context, _) {
        final note = _repo.note(widget.noteId);
        final library = scope.settings.libraryEnabled;
        final folder = note?.folderId == null ? null : _repo.folder(note!.folderId!);
        return Scaffold(
          appBar: AppBar(
            title: library
                ? ActionChip(
                    avatar: const Icon(Icons.folder_outlined, size: 18),
                    label: Text(folder?.name ?? '폴더 없음'),
                    onPressed: () => moveNoteToFolder(context, widget.noteId),
                  )
                : null,
            actions: [
              IconButton(
                tooltip: '음성 메모 녹음',
                icon: const Icon(Icons.mic_none),
                onPressed: _transcribingId == null && _recording == null
                    ? _recordVoice
                    : null,
              ),
              IconButton(
                tooltip: _handwriting ? '키보드로 쓰기' : 'S펜 손글씨',
                icon: Icon(
                    _handwriting ? Icons.keyboard_outlined : Icons.draw_outlined),
                onPressed: () => _setHandwriting(!_handwriting),
              ),
              PopupMenuButton<_EditorAction>(
                tooltip: '메뉴',
                icon: const Icon(Icons.more_vert),
                onSelected: (action) => _onEditorAction(action, note),
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    value: _EditorAction.shareNearby,
                    child: ListTile(
                      leading: Icon(Icons.qr_code_2),
                      title: Text('근처로 보내기'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: _EditorAction.history,
                    child: ListTile(
                      leading: Icon(Icons.history),
                      title: Text('메모 타임머신 (지난 버전)'),
                    ),
                  ),
                  if (note != null)
                    PopupMenuItem(
                      value: _EditorAction.pin,
                      child: ListTile(
                        leading: Icon(note.pinned
                            ? Icons.push_pin
                            : Icons.push_pin_outlined),
                        title: Text(note.pinned ? '고정 해제' : '맨 위에 고정'),
                      ),
                    ),
                  if (CapsuleScope.maybeOf(context) != null)
                    const PopupMenuItem(
                      value: _EditorAction.capsule,
                      child: ListTile(
                        leading: Icon(Icons.hourglass_empty),
                        title: Text('시간 캡슐로 봉인'),
                      ),
                    ),
                  const PopupMenuItem(
                    value: _EditorAction.delete,
                    child: ListTile(
                      leading: Icon(Icons.delete_outline),
                      title: Text('삭제'),
                    ),
                  ),
                ],
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                  child: TextField(
                    controller: _title,
                    style: Theme.of(context).textTheme.titleLarge,
                    decoration: const InputDecoration(
                      hintText: '제목',
                      border: InputBorder.none,
                    ),
                    textInputAction: TextInputAction.next,
                    onSubmitted: (_) => _editorFocus.requestFocus(),
                  ),
                ),
                OpenedCapsuleBanner(noteId: widget.noteId),
                if (_recording case final r?)
                  // Back while recording: stop and keep it, then leave.
                  PopScope(
                    canPop: false,
                    onPopInvokedWithResult: (didPop, _) async {
                      if (didPop) return;
                      await _stopRecording(keep: true);
                      if (context.mounted) Navigator.of(context).pop();
                    },
                    child: VoiceRecorderBar(
                      recording: r,
                      onStop: _finishRecording,
                      onCancel: () => _stopRecording(keep: false),
                    ),
                  ),
                VoiceMemoList(
                  noteId: widget.noteId,
                  playback: _playback,
                  transcribingId: _transcribingId,
                  onTranscribe: _transcribe,
                ),
                if (_handwriting) ...[
                  Expanded(
                    child: InkCanvas(
                      controller: _ink,
                      playback: _playback,
                      onAudioStrokeTap: _playFromStroke,
                    ),
                  ),
                  const Divider(height: 1),
                  InkToolbar(controller: _ink),
                ] else ...[
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: StylusTextSelection(
                        editorKey: _editorKey,
                        focusNode: _editorFocus,
                        child: QuillEditor(
                          controller: _quill,
                          focusNode: _editorFocus,
                          scrollController: _editorScroll,
                          config: QuillEditorConfig(
                            editorKey: _editorKey,
                            placeholder: '메모를 입력하세요',
                            padding: const EdgeInsets.only(bottom: 24),
                            expands: true,
                            onTapOutside: keepFocusForPenOnTapOutside,
                            customRecognizerBuilder: tapToOpenLink,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (_related.isNotEmpty &&
                      !_relatedDismissed &&
                      scope.settings.recallEnabled)
                    RelatedNotesBar(
                      suggestions: _related,
                      onOpen: _openRelated,
                      onDismiss: () => setState(() => _relatedDismissed = true),
                    ),
                  const Divider(height: 1),
                  RichTextToolbar(controller: _quill),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// The note screen's ⋮ menu: everything except voice and S Pen, which stay
/// as icons so the app bar fits narrow phones.
enum _EditorAction { shareNearby, history, pin, capsule, delete }

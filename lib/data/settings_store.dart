import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:sqflite_common/sqlite_api.dart';
import 'package:uuid/uuid.dart';

/// Per-device settings, stored in the encrypted database's `meta` table.
/// These are never synced: each device decides for itself.
class SettingsStore extends ChangeNotifier {
  SettingsStore._(this._db, this._values);

  final Database _db;
  final Map<String, String> _values;

  static const _deviceId = 'device_id';
  static const _deviceName = 'device_name';
  static const _libraryEnabled = 'library_enabled';
  static const _lockEnabled = 'lock_enabled';
  static const _lastHlc = 'last_hlc';
  static const _audioSync = 'audio_sync';
  static const _syncEnabled = 'sync_enabled';
  static const _autoTranscribe = 'auto_transcribe';
  static const _recallEnabled = 'recall_enabled';
  static const _noteOpenedAt = 'note_opened_at';

  static Future<SettingsStore> load(Database db) async {
    final rows = await db.query('meta');
    final values = {
      for (final r in rows) r['key'] as String: r['value'] as String,
    };
    final store = SettingsStore._(db, values);
    if (!values.containsKey(_deviceId)) {
      await store._set(_deviceId, const Uuid().v4());
    }
    return store;
  }

  /// Stable id of this device; used as the HLC node id.
  String get deviceId => _values[_deviceId]!;

  String get deviceName => _values[_deviceName] ?? '내 기기';
  Future<void> setDeviceName(String name) => _set(_deviceName, name);

  /// "서재" (folders). When off, only a flat notepad is shown.
  bool get libraryEnabled => _values[_libraryEnabled] != '0';
  Future<void> setLibraryEnabled(bool v) => _set(_libraryEnabled, v ? '1' : '0');

  /// Fingerprint / device credential lock.
  bool get lockEnabled => _values[_lockEnabled] == '1';
  Future<void> setLockEnabled(bool v) => _set(_lockEnabled, v ? '1' : '0');

  /// Whether this device syncs with its paired devices.
  bool get syncEnabled => _values[_syncEnabled] != '0';
  Future<void> setSyncEnabled(bool v) => _set(_syncEnabled, v ? '1' : '0');

  /// Whether this device keeps voice memo audio recorded on other devices.
  ///
  /// * `text_only` (default): only the transcript and the recording's details
  ///   arrive; the audio stays on the devices that have it.
  /// * `all`: audio files are copied to this device too.
  ///
  /// Recordings made on this device are always kept here.
  String get audioSync =>
      _values[_audioSync] == audioSyncAll ? audioSyncAll : audioSyncTextOnly;
  Future<void> setAudioSync(String v) => _set(_audioSync, v);

  static const audioSyncTextOnly = 'text_only';
  static const audioSyncAll = 'all';

  /// Turn a new recording into text right after it stops.
  bool get autoTranscribe => _values[_autoTranscribe] != '0';
  Future<void> setAutoTranscribe(bool v) =>
      _set(_autoTranscribe, v ? '1' : '0');

  /// "잊힌 메모 다시 보기": suggest old, similar notes while writing.
  bool get recallEnabled => _values[_recallEnabled] != '0';
  Future<void> setRecallEnabled(bool v) => _set(_recallEnabled, v ? '1' : '0');

  /// When this device last opened each note (ms since epoch). Local only:
  /// opening a note is not an edit, so it is never synced.
  late final Map<String, int> _openedAt = _decodeOpenedAt();

  Map<String, int> _decodeOpenedAt() {
    final raw = _values[_noteOpenedAt];
    if (raw == null) return {};
    try {
      return (jsonDecode(raw) as Map<String, dynamic>)
          .map((k, v) => MapEntry(k, v as int));
    } catch (_) {
      return {};
    }
  }

  DateTime? noteOpenedAt(String noteId) {
    final ms = _openedAt[noteId];
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// Records that [noteId] was opened now. Ids not in [liveIds] are dropped
  /// so the record does not grow with deleted notes.
  Future<void> markNoteOpened(String noteId,
      {DateTime? at, Iterable<String>? liveIds}) {
    _openedAt[noteId] = (at ?? DateTime.now()).millisecondsSinceEpoch;
    if (liveIds != null) {
      final live = liveIds.toSet()..add(noteId);
      _openedAt.removeWhere((id, _) => !live.contains(id));
    }
    return _set(_noteOpenedAt, jsonEncode(_openedAt), notify: false);
  }

  String? get lastHlc => _values[_lastHlc];
  Future<void> setLastHlc(String hlc) => _set(_lastHlc, hlc, notify: false);

  Future<void> _set(String key, String value, {bool notify = true}) async {
    _values[key] = value;
    await _db.insert(
      'meta',
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    if (notify) notifyListeners();
  }
}

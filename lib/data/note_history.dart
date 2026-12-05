/// Past versions of each note, for the "메모 타임머신" (note time machine).
///
/// History is kept only on this device and never synced: it is a local record
/// of every state of a note this device has seen, whether the edit was made
/// here or arrived from another device by sync. Each version remembers the
/// device that made it, so the time machine can show where a change came from.
///
/// Typing saves every fraction of a second, so edits from one device close
/// together in time are folded into one version (an "editing burst"), and
/// changes that do not touch the text (pin, folder) are not versions at all.
library;

import 'package:sqflite_common/sqlite_api.dart';

import 'models.dart';

class NoteVersion {
  const NoteVersion({
    required this.id,
    required this.noteId,
    required this.title,
    required this.content,
    required this.plainText,
    required this.ink,
    required this.deviceId,
    required this.startedAt,
    required this.updatedAt,
    required this.hlc,
    this.restoredFrom,
  });

  /// Local, increasing: versions are ordered by when this device saw them.
  final int id;
  final String noteId;
  final String title;
  final String content;
  final String plainText;
  final String ink;

  /// Device that made this change.
  final String deviceId;

  /// First and last edit folded into this version.
  final DateTime startedAt;
  final DateTime updatedAt;
  final String hlc;

  /// Set when this version was made by going back to an older version.
  final int? restoredFrom;

  bool sameText(String title, String content, String ink) =>
      this.title == title && this.content == content && this.ink == ink;

  factory NoteVersion.fromRow(Map<String, Object?> r) => NoteVersion(
        id: r['id'] as int,
        noteId: r['note_id'] as String,
        title: r['title'] as String,
        content: r['content'] as String,
        plainText: r['plain_text'] as String,
        ink: r['ink'] as String,
        deviceId: r['device_id'] as String,
        startedAt: DateTime.fromMillisecondsSinceEpoch(r['started_at'] as int),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(r['updated_at'] as int),
        hlc: r['hlc'] as String,
        restoredFrom: r['restored_from'] as int?,
      );
}

class NoteHistory {
  NoteHistory._(this._db);

  final Database _db;

  /// Edits from the same device less than this apart become one version.
  static const burstGap = Duration(minutes: 2);

  /// ...but one version never spans more than this, so a long writing
  /// session still leaves points to go back to.
  static const maxBurst = Duration(minutes: 15);

  /// Oldest versions beyond this many per note are dropped.
  static const maxVersions = 200;

  static const table = 'note_versions';

  /// Creates the table on first use. It is local-only and outside the synced
  /// schema, so it needs no schema version of its own.
  static Future<NoteHistory> open(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $table (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        note_id TEXT NOT NULL,
        title TEXT NOT NULL,
        content TEXT NOT NULL,
        plain_text TEXT NOT NULL,
        ink TEXT NOT NULL,
        device_id TEXT NOT NULL,
        started_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        hlc TEXT NOT NULL,
        restored_from INTEGER
      )''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_${table}_note ON $table(note_id, id)');
    return NoteHistory._(db);
  }

  /// All versions of a note, oldest first.
  Future<List<NoteVersion>> versions(String noteId) async => [
        for (final r in await _db.query(table,
            where: 'note_id = ?', whereArgs: [noteId], orderBy: 'id'))
          NoteVersion.fromRow(r),
      ];

  Future<int> count(String noteId) async =>
      (await _db.rawQuery(
              'SELECT COUNT(*) AS n FROM $table WHERE note_id = ?', [noteId]))
          .first['n'] as int;

  /// Records the state of [note] after it was saved or merged.
  ///
  /// [previous] is the note before this change; for a note written before
  /// history existed it becomes the first version, so the very first edit
  /// can already be undone. [newVersion] always starts a new version (used
  /// when going back to an old one, so the state it replaces is kept).
  Future<void> record(
    Note note, {
    Note? previous,
    bool newVersion = false,
    int? restoredFrom,
  }) async {
    if (note.deleted) {
      await forget(note.id);
      return;
    }
    var latest = await _latest(note.id);
    if (latest == null) {
      if (previous != null &&
          !previous.isEmpty &&
          !_same(previous, note)) {
        await _insert(previous);
        latest = await _latest(note.id);
      } else if (note.isEmpty) {
        // A just-created blank note is not worth a stop on the slider.
        return;
      }
    }
    if (latest != null && latest.sameText(note.title, note.content, note.ink)) {
      return;
    }
    if (!newVersion &&
        latest != null &&
        latest.restoredFrom == null &&
        latest.deviceId == note.deviceId &&
        note.updatedAt.difference(latest.updatedAt) < burstGap &&
        note.updatedAt.difference(latest.startedAt) < maxBurst) {
      await _db.update(
        table,
        {
          'title': note.title,
          'content': note.content,
          'plain_text': note.plainText,
          'ink': note.ink,
          'updated_at': note.updatedAt.millisecondsSinceEpoch,
          'hlc': note.hlc,
        },
        where: 'id = ?',
        whereArgs: [latest.id],
      );
      return;
    }
    await _insert(note, restoredFrom: restoredFrom);
    await _prune(note.id);
  }

  /// Drops a note's history (the note was deleted).
  Future<void> forget(String noteId) =>
      _db.delete(table, where: 'note_id = ?', whereArgs: [noteId]);

  /// Names of known devices by id, from the synced device list.
  Future<Map<String, String>> deviceNames() async => {
        for (final r in await _db.query('devices', columns: ['id', 'name']))
          r['id'] as String: r['name'] as String,
      };

  Future<NoteVersion?> _latest(String noteId) async {
    final rows = await _db.query(table,
        where: 'note_id = ?',
        whereArgs: [noteId],
        orderBy: 'id DESC',
        limit: 1);
    return rows.isEmpty ? null : NoteVersion.fromRow(rows.first);
  }

  Future<void> _insert(Note n, {int? restoredFrom}) => _db.insert(table, {
        'note_id': n.id,
        'title': n.title,
        'content': n.content,
        'plain_text': n.plainText,
        'ink': n.ink,
        'device_id': n.deviceId,
        'started_at': n.updatedAt.millisecondsSinceEpoch,
        'updated_at': n.updatedAt.millisecondsSinceEpoch,
        'hlc': n.hlc,
        'restored_from': restoredFrom,
      });

  Future<void> _prune(String noteId) => _db.rawDelete('''
        DELETE FROM $table WHERE note_id = ? AND id NOT IN (
          SELECT id FROM $table WHERE note_id = ? ORDER BY id DESC LIMIT ?
        )''', [noteId, noteId, maxVersions]);

  static bool _same(Note a, Note b) =>
      a.title == b.title && a.content == b.content && a.ink == b.ink;
}

/// How much text a version added and removed compared with the one before.
({int added, int removed}) textChange(String before, String after) {
  var start = 0;
  final minLen = before.length < after.length ? before.length : after.length;
  while (start < minLen && before.codeUnitAt(start) == after.codeUnitAt(start)) {
    start++;
  }
  var endB = before.length, endA = after.length;
  while (endB > start &&
      endA > start &&
      before.codeUnitAt(endB - 1) == after.codeUnitAt(endA - 1)) {
    endB--;
    endA--;
  }
  return (added: endA - start, removed: endB - start);
}

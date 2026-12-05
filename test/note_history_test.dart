import 'package:flutter_test/flutter_test.dart';
import 'package:gs_note/data/models.dart';
import 'package:gs_note/data/note_history.dart';
import 'package:gs_note/data/note_repository.dart';
import 'package:gs_note/data/schema.dart';
import 'package:gs_note/data/settings_store.dart';
import 'package:gs_note/ui/note_history_screen.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late Database db;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        onCreate: createSchema,
        singleInstance: false,
      ),
    );
  });
  tearDown(() => db.close());

  final t0 = DateTime(2026, 12, 5, 9);

  Note note(String text,
          {String device = 'A', DateTime? at, String title = '메모'}) =>
      Note(
        id: 'n1',
        folderId: null,
        title: title,
        content: text.isEmpty ? '' : '[{"insert":"$text\\n"}]',
        plainText: text,
        pinned: false,
        createdAt: t0,
        updatedAt: at ?? t0,
        hlc: 'h',
        deviceId: device,
      );

  group('NoteHistory', () {
    test('edits close together from one device fold into one version',
        () async {
      final h = await NoteHistory.open(db);
      await h.record(note('a'));
      await h.record(note('ab', at: t0.add(const Duration(seconds: 30))));
      await h.record(note('abc', at: t0.add(const Duration(seconds: 90))));
      final v = await h.versions('n1');
      expect(v, hasLength(1));
      expect(v.single.plainText, 'abc');
      expect(v.single.startedAt, t0);
    });

    test('a pause, another device, or a long session starts a new version',
        () async {
      final h = await NoteHistory.open(db);
      await h.record(note('a'));
      // Pause longer than the burst gap.
      await h.record(note('ab', at: t0.add(const Duration(minutes: 5))));
      // Another device.
      await h.record(note('abc',
          device: 'B', at: t0.add(const Duration(minutes: 5, seconds: 10))));
      // Same device keeps typing, but past the longest burst.
      var at = t0.add(const Duration(minutes: 6));
      for (var i = 0; i < 20; i++) {
        at = at.add(const Duration(minutes: 1));
        await h.record(note('abc$i', device: 'B', at: at));
      }
      final v = await h.versions('n1');
      expect(v.map((x) => x.deviceId).toList(), ['A', 'A', 'B', 'B']);
      expect(v.last.plainText, 'abc19');
    });

    test('changes that do not touch the text are not versions', () async {
      final h = await NoteHistory.open(db);
      await h.record(note('a'));
      await h.record(note('a', device: 'B', at: t0.add(const Duration(hours: 1))));
      expect(await h.count('n1'), 1);
    });

    test('a note from before history keeps its old text as first version',
        () async {
      final h = await NoteHistory.open(db);
      await h.record(note('new', at: t0.add(const Duration(seconds: 5))),
          previous: note('old', device: 'B'));
      final v = await h.versions('n1');
      expect(v.map((x) => x.plainText), ['old', 'new']);
      expect(v.first.deviceId, 'B');
    });

    test('keeps at most maxVersions per note, dropping the oldest', () async {
      final h = await NoteHistory.open(db);
      for (var i = 0; i < NoteHistory.maxVersions + 5; i++) {
        await h.record(note('v$i', at: t0.add(Duration(hours: i))));
      }
      final v = await h.versions('n1');
      expect(v, hasLength(NoteHistory.maxVersions));
      expect(v.first.plainText, 'v5');
    });

    test('deleting the note forgets its history', () async {
      final h = await NoteHistory.open(db);
      await h.record(note('a'));
      await h.record(Note.fromRow({
        ...note('a').toRow(),
        'deleted': 1,
      }));
      expect(await h.count('n1'), 0);
    });

    test('opening twice keeps the table', () async {
      final h = await NoteHistory.open(db);
      await h.record(note('a'));
      final again = await NoteHistory.open(db);
      expect(await again.count('n1'), 1);
    });
  });

  group('NoteRepository time machine', () {
    Future<(SettingsStore, NoteRepository)> load() async {
      final settings = await SettingsStore.load(db);
      return (settings, await NoteRepository.load(db, settings));
    }

    test('restoring an old version keeps the current one and can be undone',
        () async {
      final (settings, repo) = await load();
      final n = await repo.createNote();
      await repo.updateNote(n.id, title: '장보기', content: '우유', plainText: '우유');
      // Simulate a later editing session.
      await db.update('note_versions', {'updated_at': 0, 'started_at': 0});
      await repo.updateNote(n.id, content: '우유, 계란', plainText: '우유, 계란');

      var v = await repo.history.versions(n.id);
      expect(v.map((x) => x.plainText), ['우유', '우유, 계란']);

      final restored = (await repo.restoreVersion(v.first))!;
      expect(restored.plainText, '우유');
      expect(repo.note(n.id)!.plainText, '우유');
      expect(restored.deviceId, settings.deviceId);

      v = await repo.history.versions(n.id);
      expect(v.map((x) => x.plainText), ['우유', '우유, 계란', '우유']);
      expect(v.last.restoredFrom, v.first.id);

      // Typing right after going back is a new version, not folded into the
      // restore, so the restore itself stays a stop on the slider.
      await repo.updateNote(n.id, content: '우유, 빵', plainText: '우유, 빵');
      v = await repo.history.versions(n.id);
      expect(v, hasLength(4));

      // Going back to the version that was replaced works too.
      await repo.restoreVersion(v[1]);
      expect(repo.note(n.id)!.plainText, '우유, 계란');
    });

    test('edits merged from another device are recorded with that device',
        () async {
      final (settings, repo) = await load();
      final n = await repo.createNote();
      await repo.updateNote(n.id, content: '내가 씀', plainText: '내가 씀');
      final remote = repo.note(n.id)!.copyWith(
        plainText: '맥북에서 고침',
        content: 'x',
        updatedAt: DateTime.now(),
        hlc: '9999999999999-0000-mac',
        deviceId: 'mac',
      );
      await db.insert('notes', remote.toRow(),
          conflictAlgorithm: ConflictAlgorithm.replace);
      await repo.applyRemote(notes: [remote]);

      final v = await repo.history.versions(n.id);
      expect(v.map((x) => x.deviceId), [settings.deviceId, 'mac']);
      expect(v.last.plainText, '맥북에서 고침');
    });

    test('a new blank note has no history until it is written in', () async {
      final (_, repo) = await load();
      final n = await repo.createNote();
      expect(await repo.history.count(n.id), 0);
      await repo.updateNote(n.id, title: 'x');
      expect(await repo.history.count(n.id), 1);
    });
  });

  test('textChange counts added and removed characters', () {
    expect(textChange('hello world', 'hello brave world'),
        (added: 6, removed: 0));
    expect(textChange('abcdef', 'abXf'), (added: 1, removed: 3));
    expect(textChange('same', 'same'), (added: 0, removed: 0));
  });

  test('formatVersionTime', () {
    final now = DateTime(2026, 12, 5, 15);
    expect(formatVersionTime(DateTime(2026, 12, 5, 9, 5), now: now), '오늘 09:05');
    expect(formatVersionTime(DateTime(2026, 12, 4, 23, 0), now: now), '어제 23:00');
    expect(formatVersionTime(DateTime(2026, 3, 2, 18, 0), now: now), '3월 2일 18:00');
    expect(formatVersionTime(DateTime(2025, 3, 2, 18, 0), now: now),
        '2025. 3. 2. 18:00');
  });
}

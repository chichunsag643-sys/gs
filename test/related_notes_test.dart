import 'package:flutter_test/flutter_test.dart';
import 'package:gs_note/data/models.dart';
import 'package:gs_note/data/related_notes.dart';
import 'package:gs_note/data/schema.dart';
import 'package:gs_note/data/settings_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final now = DateTime(2026, 12, 5);

Note note(String id, String title, String text,
        {int daysAgo = 90, bool pinned = false}) =>
    Note(
      id: id,
      folderId: null,
      title: title,
      content: '',
      plainText: text,
      pinned: pinned,
      createdAt: now.subtract(Duration(days: daysAgo)),
      updatedAt: now.subtract(Duration(days: daysAgo)),
      hlc: 'h-$id',
      deviceId: 'd',
    );

void main() {
  group('termCounts', () {
    test('Hangul words match across particles', () {
      final a = termCounts('회의록을 정리');
      final b = termCounts('회의록에서 찾기');
      expect(a.keys.toSet().intersection(b.keys.toSet()),
          containsAll(['회의', '의록']));
    });

    test('drops stop words, single letters and bare numbers', () {
      final t = termCounts('the a 2026 그리고 flutter');
      expect(t.keys, ['flutter']);
    });
  });

  group('RelatedNoteFinder', () {
    final notes = [
      note('trip', '제주도 여행 계획', '렌터카 예약, 한라산 등반, 성산일출봉 숙소 알아보기'),
      note('recipe', '김치찌개 레시피', '돼지고기 김치 두부 대파 고춧가루'),
      note('recent', '제주도 숙소', '한라산 근처 숙소 후보', daysAgo: 3),
      note('pinned', '제주도 맛집', '한라산 등반 후 고기국수', pinned: true),
    ];

    List<RelatedNote> find(String title, String text,
            {DateTime? Function(String)? opened}) =>
        RelatedNoteFinder().find(
          title: title,
          text: text,
          notes: notes,
          lastOpened: opened ?? (_) => null,
          excludeId: 'current',
          now: now,
        );

    test('suggests an old note on the same topic', () {
      final r = find('제주도 가족여행', '한라산 등반하고 숙소는 성산 쪽으로');
      expect(r.map((x) => x.note.id), ['trip']);
      expect(r.first.score, greaterThan(0.12));
    });

    test('skips recently edited and pinned notes', () {
      final r = find('제주도 가족여행', '한라산 등반하고 숙소는 성산 쪽으로');
      expect(r.map((x) => x.note.id), isNot(contains('recent')));
      expect(r.map((x) => x.note.id), isNot(contains('pinned')));
    });

    test('skips a note opened recently on this device', () {
      final r = find('제주도 가족여행', '한라산 등반하고 숙소는 성산 쪽으로',
          opened: (id) => id == 'trip' ? now.subtract(const Duration(days: 2)) : null);
      expect(r, isEmpty);
    });

    test('nothing for unrelated or too-short text', () {
      expect(find('', '주식 배당금 정리 증권사 계좌'), isEmpty);
      expect(find('', '제주'), isEmpty);
    });

    test('never suggests the note being written', () {
      final r = RelatedNoteFinder().find(
        title: '제주도 여행 계획',
        text: '렌터카 예약, 한라산 등반, 성산일출봉 숙소 알아보기',
        notes: notes,
        lastOpened: (_) => null,
        excludeId: 'trip',
        now: now,
      );
      expect(r.map((x) => x.note.id), isNot(contains('trip')));
    });
  });

  test('formatAge', () {
    expect(formatAge(now.subtract(const Duration(days: 400)), now: now), '1년 전');
    expect(formatAge(now.subtract(const Duration(days: 95)), now: now), '3개월 전');
    expect(formatAge(now.subtract(const Duration(days: 15)), now: now), '2주 전');
  });

  test('opened times persist locally and prune deleted notes', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
          version: schemaVersion, onCreate: createSchema, singleInstance: false),
    );
    var settings = await SettingsStore.load(db);
    final t = DateTime(2026, 1, 2, 3, 4);
    await settings.markNoteOpened('a', at: t);
    await settings.markNoteOpened('b', at: t, liveIds: ['b']);
    settings = await SettingsStore.load(db);
    expect(settings.noteOpenedAt('b'), t);
    expect(settings.noteOpenedAt('a'), isNull);
    expect(settings.recallEnabled, isTrue);
    await db.close();
  });
}

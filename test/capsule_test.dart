import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gs_note/app.dart';
import 'package:gs_note/app_scope.dart';
import 'package:gs_note/audio/transcriber.dart';
import 'package:gs_note/capsule/capsule_channel.dart';
import 'package:gs_note/capsule/capsule_ui.dart';
import 'package:gs_note/data/attachment_repository.dart';
import 'package:gs_note/data/capsule_repository.dart';
import 'package:gs_note/data/note_repository.dart';
import 'package:gs_note/data/schema.dart';
import 'package:gs_note/data/settings_store.dart';
import 'package:gs_note/import/import_channel.dart';
import 'package:gs_note/security/app_lock.dart';
import 'package:gs_note/sync/sync_service.dart';
import 'package:gs_note/sync/sync_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<Database> _openDb() => databaseFactoryFfi.openDatabase(
  inMemoryDatabasePath,
  options: OpenDatabaseOptions(
    version: schemaVersion,
    onCreate: createSchema,
    singleInstance: false,
  ),
);

class _Dev {
  _Dev(this.db, this.settings, this.repo, this.capsules);
  final Database db;
  final SettingsStore settings;
  final NoteRepository repo;
  final CapsuleRepository capsules;

  static Future<_Dev> open() async {
    final db = await _openDb();
    final settings = await SettingsStore.load(db);
    final repo = await NoteRepository.load(db, settings);
    final capsules = await CapsuleRepository.load(db, settings, repo);
    return _Dev(db, settings, repo, capsules);
  }
}

class _FakeChannel extends CapsuleChannel {
  _FakeChannel(this.wifi);
  String? wifi;

  @override
  Future<WifiResult> currentWifi({bool ask = false}) async => wifi == null
      ? const WifiResult.failed(WifiProblem.notConnected)
      : WifiResult.ok(wifi!);

  @override
  Future<void> scheduleOpenAlarm(String noteId, DateTime at) async {}

  @override
  Future<void> cancelOpenAlarm(String noteId) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('TimeCapsule', () {
    final base = TimeCapsule(
      id: 'n',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      hlc: '',
      deviceId: 'a',
    );

    test('date condition', () {
      final c = TimeCapsule(
        id: 'n',
        openAt: DateTime(2027, 1, 1, 9),
        createdAt: base.createdAt,
        updatedAt: base.updatedAt,
        hlc: '',
        deviceId: 'a',
      );
      expect(c.canOpen(DateTime(2027, 1, 1, 8, 59), null), isFalse);
      expect(c.canOpen(DateTime(2027, 1, 1, 9), null), isTrue);
      expect(c.conditionText, '2027년 1월 1일 09:00');
    });

    test('Wi-Fi names match without quotes or case', () {
      expect(sameWifi('"Home_5G"', 'home_5g'), isTrue);
      expect(sameWifi('Home_5G', 'Office'), isFalse);
    });

    test('date and place both required when both set', () {
      final c = TimeCapsule(
        id: 'n',
        openAt: DateTime(2027),
        wifiName: 'Home',
        placeLabel: '집',
        createdAt: base.createdAt,
        updatedAt: base.updatedAt,
        hlc: '',
        deviceId: 'a',
      );
      expect(c.canOpen(DateTime(2028), 'Office'), isFalse);
      expect(c.canOpen(DateTime(2026), 'Home'), isFalse);
      expect(c.canOpen(DateTime(2028), 'Home'), isTrue);
      expect(c.conditionText, '2027년 1월 1일 00:00 · 집');
    });
  });

  group('CapsuleRepository', () {
    late _Dev d;
    setUp(() async => d = await _Dev.open());
    tearDown(() => d.db.close());

    test('seal, stay sealed before the date, open after', () async {
      final n = await d.repo.createNote();
      await d.repo.updateNote(n.id, title: '미래의 나에게', plainText: '안녕');
      final at = DateTime.now().add(const Duration(days: 1));
      await d.capsules.seal(n.id, openAt: at);
      expect(d.capsules.isSealed(n.id), isTrue);

      expect(await d.capsules.openDue(), isEmpty);
      final opened = await d.capsules.openDue(
        now: at.add(const Duration(minutes: 1)),
      );
      expect(opened.single.id, n.id);
      expect(d.capsules.isSealed(n.id), isFalse);
      expect(d.capsules.capsule(n.id)!.openedAt, isNotNull);

      // Survives a restart.
      final again = await CapsuleRepository.load(d.db, d.settings, d.repo);
      expect(again.isSealed(n.id), isFalse);
      expect(again.capsule(n.id)!.openedAt, isNotNull);
    });

    test('needs a date or a Wi-Fi', () async {
      final n = await d.repo.createNote();
      expect(() => d.capsules.seal(n.id), throwsArgumentError);
    });

    test('place capsule opens on arriving, not where it was sealed', () async {
      final n = await d.repo.createNote();
      await d.capsules.seal(n.id, wifiName: '"Home"', placeLabel: '집');
      expect(d.capsules.capsule(n.id)!.wifiName, 'Home');

      // Sealed at home: still home, nothing opens.
      await d.capsules.armAway('Home');
      expect(await d.capsules.openDue(currentWifi: 'Home'), isEmpty);

      // Leave (office Wi-Fi), then come back.
      await d.capsules.armAway('Office');
      expect(await d.capsules.openDue(currentWifi: 'Office'), isEmpty);
      // The arming is kept across restarts.
      final again = await CapsuleRepository.load(d.db, d.settings, d.repo);
      expect(again.isArmed(n.id), isTrue);
      expect((await again.openDue(currentWifi: 'home')).single.id, n.id);
    });

    test('breaking the seal removes the capsule', () async {
      final n = await d.repo.createNote();
      await d.capsules.seal(
        n.id,
        openAt: DateTime.now().add(const Duration(days: 9)),
      );
      await d.capsules.remove(n.id);
      expect(d.capsules.isSealed(n.id), isFalse);
      expect(d.capsules.capsule(n.id), isNull);
    });

    test('deleted notes do not count as sealed capsules', () async {
      final n = await d.repo.createNote();
      await d.capsules.seal(
        n.id,
        openAt: DateTime.now().add(const Duration(days: 1)),
      );
      await d.repo.deleteNote(n.id);
      expect(d.capsules.sealed, isEmpty);
    });
  });

  test('sealing and opening sync to another device', () async {
    final phone = await _Dev.open();
    final mac = await _Dev.open();
    final phoneStore = SyncStore(phone.db, phone.settings.deviceId);
    final macStore = SyncStore(mac.db, mac.settings.deviceId);
    expect(await phoneStore.tables(), contains(capsulesTable));

    Future<void> send(SyncStore from, SyncStore to, _Dev dest) async {
      final r = await to.merge((await from.changesSince(0)).rows);
      if (r.notes.isNotEmpty) await dest.repo.applyRemote(notes: r.notes);
      if (r.tables.contains(capsulesTable)) await dest.capsules.reload();
    }

    final n = await phone.repo.createNote();
    await phone.repo.updateNote(n.id, title: '편지', plainText: '비밀');
    final at = DateTime.now().add(const Duration(days: 30));
    await phone.capsules.seal(n.id, openAt: at);
    await send(phoneStore, macStore, mac);
    expect(mac.capsules.isSealed(n.id), isTrue);
    expect(mac.capsules.capsule(n.id)!.openAt, at.copyWith(microsecond: 0));

    // Opened on the Mac: the phone shows it as opened too.
    await mac.capsules.openDue(now: at.add(const Duration(hours: 1)));
    await send(macStore, phoneStore, phone);
    expect(phone.capsules.isSealed(n.id), isFalse);

    await phone.db.close();
    await mac.db.close();
  });

  test('upgrading from schema v4 adds the capsules table', () async {
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 4,
        onCreate: (db, v) async {
          // A v4 database: everything before capsules.
          await createSchema(db, v);
          await db.execute('DROP TABLE $capsulesTable');
        },
        singleInstance: false,
      ),
    );
    await upgradeSchema(db, 4, 5);
    final settings = await SettingsStore.load(db);
    final repo = await NoteRepository.load(db, settings);
    final capsules = await CapsuleRepository.load(db, settings, repo);
    final n = await repo.createNote();
    await capsules.seal(n.id, wifiName: 'Home');
    final changes = await SyncStore(db, settings.deviceId).changesSince(0);
    expect(changes.rows.where((r) => r['_t'] == capsulesTable), hasLength(1));
    await db.close();
  });

  testWidgets('a sealed note hides its content until it opens', (tester) async {
    late _Dev d;
    late AttachmentRepository attachments;
    late Directory dir;
    late String sealedId;
    final channel = _FakeChannel('Office');
    await tester.runAsync(() async {
      d = await _Dev.open();
      dir = await Directory.systemTemp.createTemp('gs_note_capsule_test');
      attachments = await AttachmentRepository.load(
        d.db,
        d.settings,
        d.repo,
        dir,
      );
      final n = await d.repo.createNote();
      await d.repo.updateNote(n.id, title: '집에서 열기', plainText: '숨은 글');
      await d.capsules.seal(n.id, wifiName: 'Home', placeLabel: '집');
      sealedId = n.id;
      final m = await d.repo.createNote();
      await d.repo.updateNote(m.id, title: '보통 메모', plainText: '숨은 글 아님');
    });

    await tester.pumpWidget(
      AppScope(
        repo: d.repo,
        settings: d.settings,
        lock: AppLock(d.settings),
        sync: SyncService(
          store: SyncStore(d.db, d.settings.deviceId),
          settings: d.settings,
          repo: d.repo,
        ),
        attachments: attachments,
        voice: Transcriber(),
        importer: ImportChannel(),
        child: CapsuleScope(
          capsules: d.capsules,
          channel: channel,
          child: const NoteApp(),
        ),
      ),
    );
    // Lets the watcher's first check (at the office: arms it) finish.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    expect(d.capsules.isArmed(sealedId), isTrue);

    // In the list: title and condition only.
    expect(find.text('집에서 열기'), findsOneWidget);
    expect(find.text('봉인됨 · 집에 열려요'), findsOneWidget);
    expect(find.text('숨은 글'), findsNothing);

    // Search does not find it by its hidden text.
    await tester.tap(find.byTooltip('검색'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '숨은');
    await tester.pumpAndSettle();
    expect(find.text('보통 메모'), findsOneWidget);
    expect(find.text('집에서 열기'), findsNothing);
    await tester.tap(find.byTooltip('검색 닫기'));
    await tester.pumpAndSettle();

    // Opening it shows the sealed screen, not the editor.
    await tester.tap(find.text('집에서 열기'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('지금 확인'), findsOneWidget);
    expect(find.text('메모를 입력하세요'), findsNothing);

    // Arrive home and check: it opens into the editor.
    channel.wifi = 'Home';
    await tester.tap(find.text('지금 확인'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect(d.capsules.isSealed(sealedId), isFalse);
    expect(find.text('지금 확인'), findsNothing);
    expect(find.textContaining('봉인해 둔 시간 캡슐'), findsOneWidget);

    // Unmount first: the editor saves on close.
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await d.db.close();
      await dir.delete(recursive: true);
    });
  });
}

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gs_note/app.dart';
import 'package:gs_note/app_scope.dart';
import 'package:gs_note/audio/transcriber.dart';
import 'package:gs_note/data/attachment_repository.dart';
import 'package:gs_note/data/note_repository.dart';
import 'package:gs_note/data/schema.dart';
import 'package:gs_note/data/settings_store.dart';
import 'package:gs_note/import/import_channel.dart';
import 'package:gs_note/security/app_lock.dart';
import 'package:gs_note/sync/sync_service.dart';
import 'package:gs_note/sync/sync_store.dart';
import 'package:gs_note/ui/ink_canvas.dart';
import 'package:gs_note/ui/note_history_screen.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  testWidgets('create a note, open editor, switch library off', (tester) async {
    late SettingsStore settings;
    late NoteRepository repo;
    late AttachmentRepository attachments;
    late Database db;
    late Directory dir;
    await tester.runAsync(() async {
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: schemaVersion,
          onCreate: createSchema,
          singleInstance: false,
        ),
      );
      settings = await SettingsStore.load(db);
      repo = await NoteRepository.load(db, settings);
      dir = await Directory.systemTemp.createTemp('gs_note_app_test');
      attachments = await AttachmentRepository.load(db, settings, repo, dir);
      final folder = await repo.createFolder('업무');
      final note = await repo.createNote(folderId: folder.id);
      await repo.updateNote(note.id, title: '회의 메모', plainText: '10시');
    });

    await tester.pumpWidget(AppScope(
      repo: repo,
      settings: settings,
      lock: AppLock(settings),
      sync: SyncService(
          store: SyncStore(db, settings.deviceId),
          settings: settings,
          repo: repo),
      attachments: attachments,
      voice: Transcriber(),
      importer: ImportChannel(),
      child: const NoteApp(),
    ));
    await tester.pumpAndSettle();

    expect(find.text('모든 메모'), findsOneWidget);
    expect(find.text('회의 메모'), findsOneWidget);
    expect(find.text('메모가 잠겨 있습니다'), findsNothing);

    // Library drawer lists the folder.
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(find.text('업무'), findsOneWidget);
    await tester.tap(find.text('업무'));
    await tester.pumpAndSettle();

    // Open the editor; the restricted toolbar is shown.
    await tester.tap(find.text('회의 메모'));
    await tester.pumpAndSettle();
    expect(find.text('글꼴'), findsOneWidget);
    expect(find.byTooltip('음성 메모 녹음'), findsOneWidget);
    expect(find.text('크기'), findsOneWidget);

    // A single S Pen tap on the text opens the input (focuses the editor).
    final pen = await tester.createGesture(kind: PointerDeviceKind.stylus);
    await pen.down(tester.getCenter(find.byType(QuillEditor)));
    await pen.up();
    await tester.pumpAndSettle();
    expect(
        tester.widget<QuillEditor>(find.byType(QuillEditor)).focusNode.hasFocus,
        isTrue);

    // Switch to the S Pen handwriting page and back.
    await tester.tap(find.byTooltip('S펜 손글씨'));
    await tester.pumpAndSettle();
    expect(find.byType(InkCanvas), findsOneWidget);
    expect(find.byTooltip('형광펜'), findsOneWidget);
    await tester.tap(find.byTooltip('키보드로 쓰기'));
    await tester.pumpAndSettle();
    expect(find.byType(QuillEditor), findsOneWidget);

    // The other note actions live in the ⋮ menu, with names.
    await tester.tap(find.byTooltip('메뉴'));
    await tester.pumpAndSettle();
    expect(find.text('근처로 보내기'), findsOneWidget);
    expect(find.text('메모 타임머신 (지난 버전)'), findsOneWidget);
    expect(find.text('맨 위에 고정'), findsOneWidget);
    expect(find.text('삭제'), findsOneWidget);
    await tester.tapAt(const Offset(5, 590));
    await tester.pumpAndSettle();
    expect(find.text('근처로 보내기'), findsNothing);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();

    // Turn the library off: drawer disappears, notes remain.
    await tester.tap(find.byTooltip('설정'));
    await tester.pumpAndSettle();
    expect(find.text('글자만 동기화'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('앱 버전'), 200);
    expect(find.text('개발용 빌드'), findsOneWidget);
    await tester.runAsync(() => settings.setLibraryEnabled(false));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.menu), findsNothing);
    expect(find.text('메모'), findsWidgets);
    expect(find.text('회의 메모'), findsOneWidget);

    await tester.runAsync(() async {
      // Let the editor's save on leave (note + its history) finish first.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await db.close();
      await dir.delete(recursive: true);
    });
  });

  testWidgets('time machine rewinds a note and goes back to a version',
      (tester) async {
    late SettingsStore settings;
    late NoteRepository repo;
    late AttachmentRepository attachments;
    late Database db;
    late Directory dir;
    late String noteId;
    await tester.runAsync(() async {
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: schemaVersion,
          onCreate: createSchema,
          singleInstance: false,
        ),
      );
      settings = await SettingsStore.load(db);
      repo = await NoteRepository.load(db, settings);
      dir = await Directory.systemTemp.createTemp('gs_note_history_test');
      attachments = await AttachmentRepository.load(db, settings, repo, dir);
      await db.insert('devices', {
        'id': 'mac',
        'name': '맥북',
        'added_at': 0,
      });
      final note = await repo.createNote();
      noteId = note.id;
      await repo.updateNote(note.id,
          title: '장보기',
          content: '[{"insert":"우유\\n"}]',
          plainText: '우유');
      final remote = repo.note(note.id)!.copyWith(
        content: '[{"insert":"우유, 계란\\n"}]',
        plainText: '우유, 계란',
        updatedAt: DateTime.now(),
        hlc: '9999999999999-0000-mac',
        deviceId: 'mac',
      );
      await db.insert('notes', remote.toRow(),
          conflictAlgorithm: ConflictAlgorithm.replace);
      await repo.applyRemote(notes: [remote]);
    });

    await tester.pumpWidget(AppScope(
      repo: repo,
      settings: settings,
      lock: AppLock(settings),
      sync: SyncService(
          store: SyncStore(db, settings.deviceId),
          settings: settings,
          repo: repo),
      attachments: attachments,
      voice: Transcriber(),
      importer: ImportChannel(),
      child: MaterialApp(home: NoteHistoryScreen(noteId: noteId)),
    ));
    await tester.runAsync(() => Future<void>.delayed(
        const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();

    // Latest version first: made on the MacBook.
    expect(find.text('맥북에서 수정'), findsOneWidget);
    expect(find.text('지금'), findsOneWidget);
    expect(find.byType(Slider), findsOneWidget);

    // Rewind to the first version, made on this device.
    final slider = tester.getRect(find.byType(Slider));
    await tester.tapAt(Offset(slider.left + 4, slider.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    expect(find.text('${settings.deviceName} (이 기기)에서 수정'), findsOneWidget);

    await tester.tap(find.text('이 버전으로 되돌리기'));
    await tester.runAsync(() => Future<void>.delayed(
        const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    expect(repo.note(noteId)!.plainText, '우유');

    await tester.runAsync(() async {
      expect(await repo.history.count(noteId), 3);
      await db.close();
      await dir.delete(recursive: true);
    });
  });

  testWidgets('an old similar note is suggested while writing', (tester) async {
    late SettingsStore settings;
    late NoteRepository repo;
    late AttachmentRepository attachments;
    late Database db;
    late Directory dir;
    late String currentId;
    await tester.runAsync(() async {
      db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: schemaVersion,
          onCreate: createSchema,
          singleInstance: false,
        ),
      );
      settings = await SettingsStore.load(db);
      repo = await NoteRepository.load(db, settings);
      dir = await Directory.systemTemp.createTemp('gs_note_recall_test');
      attachments = await AttachmentRepository.load(db, settings, repo, dir);
      final old = DateTime.now().subtract(const Duration(days: 200));
      await repo.importNote(
        title: '제주도 여행 계획',
        content: '',
        plainText: '렌터카 예약, 한라산 등반, 성산일출봉 숙소 알아보기',
        updatedAt: old,
      );
      final current = await repo.createNote();
      currentId = current.id;
      await repo.updateNote(current.id,
          title: '제주도 가족여행',
          content: '[{"insert":"한라산 등반하고 숙소는 성산 쪽으로\\n"}]',
          plainText: '한라산 등반하고 숙소는 성산 쪽으로');
    });

    await tester.pumpWidget(AppScope(
      repo: repo,
      settings: settings,
      lock: AppLock(settings),
      sync: SyncService(
          store: SyncStore(db, settings.deviceId),
          settings: settings,
          repo: repo),
      attachments: attachments,
      voice: Transcriber(),
      importer: ImportChannel(),
      child: const NoteApp(),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('제주도 가족여행'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    final chip = find.textContaining('제주도 여행 계획 · 6개월 전');
    expect(chip, findsOneWidget);

    // Tapping it opens the old note on top of the one being written.
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(find.text('제주도 여행 계획'), findsOneWidget);
    expect(settings.noteOpenedAt(currentId), isNotNull);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    // Just opened, so no longer forgotten.
    expect(find.textContaining('제주도 여행 계획 ·'), findsNothing);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();

    await tester.runAsync(() async {
      // Let the editors' last writes finish before closing the database.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await db.close();
      await dir.delete(recursive: true);
    });
  });
}

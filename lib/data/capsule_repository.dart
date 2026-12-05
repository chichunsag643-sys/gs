import 'package:flutter/foundation.dart';
import 'package:sqflite_common/sqlite_api.dart';

import 'note_repository.dart';
import 'schema.dart';
import 'settings_store.dart';

/// A note sealed until a date and/or until this device is on a given Wi-Fi.
///
/// The row's [id] is the note's id. The note keeps its content; the capsule
/// only decides whether the app shows it. Once the conditions are met on
/// any device, [openedAt] is set and the note is readable everywhere.
class TimeCapsule {
  const TimeCapsule({
    required this.id,
    this.openAt,
    this.wifiName,
    this.placeLabel,
    this.openedAt,
    required this.createdAt,
    required this.updatedAt,
    required this.hlc,
    required this.deviceId,
    this.deleted = false,
  });

  /// The note's id.
  final String id;

  /// Opens at or after this time. Null: no date condition.
  final DateTime? openAt;

  /// Opens while the device is connected to this Wi-Fi (SSID). Null: no
  /// place condition.
  final String? wifiName;

  /// What the user called the place, e.g. "집" or "회사".
  final String? placeLabel;

  /// When the capsule was opened. Null while it is still sealed.
  final DateTime? openedAt;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String hlc;
  final String deviceId;
  final bool deleted;

  bool get sealed => openedAt == null && !deleted;

  /// Whether the conditions are met: the date has come (if any) and the
  /// device is on the Wi-Fi (if any). Both must hold when both are set.
  bool canOpen(DateTime now, String? currentWifi) {
    if (openAt != null && now.isBefore(openAt!)) return false;
    if (wifiName != null &&
        (currentWifi == null || !sameWifi(currentWifi, wifiName!))) {
      return false;
    }
    return true;
  }

  /// Short description of what opens it, e.g. "2027년 1월 1일 09:00 · 집".
  String get conditionText {
    final parts = [
      if (openAt != null) formatCapsuleDate(openAt!),
      if (wifiName != null) placeName,
    ];
    return parts.join(' · ');
  }

  /// Place label if given, otherwise the Wi-Fi name.
  String get placeName {
    final label = placeLabel?.trim() ?? '';
    return label.isNotEmpty ? label : '"$wifiName" Wi-Fi';
  }

  TimeCapsule copyWith({
    DateTime? openedAt,
    DateTime? updatedAt,
    String? hlc,
    String? deviceId,
    bool? deleted,
  }) => TimeCapsule(
    id: id,
    openAt: openAt,
    wifiName: wifiName,
    placeLabel: placeLabel,
    openedAt: openedAt ?? this.openedAt,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    hlc: hlc ?? this.hlc,
    deviceId: deviceId ?? this.deviceId,
    deleted: deleted ?? this.deleted,
  );

  Map<String, Object?> toRow() => {
    'id': id,
    'open_at': openAt?.millisecondsSinceEpoch,
    'wifi_name': wifiName,
    'place_label': placeLabel,
    'opened_at': openedAt?.millisecondsSinceEpoch,
    'created_at': createdAt.millisecondsSinceEpoch,
    'updated_at': updatedAt.millisecondsSinceEpoch,
    'hlc': hlc,
    'device_id': deviceId,
    'deleted': deleted ? 1 : 0,
  };

  factory TimeCapsule.fromRow(Map<String, Object?> row) {
    DateTime? time(String key) => row[key] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(row[key] as int);
    return TimeCapsule(
      id: row['id'] as String,
      openAt: time('open_at'),
      wifiName: row['wifi_name'] as String?,
      placeLabel: row['place_label'] as String?,
      openedAt: time('opened_at'),
      createdAt: time('created_at')!,
      updatedAt: time('updated_at')!,
      hlc: row['hlc'] as String,
      deviceId: row['device_id'] as String,
      deleted: (row['deleted'] as int) == 1,
    );
  }
}

/// Wi-Fi names compare without surrounding quotes/spaces (Android reports
/// SSIDs in quotes) and case-insensitively.
bool sameWifi(String a, String b) => normalizeWifi(a) == normalizeWifi(b);

String normalizeWifi(String ssid) {
  var s = ssid.trim();
  if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
    s = s.substring(1, s.length - 1);
  }
  return s.toLowerCase();
}

String formatCapsuleDate(DateTime d) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}년 ${d.month}월 ${d.day}일 ${two(d.hour)}:${two(d.minute)}';
}

/// Time capsules, kept in memory and written through to the database.
/// Stamps come from the notes' clock, so capsule rows sync like notes.
class CapsuleRepository extends ChangeNotifier {
  CapsuleRepository._(this._db, this._settings, this._notes);

  final Database _db;
  final SettingsStore _settings;
  final NoteRepository _notes;
  final Map<String, TimeCapsule> _items = {};

  /// Place-only capsules this device has seen itself away from (local only,
  /// in `meta`). Arriving opens only an armed capsule, so a note sealed
  /// "for home" while at home does not open on the spot.
  final Set<String> _armed = {};
  static const _armedKey = 'capsule_armed';

  static Future<CapsuleRepository> load(
    Database db,
    SettingsStore settings,
    NoteRepository notes,
  ) async {
    final repo = CapsuleRepository._(db, settings, notes);
    final armed = await db.query(
      'meta',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [_armedKey],
    );
    if (armed.isNotEmpty) {
      repo._armed.addAll(
        (armed.first['value'] as String).split(',').where((s) => s.isNotEmpty),
      );
    }
    await repo.reload();
    return repo;
  }

  /// Re-reads the table, e.g. after rows arrived from another device.
  Future<void> reload() async {
    _items.clear();
    for (final row in await _db.query(capsulesTable, where: 'deleted = 0')) {
      final c = TimeCapsule.fromRow(row);
      _items[c.id] = c;
    }
    notifyListeners();
  }

  TimeCapsule? capsule(String noteId) => _items[noteId];

  /// Whether [noteId] is sealed (its content must not be shown).
  bool isSealed(String noteId) => _items[noteId]?.sealed ?? false;

  /// Sealed capsules whose note still exists.
  List<TimeCapsule> get sealed => [
    for (final c in _items.values)
      if (c.sealed && _notes.note(c.id) != null) c,
  ];

  /// Seals [noteId]. At least one of [openAt] and [wifiName] is required.
  Future<TimeCapsule> seal(
    String noteId, {
    DateTime? openAt,
    String? wifiName,
    String? placeLabel,
  }) async {
    if (openAt == null && (wifiName == null || wifiName.trim().isEmpty)) {
      throw ArgumentError('A capsule needs a date or a Wi-Fi.');
    }
    final now = DateTime.now();
    final c = TimeCapsule(
      id: noteId,
      openAt: openAt,
      wifiName: wifiName == null ? null : normalizeWifiForStore(wifiName),
      placeLabel: (placeLabel?.trim().isEmpty ?? true)
          ? null
          : placeLabel!.trim(),
      createdAt: now,
      updatedAt: now,
      hlc: await _notes.newStamp(),
      deviceId: _settings.deviceId,
    );
    await _write(c);
    return c;
  }

  /// Whether this device has been away from the place of [noteId]'s capsule.
  bool isArmed(String noteId) => _armed.contains(noteId);

  /// Records that the device is on [currentWifi] (null: on no Wi-Fi), which
  /// arms every place-only capsule for a different place.
  Future<void> armAway(String? currentWifi) async {
    var changed = false;
    for (final c in sealed) {
      if (c.wifiName == null || c.openAt != null) continue;
      if (currentWifi != null && sameWifi(currentWifi, c.wifiName!)) continue;
      changed |= _armed.add(c.id);
    }
    if (changed) await _saveArmed();
  }

  Future<void> _saveArmed() async {
    // Forget capsules that are gone or open.
    _armed.removeWhere((id) => !isSealed(id));
    await _db.insert('meta', {
      'key': _armedKey,
      'value': _armed.join(','),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Opens the capsules whose conditions hold now. Returns the ones opened.
  ///
  /// A place-only capsule also needs to be armed ([armAway]): it opens on
  /// arriving at the place, not on being there when it was sealed.
  Future<List<TimeCapsule>> openDue({
    DateTime? now,
    String? currentWifi,
  }) async {
    final t = now ?? DateTime.now();
    final opened = <TimeCapsule>[];
    for (final c in sealed) {
      if (!c.canOpen(t, currentWifi)) continue;
      if (c.wifiName != null && c.openAt == null && !_armed.contains(c.id)) {
        continue;
      }
      final o = c.copyWith(
        openedAt: t,
        updatedAt: t,
        hlc: await _notes.newStamp(),
        deviceId: _settings.deviceId,
      );
      await _write(o);
      opened.add(o);
    }
    return opened;
  }

  /// Removes the capsule (opens the note right away, without waiting).
  Future<void> remove(String noteId) async {
    final c = _items[noteId];
    if (c == null) return;
    await _write(
      c.copyWith(
        deleted: true,
        updatedAt: DateTime.now(),
        hlc: await _notes.newStamp(),
        deviceId: _settings.deviceId,
      ),
    );
  }

  Future<void> _write(TimeCapsule c) async {
    await _db.insert(
      capsulesTable,
      c.toRow(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    if (c.deleted) {
      _items.remove(c.id);
    } else {
      _items[c.id] = c;
    }
    notifyListeners();
  }
}

/// SSID as stored: without Android's surrounding quotes, case kept.
String normalizeWifiForStore(String ssid) {
  var s = ssid.trim();
  if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
    s = s.substring(1, s.length - 1);
  }
  return s;
}

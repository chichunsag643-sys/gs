import 'dart:async';

import 'package:flutter/material.dart';

import '../app_scope.dart';
import '../data/capsule_repository.dart';
import 'capsule_channel.dart';

/// Hands the time capsule services to the widget tree. Optional: without it
/// (e.g. older tests) no note is ever treated as sealed.
class CapsuleScope extends InheritedWidget {
  const CapsuleScope({
    super.key,
    required this.capsules,
    this.channel = const CapsuleChannel(),
    required super.child,
  });

  final CapsuleRepository capsules;
  final CapsuleChannel channel;

  static CapsuleScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CapsuleScope>();

  @override
  bool updateShouldNotify(CapsuleScope oldWidget) =>
      capsules != oldWidget.capsules || channel != oldWidget.channel;
}

/// Whether [noteId] is a sealed capsule (its content must stay hidden).
bool isSealedNote(BuildContext context, String noteId) =>
    CapsuleScope.maybeOf(context)?.capsules.isSealed(noteId) ?? false;

// ---- Opening capsules --------------------------------------------------------

/// Checks the sealed capsules when the app starts, comes back to the
/// foreground, every 30 seconds, and when capsules change (e.g. arrive from
/// another device). Opens the due ones and says so.
class CapsuleWatcher extends StatefulWidget {
  const CapsuleWatcher({super.key, required this.child, this.onOpenNote});

  final Widget child;

  /// Opens a note from the "capsule opened" message.
  final void Function(BuildContext context, String noteId)? onOpenNote;

  @override
  State<CapsuleWatcher> createState() => _CapsuleWatcherState();
}

class _CapsuleWatcherState extends State<CapsuleWatcher>
    with WidgetsBindingObserver {
  CapsuleScope? _scope;
  Timer? _timer;
  bool _checking = false;

  /// Date capsules whose alarm this run has set.
  final Set<String> _alarms = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => check());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = CapsuleScope.maybeOf(context);
    if (identical(scope, _scope)) return;
    _scope?.capsules.removeListener(_onChanged);
    _scope = scope;
    scope?.capsules.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onChanged());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) check();
  }

  void _onChanged() {
    if (!mounted) return;
    _syncAlarms();
    check();
  }

  /// Keeps one "capsule opened" alarm per sealed date capsule.
  void _syncAlarms() {
    final scope = _scope;
    if (scope == null) return;
    final now = DateTime.now();
    final want = {
      for (final c in scope.capsules.sealed)
        if (c.openAt != null && c.openAt!.isAfter(now)) c.id: c.openAt!,
    };
    for (final id in _alarms.difference(want.keys.toSet())) {
      scope.channel.cancelOpenAlarm(id);
    }
    for (final e in want.entries) {
      if (_alarms.contains(e.key)) continue;
      scope.channel.scheduleOpenAlarm(e.key, e.value);
    }
    _alarms
      ..clear()
      ..addAll(want.keys);
  }

  Future<void> check() async {
    final scope = _scope;
    if (scope == null || _checking || !mounted) return;
    final sealed = scope.capsules.sealed;
    if (sealed.isEmpty) return;
    _checking = true;
    try {
      String? wifi;
      final needsWifi = sealed.any((c) => c.wifiName != null);
      if (needsWifi) {
        final r = await scope.channel.currentWifi();
        wifi = r.ssid;
        // Away from a place (or off Wi-Fi): arrival there may now open it.
        if (r.ssid != null || r.problem == WifiProblem.notConnected) {
          await scope.capsules.armAway(wifi);
        }
      }
      final opened = await scope.capsules.openDue(currentWifi: wifi);
      if (opened.isNotEmpty && mounted) _announce(opened);
    } finally {
      _checking = false;
    }
  }

  void _announce(List<TimeCapsule> opened) {
    final repo = AppScope.of(context).repo;
    final first = opened.first;
    final title = repo.note(first.id)?.title.trim() ?? '';
    final text = opened.length > 1
        ? '시간 캡슐 ${opened.length}개가 열렸어요'
        : (title.isEmpty ? '시간 캡슐이 열렸어요' : '시간 캡슐 "$title"이(가) 열렸어요');
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text('⏳ $text'),
        duration: const Duration(seconds: 6),
        action: widget.onOpenNote == null
            ? null
            : SnackBarAction(
                label: '열기',
                onPressed: () => widget.onOpenNote!(context, first.id),
              ),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scope?.capsules.removeListener(_onChanged);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

// ---- Sealing -----------------------------------------------------------------

/// Asks when/where the note should open and seals it. True if sealed.
Future<bool> showSealCapsuleSheet(BuildContext context, String noteId) async {
  final scope = CapsuleScope.maybeOf(context);
  if (scope == null) return false;
  final sealed = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => CapsuleScope(
      capsules: scope.capsules,
      channel: scope.channel,
      child: _SealSheet(noteId: noteId),
    ),
  );
  return sealed ?? false;
}

class _SealSheet extends StatefulWidget {
  const _SealSheet({required this.noteId});
  final String noteId;

  @override
  State<_SealSheet> createState() => _SealSheetState();
}

class _SealSheetState extends State<_SealSheet> {
  bool _useDate = true;
  bool _usePlace = false;
  late DateTime _openAt;
  final _wifi = TextEditingController();
  final _label = TextEditingController();
  String? _wifiMessage;
  bool _readingWifi = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    // Default: one year from now, 9 AM.
    _openAt = DateTime(now.year + 1, now.month, now.day, 9);
  }

  @override
  void dispose() {
    _wifi.dispose();
    _label.dispose();
    super.dispose();
  }

  bool get _valid =>
      (_useDate || _usePlace) &&
      (!_useDate || _openAt.isAfter(DateTime.now())) &&
      (!_usePlace || _wifi.text.trim().isNotEmpty);

  void _preset(Duration d) {
    final t = DateTime.now().add(d);
    setState(() => _openAt = DateTime(t.year, t.month, t.day, 9));
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final day = await showDatePicker(
      context: context,
      initialDate: _openAt,
      firstDate: now,
      lastDate: DateTime(now.year + 50),
    );
    if (day == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_openAt),
    );
    if (!mounted) return;
    setState(
      () => _openAt = DateTime(
        day.year,
        day.month,
        day.day,
        time?.hour ?? _openAt.hour,
        time?.minute ?? _openAt.minute,
      ),
    );
  }

  Future<void> _useCurrentWifi() async {
    setState(() {
      _readingWifi = true;
      _wifiMessage = null;
    });
    final r = await CapsuleScope.maybeOf(context)!.channel
        .currentWifi(ask: true);
    if (!mounted) return;
    setState(() {
      _readingWifi = false;
      if (r.ssid != null) {
        _wifi.text = normalizeWifiForStore(r.ssid!);
      } else {
        _wifiMessage = r.message;
      }
    });
  }

  Future<void> _seal() async {
    setState(() => _saving = true);
    final scope = CapsuleScope.maybeOf(context)!;
    final c = await scope.capsules.seal(
      widget.noteId,
      openAt: _useDate ? _openAt : null,
      wifiName: _usePlace ? _wifi.text : null,
      placeLabel: _usePlace ? _label.text : null,
    );
    if (c.openAt != null) {
      await scope.channel.scheduleOpenAlarm(c.id, c.openAt!);
    }
    if (c.wifiName != null) {
      // Asks for location access now, so later checks can read the Wi-Fi,
      // and arms it if we are somewhere else already.
      final r = await scope.channel.currentWifi(ask: true);
      if (r.ssid != null || r.problem == WifiProblem.notConnected) {
        await scope.capsules.armAway(r.ssid);
      }
    }
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hint = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.outline,
    );
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('시간 캡슐로 봉인', style: theme.textTheme.titleLarge),
              const SizedBox(height: 4),
              Text(
                '정한 날짜가 되거나 정한 장소에 도착하면 열립니다. '
                '그때까지는 모든 기기에서 내용이 가려집니다.',
                style: hint,
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                secondary: const Icon(Icons.event_outlined),
                title: const Text('날짜에 열기'),
                value: _useDate,
                onChanged: (v) => setState(() => _useDate = v),
              ),
              if (_useDate) ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    ActionChip(
                      label: const Text('1주 뒤'),
                      onPressed: () => _preset(const Duration(days: 7)),
                    ),
                    ActionChip(
                      label: const Text('1달 뒤'),
                      onPressed: () => _preset(const Duration(days: 30)),
                    ),
                    ActionChip(
                      label: const Text('1년 뒤'),
                      onPressed: () => _preset(const Duration(days: 365)),
                    ),
                  ],
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(formatCapsuleDate(_openAt)),
                  subtitle: _openAt.isAfter(DateTime.now())
                      ? null
                      : Text(
                          '지난 시각입니다. 앞으로의 날짜를 고르세요.',
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                  trailing: TextButton(
                    onPressed: _pickDate,
                    child: const Text('날짜·시각 선택'),
                  ),
                ),
              ],
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                secondary: const Icon(Icons.wifi),
                title: const Text('장소에서 열기 (Wi-Fi)'),
                subtitle: const Text('그 Wi-Fi에 연결되면 열립니다'),
                value: _usePlace,
                onChanged: (v) => setState(() => _usePlace = v),
              ),
              if (_usePlace) ...[
                TextField(
                  controller: _wifi,
                  decoration: InputDecoration(
                    labelText: 'Wi-Fi 이름',
                    border: const OutlineInputBorder(),
                    suffixIcon: _readingWifi
                        ? const Padding(
                            padding: EdgeInsets.all(12),
                            child: SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          )
                        : IconButton(
                            tooltip: '지금 연결된 Wi-Fi',
                            icon: const Icon(Icons.my_location),
                            onPressed: _useCurrentWifi,
                          ),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
                if (_wifiMessage != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      _wifiMessage!,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ),
                const SizedBox(height: 12),
                TextField(
                  controller: _label,
                  decoration: const InputDecoration(
                    labelText: '장소 이름 (선택)',
                    hintText: '예: 집, 회사',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _useDate
                      ? '날짜가 지난 뒤 이 Wi-Fi에 있을 때 열립니다.'
                      : '지금 이 Wi-Fi에 있다면, 한 번 떠났다가 다시 도착할 때 열립니다.',
                  style: hint,
                ),
              ],
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  icon: const Icon(Icons.hourglass_top),
                  label: const Text('봉인하기'),
                  onPressed: _valid && !_saving ? _seal : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---- A sealed note -----------------------------------------------------------

/// Shown instead of the editor while a note is sealed.
class SealedCapsuleScreen extends StatefulWidget {
  const SealedCapsuleScreen({
    super.key,
    required this.noteId,
    required this.openEditor,
  });
  final String noteId;

  /// Replaces this screen with the editor once the capsule opens.
  final Route<void> Function() openEditor;

  @override
  State<SealedCapsuleScreen> createState() => _SealedCapsuleScreenState();
}

class _SealedCapsuleScreenState extends State<SealedCapsuleScreen> {
  Timer? _tick;
  String? _message;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  /// Checks right now, asking for location access if the place needs it.
  Future<void> _checkNow(TimeCapsule c) async {
    final scope = CapsuleScope.maybeOf(context)!;
    setState(() {
      _checking = true;
      _message = null;
    });
    String? wifi;
    if (c.wifiName != null) {
      final r = await scope.channel.currentWifi(ask: true);
      wifi = r.ssid;
      if (r.ssid == null && r.problem != WifiProblem.notConnected) {
        _message = r.message;
      } else {
        await scope.capsules.armAway(wifi);
      }
    }
    final opened = await scope.capsules.openDue(currentWifi: wifi);
    if (!mounted) return;
    setState(() {
      _checking = false;
      if (!opened.any((o) => o.id == c.id)) {
        _message ??= '아직 열 수 없어요.';
      }
    });
  }

  Future<void> _breakSeal() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('봉인을 풀까요?'),
        content: const Text('기다리지 않고 지금 바로 열고, 모든 기기에서 시간 캡슐이 해제됩니다.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('취소'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(d, true),
            child: const Text('지금 열기'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final scope = CapsuleScope.maybeOf(context)!;
    await scope.capsules.remove(widget.noteId);
    await scope.channel.cancelOpenAlarm(widget.noteId);
  }

  @override
  Widget build(BuildContext context) {
    final scope = CapsuleScope.maybeOf(context)!;
    final repo = AppScope.of(context).repo;
    return ListenableBuilder(
      listenable: Listenable.merge([scope.capsules, repo]),
      builder: (context, _) {
        final note = repo.note(widget.noteId);
        final c = scope.capsules.capsule(widget.noteId);
        if (note == null || c == null || !c.sealed) {
          // Opened (here or on another device), or deleted.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            final nav = Navigator.of(context);
            if (note == null) {
              nav.pop();
            } else {
              nav.pushReplacement(widget.openEditor());
            }
          });
          return const Scaffold();
        }
        final theme = Theme.of(context);
        final title = note.title.trim();
        return Scaffold(
          appBar: AppBar(
            actions: [
              PopupMenuButton<String>(
                onSelected: (_) => _breakSeal(),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'break', child: Text('봉인 풀기')),
                ],
              ),
            ],
          ),
          body: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.hourglass_top,
                    size: 72,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    title.isEmpty ? '시간 캡슐' : title,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '${formatCapsuleDate(c.createdAt)}에 봉인한 메모',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.outline,
                    ),
                  ),
                  const SizedBox(height: 24),
                  if (c.openAt != null)
                    _Condition(
                      icon: Icons.event_outlined,
                      text: formatCapsuleDate(c.openAt!),
                      detail: _remaining(c.openAt!),
                    ),
                  if (c.wifiName != null)
                    _Condition(
                      icon: Icons.wifi,
                      text: c.placeName,
                      detail: c.placeLabel == null
                          ? '이 Wi-Fi에 연결되면'
                          : '"${c.wifiName}" Wi-Fi에 연결되면',
                    ),
                  if (c.openAt != null && c.wifiName != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '두 조건이 모두 맞아야 열립니다.',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  const SizedBox(height: 24),
                  OutlinedButton.icon(
                    icon: _checking
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh),
                    label: const Text('지금 확인'),
                    onPressed: _checking ? null : () => _checkNow(c),
                  ),
                  if (_message != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(_message!, textAlign: TextAlign.center),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _Condition extends StatelessWidget {
  const _Condition({
    required this.icon,
    required this.text,
    required this.detail,
  });
  final IconData icon;
  final String text;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ListTile(
        leading: Icon(icon),
        title: Text(text),
        subtitle: Text(detail),
      ),
    );
  }
}

/// "3일 4시간 남음", counting down to the second in the last hour.
String _remaining(DateTime at) {
  final d = at.difference(DateTime.now());
  if (d.isNegative) return '날짜가 지났어요';
  if (d.inDays >= 1) return '${d.inDays}일 ${d.inHours % 24}시간 남음';
  if (d.inHours >= 1) return '${d.inHours}시간 ${d.inMinutes % 60}분 남음';
  return '${d.inMinutes}분 ${d.inSeconds % 60}초 남음';
}

/// One-line note under the title of a capsule that has opened.
class OpenedCapsuleBanner extends StatelessWidget {
  const OpenedCapsuleBanner({super.key, required this.noteId});
  final String noteId;

  @override
  Widget build(BuildContext context) {
    final scope = CapsuleScope.maybeOf(context);
    if (scope == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: scope.capsules,
      builder: (context, _) {
        final c = scope.capsules.capsule(noteId);
        if (c == null || c.openedAt == null) return const SizedBox.shrink();
        final theme = Theme.of(context);
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Row(
            children: [
              Icon(
                Icons.hourglass_bottom,
                size: 16,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${formatCapsuleDate(c.createdAt)}에 봉인해 둔 시간 캡슐',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

import 'dart:async';

import 'package:flutter/material.dart';

import '../app_scope.dart';
import '../capsule/capsule_ui.dart';
import '../data/models.dart';
import 'folder_dialogs.dart';
import 'import_flow.dart';
import 'note_editor_screen.dart';
import 'settings_screen.dart';

/// Which notes the list shows.
sealed class NoteFilter {
  const NoteFilter();
}

class AllNotes extends NoteFilter {
  const AllNotes();
}

class UnfiledNotes extends NoteFilter {
  const UnfiledNotes();
}

class FolderNotes extends NoteFilter {
  const FolderNotes(this.folderId);
  final String folderId;
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  NoteFilter _filter = const AllNotes();
  bool _searching = false;
  final _searchController = TextEditingController();
  StreamSubscription<void>? _sharedSub;
  bool _importing = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_sharedSub != null) return;
    final importer = AppScope.of(context).importer;
    _sharedSub = importer.sharedArrived.listen((_) => _takeShared());
    // Shared before the app was running (it was started by 공유 / 열기).
    WidgetsBinding.instance.addPostFrameCallback((_) => _takeShared());
  }

  /// Folder that new and imported notes go into.
  String? get _currentFolderId {
    final f = _filter;
    return f is FolderNotes && AppScope.of(context).settings.libraryEnabled
        ? f.folderId
        : null;
  }

  /// Imports what another app shared, once the app is unlocked.
  Future<void> _takeShared() async {
    if (_importing || !mounted) return;
    final scope = AppScope.of(context);
    final lock = scope.lock;
    if (lock.locked) {
      void onUnlock() {
        if (!lock.locked) {
          lock.removeListener(onUnlock);
          _takeShared();
        }
      }

      lock.addListener(onUnlock);
      return;
    }
    _importing = true;
    try {
      final items = await scope.importer.takeShared();
      if (items.isEmpty || !mounted) return;
      // Show the import on the home screen, above any open note.
      Navigator.of(context).popUntil((r) => r.isFirst);
      await importShared(context, items,
          folderId: _currentFolderId, openNote: _open);
    } finally {
      _importing = false;
    }
  }

  static Future<void> _open(BuildContext context, String id) =>
      openNote(context, id);

  @override
  void dispose() {
    _sharedSub?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([
        scope.repo,
        scope.settings,
        scope.attachments,
        ?CapsuleScope.maybeOf(context)?.capsules,
      ]),
      builder: (context, _) {
        final repo = scope.repo;
        final library = scope.settings.libraryEnabled;
        var filter = _filter;
        // Library off, or the selected folder vanished: show everything.
        if (!library ||
            (filter is FolderNotes && repo.folder(filter.folderId) == null)) {
          filter = const AllNotes();
        }
        final query = _searchController.text.trim().toLowerCase();
        final capsules = CapsuleScope.maybeOf(context)?.capsules;
        final found = switch (filter) {
          AllNotes() => repo.notes(query: _searchController.text),
          UnfiledNotes() =>
            repo.notes(unfiledOnly: true, query: _searchController.text),
          FolderNotes(:final folderId) =>
            repo.notes(folderId: folderId, query: _searchController.text),
        };
        // A sealed capsule's text stays hidden: search matches its title only.
        final notes = query.isEmpty || capsules == null
            ? found
            : [
                for (final n in found)
                  if (!capsules.isSealed(n.id) ||
                      n.title.toLowerCase().contains(query))
                    n,
              ];
        final title = switch (filter) {
          AllNotes() => library ? '모든 메모' : '메모',
          UnfiledNotes() => '폴더 없음',
          FolderNotes(:final folderId) => repo.folder(folderId)!.name,
        };

        // Opens due time capsules and says so, on any screen.
        return CapsuleWatcher(
          onOpenNote: _open,
          child: Scaffold(
          appBar: AppBar(
            title: _searching
                ? TextField(
                    controller: _searchController,
                    autofocus: true,
                    decoration: const InputDecoration(
                      hintText: '메모 검색',
                      border: InputBorder.none,
                    ),
                    onChanged: (_) => setState(() {}),
                  )
                : Text(title),
            actions: [
              IconButton(
                tooltip: _searching ? '검색 닫기' : '검색',
                icon: Icon(_searching ? Icons.close : Icons.search),
                onPressed: () => setState(() {
                  _searching = !_searching;
                  if (!_searching) _searchController.clear();
                }),
              ),
              IconButton(
                tooltip: '불러오기',
                icon: const Icon(Icons.file_open_outlined),
                onPressed: () async {
                  if (_importing) return;
                  _importing = true;
                  try {
                    await showImportMenu(context,
                        folderId: _currentFolderId, openNote: _open);
                  } finally {
                    _importing = false;
                  }
                },
              ),
              IconButton(
                tooltip: '설정',
                icon: const Icon(Icons.settings_outlined),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const SettingsScreen()),
                ),
              ),
            ],
          ),
          drawer: library
              ? _LibraryDrawer(
                  selected: filter,
                  onSelect: (f) {
                    setState(() => _filter = f);
                    Navigator.of(context).pop();
                  },
                )
              : null,
          body: notes.isEmpty
              ? _EmptyState(searching: _searchController.text.isNotEmpty)
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
                  itemCount: notes.length,
                  itemBuilder: (context, i) => _NoteTile(
                    note: notes[i],
                    folderName: library && filter is AllNotes
                        ? repo.folder(notes[i].folderId ?? '')?.name
                        : null,
                  ),
                ),
          floatingActionButton: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              FloatingActionButton.small(
                heroTag: 'new-handwriting',
                tooltip: '새 손글씨 메모',
                onPressed: () async {
                  final note = await repo.createNote(
                    folderId: filter is FolderNotes ? filter.folderId : null,
                  );
                  if (!context.mounted) return;
                  await openNote(context, note.id, handwriting: true);
                },
                child: const Icon(Icons.draw_outlined),
              ),
              const SizedBox(height: 12),
              FloatingActionButton(
                heroTag: 'new-note',
                tooltip: '새 메모',
                onPressed: () async {
                  final note = await repo.createNote(
                    folderId: filter is FolderNotes ? filter.folderId : null,
                  );
                  if (!context.mounted) return;
                  await openNote(context, note.id);
                },
                child: const Icon(Icons.edit_outlined),
              ),
            ],
          ),
        ),
        );
      },
    );
  }
}

Future<void> openNote(BuildContext context, String id,
    {bool handwriting = false}) {
  Route<void> editor() => MaterialPageRoute(
      builder: (_) =>
          NoteEditorScreen(noteId: id, startInHandwriting: handwriting));
  // A sealed time capsule shows when it opens instead of its content.
  if (isSealedNote(context, id)) {
    return Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => SealedCapsuleScreen(noteId: id, openEditor: editor)));
  }
  return Navigator.of(context).push(editor());
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.searching});
  final bool searching;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.outline;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(searching ? Icons.search_off : Icons.sticky_note_2_outlined,
              size: 56, color: color),
          const SizedBox(height: 12),
          Text(searching ? '검색 결과가 없습니다' : '메모가 없습니다',
              style: TextStyle(color: color)),
        ],
      ),
    );
  }
}

class _NoteTile extends StatelessWidget {
  const _NoteTile({required this.note, this.folderName});
  final Note note;
  final String? folderName;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final capsule = CapsuleScope.maybeOf(context)?.capsules.capsule(note.id);
    if (capsule != null && capsule.sealed) {
      return _SealedTile(note: note, condition: capsule.conditionText);
    }
    final hasVoice = AppScope.of(context).attachments.hasAny(note.id);
    final lines = note.plainText.trim().split('\n');
    final title = note.title.trim().isNotEmpty
        ? note.title.trim()
        : (lines.first.trim().isNotEmpty
            ? lines.first.trim()
            : (note.ink.isNotEmpty
                ? '손글씨 메모'
                : (hasVoice ? '음성 메모' : '새 메모')));
    final preview = note.title.trim().isNotEmpty
        ? note.plainText.trim()
        : lines.skip(1).join(' ').trim();
    final meta = [
      _formatDate(note.updatedAt),
      ?folderName,
    ].join(' · ');

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: ListTile(
        contentPadding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (preview.isNotEmpty)
              Text(preview, maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 4),
            Text(meta,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.outline)),
          ],
        ),
        trailing: note.pinned || note.ink.isNotEmpty || hasVoice || capsule != null
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (capsule != null)
                    Icon(Icons.hourglass_bottom,
                        size: 18, color: theme.colorScheme.outline),
                  if (hasVoice)
                    Icon(Icons.mic_none,
                        size: 18, color: theme.colorScheme.outline),
                  if (note.ink.isNotEmpty)
                    Icon(Icons.draw_outlined,
                        size: 18, color: theme.colorScheme.outline),
                  if (note.pinned)
                    Icon(Icons.push_pin,
                        size: 18, color: theme.colorScheme.primary),
                ],
              )
            : null,
        onTap: () => openNote(context, note.id),
        onLongPress: () => _showNoteActions(context, note),
      ),
    );
  }
}

/// A sealed time capsule: title (if any) and when it opens, never content.
class _SealedTile extends StatelessWidget {
  const _SealedTile({required this.note, required this.condition});
  final Note note;
  final String condition;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final title = note.title.trim();
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: ListTile(
        contentPadding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
        leading: Icon(Icons.hourglass_top, color: theme.colorScheme.primary),
        title: Text(title.isEmpty ? '시간 캡슐' : title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text('봉인됨 · $condition에 열려요',
            maxLines: 2, overflow: TextOverflow.ellipsis),
        trailing: note.pinned
            ? Icon(Icons.push_pin, size: 18, color: theme.colorScheme.primary)
            : null,
        onTap: () => openNote(context, note.id),
        onLongPress: () => _showNoteActions(context, note),
      ),
    );
  }
}

Future<void> _showNoteActions(BuildContext context, Note note) async {
  final scope = AppScope.of(context);
  final repo = scope.repo;
  final library = scope.settings.libraryEnabled;
  await showModalBottomSheet<void>(
    context: context,
    builder: (sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: Icon(note.pinned ? Icons.push_pin_outlined : Icons.push_pin),
            title: Text(note.pinned ? '고정 해제' : '맨 위에 고정'),
            onTap: () {
              Navigator.pop(sheet);
              repo.updateNote(note.id, pinned: !note.pinned);
            },
          ),
          if (library)
            ListTile(
              leading: const Icon(Icons.drive_file_move_outline),
              title: const Text('폴더로 이동'),
              onTap: () async {
                Navigator.pop(sheet);
                await moveNoteToFolder(context, note.id);
              },
            ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('삭제'),
            onTap: () async {
              Navigator.pop(sheet);
              if (await confirmDeleteNote(context)) {
                await scope.attachments.deleteForNote(note.id);
                await repo.deleteNote(note.id);
              }
            },
          ),
        ],
      ),
    ),
  );
}

String _formatDate(DateTime d) {
  final now = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  if (d.year == now.year && d.month == now.month && d.day == now.day) {
    return '${two(d.hour)}:${two(d.minute)}';
  }
  if (d.year == now.year) return '${d.month}월 ${d.day}일';
  return '${d.year}. ${d.month}. ${d.day}.';
}

class _LibraryDrawer extends StatelessWidget {
  const _LibraryDrawer({required this.selected, required this.onSelect});
  final NoteFilter selected;
  final ValueChanged<NoteFilter> onSelect;

  @override
  Widget build(BuildContext context) {
    final repo = AppScope.of(context).repo;
    final folders = repo.folders;
    bool isSel(NoteFilter f) => switch ((selected, f)) {
          (AllNotes(), AllNotes()) => true,
          (UnfiledNotes(), UnfiledNotes()) => true,
          (FolderNotes(folderId: final a), FolderNotes(folderId: final b)) =>
            a == b,
          _ => false,
        };

    return NavigationDrawer(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 16, 16, 10),
          child: Text('서재', style: Theme.of(context).textTheme.titleSmall),
        ),
        ListTile(
          leading: const Icon(Icons.notes),
          title: const Text('모든 메모'),
          selected: isSel(const AllNotes()),
          onTap: () => onSelect(const AllNotes()),
        ),
        ListTile(
          leading: const Icon(Icons.inbox_outlined),
          title: const Text('폴더 없음'),
          selected: isSel(const UnfiledNotes()),
          onTap: () => onSelect(const UnfiledNotes()),
        ),
        const Divider(indent: 16, endIndent: 16),
        for (final f in folders)
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: Text('${repo.noteCount(f.id)}'),
            selected: isSel(FolderNotes(f.id)),
            onTap: () => onSelect(FolderNotes(f.id)),
            onLongPress: () => showFolderActions(context, f),
          ),
        ListTile(
          leading: const Icon(Icons.create_new_folder_outlined),
          title: const Text('새 폴더'),
          onTap: () async {
            final name = await promptFolderName(context);
            if (name != null) await repo.createFolder(name);
          },
        ),
      ],
    );
  }
}

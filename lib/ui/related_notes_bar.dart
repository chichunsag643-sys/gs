import 'package:flutter/material.dart';

import '../data/related_notes.dart';

/// A slim strip under the editor: "예전에 쓴 비슷한 메모" with one chip per
/// suggested note. Stays out of the way; one tap on × hides it.
class RelatedNotesBar extends StatelessWidget {
  const RelatedNotesBar({
    super.key,
    required this.suggestions,
    required this.onOpen,
    required this.onDismiss,
  });

  final List<RelatedNote> suggestions;
  final ValueChanged<RelatedNote> onOpen;
  final VoidCallback onDismiss;

  static String titleOf(RelatedNote r) {
    final t = r.note.title.trim();
    if (t.isNotEmpty) return t;
    final firstLine = r.note.plainText.trim().split('\n').first.trim();
    return firstLine.isEmpty ? '제목 없음' : firstLine;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 0, 4),
        child: Row(
          children: [
            Icon(Icons.history_edu_outlined, size: 18, color: muted),
            const SizedBox(width: 6),
            Text('예전 메모',
                style: theme.textTheme.labelMedium?.copyWith(color: muted)),
            const SizedBox(width: 8),
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final r in suggestions)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ActionChip(
                          visualDensity: VisualDensity.compact,
                          label: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 180),
                            child: Text(
                              '${titleOf(r)} · ${formatAge(r.lastSeen)}',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          onPressed: () => onOpen(r),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            IconButton(
              tooltip: '이번에는 그만 보기',
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.close, size: 18, color: muted),
              onPressed: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}

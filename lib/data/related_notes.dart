/// "잊힌 메모 다시 보기": finds old notes that are about the same thing as
/// the note being written.
///
/// Everything runs on this device. There is no model, no server and no
/// network call: notes are compared by the words they share (TF-IDF cosine
/// similarity). Korean has no spaces between a word and its particles
/// ("회의록을", "회의록에서"), so Hangul words are split into overlapping
/// two-letter pieces ("회의", "의록", ...) that still match across endings.
library;

import 'dart:math' as math;

import 'models.dart';

/// One suggested note and why it was picked.
class RelatedNote {
  const RelatedNote({
    required this.note,
    required this.score,
    required this.lastSeen,
  });

  final Note note;

  /// Cosine similarity, 0..1.
  final double score;

  /// When this note was last opened or edited, whichever is later.
  final DateTime lastSeen;
}

class RelatedNoteFinder {
  RelatedNoteFinder({
    this.forgottenAfter = const Duration(days: 30),
    this.minScore = 0.12,
    this.maxResults = 3,
  });

  /// A note counts as forgotten once it has not been opened or edited for
  /// this long.
  final Duration forgottenAfter;

  /// Below this similarity a note is not shown. Kept fairly high so a
  /// suggestion is rare and worth looking at.
  final double minScore;
  final int maxResults;

  /// Term counts per note, reused while the note is unchanged (same HLC).
  final Map<String, ({String hlc, Map<String, int> terms})> _cache = {};

  /// Old notes similar to [title] + [text], best first.
  ///
  /// [lastOpened] gives when this device last opened a note (null if never
  /// recorded). [excludeId] is the note being written.
  List<RelatedNote> find({
    required String title,
    required String text,
    required Iterable<Note> notes,
    required DateTime? Function(String noteId) lastOpened,
    String? excludeId,
    DateTime? now,
  }) {
    final query = termCounts('$title\n$text');
    // Too little written yet to say what the note is about.
    if (query.length < 4) return const [];

    final all = notes.where((n) => n.id != excludeId).toList();
    final liveIds = {for (final n in all) n.id};
    _cache.removeWhere((id, _) => !liveIds.contains(id));

    // Document frequency over all notes (not only old ones), so words that
    // appear everywhere count for little.
    final termsById = <String, Map<String, int>>{};
    final df = <String, int>{};
    for (final n in all) {
      final terms = _termsOf(n);
      termsById[n.id] = terms;
      for (final t in terms.keys) {
        df[t] = (df[t] ?? 0) + 1;
      }
    }
    final docCount = all.length + 1;
    double idf(String t) => math.log((docCount + 1) / ((df[t] ?? 0) + 1)) + 1;

    final qVec = _weigh(query, idf);
    final qNorm = _norm(qVec);
    if (qNorm == 0) return const [];

    final cutoff = (now ?? DateTime.now()).subtract(forgottenAfter);
    final results = <RelatedNote>[];
    for (final n in all) {
      if (n.pinned) continue; // pinned notes are already in plain sight
      final opened = lastOpened(n.id);
      final seen =
          opened != null && opened.isAfter(n.updatedAt) ? opened : n.updatedAt;
      if (seen.isAfter(cutoff)) continue;
      final terms = termsById[n.id]!;
      if (terms.isEmpty) continue;

      var dot = 0.0;
      var shared = 0;
      for (final e in qVec.entries) {
        final c = terms[e.key];
        if (c == null) continue;
        shared++;
        dot += e.value * _tf(c) * idf(e.key);
      }
      // One shared word is a coincidence, not a topic.
      if (shared < 2 || dot == 0) continue;
      final score = dot / (qNorm * _norm(_weigh(terms, idf)));
      if (score < minScore) continue;
      results.add(RelatedNote(note: n, score: score, lastSeen: seen));
    }
    results.sort((a, b) => b.score.compareTo(a.score));
    return results.take(maxResults).toList();
  }

  Map<String, int> _termsOf(Note n) {
    final hit = _cache[n.id];
    if (hit != null && hit.hlc == n.hlc) return hit.terms;
    final terms = termCounts('${n.title}\n${n.plainText}');
    _cache[n.id] = (hlc: n.hlc, terms: terms);
    return terms;
  }

  static double _tf(int count) => 1 + math.log(count);

  static Map<String, double> _weigh(
          Map<String, int> counts, double Function(String) idf) =>
      {for (final e in counts.entries) e.key: _tf(e.value) * idf(e.key)};

  static double _norm(Map<String, double> v) =>
      math.sqrt(v.values.fold(0.0, (s, x) => s + x * x));
}

final _wordSplit = RegExp(r'[^0-9A-Za-zÀ-ɏ가-힣]+');
final _hangul = RegExp(r'[가-힣]');

/// Common words that say nothing about what a note is about.
const _stopWords = {
  // English
  'the', 'and', 'for', 'are', 'but', 'not', 'you', 'all', 'any', 'can',
  'was', 'one', 'our', 'out', 'has', 'have', 'had', 'this', 'that', 'with',
  'from', 'they', 'will', 'what', 'when', 'your', 'about', 'there', 'their',
  'which', 'would', 'into', 'then', 'than', 'them', 'were', 'been', 'is',
  'it', 'in', 'on', 'of', 'to', 'a', 'an', 'or', 'as', 'at', 'be', 'by',
  'do', 'if', 'my', 'no', 'so', 'up', 'we', 'me',
  // Korean pieces that show up in almost every sentence
  '그리', '리고', '하지', '지만', '그래', '래서', '그런', '런데', '있다', '없다',
  '했다', '한다', '하는', '하고', '해서', '에서', '으로', '이다', '입니', '니다',
  '습니', '합니', '있는', '있습', '것을', '것이', '그것', '이것', '저것', '오늘',
  '내일', '어제', '정말', '진짜', '너무', '조금', '많이', '같은', '같아', '이번',
  '그냥', '우리', '나는', '내가', '제가', '저는',
};

/// Words and Hangul two-letter pieces in [text], with how often each occurs.
Map<String, int> termCounts(String text) {
  final counts = <String, int>{};
  void add(String t) {
    if (_stopWords.contains(t)) return;
    counts[t] = (counts[t] ?? 0) + 1;
  }

  for (final raw in text.toLowerCase().split(_wordSplit)) {
    if (raw.isEmpty) continue;
    if (_hangul.hasMatch(raw)) {
      final chars = raw.runes.toList();
      if (chars.length == 1) continue;
      for (var i = 0; i + 1 < chars.length; i++) {
        add(String.fromCharCodes(chars.sublist(i, i + 2)));
      }
    } else {
      // Bare numbers (dates, prices) rarely mean the same topic.
      if (raw.length < 2 || RegExp(r'^\d+$').hasMatch(raw)) continue;
      add(raw);
    }
  }
  return counts;
}

/// "3개월 전" style age, for showing how long a note has been untouched.
String formatAge(DateTime then, {DateTime? now}) {
  final days = (now ?? DateTime.now()).difference(then).inDays;
  if (days >= 365) return '${days ~/ 365}년 전';
  if (days >= 30) return '${days ~/ 30}개월 전';
  if (days >= 7) return '${days ~/ 7}주 전';
  return '$days일 전';
}

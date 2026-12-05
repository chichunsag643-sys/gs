import 'dart:convert';

import '../data/ink.dart';

/// Turns a note into a self-contained HTML page, for a phone that does not
/// have this app and opens the share link in its browser.
///
/// Only formatting the app itself produces is kept (bold, italic, underline,
/// strike, colours, font, size, headings, lists, links). Every value that
/// goes into the page is escaped or checked against a strict pattern, so a
/// note cannot inject markup or script into the page.
class NoteHtml {
  static final _escape = HtmlEscape(HtmlEscapeMode.element);
  static final _escapeAttr = HtmlEscape(HtmlEscapeMode.attribute);

  static String page({
    required String title,
    required String content,
    required String plainText,
    String ink = '',
    String? textDownloadPath,
  }) {
    final shownTitle = title.trim().isEmpty ? '메모' : title.trim();
    final body = StringBuffer();
    final delta = _decodeDelta(content);
    if (delta != null) {
      body.write(deltaToHtml(delta));
    } else if (plainText.trim().isNotEmpty) {
      for (final line in plainText.split('\n')) {
        body.write(line.isEmpty ? '<p><br></p>' : '<p>${_escape.convert(line)}</p>');
      }
    }
    final svg = inkToSvg(InkDrawing.decode(ink));
    return '''<!DOCTYPE html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>${_escape.convert(shownTitle)}</title>
<style>
body{margin:0;font:17px/1.6 -apple-system,system-ui,"Noto Sans KR",sans-serif;color:#1d1d1f;background:#fafafa}
main{max-width:720px;margin:0 auto;padding:24px 20px 48px}
h1.t{font-size:24px;margin:0 0 16px}
p{margin:0}
.ink{margin-top:16px;background:#fff;border:1px solid #e5e5e5;border-radius:8px;width:100%;height:auto}
footer{margin-top:32px;font-size:13px;color:#888}
a.dl{display:inline-block;margin-top:8px;padding:8px 14px;border:1px solid #ccc;border-radius:8px;color:inherit;text-decoration:none}
@media (prefers-color-scheme: dark){body{background:#121212;color:#eee}.ink{border-color:#333}}
</style>
</head>
<body><main>
<h1 class="t">${_escape.convert(shownTitle)}</h1>
$body
$svg
<footer>메모 앱에서 근처로 보낸 메모입니다. 인터넷이나 서버를 거치지 않고 보낸 휴대폰에서 직접 받았습니다.
${textDownloadPath == null ? '' : '<br><a class="dl" href="${_escapeAttr.convert(textDownloadPath)}" download>텍스트 파일로 저장</a>'}
</footer>
</main></body>
</html>
''';
  }

  static List<Map<String, dynamic>>? _decodeDelta(String content) {
    if (content.isEmpty) return null;
    try {
      return [
        for (final op in jsonDecode(content) as List)
          (op as Map).cast<String, dynamic>(),
      ];
    } catch (_) {
      return null;
    }
  }

  /// Converts Quill Delta operations to HTML.
  static String deltaToHtml(List<Map<String, dynamic>> ops) {
    final out = StringBuffer();
    var line = StringBuffer();
    String? openList; // 'ul' or 'ol'

    void closeList() {
      if (openList != null) out.write('</$openList>');
      openList = null;
    }

    void endLine(Map<String, dynamic>? attrs) {
      final inner = line.isEmpty ? '<br>' : line.toString();
      line = StringBuffer();
      final list = attrs?['list'];
      final header = attrs?['header'];
      if (list is String) {
        final tag = list == 'ordered' ? 'ol' : 'ul';
        if (openList != tag) {
          closeList();
          out.write('<$tag>');
          openList = tag;
        }
        final box = switch (list) {
          'checked' => '☑ ',
          'unchecked' => '☐ ',
          _ => '',
        };
        out.write('<li>$box$inner</li>');
        return;
      }
      closeList();
      if (header is int && header >= 1 && header <= 3) {
        out.write('<h${header + 1}>$inner</h${header + 1}>');
      } else {
        out.write('<p>$inner</p>');
      }
    }

    for (final op in ops) {
      final insert = op['insert'];
      if (insert is! String) continue; // images and other embeds
      final attrs = (op['attributes'] as Map?)?.cast<String, dynamic>();
      final parts = insert.split('\n');
      for (var i = 0; i < parts.length; i++) {
        if (parts[i].isNotEmpty) line.write(_inline(parts[i], attrs));
        if (i < parts.length - 1) endLine(attrs);
      }
    }
    if (line.isNotEmpty) endLine(null);
    closeList();
    return out.toString();
  }

  static String _inline(String text, Map<String, dynamic>? attrs) {
    var html = _escape.convert(text);
    if (attrs == null || attrs.isEmpty) return html;
    final style = <String>[];
    final color = cssColor(attrs['color']);
    if (color != null) style.add('color:$color');
    final background = cssColor(attrs['background']);
    if (background != null) style.add('background-color:$background');
    final font = switch (attrs['font']) {
      'sans-serif' => 'sans-serif',
      'serif' => 'serif',
      'monospace' => 'monospace',
      _ => null,
    };
    if (font != null) style.add('font-family:$font');
    final size = _cssSize(attrs['size']);
    if (size != null) style.add('font-size:$size');
    if (style.isNotEmpty) html = '<span style="${style.join(';')}">$html</span>';
    if (attrs['bold'] == true) html = '<b>$html</b>';
    if (attrs['italic'] == true) html = '<i>$html</i>';
    if (attrs['underline'] == true) html = '<u>$html</u>';
    if (attrs['strike'] == true) html = '<s>$html</s>';
    final link = attrs['link'];
    if (link is String && _safeLink(link)) {
      html = '<a href="${_escapeAttr.convert(link)}" rel="noopener noreferrer">$html</a>';
    }
    return html;
  }

  static bool _safeLink(String link) {
    final uri = Uri.tryParse(link.trim());
    return uri != null &&
        const {'http', 'https', 'mailto', 'tel'}.contains(uri.scheme.toLowerCase());
  }

  static final _hex = RegExp(r'^#([0-9a-fA-F]{6}|[0-9a-fA-F]{8})$');

  /// Quill stores colours as `#RRGGBB` or `#AARRGGBB`. Anything else is
  /// dropped rather than passed into CSS.
  static String? cssColor(Object? value) {
    if (value is! String || !_hex.hasMatch(value)) return null;
    if (value.length == 7) return value.toLowerCase();
    final a = int.parse(value.substring(1, 3), radix: 16);
    final rgb = value.substring(3).toLowerCase();
    if (a == 255) return '#$rgb';
    return '#$rgb${value.substring(1, 3).toLowerCase()}';
  }

  static String? _cssSize(Object? value) {
    final n = value is num ? value.toDouble() : double.tryParse('$value');
    if (n != null) return n > 0 && n <= 96 ? '${n}px' : null;
    return switch (value) {
      'small' => '13px',
      'large' => '20px',
      'huge' => '28px',
      _ => null,
    };
  }

  /// S Pen handwriting as an inline SVG, or '' when there is none.
  static String inkToSvg(InkDrawing drawing) {
    if (drawing.isEmpty) return '';
    final height = (drawing.bottom + 40).ceil();
    final out = StringBuffer(
        '<svg class="ink" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 '
        '${InkDrawing.pageWidth.toInt()} $height" role="img" aria-label="손글씨">');
    for (final s in drawing.strokes) {
      if (s.points.isEmpty) continue;
      final c = s.color;
      final rgb = '#${(c & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
      var opacity = ((c >> 24) & 0xFF) / 255;
      if (s.tool == InkTool.highlighter) opacity = opacity.clamp(0, 0.4);
      final d = StringBuffer('M${_n(s.points.first.x)} ${_n(s.points.first.y)}');
      if (s.points.length == 1) {
        d.write('l0.1 0');
      } else {
        for (final p in s.points.skip(1)) {
          d.write('L${_n(p.x)} ${_n(p.y)}');
        }
      }
      out.write('<path d="$d" fill="none" stroke="$rgb" '
          'stroke-opacity="${opacity.toStringAsFixed(2)}" '
          'stroke-width="${_n(s.width)}" stroke-linecap="round" '
          'stroke-linejoin="round"/>');
    }
    out.write('</svg>');
    return out.toString();
  }

  static String _n(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(1);
}

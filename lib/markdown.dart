import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'apps.dart';
import 'files.dart';
import 'ui.dart';

/// Markdown de las respuestas de Claude con el estilo del launcher. Render propio (sin paquete): todo sale de `Px`,
/// los enlaces son `PixelTile` (se llegan con el D-pad) y un paquete markdown traería su propio tema Material.
/// Soporta: títulos, párrafos, viñetas (anidadas y tareas), listas numeradas, citas, separadores, tablas,
/// **negrita**, *cursiva*, ~~tachado~~, `código`, enlaces, y bloques de código con resaltado y diagramas mermaid.

sealed class MdBlock {
  const MdBlock();
}

/// Prosa: una o más líneas (se dibuja con [mdLine] por línea).
class MdText extends MdBlock {
  const MdText(this.text);
  final String text;
  @override
  bool operator ==(Object other) => other is MdText && other.text == text;
  @override
  int get hashCode => text.hashCode;
  @override
  String toString() => 'MdText($text)';
}

class MdHeading extends MdBlock {
  const MdHeading(this.level, this.text);
  final int level;
  final String text;
  @override
  bool operator ==(Object other) => other is MdHeading && other.level == level && other.text == text;
  @override
  int get hashCode => Object.hash(level, text);
  @override
  String toString() => 'MdHeading($level, $text)';
}

class MdQuote extends MdBlock {
  const MdQuote(this.text);
  final String text; // sin los `>`
  @override
  bool operator ==(Object other) => other is MdQuote && other.text == text;
  @override
  int get hashCode => text.hashCode;
  @override
  String toString() => 'MdQuote($text)';
}

class MdRule extends MdBlock {
  const MdRule();
  @override
  bool operator ==(Object other) => other is MdRule;
  @override
  int get hashCode => 1;
}

/// Bloque de código. [closed] es false mientras la respuesta todavía está llegando (fence sin cerrar).
class MdCode extends MdBlock {
  const MdCode(this.code, {this.lang = '', this.closed = true});
  final String code, lang;
  final bool closed;
  @override
  bool operator ==(Object other) => other is MdCode && other.code == code && other.lang == lang && other.closed == closed;
  @override
  int get hashCode => Object.hash(code, lang, closed);
  @override
  String toString() => 'MdCode($lang, $code${closed ? '' : ', abierto'})';
}

class MdTable extends MdBlock {
  const MdTable(this.header, this.aligns, this.rows);
  final List<String> header;
  final List<TextAlign> aligns;
  final List<List<String>> rows;
  @override
  String toString() => 'MdTable($header, $rows)';
}

final _fence = RegExp(r'^ *```\s*([^\s`]*)[^`]*$');
final _headingRe = RegExp(r'^ {0,3}(#{1,6}) +(.*?)(?: +#+)?\s*$');
final _ruleRe = RegExp(r'^ {0,3}([-*_])(?: *\1){2,} *$');
final _quoteRe = RegExp(r'^ {0,3}> ?');
final _tableSep = RegExp(r'^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$');

List<String> _cells(String line) {
  var t = line.trim();
  if (t.startsWith('|')) t = t.substring(1);
  if (t.endsWith('|') && !t.endsWith(r'\|')) t = t.substring(0, t.length - 1);
  return [for (final c in t.split(RegExp(r'(?<!\\)\|'))) c.trim().replaceAll(r'\|', '|')];
}

/// Parte un texto markdown en bloques. Un bloque de código sin cerrar (respuesta a medio llegar) es código igual,
/// con `closed: false`.
List<MdBlock> mdBlocks(String md) {
  final out = <MdBlock>[];
  final lines = md.split('\n');
  final text = <String>[];
  void flush() {
    final t = text.join('\n').trim();
    if (t.isNotEmpty) out.add(MdText(t));
    text.clear();
  }

  for (var i = 0; i < lines.length; i++) {
    final l = lines[i];
    final f = _fence.firstMatch(l);
    if (f != null) {
      flush();
      final code = <String>[];
      var closed = false;
      for (i++; i < lines.length; i++) {
        if (RegExp(r'^ *```\s*$').hasMatch(lines[i])) {
          closed = true;
          break;
        }
        code.add(lines[i]);
      }
      final c = code.join('\n');
      if (c.trim().isNotEmpty || closed) out.add(MdCode(c, lang: f[1]!.toLowerCase(), closed: closed));
      continue;
    }
    final h = _headingRe.firstMatch(l);
    if (h != null) {
      flush();
      out.add(MdHeading(h[1]!.length, h[2]!));
      continue;
    }
    if (_ruleRe.hasMatch(l)) {
      flush();
      out.add(const MdRule());
      continue;
    }
    if (_quoteRe.hasMatch(l)) {
      flush();
      final q = <String>[];
      for (; i < lines.length && _quoteRe.hasMatch(lines[i]); i++) {
        q.add(lines[i].replaceFirst(_quoteRe, ''));
      }
      i--;
      out.add(MdQuote(q.join('\n').trim()));
      continue;
    }
    if (l.contains('|') && i + 1 < lines.length && _tableSep.hasMatch(lines[i + 1]) && lines[i + 1].contains('-')) {
      flush();
      final header = _cells(l);
      final aligns = [
        for (final c in _cells(lines[i + 1]))
          c.startsWith(':') && c.endsWith(':')
              ? TextAlign.center
              : c.endsWith(':')
              ? TextAlign.right
              : TextAlign.left,
      ];
      final rows = <List<String>>[];
      for (i += 2; i < lines.length && lines[i].contains('|') && lines[i].trim().isNotEmpty; i++) {
        final r = _cells(lines[i]);
        // todas las filas con el ancho del encabezado
        rows.add([for (var k = 0; k < header.length; k++) k < r.length ? r[k] : '']);
      }
      i--;
      out.add(MdTable(header, [for (var k = 0; k < header.length; k++) k < aligns.length ? aligns[k] : TextAlign.left], rows));
      continue;
    }
    text.add(l);
  }
  flush();
  return out;
}

final _inline = RegExp(
  r'\*\*(.+?)\*\*|`([^`]+)`|~~(.+?)~~|\[([^\]]+)\]\((\S+?)\)|(?<![\w*])\*([^*\s][^*]*?)\*(?![\w*])|(https?://[^\s)<>]+)',
);

/// Enlaces de una línea (`[texto](url)` y URLs sueltas), para mostrarlos como botones.
List<(String label, String url)> mdLinks(String line) => [
  for (final m in _inline.allMatches(line))
    if (m[5] != null)
      (m[4]!, m[5]!)
    else if (m[7] != null)
      (m[7]!, m[7]!),
];

/// Una línea de prosa: viñetas (con sangría), tareas, listas numeradas, **negrita**, *cursiva*, ~~tachado~~,
/// `código` y enlaces, con los colores de `Px`.
TextSpan mdLine(String line) {
  final h = RegExp(r'^#{1,6} +').firstMatch(line);
  if (h != null) return TextSpan(text: line.substring(h.end), style: TextStyle(color: Px.accent));
  final quote = line.startsWith('> ');
  var text = line.replaceFirst(RegExp(r'^> '), '▎ ');
  var lead = '';
  final b = RegExp(r'^( *)[-*+] +(\[[ xX]\] +)?').firstMatch(text);
  final n = RegExp(r'^( *)(\d+[.)]) +').firstMatch(text);
  if (b != null) {
    final depth = b[1]!.length ~/ 2;
    final task = b[2];
    lead = '${b[1]}${task != null ? (task.contains(RegExp('[xX]')) ? '☑ ' : '☐ ') : '${['•', '◦', '▪'][depth % 3]} '}';
    text = text.substring(b.end);
  } else if (n != null) {
    lead = '${n[1]}${n[2]} ';
    text = text.substring(n.end);
  }
  final spans = <InlineSpan>[];
  var at = 0;
  for (final m in _inline.allMatches(text)) {
    spans.add(TextSpan(text: text.substring(at, m.start)));
    spans.add(
      TextSpan(
        text: m[1] ?? m[2] ?? m[3] ?? m[4] ?? m[6] ?? m[7],
        style: m[6] != null
            ? const TextStyle(fontStyle: FontStyle.italic)
            : m[3] != null
            ? const TextStyle(decoration: TextDecoration.lineThrough)
            : m[4] != null || m[7] != null
            ? TextStyle(color: Px.hi == Px.fg ? Px.accent : Px.hi, decoration: TextDecoration.underline)
            : m[2] != null
            ? TextStyle(color: Px.dimText, backgroundColor: Px.dim.withAlpha(90))
            : TextStyle(color: Px.accent),
      ),
    );
    at = m.end;
  }
  return TextSpan(
    children: [
      if (lead.isNotEmpty) TextSpan(text: lead, style: TextStyle(color: n != null ? Px.accent : Px.dimText)),
      ...spans,
      TextSpan(text: text.substring(at), style: quote ? TextStyle(color: Px.dimText) : null),
    ],
  );
}

// ─── Resaltado de código ─────────────────────────────────────────────────────

const _kw =
    'abstract|as|async|await|break|case|catch|class|const|continue|default|def|defer|del|do|elif|else|enum|except|export|extends|'
    'false|final|finally|fn|for|from|func|function|if|implements|import|in|interface|is|let|late|lambda|match|new|nil|none|null|'
    'None|of|override|package|pass|private|public|pub|raise|return|self|static|struct|super|switch|this|throw|true|True|False|try|'
    'type|typedef|use|var|val|void|while|with|yield|echo|fi|then|done|esac|export|sudo|git|cd|ls|npm|flutter|dart|pip|apt';

/// Lenguajes donde `#` abre un comentario / donde lo hace `//`.
const _hashLangs = {'sh', 'bash', 'shell', 'zsh', 'py', 'python', 'yaml', 'yml', 'toml', 'rb', 'ruby', 'dockerfile', 'ini', 'conf', 'make', 'makefile', ''};
const _slashLangs = {'dart', 'js', 'javascript', 'ts', 'typescript', 'java', 'kotlin', 'kt', 'c', 'cpp', 'cs', 'go', 'rust', 'rs', 'swift', 'json', 'jsonc', 'css', 'php', 'scala', 'groovy', 'gradle', ''};

/// Pinta [code] por tokens (comentarios, cadenas, números, palabras clave). Los diffs colorean + y -.
/// Sin gramáticas: una sola regex por lenguaje; lo que no reconoce queda en el color de código normal.
List<TextSpan> highlight(String code, String lang) {
  final base = Px.code;
  if (lang == 'diff' || lang == 'patch') {
    return [
      for (final (i, l) in code.split('\n').indexed)
        TextSpan(
          text: '${i > 0 ? '\n' : ''}$l',
          style: base.copyWith(
            color: l.startsWith('+') && !l.startsWith('+++')
                ? Px.lane(0)
                : l.startsWith('-') && !l.startsWith('---')
                ? Px.lane(3)
                : l.startsWith('@@')
                ? Px.lane(2)
                : null,
          ),
        ),
    ];
  }
  if (code.length > 6000) return [TextSpan(text: code, style: base)]; // largo: sin resaltar, no vale la pena el costo
  final comments = [
    if (_slashLangs.contains(lang)) r'//[^\n]*|/\*[\s\S]*?(?:\*/|$)',
    if (_hashLangs.contains(lang)) r'(?:^|(?<=\s))#[^\n]*',
    if (lang == 'sql') r'--[^\n]*',
  ];
  final re = RegExp(
    '(${comments.isEmpty ? r'(?!)' : comments.join('|')})' // 1 comentario
    r'''|("(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`)''' // 2 cadena
    r'|(\b\d+(?:\.\d+)?\b)' // 3 número
    '|\\b($_kw)\\b', // 4 palabra clave
    multiLine: true,
  );
  final out = <TextSpan>[];
  var at = 0;
  for (final m in re.allMatches(code)) {
    if (m.start > at) out.add(TextSpan(text: code.substring(at, m.start), style: base));
    final color = m[1] != null
        ? Px.dimText
        : m[2] != null
        ? Px.lane(2)
        : m[3] != null
        ? Px.lane(4)
        : Px.accent;
    out.add(TextSpan(text: m[0], style: base.copyWith(color: color)));
    at = m.end;
  }
  if (at < code.length) out.add(TextSpan(text: code.substring(at), style: base));
  return out;
}

// ─── Widgets ─────────────────────────────────────────────────────────────────

Future<void> openUrl(String url) => AndroidIntent(action: 'action_view', data: url, package: store.browser).launch();

/// Respuesta de Claude: prosa con formato, tablas, citas, enlaces y código en recuadro con COPIAR; los diagramas
/// mermaid se dibujan en el chat (con AMPLIAR opcional).
class MdView extends StatelessWidget {
  const MdView(this.md, {super.key});

  final String md;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [for (final b in mdBlocks(md)) _block(context, b)],
  );

  Widget _links(String text) {
    final links = mdLinks(text);
    if (links.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [for (final (l, u) in links) PixelTile(label: '↗ ${l.length > 40 ? '${l.substring(0, 40)}…' : l}', onTap: () => openUrl(u))],
      ),
    );
  }

  Widget _prose(String text, {TextStyle? style}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text.rich(
        TextSpan(
          children: [for (final (i, l) in text.split('\n').indexed) ...[if (i > 0) const TextSpan(text: '\n'), mdLine(l)]],
        ),
        style: style ?? Px.text,
      ),
      _links(text),
    ],
  );

  Widget _block(BuildContext context, MdBlock b) => switch (b) {
    MdText(:final text) => Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: _prose(text)),
    MdHeading(:final level, :final text) => Padding(
      padding: EdgeInsets.only(top: level <= 2 ? 8 : 4, bottom: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text.rich(
            TextSpan(children: [mdLine(text)]),
            style: Px.text.copyWith(color: Px.accent, fontSize: Px.sz(level == 1 ? 28 : level == 2 ? 24 : 22)),
          ),
          if (level <= 2) Container(margin: const EdgeInsets.only(top: 2), height: Px.unit, color: Px.dim),
        ],
      ),
    ),
    MdQuote(:final text) => Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: Px.accent, width: Px.unit * 2)),
      ),
      child: _prose(text, style: Px.text.copyWith(color: Px.dimText)),
    ),
    MdRule() => Container(margin: const EdgeInsets.symmetric(vertical: 8), height: Px.unit, color: Px.dim),
    MdTable() => _table(b),
    MdCode() => _code(context, b),
  };

  Widget _table(MdTable t) {
    Widget cell(String s, TextAlign a, {bool head = false}) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Text.rich(
        TextSpan(children: [mdLine(s)]),
        textAlign: a,
        style: Px.text.copyWith(color: head ? Px.accent : Px.fg),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      // ancha: se desliza de costado en vez de apretar las columnas
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Container(
          decoration: Px.box(),
          child: Table(
            defaultColumnWidth: const IntrinsicColumnWidth(),
            border: TableBorder.symmetric(inside: BorderSide(color: Px.dim, width: Px.unit / 2)),
            children: [
              TableRow(
                decoration: BoxDecoration(color: Px.dim.withAlpha(70)),
                children: [for (final (i, h) in t.header.indexed) cell(h, t.aligns[i], head: true)],
              ),
              for (final r in t.rows) TableRow(children: [for (final (i, c) in r.indexed) cell(c, t.aligns[i])]),
            ],
          ),
        ),
      ),
    );
  }

  Widget _code(BuildContext context, MdCode b) {
    final diagram = b.closed && (b.lang == 'mermaid' || isMermaid(b.code));
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.all(8),
      decoration: Px.box(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (b.lang.isNotEmpty) Text(b.lang.toUpperCase(), style: Px.text.copyWith(color: Px.dimText, fontSize: Px.sz(16))),
              const Spacer(),
              if (diagram) ...[
                PixelTile(
                  label: 'AMPLIAR',
                  onTap: () => showPixelDialog(context, 'DIAGRAMA', (_) => MermaidView(code: b.code)),
                ),
                const SizedBox(width: 8),
              ],
              // Android 13+ ya avisa que se copió
              PixelTile(label: 'COPIAR', onTap: () => Clipboard.setData(ClipboardData(text: b.code))),
            ],
          ),
          const SizedBox(height: 4),
          if (diagram)
            MermaidInline(code: b.code)
          else
            // largo: se desliza de costado en vez de partir los comandos
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Text.rich(TextSpan(children: highlight(b.code, b.lang)), style: Px.code),
            ),
        ],
      ),
    );
  }
}

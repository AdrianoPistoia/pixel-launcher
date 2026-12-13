import 'dart:math';

import 'package:flutter/widgets.dart';

import 'ui.dart';

/// Árbol de commits del pane GIT de TERMINAL: parseo de `git log --all --format=…` y acomodo en carriles
/// (lógica pura, con tests) más el pintor con `Px`. El acomodo se calcula acá a partir de los padres de cada
/// commit, en vez de leer el dibujo en ASCII de `git log --graph`: así se pinta con los colores del launcher.

/// Formato que el engine le pasa a `git log` (campos separados por 0x1F).
const gitLogFormat = '%H%x1f%P%x1f%an%x1f%at%x1f%D%x1f%s';

enum RefKind { head, branch, remote, tag }

class GitRef {
  const GitRef(this.name, this.kind);
  final String name;
  final RefKind kind;

  @override
  String toString() => switch (kind) {
    RefKind.head => name == 'HEAD' ? 'HEAD' : 'HEAD→$name',
    RefKind.tag => '#$name',
    _ => name,
  };
}

class GitCommit {
  const GitCommit({
    required this.hash,
    required this.parents,
    required this.author,
    required this.time,
    required this.refs,
    required this.subject,
  });
  final String hash;
  final List<String> parents;
  final String author;
  final int time; // segundos desde 1970
  final List<GitRef> refs;
  final String subject;

  String get short => hash.length > 7 ? hash.substring(0, 7) : hash;
}

/// `%D` de git: "HEAD -> main, tag: v1, origin/main".
List<GitRef> parseRefs(String d) {
  final out = <GitRef>[];
  for (final r in d.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty)) {
    if (r.startsWith('HEAD -> ')) {
      out.add(GitRef(r.substring(8), RefKind.head));
    } else if (r == 'HEAD') {
      out.add(const GitRef('HEAD', RefKind.head));
    } else if (r.startsWith('tag: ')) {
      out.add(GitRef(r.substring(5), RefKind.tag));
    } else {
      out.add(GitRef(r, r.contains('/') ? RefKind.remote : RefKind.branch));
    }
  }
  return out;
}

/// Salida de `git log --format=[gitLogFormat]`: un commit por línea. Las líneas rotas se saltean.
List<GitCommit> parseGitLog(String out) {
  final res = <GitCommit>[];
  for (final l in out.split('\n')) {
    final f = l.split('\x1f');
    if (f.length < 6 || f[0].trim().isEmpty) continue;
    res.add(
      GitCommit(
        hash: f[0].trim(),
        parents: f[1].trim().isEmpty ? const [] : f[1].trim().split(' '),
        author: f[2],
        time: int.tryParse(f[3]) ?? 0,
        refs: parseRefs(f[4]),
        subject: f.sublist(5).join('\x1f'),
      ),
    );
  }
  return res;
}

/// Tramo de una fila del grafo: de ([x0] carril, [y0]) a ([x1], [y1]), con y en {0 arriba, .5 el nodo, 1 abajo}.
class GraphSeg {
  const GraphSeg(this.x0, this.y0, this.x1, this.y1, this.color);
  final int x0, x1, color;
  final double y0, y1;

  @override
  bool operator ==(Object other) =>
      other is GraphSeg && other.x0 == x0 && other.y0 == y0 && other.x1 == x1 && other.y1 == y1 && other.color == color;
  @override
  int get hashCode => Object.hash(x0, y0, x1, y1, color);
  @override
  String toString() => '($x0,$y0→$x1,$y1 c$color)';
}

class GraphRow {
  const GraphRow(this.commit, this.col, this.color, this.segs, this.merge);
  final GitCommit commit;
  final int col; // carril del nodo
  final int color;
  final List<GraphSeg> segs;
  final bool merge; // más de un padre
}

/// Acomoda [commits] (hijos antes que padres, como sale de `git log --date-order`) en carriles.
/// Cada carril espera el hash de su próximo commit; los que no son el nodo pasan derecho, y los padres
/// que ya tienen carril (una unión) o uno nuevo (una bifurcación) salen en diagonal desde el nodo.
List<GraphRow> layoutGraph(List<GitCommit> commits) {
  final lanes = <String?>[];
  final colors = <int>[];
  var nextColor = 0;
  final rows = <GraphRow>[];

  int freeLane() {
    final i = lanes.indexOf(null);
    if (i >= 0) return i;
    lanes.add(null);
    colors.add(0);
    return lanes.length - 1;
  }

  for (final c in commits) {
    final ins = [
      for (var i = 0; i < lanes.length; i++)
        if (lanes[i] == c.hash) i,
    ];
    final int col, color;
    if (ins.isEmpty) {
      col = freeLane();
      color = colors[col] = nextColor++;
    } else {
      col = ins.first;
      color = colors[col];
    }
    final segs = <GraphSeg>[];
    for (var i = 0; i < lanes.length; i++) {
      if (lanes[i] != null && lanes[i] != c.hash) segs.add(GraphSeg(i, 0, i, 1, colors[i]));
    }
    for (final i in ins) {
      segs.add(GraphSeg(i, 0, col, .5, colors[i]));
      lanes[i] = null;
    }
    for (final (k, p) in c.parents.indexed) {
      final at = lanes.indexOf(p);
      if (at >= 0) {
        segs.add(GraphSeg(col, .5, at, 1, colors[at])); // unión con un carril que ya esperaba a ese padre
      } else if (k == 0) {
        lanes[col] = p;
        colors[col] = color;
        segs.add(GraphSeg(col, .5, col, 1, color));
      } else {
        final s = freeLane();
        lanes[s] = p;
        colors[s] = nextColor++;
        segs.add(GraphSeg(col, .5, s, 1, colors[s]));
      }
    }
    while (lanes.isNotEmpty && lanes.last == null) {
      lanes.removeLast();
      colors.removeLast();
    }
    rows.add(GraphRow(c, col, color, segs, c.parents.length > 1));
  }
  return rows;
}

/// Cantidad de carriles que usa el grafo (para el ancho de la columna).
int graphWidth(List<GraphRow> rows) =>
    rows.fold(1, (w, r) => max(w, r.segs.fold(r.col + 1, (m, s) => max(m, max(s.x0, s.x1) + 1))));

/// Pinta una fila del grafo: líneas sin suavizado (pixel) y el nodo; los merges llevan el nodo hueco.
class GraphPainter extends CustomPainter {
  const GraphPainter(this.row, this.lane, {required this.head});
  final GraphRow row;
  final double lane; // ancho de un carril
  final bool head;

  @override
  void paint(Canvas canvas, Size size) {
    double x(int l) => (l * lane + lane / 2).roundToDouble();
    Offset at(int l, double y) => Offset(x(l), (y * size.height).roundToDouble());
    for (final s in row.segs) {
      canvas.drawLine(
        at(s.x0, s.y0),
        at(s.x1, s.y1),
        Paint()
          ..color = Px.lane(s.color)
          ..strokeWidth = Px.unit
          ..isAntiAlias = false,
      );
    }
    final c = at(row.col, .5);
    final r = min(head ? 6.0 : 4.0, lane / 2 + 1); // con carriles angostos el nodo se achica
    final box = Rect.fromCenter(center: c, width: r * 2, height: r * 2);
    canvas.drawRect(
      box,
      Paint()
        ..color = Px.bg
        ..isAntiAlias = false,
    );
    canvas.drawRect(
      row.merge ? box.deflate(Px.unit) : box,
      Paint()
        ..color = head ? Px.accent : Px.lane(row.color)
        ..isAntiAlias = false,
    );
  }

  @override
  bool shouldRepaint(GraphPainter o) => o.row != row || o.lane != lane || o.head != head;
}


/// "hace 5 min", "hace 3 d"… de [time] (segundos desde 1970) respecto de [now].
String ago(int now, int time) {
  final s = now - time;
  if (time <= 0) return '';
  if (s < 60) return 'ahora';
  if (s < 3600) return 'hace ${s ~/ 60} min';
  if (s < 86400) return 'hace ${s ~/ 3600} h';
  if (s < 86400 * 30) return 'hace ${s ~/ 86400} d';
  if (s < 86400 * 365) return 'hace ${s ~/ (86400 * 30)} m';
  return 'hace ${s ~/ (86400 * 365)} a';
}

/// Hashes ya pusheados: los commits de una rama remota (origin/*) y todos sus ancestros que están en [commits].
/// Anda en una pasada porque los hijos vienen antes que los padres.
Set<String> pushedHashes(List<GitCommit> commits) {
  final pushed = <String>{};
  for (final c in commits) {
    if (c.refs.any((r) => r.kind == RefKind.remote)) pushed.add(c.hash);
    if (pushed.contains(c.hash)) pushed.addAll(c.parents);
  }
  return pushed;
}

/// Ancho de un carril para que [lanes] carriles entren en [maxWidth] sin pasar de [ideal] ni bajar de [min].
double laneWidth(int lanes, double maxWidth, {double ideal = 14, double min = 6}) =>
    (maxWidth / max(1, lanes)).clamp(min, ideal).toDouble();

/// Archivo del working tree según `git status -sb`: [code] son las dos letras de XY.
class StatusFile {
  const StatusFile(this.code, this.path);
  final String code;
  final String path;
  bool get untracked => code == '??';
  bool get staged => !untracked && code[0] != ' ';
  bool get modified => !untracked && code[1] != ' ';
}

class GitStatus {
  const GitStatus(this.branch, this.upstream, this.ahead, this.behind, this.files);
  final String branch;
  final String? upstream; // origin/main, o null si la rama no sigue a ninguna
  final int ahead, behind;
  final List<StatusFile> files;
  bool get clean => files.isEmpty;
}

/// Salida de `git status -sb`: "## main...origin/main [ahead 1, behind 2]" y un archivo por línea.
GitStatus parseStatus(String out) {
  var branch = '', ahead = 0, behind = 0;
  String? upstream;
  final files = <StatusFile>[];
  for (final l in out.split('\n')) {
    if (l.startsWith('## ')) {
      var h = l.substring(3);
      final br = RegExp(r' \[(.*)\]$').firstMatch(h);
      if (br != null) {
        h = h.substring(0, br.start);
        ahead = int.tryParse(RegExp(r'ahead (\d+)').firstMatch(br[1]!)?[1] ?? '') ?? 0;
        behind = int.tryParse(RegExp(r'behind (\d+)').firstMatch(br[1]!)?[1] ?? '') ?? 0;
      }
      final i = h.indexOf('...');
      branch = i < 0 ? h : h.substring(0, i);
      upstream = i < 0 ? null : h.substring(i + 3);
      if (branch.startsWith('No commits yet on ')) branch = branch.substring(18);
    } else if (l.length > 3) {
      files.add(StatusFile(l.substring(0, 2), l.substring(3)));
    }
  }
  return GitStatus(branch, upstream, ahead, behind, files);
}

/// Archivo tocado por un commit (`git show --numstat`); [add]/[del] son null en los binarios.
class FileStat {
  const FileStat(this.path, this.add, this.del);
  final String path;
  final int? add, del;
}

List<FileStat> parseNumstat(String out) => [
  for (final l in out.split('\n'))
    if (l.split('\t') case [final a, final d, ...final p] when p.isNotEmpty)
      FileStat(p.join('\t'), int.tryParse(a), int.tryParse(d)),
];

/// Detalle de un commit: encabezado más archivos.
class CommitDetail {
  const CommitDetail(this.hash, this.author, this.date, this.message, this.files);
  final String hash, author, date, message;
  final List<FileStat> files;
}

/// Salida de `show --numstat --format=%H%x1f%an%x1f%ad%x1f%B%x1e`.
CommitDetail parseCommitDetail(String out) {
  final i = out.indexOf('\x1e');
  final f = (i < 0 ? out : out.substring(0, i)).split('\x1f');
  return CommitDetail(
    f.isNotEmpty ? f[0].trim() : '',
    f.length > 1 ? f[1] : '',
    f.length > 2 ? f[2] : '',
    f.length > 3 ? f.sublist(3).join('\x1f').trim() : '',
    i < 0 ? const [] : parseNumstat(out.substring(i + 1)),
  );
}

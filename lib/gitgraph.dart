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
    final r = head ? 6.0 : 4.0;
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


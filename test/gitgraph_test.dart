import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/gitgraph.dart';

GitCommit c(String h, [List<String> p = const [], String refs = '']) =>
    GitCommit(hash: h, parents: p, author: 'a', time: 0, refs: parseRefs(refs), subject: 's$h');

void main() {
  test('parseRefs: HEAD, ramas, remotas y tags', () {
    final r = parseRefs('HEAD -> main, tag: v1, origin/main, dev');
    expect(r.map((x) => x.kind), [RefKind.head, RefKind.tag, RefKind.remote, RefKind.branch]);
    expect(r.map((x) => '$x'), ['HEAD→main', '#v1', 'origin/main', 'dev']);
    expect(parseRefs('HEAD').single.kind, RefKind.head);
    expect(parseRefs(''), isEmpty);
  });

  test('parseGitLog: campos por 0x1F, padres, asunto con separadores y líneas rotas', () {
    final out = 'aaa\x1fbbb ccc\x1fAna\x1f100\x1fHEAD -> main\x1fMerge x\n'
        'roto\n'
        'bbb\x1f\x1fLu\x1f90\x1f\x1fRaíz\n';
    final l = parseGitLog(out);
    expect(l.length, 2);
    expect(l[0].parents, ['bbb', 'ccc']);
    expect(l[0].refs.single.name, 'main');
    expect(l[1].parents, isEmpty);
    expect(l[1].subject, 'Raíz');
  });

  test('layoutGraph: historia lineal usa un solo carril', () {
    final rows = layoutGraph([c('c', ['b']), c('b', ['a']), c('a')]);
    expect(rows.map((r) => r.col), [0, 0, 0]);
    expect(graphWidth(rows), 1);
    expect(rows[1].segs, containsAll([const GraphSeg(0, 0, 0, .5, 0), const GraphSeg(0, .5, 0, 1, 0)]));
    expect(rows.last.segs.any((s) => s.y1 == 1), isFalse); // la raíz no sigue hacia abajo
  });

  test('layoutGraph: merge abre un carril y la bifurcación lo cierra', () {
    // m (merge de b y x) → b → a ; x → a
    final rows = layoutGraph([c('m', ['b', 'x']), c('b', ['a']), c('x', ['a']), c('a')]);
    expect(rows[0].merge, isTrue);
    expect(rows[0].segs, contains(isA<GraphSeg>().having((s) => s.x1, 'x1', 1)));
    expect(rows.map((r) => r.col), [0, 0, 1, 0]);
    // en b pasa derecho el carril 1 (espera a x)
    expect(rows[1].segs, contains(const GraphSeg(1, 0, 1, 1, 1)));
    // x vuelve al carril 0 en diagonal (la unión), y a llega solo por ese carril
    expect(rows[2].segs, contains(const GraphSeg(1, .5, 0, 1, 0)));
    expect(rows[3].segs.where((s) => s.y0 == 0).map((s) => s.x0), [0]);
    expect(graphWidth(rows), 2);
  });

  test('layoutGraph: dos ramas que no se tocan reparten carriles y colores', () {
    final rows = layoutGraph([c('a2', ['a1']), c('b2', ['b1']), c('a1'), c('b1')]);
    expect(rows.map((r) => r.col), [0, 1, 0, 1]);
    expect(rows[0].color, isNot(rows[1].color));
  });

  test('layoutGraph: un padre fuera de lo cargado deja el carril colgando sin romper', () {
    final rows = layoutGraph([c('b', ['zzz'])]);
    expect(rows.single.segs, [const GraphSeg(0, .5, 0, 1, 0)]);
  });
}

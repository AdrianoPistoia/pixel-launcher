import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/gitgraph.dart';

GitCommit c(String h, [List<String> p = const [], String refs = '']) =>
    GitCommit(hash: h, parents: p, author: 'a', time: 0, refs: parseRefs(refs), subject: 's$h');

void main() {
  gitHelpersTests();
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

void gitHelpersTests() {
  test('ago: unidades y casos borde', () {
    expect(ago(1000, 970), 'ahora');
    expect(ago(1000, 1000 - 300), 'hace 5 min');
    expect(ago(100000, 100000 - 7300), 'hace 2 h');
    expect(ago(1000000, 1000000 - 86400 * 3), 'hace 3 d');
    expect(ago(100000000, 100000000 - 86400 * 90), 'hace 3 m');
    expect(ago(100000000, 100000000 - 86400 * 800), 'hace 2 a');
    expect(ago(1000, 0), '');
  });

  test('pushedHashes: remotas y sus ancestros; lo de arriba queda local', () {
    final l = [
      c('c', ['b'], 'HEAD -> main'),
      c('b', ['a'], 'origin/main'),
      c('a'),
      c('x', ['a'], 'dev'),
    ];
    expect(pushedHashes(l), {'b', 'a'});
  });

  test('laneWidth: ideal con pocos carriles, achica con muchos y no baja del mínimo', () {
    expect(laneWidth(3, 120), 14);
    expect(laneWidth(12, 120), 10);
    expect(laneWidth(40, 120), 6);
  });

  test('parseStatus: rama, upstream, ahead/behind y archivos', () {
    final s = parseStatus('## main...origin/main [ahead 2, behind 1]\n M lib/a.dart\nM  b.dart\nMM c.dart\n?? n.txt');
    expect((s.branch, s.upstream, s.ahead, s.behind), ('main', 'origin/main', 2, 1));
    expect(s.files.length, 4);
    expect(s.files[0].modified && !s.files[0].staged, isTrue);
    expect(s.files[1].staged && !s.files[1].modified, isTrue);
    expect(s.files[2].staged && s.files[2].modified, isTrue);
    expect(s.files[3].untracked, isTrue);
    final t = parseStatus('## dev');
    expect((t.branch, t.upstream, t.clean), ('dev', null, true));
    expect(parseStatus('## No commits yet on main').branch, 'main');
    expect(parseStatus('## x...origin/x [gone]').upstream, 'origin/x');
  });

  test('parseCommitDetail y parseNumstat', () {
    final d = parseCommitDetail('abc\x1fAna\x1f2026-01-01 10:00:00 -0300\x1fAsunto\n\ncuerpo\x1e\n\n3\t1\tlib/a.dart\n-\t-\timg.png\n');
    expect((d.hash, d.author, d.message), ('abc', 'Ana', 'Asunto\n\ncuerpo'));
    expect(d.files.map((f) => (f.path, f.add, f.del)), [('lib/a.dart', 3, 1), ('img.png', null, null)]);
    expect(parseCommitDetail('abc').files, isEmpty);
  });
}

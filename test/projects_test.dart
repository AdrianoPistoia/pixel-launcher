// ignore_for_file: depend_on_referenced_packages
import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/claude.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:pixel_launcher/projects.dart';

void main() {
  late SessionProjects pr;
  setUp(() {
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    pr = SessionProjects();
  });

  test('subproyectos: rutas, profundidad y resolución por ruta o nombre único', () {
    final a = pr.create('A', const []);
    final b = pr.create('B', const [], parent: a);
    final c = pr.create('C', const [], parent: b);
    expect(pr.pathOf(pr.byId(c)!), 'A/B/C');
    expect(pr.depthOf(pr.byId(c)!), 2);
    expect(pr.resolve('a/b/c')!['id'], c);
    expect(pr.resolve('C')!['id'], c); // nombre único
    expect(pr.resolve('B/C')?['id'], isNull); // la ruta parte de la raíz
    expect(pr.children(null).map((p) => p['id']), [a]);
  });

  test('ensurePath crea lo que falta y no duplica', () {
    final id = pr.ensurePath('X/Y');
    expect(pr.pathOf(pr.byId(id)!), 'X/Y');
    expect(pr.ensurePath('x/y'), id);
    expect(pr.list.length, 2);
  });

  test('mover proyectos: sin ciclos, a la raíz y con el contenido', () {
    final a = pr.create('A', ['s1']);
    final b = pr.create('B', const [], parent: a);
    expect(pr.moveProject(a, b), isFalse); // adentro de su propio hijo
    expect(pr.moveProject(a, a), isFalse);
    expect(pr.moveProject(b, null), isTrue);
    expect(pr.moveProject(a, b), isTrue);
    expect(pr.pathOf(pr.byId(a)!), 'B/A');
    expect(pr.totalIn(pr.byId(b)!), 1); // la sesión de A cuenta en B
  });

  test('borrar un proyecto sube sus subproyectos un nivel', () {
    final a = pr.create('A', const []);
    final b = pr.create('B', const [], parent: a);
    final c = pr.create('C', const [], parent: b);
    pr.delete(b);
    expect(pr.parentOf(pr.byId(c)!), a);
  });

  test('nombres sin "/"', () {
    final a = pr.create('uno/dos', const []);
    expect(pr.byId(a)!['name'], 'uno-dos');
  });

  test('buscar comandos: contiene, sin barra ni mayúsculas, los que empiezan primero', () {
    const all = ['review', 'code-review', 'init', 'simplify'];
    expect(filterCommands(all, '/REV'), ['review', 'code-review']);
    expect(filterCommands(all, ''), all);
    expect(filterCommands(all, 'zzz'), isEmpty);
  });

  test('recientes: las últimas n tools, la más nueva primero', () {
    final events = <Map>[
      for (var i = 0; i < 20; i++)
        {
          'type': 'assistant',
          'message': {
            'content': [
              {'type': 'text', 'text': 'x'},
              {'type': 'tool_use', 'id': '$i', 'name': 'Read', 'input': {'file_path': 'f$i'}},
            ],
          },
        },
    ];
    final r = recentToolCalls(events);
    expect(r.length, 15);
    expect(r.first.input['file_path'], 'f19');
    expect(r.last.input['file_path'], 'f5');
  });

  test('organizar proyectos es libre; session_new sigue pidiendo permiso', () {
    for (final t in ['projects_get', 'project_new', 'project_move', 'session_move']) {
      expect(decide('mcp__launcher__$t', {}, '/p', turnApproved: false), Ask.allow);
    }
    expect(decide('mcp__launcher__session_new', {}, '/p', turnApproved: false), Ask.askEach);
  });
}

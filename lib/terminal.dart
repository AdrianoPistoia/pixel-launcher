import 'dart:io';
import 'dart:math';

import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'apps.dart';
import 'claude.dart';
import 'conversation.dart';
import 'files.dart';
import 'github.dart';
import 'install.dart';
import 'lang.dart';
import 'login.dart';
import 'markdown.dart';
import 'pad.dart';
import 'progress.dart';
import 'projects.dart';
import 'stt.dart';
import 'tabs.dart';
import 'tts.dart';
import 'ui.dart';
import 'utilities.dart';
import 'views.dart';

export 'markdown.dart' show mdBlocks, mdLine, MdText, MdCode, MdTable, MdHeading, MdQuote, MdRule;

// Pestaña TERMINAL (docs/terminal.md): Claude Code (chat), claude.ai / app oficial, y la búsqueda
// de apps de antes. La vista, la sesión y su carpeta se guardan en la config de la pestaña.

const terminalViews = {'buscar': 'buscar apps', 'chat': 'Claude Code', 'app': 'claude.ai'};

/// Pasa a la vista siguiente (Y o menú de la pestaña). Sin 'view' es el chat de Claude.
Future<void> nextTerminalView(int tab) {
  final keys = terminalViews.keys.toList();
  final now = keys.indexOf(tabStore.tabs[tab]['view'] as String? ?? 'chat');
  return tabStore.setConfig(tab, {'view': keys[(now + 1) % keys.length]});
}

const _claudeApp = 'com.anthropic.claude';

enum Msg { user, claude, tool, status, file, apk, grill, session }

/// Una línea del chat: tipo, texto y el detalle que se abre al tocarla (tools y avisos).
typedef Line = (Msg, String, String?);

/// Archivos que Claude escribió con Write y salieron bien (ruta tal cual, para pedirla al puente).
String? _writtenFile(Map b, Map? r) {
  if (b['name'] != 'Write' || r == null || r['is_error'] == true) return null;
  final input = b['input'];
  final p = input is Map ? input['file_path'] : null;
  return p is String && p.isNotEmpty ? p : null;
}

/// APK que un comando Bash dejó en el almacenamiento compartido (p. ej. `cp … /sdcard/Download/app.apk`)
/// y salió bien: se ofrece instalarlo con un toque.
String? _builtApk(Map b, Map? r) {
  if (b['name'] != 'Bash' || r == null || r['is_error'] == true) return null;
  final cmd = '${(b['input'] is Map ? (b['input'] as Map)['command'] : null) ?? ''}';
  final m = RegExp(r'((?:/sdcard|/storage/emulated/0)/[^\s\x27"]*\.apk)\b').allMatches(cmd).lastOrNull;
  if (m != null) return m[1];
  // `cp build/app.apk /sdcard/Download/`: el destino es la carpeta y el archivo conserva el nombre
  final c = RegExp(r'\bcp\s+(?:-\S+\s+)*\S*?([^/\s\x27"]+\.apk)\s+((?:/sdcard|/storage/emulated/0)/[^\s\x27";&|]*)').allMatches(cmd).lastOrNull;
  return c == null ? null : '${c[2]!.replaceFirst(RegExp(r'/+$'), '')}/${c[1]}';
}

/// Sesión que creó `session_new` y salió bien: (id, carpeta), para ofrecer ir a ella.
(String, String)? _createdSession(Map b, Map? r) {
  if (bareTool('${b['name']}') != 'session_new' || r == null || r['is_error'] == true) return null;
  final m = RegExp(r'\((/[^,)]*), id ([0-9a-f-]{36})\)').firstMatch(_plain(r['content']));
  return m == null ? null : (m[2]!, m[1]!);
}

/// ¿El texto nombra la skill grill-me (con guion, espacio o sin nada)?
bool isGrillMe(String t) => RegExp(r'grill[- ]?me', caseSensitive: false).hasMatch(t);

/// Preguntas numeradas (`1.` o `1)`) de un mensaje de Claude. Las líneas que siguen a una pregunta
/// (sangradas, o pegadas a ella) son parte de ella; una línea sin sangría después de un renglón
/// vacío es prosa y la cierra.
List<String> grillQuestions(String md) {
  final out = <StringBuffer>[];
  var open = false;
  var gap = false;
  for (final l in md.split('\n')) {
    final m = RegExp(r'^\s{0,3}(?:\d+[.)])\s+(.*)').firstMatch(l);
    if (m != null) {
      out.add(StringBuffer(m[1]!.trim()));
      open = true;
      gap = false;
    } else if (l.trim().isEmpty) {
      gap = true;
    } else if (open && !(gap && !l.startsWith(' '))) {
      out.last.write('\n${l.trim()}');
    } else {
      open = false;
    }
  }
  return [for (final q in out) q.toString().trim()];
}

/// El mensaje que se manda con las respuestas del grill-me: cada pregunta con su respuesta.
String grillReply(List<String> questions, List<String> answers) => [
  'Respuestas del grill-me:',
  for (final (i, q) in questions.indexed)
    '\n${i + 1}. ${q.split('\n').first}\n→ ${answers[i].trim().isEmpty ? '(sin respuesta)' : answers[i].trim()}',
].join('\n');

/// Qué mostrar de los eventos de stream-json de una sesión. Cada tool es una línea con su resultado
/// adentro: `~` corriendo, `>` bien, `!` error. Pensamientos, system y rate limits no se muestran.
List<Line> chatLines(List<Map> events, String cwd) {
  String rel(String s) => s.startsWith('$cwd/') ? s.substring(cwd.length + 1) : s;
  final results = {
    for (final ev in events)
      for (final b in blocksOf(ev))
        if (b['type'] == 'tool_result') '${b['tool_use_id']}': b,
  };
  // avisos que Claude Code mete como mensajes del usuario (p. ej. terminó una tarea en segundo plano)
  Line say(Msg who, String t) => who == Msg.user && t.startsWith('<')
      ? (
          Msg.status,
          '· ${RegExp(r'<summary>(.*?)</summary>', dotAll: true).firstMatch(t)?[1] ?? 'aviso de Claude Code'}',
          _plain(t),
        )
      : (who, t, null);
  // grill-me: se invocó la skill (o el usuario la escribió) y Claude arma una lista de preguntas
  // que todavía no se respondió (no hay mensaje mío después) → recuadro que abre el modal
  var armedAt = events.length; // primer evento que invoca grill-me
  var lastUser = -1; // último mensaje de texto del usuario
  for (final (i, ev) in events.indexed) {
    final blocks = blocksOf(ev);
    final c = (ev['message'] as Map?)?['content'];
    final skill = [
      for (final b in blocks)
        if (b['name'] == 'Skill') '${(b['input'] as Map?)?['skill']}',
    ];
    final mentions =
        (c is String && isGrillMe(c)) ||
        skill.any(isGrillMe) ||
        blocks.any((b) => b['type'] == 'text' && isGrillMe('${b['text']}'));
    if (mentions && i < armedAt) armedAt = i;
    if (ev['type'] == 'user' && !blocks.any((b) => b['type'] == 'tool_result')) lastUser = i;
  }
  final lines = [
    for (final (i, ev) in events.indexed)
      ...switch (ev['type']) {
        'user' || 'assistant' => () {
          final who = ev['type'] == 'user' ? Msg.user : Msg.claude;
          final c = (ev['message'] as Map?)?['content'];
          if (c is String) return [say(who, c)];
          return [
            for (final b in blocksOf(ev))
              if (b['type'] == 'text')
                if (who == Msg.claude && i >= armedAt && i > lastUser && grillQuestions('${b['text']}').length >= 2)
                  (Msg.grill, '${b['text']}', null)
                else
                  say(who, '${b['text']}')
              else if (b['type'] == 'tool_use') ...[
                _tool(b, results['${b['id']}'], rel),
                if (_writtenFile(b, results['${b['id']}']) case final f?) (Msg.file, f, '${b['id']}'),
                if (_builtApk(b, results['${b['id']}']) case final a?) (Msg.apk, a, '${b['id']}'),
                if (_createdSession(b, results['${b['id']}']) case final c?) (Msg.session, c.$1, c.$2),
              ],
          ];
        }(),
        'conv' => [(ev['user'] == true ? Msg.user : Msg.claude, '${ev['text']}', null)],
        'result' => [_result(ev)],
        'system' when ev['subtype'] == 'api_retry' => [
          (
            Msg.status,
            '· reintentando (${ev['error'] ?? 'error'}) ${ev['attempt'] ?? '?'}/${ev['max_retries'] ?? '?'}',
            null,
          ),
        ],
        _ => const <Line>[],
      },
  ];
  // un mismo APK recompilado varias veces: solo el último recuadro
  final lastApk = {
    for (final (i, l) in lines.indexed)
      if (l.$1 == Msg.apk) l.$2: i,
  };
  return [
    for (final (i, l) in lines.indexed)
      if (l.$1 != Msg.apk || lastApk[l.$2] == i) l,
  ];
}

/// Lista de tareas de Claude: el último TodoWrite de la sesión, [{content, status, activeForm}].
List<Map> latestTodos(List<Map> events) {
  for (final ev in events.reversed) {
    for (final b in blocksOf(ev).toList().reversed) {
      if (b['type'] != 'tool_use' || b['name'] != 'TodoWrite') continue;
      final input = b['input'];
      final todos = input is Map ? input['todos'] : null;
      if (todos is List) return todos.whereType<Map>().toList();
    }
  }
  return const [];
}

Line _tool(Map b, Map? r, String Function(String) rel) {
  final input = b['input'] is Map ? b['input'] as Map : const {};
  final mark = r == null ? '~' : (r['is_error'] == true ? '!' : '>');
  var out = r == null ? '(corriendo)' : _plain(r['content']);
  if (out.length > 6000) out = '…${out.substring(out.length - 6000)}'; // ponytail: solo la cola de salidas enormes
  // cada tool lleva un título con su objetivo, en su propia línea arriba de lo que hace: el `description`
  // de Claude o uno por defecto según la tool. Si el título es el genérico y no hay sobre qué, basta con él.
  final tool = bareTool('${b['name']}');
  final (why, own) = _title(tool, input);
  final target = rel(_target(input));
  final what = '$tool $target'.trim();
  return (
    Msg.tool,
    why.isEmpty ? '$mark $what' : (!own && target.isEmpty ? '$mark $why' : '$mark $why\n  $what'),
    '${[for (final e in input.entries) '${e.key}: ${e.value}'].join('\n')}\n\n── resultado ──\n$out',
  );
}

Line _result(Map ev) {
  final secs = (ev['duration_ms'] as num? ?? 0) / 1000;
  final cost = ev['total_cost_usd'] as num?;
  final what = ev['subtype'] == 'error_during_execution'
      ? 'detenido'
      : ev['is_error'] == true
      ? 'error'
      : 'listo';
  final denied = (ev['permission_denials'] as List?)?.length ?? 0;
  return (
    Msg.status,
    '— $what · ${secs.toStringAsFixed(1)} s${cost == null ? '' : ' · US\$ ${cost.toStringAsFixed(3)}'}'
        '${denied == 0 ? '' : ' · $denied sin permiso'}',
    null,
  );
}

/// Líneas útiles de un script: sin vacías, sin `#!` y sin comentarios `# …`.
Iterable<String> _code(String script) =>
    script.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty && !l.startsWith('#'));

/// Título por defecto de cada tool (cuando Claude no mandó `description`): para qué sirve, en pocas palabras.
const _toolTitles = {
  'Read': 'Leer archivo',
  'Edit': 'Editar archivo',
  'MultiEdit': 'Editar archivo',
  'Write': 'Crear archivo',
  'NotebookEdit': 'Editar notebook',
  'Glob': 'Buscar archivos',
  'Grep': 'Buscar en el código',
  'LS': 'Listar carpeta',
  'Bash': 'Ejecutar comando',
  'BashOutput': 'Leer salida de un comando',
  'KillShell': 'Frenar un comando',
  'WebFetch': 'Leer una página web',
  'WebSearch': 'Buscar en la web',
  'TodoWrite': 'Actualizar tareas',
  'Task': 'Delegar en un subagente',
  'ExitPlanMode': 'Terminar el plan',
  'android_shell': 'Comando de Android',
  'install_apk': 'Instalar app',
  'apps': 'Ver apps instaladas',
  'launch_app': 'Abrir app',
  'tabs_get': 'Ver pestañas',
  'tabs_set': 'Cambiar pestañas',
  'session_new': 'Crear sesión nueva',
  'projects_get': 'Ver proyectos',
  'project_new': 'Crear proyecto',
  'project_move': 'Mover proyecto',
  'session_move': 'Mover sesión',
};

/// Título de una tool: el objetivo que mandó Claude en `description`; si no, el de [_toolTitles].
(String title, bool own) _title(String tool, Object? input) {
  final d = input is Map ? input['description'] : null;
  if (d is String && d.trim().isNotEmpty) return (d.trim().split('\n').first, true);
  return (_toolTitles[tool] ?? '', false);
}

/// Sobre qué actúa una tool, en una línea: archivo, comando, patrón, dirección…
String _target(Object? input) {
  if (input is! Map) return '';
  for (final k in ['file_path', 'notebook_path', 'command', 'cmd', 'pattern', 'path', 'url', 'query', 'package']) {
    if (input[k] == null) continue;
    final v = '${input[k]}';
    // en scripts, la primera línea real (los comentarios ya son el título)
    return k == 'command' || k == 'cmd' ? _code(v).firstOrNull ?? v.split('\n').first : v.split('\n').first;
  }
  return '';
}

/// Texto de un tool_result (string o bloques), sin las etiquetas tipo `<tool_use_error>`.
String _plain(Object? content) =>
    (content is List ? content.map((b) => b is Map ? b['text'] ?? '' : '').join(' ') : '$content')
        .replaceAll(RegExp('<[^>]+>'), '')
        .trim();

class TerminalTab extends StatefulWidget {
  const TerminalTab(this.tab, {super.key});

  final int tab;

  @override
  State<TerminalTab> createState() => _TerminalTabState();
}

class _TerminalTabState extends State<TerminalTab> with TickerProviderStateMixin {
  // mientras se arrastra una sesión, las demás hacen sube-y-baja (giran sobre su centro) sin parar;
  // ease entra y sale suave: al soltar el vaivén se asienta solo en vez de cortarse
  late final wiggle = AnimationController(vsync: this, duration: const Duration(milliseconds: 700));
  late final ease = AnimationController(vsync: this, duration: const Duration(milliseconds: 180));
  String? dragId; // sesión que se está arrastrando
  String? hoverId; // fila sobre la que está el arrastre...
  int hoverZone = 0; // ...y zona: -1 borde de arriba (poner antes), 0 medio (agrupar), 1 borde de abajo (poner después)
  final _scrolls = <String, ScrollController>{}; // una por sesión: en vista dividida hay dos consolas
  final _seen = <String, int>{}; // eventos ya mostrados por sesión: si llegan más, baja al final
  bool todosOpen = true; // el panel de tareas del chat, desplegado o solo la barra
  bool showSteps = false; // los pasos de instalación con el puente andando (LOGIN…)
  // forma de la lista de sesiones: classic (la de siempre), compact (árbol de una línea) o board (por actividad)
  String treeMode = 'classic';
  String treeQuery = ''; // filtro de texto (compact y board)
  bool runOnly = false; // solo las que están corriendo
  final boardTags = <String>{}; // proyectos elegidos como filtro en board
  final _prefsTree = SharedPreferencesAsync();

  @override
  void initState() {
    super.initState();
    bridge.connect(); // sin arrancar nada: si el puente no está, se ve la lista de pasos
    _prefsTree.getString('tree_mode').then((m) {
      if (m != null && mounted) setState(() => treeMode = m);
    });
  }

  bool _topSet = false; // este build dejó botones arriba a la derecha
  String? _viewKey; // vista y sesiones del último build: si cambia, se borra el aviso

  @override
  void dispose() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (topActions.value?.$1 == widget.tab) topActions.value = null;
      bridge.say(null); // cambiar de pestaña también borra el aviso
    });
    for (final c in _scrolls.values) {
      c.dispose();
    }
    wiggle.dispose();
    ease.dispose();
    super.dispose();
  }

  void set(Map<String, dynamic> values) => tabStore.setConfig(widget.tab, values);

  Widget _hint(String text) => Text(
    text,
    style: Px.text.copyWith(fontSize: Px.sz(17), color: Px.dimText),
  );

  Widget _cwdLine(String cwd) => Text(
    cwd,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: Px.text.copyWith(fontSize: Px.sz(17), color: Px.dimText),
  );

  Widget get _viewHint => _hint('${padLabel(PadButton.view)} cambia de vista');

  /// Corre una acción de los pasos y muestra el error, si hay.
  Future<void> _run(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      bridge.say(e is PlatformException ? e.message ?? e.code : '$e');
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([tabStore, bridge, store, fileOpeners, projects]),
    builder: (context, _) {
      if (widget.tab >= tabStore.tabs.length) return const SizedBox();
      final c = tabStore.tabs[widget.tab];
      final session = c['session'] as String?;
      _topSet = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_topSet && topActions.value?.$1 == widget.tab) topActions.value = null;
      });
      // los avisos son del lugar donde nacieron: al cambiar de vista o de sesión se borran
      final viewKey = '${c['view']}|$session|${c['session2']}';
      if (_viewKey != null && _viewKey != viewKey && bridge.status != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => bridge.say(null));
      }
      _viewKey = viewKey;
      return Focus(
        skipTraversal: true, // solo escucha Y: que el D-pad no se detenga en este nodo
        onKeyEvent: (_, e) {
          if (e is! KeyDownEvent || e.logicalKey != padKey(PadButton.view)) return KeyEventResult.ignored;
          nextTerminalView(widget.tab);
          return KeyEventResult.handled;
        },
        child: Stack(
          children: [
            Positioned.fill(
              child: switch (c['view'] ?? 'chat') {
                'buscar' => const TerminalPage(),
                'app' => _app(c),
                _ when !bridge.connected || showSteps => _setup(),
                _ when session == null => _sessions(),
                _ when c['split'] == true && MediaQuery.orientationOf(context) == Orientation.landscape => _split(c),
                _ => _chat(session, c['cwd'] as String? ?? '/root'),
              },
            ),
            // barras de progreso de los procesos en curso: solo dentro de las sesiones
            if (bridge.connected && !showSteps && (c['view'] ?? 'chat') == 'chat') const Positioned.fill(child: ProgressDrawer()),
          ],
        ),
      );
    },
  );

  Widget _setup() {
    final steps = [
      bridge.connected
          ? (
              'RECONECTAR',
              'Vuelve a conectar el engine. Corta las sesiones; siguen con el próximo mensaje.',
              bridge.reconnect,
            )
          : (
              'CONECTAR',
              'Conecta con claude: hace falta el server propio (SYS) y claude instalado (el paso de abajo).',
              bridge.connectOwn,
            ),
      (
        'INSTALAR CLAUDE',
        'Baja claude (~330 MB) y las libs glibc a $pixelRoot, con verificación sha256. Una sola vez; necesita el server propio.',
        installer.start,
      ),
      (
        'LOGIN',
        'Abre el navegador para entrar con tu cuenta de Claude y te pide pegar el código que muestra.',
        () async => bridge.say(await claudeLogin(context)),
      ),
      ('LOGOUT', 'Cierra la sesión de Claude en este teléfono.', () async => bridge.say(await claudeLogout())),
      (
        'GITHUB: CONECTAR',
        'Abre GitHub en la página que crea el token con los permisos justos; lo pegás acá y queda guardado para git y Claude.',
        () async => bridge.say(await githubConnect(context)),
      ),
      ('GITHUB: DESCONECTAR', 'Borra el token guardado en este teléfono.', () async => bridge.say(await githubDisconnect())),
      (
        'PROCESOS FANTASMA',
        'Apaga el límite de procesos de Android 12+ (si no, corta las sesiones largas). '
            'Necesita el server propio andando (SYS > SHELL PROPIO).',
        () async {
          final st = await shellStatus();
          if (st?['backend'] != 'server') {
            return bridge.say('Primero arrancá el server propio en SYS > SHELL PROPIO.');
          }
          // Android 13+: el ajuste; Android 12: el límite (GMS lo puede pisar al rato)
          final r = await runShell(
            'settings put global settings_enable_monitor_phantom_procs false; '
            'device_config put activity_manager max_phantom_processes 2147483647',
          );
          bridge.say(r?['code'] == 0 ? 'Límite de procesos fantasma apagado.' : 'Falló: ${r?['err']}');
        },
      ),
    ];
    return ListView(
      padding: const EdgeInsets.only(right: Px.unit * 2, bottom: Px.unit * 2),
      children: [
        if (bridge.connected) ...[
          PixelTile(label: '< VOLVER', onTap: () => setState(() => showSteps = false)),
          const SizedBox(height: 8),
        ],
        _hint('Hace falta el server propio andando (SYS > SHELL PROPIO).'),
        for (final (i, (label, about, action)) in steps.indexed) ...[
          const SizedBox(height: 8),
          PixelTile(autofocus: i == 0, label: label, onTap: () => _run(action)),
          _hint(about),
        ],
        const SizedBox(height: 8),
        ListenableBuilder(
          listenable: installer,
          builder: (_, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (installer.stage.isNotEmpty) Text(installer.stage, style: Px.text.copyWith(color: Px.accent)),
              if (installer.progress != null) ...[
                const SizedBox(height: 4),
                Container(
                  height: 8,
                  decoration: Px.box(),
                  alignment: Alignment.centerLeft,
                  child: FractionallySizedBox(
                    widthFactor: installer.progress!.clamp(0.0, 1.0),
                    child: Container(color: Px.accent),
                  ),
                ),
              ],
              if (installer.error != null) Text(installer.error!, style: Px.text.copyWith(color: Px.accent)),
            ],
          ),
        ),
        if (bridge.status != null) ToastTile(bridge.status!),
      ],
    );
  }

  static const _todoStatus = {'completed': 'hecha', 'in_progress': 'en curso', 'pending': 'pendiente'};

  /// Tareas de Claude (TodoWrite): barra de avance y pasos en línea de tiempo; tocar uno abre su detalle.
  Widget _todos(List<Map> todos) {
    final done = todos.where((t) => t['status'] == 'completed').length;
    return Container(
      margin: const EdgeInsets.only(bottom: 8, right: Px.unit * 2),
      padding: const EdgeInsets.all(8),
      decoration: Px.box(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PixelTile(
            label: 'TAREAS $done/${todos.length} ${todosOpen ? '-' : '+'}',
            onTap: () => setState(() => todosOpen = !todosOpen),
          ),
          const SizedBox(height: 6),
          Container(
            height: 16,
            padding: const EdgeInsets.all(Px.unit),
            decoration: BoxDecoration(
              border: Border.all(color: Px.dim, width: Px.unit * 2),
            ),
            child: Align(
              alignment: Alignment.centerLeft,
              child: FractionallySizedBox(
                widthFactor: done / todos.length,
                heightFactor: 1,
                child: ColoredBox(color: Px.accent),
              ),
            ),
          ),
          if (todosOpen) ...[
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final (i, t) in todos.indexed)
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(
                            width: 22,
                            child: Column(
                              children: [
                                Container(
                                  width: 14,
                                  height: 14,
                                  margin: const EdgeInsets.only(top: 6),
                                  decoration: BoxDecoration(
                                    color: t['status'] == 'completed' ? Px.accent : Px.bg,
                                    border: Border.all(
                                      color: switch (t['status']) {
                                        'completed' => Px.accent,
                                        'in_progress' => Px.hi,
                                        _ => Px.dim,
                                      },
                                      width: Px.unit * 2,
                                    ),
                                  ),
                                ),
                                if (i < todos.length - 1)
                                  Expanded(
                                    child: Container(
                                      width: Px.unit * 2,
                                      color: t['status'] == 'completed' ? Px.accent : Px.dim,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: PixelTile(
                                maxLines: 2,
                                selected: t['status'] == 'in_progress',
                                label:
                                    '${t['status'] == 'in_progress' ? (t['activeForm'] ?? t['content']) : t['content']}',
                                onTap: () => _todoDetail(i, todos),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _todoDetail(int i, List<Map> todos) {
    final t = todos[i];
    showPixelDialog<void>(
      context,
      'Tarea ${i + 1} de ${todos.length}',
      (c) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('${t['content']}', style: Px.text),
          const SizedBox(height: 8),
          _hint('Estado: ${_todoStatus[t['status']] ?? t['status']}'),
          if (t['activeForm'] != null && t['activeForm'] != t['content']) _hint('Mientras corre: ${t['activeForm']}'),
          const SizedBox(height: 8),
          PixelTile(autofocus: true, label: 'OK', onTap: () => Navigator.pop(c)),
        ],
      ),
    );
  }

  /// Uso del plan: 5 horas, semanal y Fable. Claude Code informa el límite (`rate_limit_event`) mientras
  /// trabaja, así que se muestra lo último que llegó; se actualiza solo si Claude responde con el diálogo abierto.
  void _usage() => showPixelDialog<void>(
    context,
    'Uso del plan',
    (c) => ListenableBuilder(
      listenable: bridge,
      builder: (c, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (name, key) in const [
            ('Últimas 5 horas', 'five_hour'),
            ('Semanal', 'seven_day'),
            ('Fable', 'fable'),
          ])
            _usageRow(name, usageOf(bridge.usage, key)),
          _hint('Datos reales de tu plan: se actualizan en cada respuesta de Claude y se guardan en el puente.'),
          const SizedBox(height: 8),
          PixelTile(autofocus: true, label: 'CERRAR', onTap: () => Navigator.pop(c)),
        ],
      ),
    ),
  );

  static const _lupa = ['..####..', '.#....#.', '#......#', '#......#', '.#....#.', '..####..', '.....###', '......##'];
  static const _mic = ['..###...', '..###...', '#.###.#.', '#.###.#.', '.#####..', '..###...', '...#....', '..###...'];

  /// Comandos y skills: un buscador con su lupa y RECIENTES (las últimas 15 tools de la sesión).
  /// Elegir uno lo pone en el mensaje.
  Future<void> _commands(BuildContext ctx, TextEditingController input, String id) {
    final search = TextEditingController();
    var query = '', recents = false;
    void put(String text) {
      input.text = text;
      input.selection = TextSelection.collapsed(offset: text.length);
    }

    return showPixelDialog<void>(
      ctx,
      'Comandos y skills',
      (c) => StatefulBuilder(
        builder: (c, setLocal) {
          final shown = filterCommands(bridge.commands, query);
          final calls = recentToolCalls([for (final e in bridge.events[id] ?? const []) e]);
          Widget item(String label, String text) => Padding(
            padding: const EdgeInsets.only(top: 4),
            child: PixelTile(
              label: label,
              onTap: () {
                Navigator.pop(c);
                put(text);
              },
            ),
          );
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: search,
                      style: Px.text,
                      decoration: Px.input('buscar comando...'),
                      textInputAction: TextInputAction.search,
                      onChanged: (v) => setLocal(() {
                        query = v;
                        recents = false;
                      }),
                      onSubmitted: (v) => setLocal(() {
                        query = v;
                        recents = false;
                      }),
                    ),
                  ),
                  const SizedBox(width: 4),
                  PixelTile(
                    label: '',
                    leading: const PixelGlyph(_lupa),
                    onTap: () => setLocal(() {
                      query = search.text;
                      recents = false;
                    }),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              PixelTile(
                label: recents ? 'VER COMANDOS' : 'RECIENTES',
                selected: recents,
                onTap: () => setLocal(() => recents = !recents),
              ),
              if (recents) ...[
                if (calls.isEmpty) _hint('Esta sesión todavía no llamó a ninguna tool'),
                for (final (:name, :input) in calls)
                  item('${bareTool(name)} · ${_title(name, input).$1}\n${_target(input)}'.trimRight(), bareTool(name)),
              ] else ...[
                if (bridge.commands.isEmpty) _hint('Todavía no hay lista: mandá un mensaje y volvé a abrir'),
                if (bridge.commands.isNotEmpty && shown.isEmpty) _hint('Ningún comando coincide'),
                for (final cmd in shown) item('/$cmd', '/$cmd '),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _usageRow(String name, Map<String, dynamic>? info) {
    final pct = info == null ? null : usagePct(info);
    final reset = info == null ? null : usageReset(info, DateTime.now());
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(name, style: Px.text)),
              Text(
                info == null ? 'sin datos' : (pct == null ? '${info['status'] ?? '?'}' : '${pct.round()}%'),
                style: Px.text.copyWith(color: Px.accent),
              ),
            ],
          ),
          if (pct != null)
            Container(
              height: 16,
              margin: const EdgeInsets.symmetric(vertical: 4),
              padding: const EdgeInsets.all(Px.unit),
              decoration: BoxDecoration(
                border: Border.all(color: Px.dim, width: Px.unit * 2),
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                  widthFactor: pct / 100,
                  heightFactor: 1,
                  child: ColoredBox(color: pct > 85 ? Colors.redAccent : (pct > 60 ? Colors.amber : Px.accent)),
                ),
              ),
            ),
          if (reset != null) _hint('se reinicia $reset'),
        ],
      ),
    );
  }

  /// Mensaje para Claude: caja grande de varias líneas, con ADJUNTAR (archivos, fotos, capturas, PDFs).
  /// Los adjuntos quedan en `bridge.drafts[id]`. Devuelve el texto, o null si se cancela.
  Future<String?> _compose(String id) async {
    final input = TextEditingController(text: bridge.textDrafts[id] ?? '');
    final files = bridge.drafts[id] ??= [];
    final sent = await _composeDialog(id, input, files);
    stt.cancel(); // si se cerró grabando, se descarta
    // tocar afuera o volver no pierde lo escrito: queda de borrador para la próxima vez
    if (sent == null) {
      input.text.trim().isEmpty ? bridge.textDrafts.remove(id) : bridge.textDrafts[id] = input.text;
    } else {
      bridge.textDrafts.remove(id);
    }
    // el TextField sigue en el árbol mientras el diálogo hace su animación de salida: liberar el
    // controlador acá mismo rompe asserts del framework. Se libera cuando ya terminó.
    Future<void>.delayed(const Duration(seconds: 1), input.dispose);
    return sent;
  }

  Future<String?> _composeDialog(String id, TextEditingController input, List<Attachment> files) {
    return showPixelDialog<String>(
      context,
      'Mensaje para Claude',
      (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: input,
              autofocus: true,
              style: Px.text,
              decoration: Px.input('escribí acá...'),
              keyboardType: TextInputType.multiline,
              textInputAction: TextInputAction.newline,
              minLines: 8,
              maxLines: 14,
            ),
            for (final f in files)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: PixelTile(
                  label: '${f.name} (${_size(f.size)}) · QUITAR',
                  onTap: () {
                    File(f.path).delete().ignore();
                    setLocal(() => files.remove(f));
                  },
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                PixelTile(label: '/ COMANDOS', onTap: () => _commands(ctx, input, id)),
                PixelTile(
                  label: tabStore.tabs[widget.tab]['voice'] == true ? 'VOZ: SÍ' : 'VOZ: NO',
                  selected: tabStore.tabs[widget.tab]['voice'] == true,
                  onTap: () async {
                    final on = tabStore.tabs[widget.tab]['voice'] == true;
                    if (on) tts.stop();
                    await tabStore.setConfig(widget.tab, {'voice': !on});
                    setLocal(() {});
                  },
                ),
                PixelTile(
                  label: 'ADJUNTAR',
                  onTap: () async {
                    final picked = await pickAttachments();
                    setLocal(() => files.addAll(picked));
                  },
                ),
                ListenableBuilder(
                  listenable: stt,
                  builder: (_, _) => PixelTile(
                    leading: const PixelGlyph(_mic, size: Px.icon * 0.75),
                    label: switch (stt.state) {
                      SttState.idle => 'HABLAR',
                      SttState.listening => stt.heard ? 'ESCUCHANDO ${'|' * (1 + (stt.level * 6).round())} · CORTAR' : 'ESCUCHANDO... · CORTAR',
                      SttState.transcribing => 'TRANSCRIBIENDO...',
                    },
                    selected: stt.state == SttState.listening,
                    pulse: stt.state != SttState.idle,
                    onTap: () => _dictate(ctx, input),
                  ),
                ),
                ListenableBuilder(
                  listenable: stt,
                  builder: (_, _) => PixelTile(
                    leading: const PixelGlyph(_mic, size: Px.icon * 0.75),
                    label: stt.streaming
                        ? 'EN VIVO ${stt.heard ? '|' * (1 + (stt.level * 6).round()) : '...'}${stt.pending > 0 ? ' (${stt.pending})' : ''} · CORTAR'
                        : 'EN VIVO',
                    selected: stt.streaming,
                    pulse: stt.streaming,
                    onTap: () => _dictateLive(ctx, input),
                  ),
                ),
                PixelTile(label: 'ENVIAR', onTap: () => Navigator.pop(ctx, input.text)),
              ],
            ),
            ListenableBuilder(
              listenable: stt,
              builder: (_, _) => stt.last == null
                  ? const SizedBox.shrink()
                  : Padding(padding: const EdgeInsets.only(top: 4), child: Text(stt.last!, style: Px.text.copyWith(color: Px.dim))),
            ),
          ],
        ),
      ),
    );
  }

  /// Micrófono de la caja de mensajes: un toque graba, un segundo toque (o el silencio) corta y transcribe;
  /// el texto se inserta en el cursor. El idioma sale de SYS (`replyLang`), ver `stt.dart`.
  Future<void> _dictate(BuildContext ctx, TextEditingController input) async {
    if (stt.state == SttState.listening) return stt.endNow();
    if (stt.state != SttState.idle) return;
    final err = await stt.start();
    if (err != null) return;
    final text = await stt.finish();
    if (!ctx.mounted || text.isEmpty) return;
    final v = input.value;
    final s = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    final pre = v.text.substring(0, s.start), post = v.text.substring(s.end);
    final sep = pre.isEmpty || pre.endsWith(' ') || pre.endsWith('\n') ? '' : ' ';
    input.value = TextEditingValue(
      text: '$pre$sep$text$post',
      selection: TextSelection.collapsed(offset: pre.length + sep.length + text.length),
    );
  }

  /// Modo conversacional: la charla se ve en esta misma consola (líneas `conv`). Hablás, el orquestador contesta en voz
  /// alta y delega el trabajo a esta sesión. El tile de estado de abajo la termina.
  Future<void> _converse(String id, String cwd) async {
    final err = await conversation.start(id, cwd);
    if (err != null && mounted) {
      await showPixelDialog<void>(context, 'No se pudo escuchar', (ctx) => Text(err, style: Px.text));
    }
  }

  /// Dictado en vivo: sigue escuchando y agrega cada trozo (por pausa) al texto apenas se transcribe. Otro toque corta.
  Future<void> _dictateLive(BuildContext ctx, TextEditingController input) async {
    if (stt.streaming) return stt.stopStream();
    if (stt.state != SttState.idle) return;
    final sub = stt.chunks.listen((t) {
      if (!ctx.mounted || t.isEmpty) return;
      final v = input.text;
      input.value = TextEditingValue(
        text: v.isEmpty || v.endsWith(' ') || v.endsWith('\n') ? '$v$t' : '$v $t',
      );
      input.selection = TextSelection.collapsed(offset: input.text.length);
    });
    if (await stt.startStream() != null) return sub.cancel();
    while (stt.streaming && ctx.mounted) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    await sub.cancel();
  }

  static String _size(int b) => b >= 1 << 20 ? '${(b / (1 << 20)).toStringAsFixed(1)} MB' : '${(b / 1024).ceil()} KB';

  Future<void> _newSession({String? project}) async {
    final input = TextEditingController(text: '/root');
    var skip = bridge.skipDefault; // pretildado si SYS lo dice
    final ok = await showPixelDialog<bool>(
      context,
      'Carpeta de la sesión',
      (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: input,
              autofocus: true,
              style: Px.text,
              decoration: Px.input('/root'),
              onSubmitted: (_) => Navigator.pop(ctx, true),
            ),
            const SizedBox(height: 8),
            PixelTile(
              label: skip ? '[X] SIN PERMISOS (--dangerously-skip-permissions)' : '[ ] SIN PERMISOS (--dangerously-skip-permissions)',
              selected: skip,
              maxLines: null,
              onTap: () => setLocal(() => skip = !skip),
            ),
            const SizedBox(height: 8),
            PixelTile(label: 'OK', onTap: () => Navigator.pop(ctx, true)),
          ],
        ),
      ),
    );
    final cwd = input.text.trim();
    // el TextField sigue en el árbol durante la animación de salida del diálogo: se libera cuando ya terminó
    Future<void>.delayed(const Duration(seconds: 1), input.dispose);
    if (ok != true || cwd.isEmpty) return;
    final id = uuid4();
    bridge.skipPerms[id] = skip;
    if (project != null) projects.add(project, id);
    set({'session': id, 'cwd': cwd});
  }

  /// id = empieza a arrastrar esa sesión; null = soltó (se llama desde varios lados, es idempotente).
  void _drag(String? id) {
    if (!mounted || dragId == id) return;
    setState(() {
      dragId = id;
      hoverId = null;
    });
    if (id != null) {
      wiggle.repeat();
      ease.forward();
    } else {
      ease.reverse().whenComplete(() {
        if (dragId == null) wiggle.stop();
      });
    }
  }

  String _titleOf(String id) {
    final s = bridge.sessions.where((s) => s['id'] == id).firstOrNull;
    return '${s?['title'] ?? '(sin título)'}';
  }

  /// Pide el nombre y crea un proyecto con esas sesiones.
  Future<void> _newProject(List<String> ids, {String? parent}) async {
    final name = (await askText(
      context,
      parent == null ? 'Nombre del proyecto' : 'Nombre del subproyecto',
      initial: 'Proyecto',
    ))?.trim();
    if (name == null || name.isEmpty) return;
    projects.create(name, ids, parent: parent);
  }

  /// Menú para elegir adentro de qué proyecto va [id] (la raíz incluida). Salta [id] y lo que tiene adentro.
  void _moveProjectMenu(Map<String, dynamic> p) {
    final id = p['id'] as String;
    showPixelMenu(context, 'Mover "${p['name']}" a…', [
      if (projects.parentOf(p) != null) ('Raíz (sin proyecto padre)', () => projects.moveProject(id, null)),
      for (final q in projects.list)
        if (!projects.isUnder(q['id'] as String, id) && projects.parentOf(p) != q['id'])
          ('Adentro de "${projects.pathOf(q)}"', () => projects.moveProject(id, q['id'] as String)),
      ('Cancelar', () {}),
    ]);
  }

  /// Soltar [dragged] sobre la sesión [target]: si está en un proyecto se suma a él, si no se arma uno.
  void _dropOnSession(String dragged, String target) {
    final p = projects.of(target);
    if (p != null) {
      projects.add(p['id'] as String, dragged);
    } else {
      _newProject([target, dragged]);
    }
  }

  /// Árbol de proyectos como un explorador de archivos: cada proyecto sangrado bajo su padre.
  /// Tocar uno lo elige ([current] va marcado y no se puede elegir de nuevo).
  void _folderPicker(String title, {Map<String, dynamic>? current, required void Function(String project) onPick}) {
    final rows = <Widget>[];
    void walk(String? parent, int depth) {
      for (final p in projects.children(parent)) {
        final here = p == current;
        rows.add(
          Builder(
            builder: (ctx) => Padding(
              padding: EdgeInsets.only(left: 16.0 * depth, top: 4),
              child: PixelTile(
                label:
                    '${projects.children(p['id'] as String).isEmpty ? '▪' : '▾'} ${p['name']}${here ? '  (acá)' : ''}',
                selected: here,
                maxLines: null,
                onTap: here
                    ? null
                    : () {
                        Navigator.pop(ctx);
                        onPick(p['id'] as String);
                      },
              ),
            ),
          ),
        );
        walk(p['id'] as String, depth + 1);
      }
    }

    walk(null, 0);
    showPixelDialog<void>(
      context,
      title,
      (ctx) => rows.isEmpty
          ? Text('Todavía no hay proyectos.', style: Px.text.copyWith(color: Px.dimText))
          : Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: rows),
    );
  }

  void _sessionMenu(Map<String, dynamic> s) {
    final id = s['id'] as String;
    final inProject = projects.of(id);
    showPixelMenu(context, 'Sesión', [
      if (inProject != null) ('Sacar de "${inProject['name']}"', () => projects.remove(id)),
      ('Mover a…', () => _folderPicker('Mover sesión a…', current: inProject, onPick: (p) => projects.add(p, id))),
      ('Nuevo proyecto con esta sesión', () => _newProject([id])),
      (
        'Renombrar sesión',
        () async {
          final name = await askText(
            context,
            'Título de la sesión (vacío = automático)',
            initial: '${s['title'] ?? ''}',
          );
          if (name != null) bridge.rename(id, name.trim());
        },
      ),
      ('Terminar proceso', () => bridge.close(id)),
      (
        'Borrar sesión',
        () => showPixelMenu(context, '¿Borrar "${s['title'] ?? '(sin título)'}"? No se puede deshacer', [
          ('Cancelar', () {}),
          (
            'Sí, borrar',
            () {
              projects.remove(id);
              bridge.delete(id);
            },
          ),
        ]),
      ),
    ]);
  }

  void _projectMenu(Map<String, dynamic> p) {
    final id = p['id'] as String;
    showPixelMenu(context, 'Proyecto "${p['name']}"', [
      ('Nueva sesión adentro', () => _newSession(project: id)),
      ('Nuevo subproyecto adentro', () => _newProject(const [], parent: id)),
      ('Mover a otro proyecto', () => _moveProjectMenu(p)),
      (
        'Renombrar',
        () async {
          final name = (await askText(context, 'Nombre del proyecto', initial: '${p['name']}'))?.trim();
          if (name != null && name.isNotEmpty) projects.rename(id, name);
        },
      ),
      (
        'Borrar proyecto',
        () => showPixelMenu(
          context,
          '¿Borrar "${p['name']}"? Las sesiones no se borran, quedan sueltas; los subproyectos suben un nivel',
          [('Cancelar', () {}), ('Sí, borrar proyecto', () => projects.delete(id))],
        ),
      ),
    ]);
  }

  static const _folder = [
    '........',
    '.###....',
    '########',
    '#......#',
    '#......#',
    '#......#',
    '########',
    '........',
  ];

  /// Sube-y-baja: rotación rígida sobre el centro (un lado menor sube y el otro baja), ±1,6°.
  /// Filas vecinas en contrafase. Siempre envuelve (sin cambiar el árbol: si no, el Draggable se
  /// recrea al empezar el arrastre). [i] < 0 = la fila arrastrada, quieta.
  Widget _skewed(Widget child, int i) => AnimatedBuilder(
    animation: Listenable.merge([wiggle, ease]),
    builder: (_, c) => ease.value == 0 || i < 0
        ? c!
        : Transform.rotate(
            angle:
                sin(wiggle.value * 2 * pi + (i.isEven ? 0 : pi)) *
                1.6 *
                pi /
                180 *
                Curves.easeOut.transform(ease.value),
            child: c,
          ),
    child: child,
  );

  Widget _projectHeader(Map<String, dynamic> p, int i, int count, int depth) {
    final id = p['id'] as String;
    final open = p['open'] == true;
    return DragTarget<String>(
      onWillAcceptWithDetails: (d) => !projects.idsOf(p).contains(d.data),
      onAcceptWithDetails: (d) => projects.add(id, d.data),
      builder: (_, over, _) => _skewed(
        Padding(
          padding: EdgeInsets.only(top: 4, left: Px.unit * 4 * depth),
          child: PixelTile(
            leading: const PixelGlyph(_folder, size: Px.icon * 0.75),
            label: '${p['name']} ($count) ${open ? 'v' : '>'}',
            selected: over.isNotEmpty,
            onTap: () => projects.toggle(id),
            onLongPress: () => _projectMenu(p),
          ),
        ),
        i,
      ),
    );
  }

  List<Map<String, dynamic>> _loose() {
    final grouped = {for (final p in projects.list) ...projects.idsOf(p)};
    return projects.ordered([
      for (final s in bridge.sessions)
        if (!grouped.contains(s['id'])) s,
    ]);
  }

  /// Fila de una sesión: mantener apretado y mover = arrastrar. Sobre el medio de otra sesión arma
  /// proyecto (o se suma al suyo); sobre su borde de arriba/abajo la acomoda antes/después sin agrupar.
  /// El menú es el botón `...` de la derecha (o el botón de menú del mando).
  Widget _sessionRow(Map<String, dynamic> s, int i, {int depth = 0}) {
    final id = s['id'] as String;
    final tile = PixelTile(
      maxLines: 2,
      label: '${s['running'] == true ? '* ' : ''}${s['title'] ?? '(sin título)'}\n${s['cwd']}',
      onTap: () => set({'session': id, 'cwd': s['cwd']}),
      onMenu: () => _sessionMenu(s),
    );
    return Padding(
      key: ValueKey(id), // que la fila no se recree si cambia de lugar (perdería el arrastre)
      padding: EdgeInsets.only(top: 4, left: Px.unit * 4 * depth),
      child: LayoutBuilder(
        builder: (context, box) => DragTarget<String>(
          onWillAcceptWithDetails: (d) => d.data != id,
          onMove: (d) {
            final rb = context.findRenderObject() as RenderBox;
            // el centro de la fila arrastrada (la del feedback mide más o menos lo mismo)
            final y = rb.globalToLocal(Offset(0, d.offset.dy + rb.size.height / 2)).dy / rb.size.height;
            final z = y < 0.3 ? -1 : (y > 0.7 ? 1 : 0);
            if (hoverId != id || hoverZone != z) {
              setState(() {
                hoverId = id;
                hoverZone = z;
              });
            }
          },
          onLeave: (_) {
            if (hoverId == id) setState(() => hoverId = null);
          },
          onAcceptWithDetails: (d) {
            final z = hoverId == id ? hoverZone : 0;
            hoverId = null;
            if (z == 0) {
              _dropOnSession(d.data, id);
            } else {
              projects.move(d.data, id, after: z > 0, loose: [for (final l in _loose()) l['id'] as String]);
            }
          },
          builder: (_, over, _) {
            final zone = over.isNotEmpty && hoverId == id ? hoverZone : 0;
            final grouping = over.isNotEmpty && zone == 0;
            final shown = grouping
                ? PixelTile(maxLines: 2, selected: true, label: 'Soltar acá: agrupar con esta sesión\n${_titleOf(id)}')
                : tile;
            return _skewed(
              Row(
                children: [
                  Expanded(
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        LongPressDraggable<String>(
                          data: id,
                          delay: const Duration(milliseconds: 300),
                          hapticFeedbackOnStart: true,
                          onDragStarted: () => _drag(id),
                          onDragEnd: (_) => _drag(null),
                          feedback: Material(
                            type: MaterialType.transparency,
                            child: SizedBox(
                              width: box.maxWidth - 48, // sin el botón del menú
                              child: Transform.rotate(
                                angle: -0.03,
                                child: PixelTile(
                                  maxLines: 2,
                                  selected: true,
                                  label: '${s['title'] ?? '(sin título)'}\n${s['cwd']}',
                                ),
                              ),
                            ),
                          ),
                          childWhenDragging: Opacity(opacity: 0.3, child: tile),
                          child: shown,
                        ),
                        // línea de inserción: antes / después de esta fila
                        if (zone != 0)
                          Positioned(
                            left: 0,
                            right: 0,
                            top: zone < 0 ? -3 : null,
                            bottom: zone > 0 ? -3 : null,
                            height: 4,
                            child: IgnorePointer(child: ColoredBox(color: Px.accent)),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  // el menú, aparte del arrastre: mantener apretado la fila ya es arrastrar
                  PixelTile(label: '...', onTap: () => _sessionMenu(s)),
                ],
              ),
              dragId == id ? -1 : i,
            );
          },
        ),
      ),
    );
  }

  /// Un proyecto con sus sesiones y, recursivo, sus subproyectos (sangrados según la profundidad).
  /// [next] da el índice de cada fila (el vaivén alterna según él).
  List<Widget> _projectTree(
    Map<String, dynamic> p,
    Map<String, Map<String, dynamic>> byId,
    int depth,
    int Function() next,
  ) {
    final count = projects.idsOf(p).where(byId.containsKey).length;
    return [
      _projectHeader(p, next(), count, depth - 1),
      if (p['open'] == true) ...[
        for (final id in projects.idsOf(p))
          if (byId[id] != null) _sessionRow(byId[id]!, next(), depth: depth),
        for (final c in projects.children(p['id'] as String)) ..._projectTree(c, byId, depth + 1, next),
      ],
    ];
  }

  // ---- formas alternativas de la lista de sesiones -------------------------------------------

  void _setTreeMode(String m) {
    setState(() => treeMode = m);
    _prefsTree.setString('tree_mode', m);
  }

  bool _matchSession(Map<String, dynamic> s) {
    if (runOnly && s['running'] != true) return false;
    final q = treeQuery.toLowerCase();
    return q.isEmpty || '${s['title']} ${s['cwd']}'.toLowerCase().contains(q);
  }

  static String _ago(Object? ms) {
    if (ms is! int) return '';
    final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
    if (d.inMinutes < 1) return 'now';
    if (d.inHours < 1) return '${d.inMinutes}m';
    if (d.inDays < 1) return '${d.inHours}h';
    if (d.inDays < 14) return '${d.inDays}d';
    return '${d.inDays ~/ 7}w';
  }

  /// Selector de forma + búsqueda + "solo corriendo", común a compact y board.
  List<Widget> _treeBar() => [
    Row(
      children: [
        for (final (m, l) in [('classic', 'CLASSIC'), ('compact', 'COMPACT'), ('board', 'BOARD')]) ...[
          Expanded(
            child: PixelTile(label: l, selected: treeMode == m, onTap: () => _setTreeMode(m)),
          ),
          if (m != 'board') const SizedBox(width: 4),
        ],
      ],
    ),
    if (treeMode != 'classic') ...[
      const SizedBox(height: 4),
      Row(
        children: [
          Expanded(
            flex: 2,
            child: PixelTile(
              label: treeQuery.isEmpty ? '? search' : '? $treeQuery',
              selected: treeQuery.isNotEmpty,
              onTap: () async {
                final q = await askText(context, 'Search sessions', hint: 'title or path', initial: treeQuery);
                if (q != null && mounted) setState(() => treeQuery = q.trim());
              },
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: PixelTile(label: '* only', selected: runOnly, onTap: () => setState(() => runOnly = !runOnly)),
          ),
          if (treeMode == 'compact') ...[
            const SizedBox(width: 4),
            Expanded(
              child: PixelTile(
                label: projects.list.every((p) => p['open'] != true) ? 'OPEN' : 'FOLD',
                onTap: () => projects.setAllOpen(projects.list.every((p) => p['open'] != true)),
              ),
            ),
          ],
        ],
      ),
    ],
  ];

  /// Una línea: ● título  2h
  Widget _compactRow(Map<String, dynamic> s, int depth) {
    final run = s['running'] == true;
    return Padding(
      padding: EdgeInsets.only(top: 2, left: Px.unit * 3 * depth),
      child: PixelTile(
        pulse: run,
        match: treeQuery,
        label: '${run ? '●' : '○'} ${s['title'] ?? '(sin título)'}  ${_ago(s['updated'])}',
        onTap: () => set({'session': s['id'], 'cwd': s['cwd']}),
        onMenu: () => _sessionMenu(s),
        onLongPress: () => _sessionMenu(s),
      ),
    );
  }

  bool _projectHas(Map<String, dynamic> p, Map<String, Map<String, dynamic>> byId) =>
      projects.idsOf(p).any((id) => byId[id] != null && _matchSession(byId[id]!)) ||
      projects.children(p['id'] as String).any((c) => _projectHas(c, byId));

  List<Widget> _compactTree(Map<String, dynamic> p, Map<String, Map<String, dynamic>> byId, int depth) {
    if (!_projectHas(p, byId)) return const [];
    final filtering = treeQuery.isNotEmpty || runOnly;
    final open = filtering || p['open'] == true;
    return [
      Padding(
        padding: EdgeInsets.only(top: 2, left: Px.unit * 3 * depth),
        child: PixelTile(
          label: '${open ? 'v' : '>'} ${p['name']} (${projects.totalIn(p)})',
          onTap: () => projects.toggle(p['id'] as String),
          onLongPress: () => _projectMenu(p),
          onMenu: () => _projectMenu(p),
        ),
      ),
      if (open) ...[
        for (final id in projects.idsOf(p))
          if (byId[id] != null && _matchSession(byId[id]!)) _compactRow(byId[id]!, depth + 1),
        for (final c in projects.children(p['id'] as String)) ..._compactTree(c, byId, depth + 1),
      ],
    ];
  }

  List<Widget> _compactView(Map<String, Map<String, dynamic>> byId) => [
    for (final p in projects.children(null)) ..._compactTree(p, byId, 0),
    for (final s in _loose())
      if (_matchSession(s)) _compactRow(s, 0),
  ];

  /// Board: franja de las que corren, chips de proyecto como filtro y el resto por actividad.
  List<Widget> _boardView(Map<String, Map<String, dynamic>> byId) {
    String tag(String id) => projects.of(id) == null ? 'loose' : projects.pathOf(projects.of(id)!);
    final chips = ['loose', for (final p in projects.list) projects.pathOf(p)];
    bool ok(Map<String, dynamic> s) {
      if (!_matchSession(s)) return false;
      if (boardTags.isEmpty) return true;
      final t = tag(s['id'] as String);
      return boardTags.any((c) => t == c || t.startsWith('$c/'));
    }

    final all = [
      for (final s in bridge.sessions)
        if (ok(s)) s,
    ]..sort((a, b) => ((b['updated'] as int?) ?? 0).compareTo((a['updated'] as int?) ?? 0));
    final running = [
      for (final s in all)
        if (s['running'] == true) s,
    ];
    final now = DateTime.now();
    String group(Map<String, dynamic> s) {
      final u = s['updated'];
      if (u is! int) return 'Older';
      final d = now.difference(DateTime.fromMillisecondsSinceEpoch(u)).inDays;
      return d < 1 ? 'Today' : (d < 7 ? 'This week' : 'Older');
    }

    Widget card(Map<String, dynamic> s) => Padding(
      padding: const EdgeInsets.only(top: 4),
      child: PixelTile(
        maxLines: 2,
        pulse: s['running'] == true,
        match: treeQuery,
        label: '${s['title'] ?? '(sin título)'}\n${tag(s['id'] as String)} · ${_ago(s['updated'])}',
        onTap: () => set({'session': s['id'], 'cwd': s['cwd']}),
        onMenu: () => _sessionMenu(s),
        onLongPress: () => _sessionMenu(s),
      ),
    );

    return [
      const SizedBox(height: 4),
      Wrap(
        spacing: 4,
        runSpacing: 4,
        children: [
          for (final c in chips)
            PixelTile(
              label: c,
              selected: boardTags.contains(c),
              onTap: () => setState(() => boardTags.contains(c) ? boardTags.remove(c) : boardTags.add(c)),
            ),
        ],
      ),
      if (running.isNotEmpty) ...[
        const SizedBox(height: 6),
        _hint('RUNNING NOW'),
        SizedBox(
          height: 64,
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              for (final s in running)
                SizedBox(
                  width: 180,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 4, top: 4),
                    child: PixelTile(
                      maxLines: 2,
                      pulse: true,
                      label: '${s['title'] ?? '(sin título)'}\n${tag(s['id'] as String)}',
                      onTap: () => set({'session': s['id'], 'cwd': s['cwd']}),
                      onMenu: () => _sessionMenu(s),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
      for (final g in ['Today', 'This week', 'Older'])
        if (all.any((s) => group(s) == g)) ...[
          const SizedBox(height: 6),
          _hint(g.toUpperCase()),
          for (final s in all)
            if (group(s) == g) card(s),
        ],
    ];
  }

  Widget _sessions() {
    final byId = {for (final s in bridge.sessions) s['id'] as String: s};
    final loose = _loose();
    var i = 0;
    return Listener(
      // red de seguridad: sea como sea que termine el gesto, el vaivén se apaga
      onPointerUp: (_) => _drag(null),
      onPointerCancel: (_) => _drag(null),
      child: ListView(
        padding: const EdgeInsets.only(right: Px.unit * 2, bottom: Px.unit * 2),
        children: [
          PixelTile(autofocus: true, label: '+ NUEVA SESIÓN', onTap: _newSession),
          const SizedBox(height: 4),
          PixelTile(label: '+ NUEVO PROYECTO', onTap: () => _newProject(const [])),
          const SizedBox(height: 4),
          PixelTile(label: 'INSTALACIÓN Y LOGIN', onTap: () => setState(() => showSteps = true)),
          const SizedBox(height: 4),
          ..._treeBar(),
          // mientras se arrastra una sesión de un proyecto: soltarla acá la saca
          if (dragId != null && projects.of(dragId!) != null)
            DragTarget<String>(
              onAcceptWithDetails: (d) => projects.remove(d.data),
              builder: (_, over, _) => Padding(
                padding: const EdgeInsets.only(top: 4),
                child: PixelTile(selected: over.isNotEmpty, label: 'Soltar acá: sacar del proyecto'),
              ),
            ),
          if (treeMode == 'classic') ...[
            for (final p in projects.children(null)) ..._projectTree(p, byId, 1, () => i++),
            for (final s in loose) _sessionRow(s, i++),
          ] else if (treeMode == 'compact')
            ..._compactView(byId)
          else
            ..._boardView(byId),
          const SizedBox(height: 8),
          if (bridge.status != null) ToastTile(bridge.status!),
          _hint(
            '* = corriendo · mantené y arrastrá: sobre el medio de otra arma un proyecto, en el borde la acomoda arriba o abajo · ... o ${padLabel(PadButton.menu)} menú',
          ),
          _viewHint, // el único lugar del aviso de Y
        ],
      ),
    );
  }

  /// Mensaje de grill-me enmarcado (borde de acento): tocar o confirmar abre [_grill].
  Widget _grillFrame(String id, String cwd, String t) {
    final n = grillQuestions(t).length;
    return FocusableActionDetector(
      actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => _grill(id, cwd, t))},
      child: Builder(
        builder: (ctx) {
          final focused = Focus.of(ctx).hasFocus;
          return GestureDetector(
            onTap: () => _grill(id, cwd, t),
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: Px.box(active: focused, edge: Px.accent),
              child: IconTheme(
                data: IconThemeData(color: focused ? Px.bg : Px.fg),
                child: DefaultTextStyle.merge(
                  style: TextStyle(color: focused ? Px.bg : Px.fg),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      MdView(t),
                      const SizedBox(height: 4),
                      Text(
                        '> RESPONDER GRILL-ME ($n preguntas)',
                        style: Px.text.copyWith(color: focused ? Px.bg : Px.accent),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// Modal del grill-me: una pregunta por vez con su input; al responder la última manda todo
  /// como un mensaje más de la sesión.
  Future<void> _grill(String id, String cwd, String msg) async {
    if (bridge.busy.contains(id)) return; // un turno a la vez
    final qs = grillQuestions(msg);
    final inputs = [for (final _ in qs) TextEditingController()];
    var at = 0;
    final answers = await showPixelDialog<List<String>>(context, 'GRILL-ME', (ctx) {
      return StatefulBuilder(
        builder: (ctx, setLocal) {
          final last = at == qs.length - 1;
          void next() {
            if (last) return Navigator.pop(ctx, [for (final c in inputs) c.text]);
            setLocal(() => at++);
          }

          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('PREGUNTA ${at + 1}/${qs.length}', style: Px.text.copyWith(color: Px.dimText)),
              const SizedBox(height: 4),
              Text.rich(
                TextSpan(
                  children: [
                    for (final (i, l) in qs[at].split('\n').indexed) ...[
                      if (i > 0) const TextSpan(text: '\n'),
                      mdLine(l),
                    ],
                  ],
                ),
                style: Px.text,
              ),
              const SizedBox(height: 8),
              TextField(
                key: ValueKey(at), // un input por pregunta: conserva lo escrito al ir y volver
                controller: inputs[at],
                autofocus: true,
                style: Px.text,
                decoration: Px.input('tu respuesta...'),
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.done,
                minLines: 2,
                maxLines: 6,
                onSubmitted: (_) => next(),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  if (at > 0) PixelTile(label: 'ATRÁS', onTap: () => setLocal(() => at--)),
                  PixelTile(label: last ? 'ENVIAR' : 'SIGUIENTE', onTap: next),
                  PixelTile(label: 'CANCELAR', onTap: () => Navigator.pop(ctx)),
                ],
              ),
            ],
          );
        },
      );
    });
    if (answers != null) bridge.send(id, cwd, grillReply(qs, answers));
  }

  /// Comando y salida completos de una tool (o el texto de un aviso).
  void _detail(String title, String text) => showPixelDialog(
    context,
    title,
    (ctx) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(text, style: Px.text.copyWith(fontSize: Px.sz(17))),
        const SizedBox(height: 8),
        PixelTile(autofocus: true, label: 'CERRAR', onTap: () => Navigator.pop(ctx)),
      ],
    ),
  );

  /// Vista dividida (solo landscape): dos consolas lado a lado, cada una con su sesión. El panel
  /// que tiene el foco (teclado o D-pad) se marca con marco.
  Widget _split(Config c) {
    final left = c['session'] as String;
    final right = c['session2'] as String?;
    Widget pane(int side, Widget child) => Expanded(
      child: Focus(
        skipTraversal: true,
        canRequestFocus: false,
        child: Builder(
          builder: (ctx) => Container(
            padding: const EdgeInsets.all(4),
            decoration: Focus.of(ctx).hasFocus ? Px.box() : null,
            child: child,
          ),
        ),
      ),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        pane(0, _chat(left, c['cwd'] as String? ?? '/root', side: 0)),
        const SizedBox(width: 8),
        pane(
          1,
          right == null
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    PixelTile(label: '+ ELEGIR SESIÓN (DER)', onTap: () => _pickSession(1)),
                    const SizedBox(height: 4),
                    PixelTile(label: 'SALIR DE DIVIDIDO', onTap: () => set({'split': false})),
                  ],
                )
              : _chat(right, c['cwd2'] as String? ?? '/root', side: 1),
        ),
      ],
    );
  }

  /// Elige qué sesión va en el lado [side] (0 izquierda, 1 derecha) de la vista dividida.
  void _pickSession(int side) => showPixelMenu(context, 'Sesión del lado ${side == 0 ? 'izquierdo' : 'derecho'}', [
    for (final s in bridge.sessions)
      (
        '${s['running'] == true ? '* ' : ''}${s['title'] ?? '(sin título)'}',
        () => set(side == 0 ? {'session': s['id'], 'cwd': s['cwd']} : {'session2': s['id'], 'cwd2': s['cwd']}),
      ),
  ]);

  Widget _chat(String id, String cwd, {int side = 0}) {
    final split =
        tabStore.tabs[widget.tab]['split'] == true && MediaQuery.orientationOf(context) == Orientation.landscape;
    final scroll = _scrolls[id] ??= ScrollController();
    bridge.open(id, cwd); // una vez por conexión; no notifica
    final events = bridge.events[id] ?? [];
    final lines = [
      ...chatLines(events, cwd),
      if (bridge.live[id] case final t? when t.isNotEmpty) (Msg.claude, t, null),
    ];
    final todos = latestTodos(events);
    final pane = (tabStore.tabs[widget.tab]['pane'] as String?) ?? 'console';
    // html que Claude escribió, del más nuevo al más viejo, sin repetir
    final htmls = <String>{
      for (final l in lines.reversed)
        if (l.$1 == Msg.file && fileKind(l.$2) == 'html') l.$2,
    }.toList();
    final queued = bridge.queue[id] ?? const <QueuedMsg>[];
    if (events.length != (_seen[id] ?? 0)) {
      _seen[id] = events.length;
      // la lista va al revés: 0 es el final
      // solo si ya estás pegado al final: si subiste a leer, nada te tira para abajo
      final atEnd = !scroll.hasClients || scroll.position.pixels < 80;
      if (atEnd) WidgetsBinding.instance.addPostFrameCallback((_) => scroll.hasClients ? scroll.jumpTo(0) : null);
    }
    // landscape sin dividir: los botones de la sesión suben junto a las pestañas (arriba a la derecha)
    final up = !split && MediaQuery.orientationOf(context) == Orientation.landscape;
    final header = Row(
      mainAxisSize: up ? MainAxisSize.min : MainAxisSize.max,
      children: [
        if (split) ...[
          // dividido: el título abre el selector de sesión de este lado
          Expanded(
            child: PixelTile(
              label: '${bridge.sessions.where((s) => s['id'] == id).firstOrNull?['title'] ?? '(sin título)'} v',
              onTap: () => _pickSession(side),
            ),
          ),
          const SizedBox(width: 8),
          PixelTile(label: 'DIVIDIR: SÍ', onTap: () => set({'split': false})),
        ] else ...[
          PixelTile(
            label: '< SESIONES',
            onTap: () {
              set({'session': null});
              bridge.refreshSessions();
            },
          ),
          const SizedBox(width: 8),
          // consola → html que armó Claude en un navegador interno → historial git
          PixelTile(
            label: 'VISTA: ${const {'console': 'CONSOLA', 'web': 'WEB', 'git': 'GIT'}[pane]}',
            onTap: () => set({
              'pane': const {'console': 'web', 'web': 'git', 'git': 'console'}[pane],
            }),
          ),
          if (MediaQuery.orientationOf(context) == Orientation.landscape) ...[
            const SizedBox(width: 8),
            PixelTile(label: 'DIVIDIR', onTap: () => set({'split': true})),
          ],
        ],
      ],
    );
    if (up) {
      _topSet = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) topActions.value = (widget.tab, header);
      });
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // la ruta de la carpeta, estirada: sobre los botones (vertical) o bajo ellos, que están arriba con las pestañas (horizontal)
        if (!split) ...[_cwdLine(cwd), const SizedBox(height: 8)],
        if (!up) ...[header, const SizedBox(height: 8)],
        if (todos.isNotEmpty && pane == 'console') _todos(todos),
        Expanded(
          // SelectionArea: mantener apretado selecciona texto; arrastrar sigue scrolleando
          child: switch (pane) {
            'web' => HtmlPane(key: ValueKey('web$id${htmls.length}'), paths: htmls),
            'git' => GitPane(key: ValueKey('git$id'), cwd: cwd),
            _ => SelectionArea(
              child: ListView.separated(
                controller: scroll,
                reverse: true,
                padding: const EdgeInsets.only(right: Px.unit * 2, bottom: Px.unit * 2),
                itemCount: lines.length,
                separatorBuilder: (_, _) => const SizedBox(height: 4),
                itemBuilder: (context, i) => switch (lines[lines.length - 1 - i]) {
                  (Msg.status, final t, null) => _hint(t),
                  // una tool corriendo (~) late mientras la sesión siga en un turno; si se cortó, queda como interrumpida (×)
                  (Msg.status || Msg.tool, final t, final d) => PixelTile(
                    maxLines: t.contains('\n') ? 2 : 1, // con título: objetivo arriba, comando abajo
                    label: t.startsWith('~ ') && !bridge.busy.contains(id) ? '× ${t.substring(2)}' : t,
                    pulse: t.startsWith('~ ') && bridge.busy.contains(id),
                    onTap: d == null ? null : () => _detail(t, d),
                  ),
                  // mis mensajes: pegados a la derecha, con fondo celeste (enfocables para bajar con el D-pad)
                  // archivo generado: tocar abre con la última app de su tipo; mantener (o menú) = elegir otra
                  (Msg.file, final t, final id) => FileCard(path: t, id: id ?? t),
                  // APK compilado: un toque lo instala (sin ir al explorador de archivos)
                  (Msg.apk, final t, _) => ApkCard(path: t),
                  // grill-me: el mensaje de Claude enmarcado; tocarlo abre el modal con las preguntas
                  (Msg.grill, final t, _) => _grillFrame(id, cwd, t),
                  // sesión creada desde esta: un toque pasa a ella
                  (Msg.session, final sid, final scwd) => PixelTile(
                    label:
                        'SESIÓN CREADA: ${bridge.sessions.where((s) => s['id'] == sid).firstOrNull?['title'] ?? sid.substring(0, 8)} · IR',
                    onTap: () => set({'session': sid, 'cwd': scwd}),
                  ),
                  (Msg.user, final t, _) => Align(
                    alignment: Alignment.centerRight,
                    child: LayoutBuilder(
                      builder: (_, box) => ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: box.maxWidth * 0.85),
                        child: Focus(
                          child: Builder(
                            builder: (ctx) => Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              decoration: Px.bubble(focused: Focus.of(ctx).hasFocus),
                              child: Text(t, style: Px.text),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // la respuesta de Claude, entera y sin marco: es lo que se lee
                  // (enfocable igual, para bajar con el D-pad; el marco aparece solo con foco)
                  (_, final t, _) => Focus(
                    child: Builder(
                      builder: (ctx) => Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: Focus.of(ctx).hasFocus ? Px.box() : null,
                        child: MdView(t),
                      ),
                    ),
                  ),
                },
              ),
            ),
          },
        ),
        const SizedBox(height: 8),
        if (bridge.status != null) ToastTile(bridge.status!),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            PixelTile(
              autofocus: side == 0,
              // con Claude respondiendo el mensaje queda en cola y sale cuando termina el turno
              label: bridge.busy.contains(id)
                  ? 'ESCRIBIR (EN COLA)'
                  : bridge.textDrafts.containsKey(id)
                  ? 'ESCRIBIR (BORRADOR)'
                  : 'ESCRIBIR',
              pulse: bridge.busy.contains(id),
              onTap: () async {
                final t = (await _compose(id))?.trim();
                final voice = tabStore.tabs[widget.tab]['voice'] == true; // se pudo cambiar en el modal
                final files = List<Attachment>.of(bridge.drafts.remove(id) ?? []);
                if (t != null && (t.isNotEmpty || files.isNotEmpty)) {
                  bridge.enqueue(id, cwd, t, files: files, voice: voice);
                } else {
                  // se canceló: los archivos quedan para el próximo mensaje
                  if (files.isNotEmpty) bridge.drafts[id] = files;
                }
              },
            ),
            if (bridge.busy.contains(id))
              PixelTile(
                label: 'DETENER',
                onTap: () {
                  tts.stop();
                  bridge.stop(id);
                },
              ),
            if (queued.isNotEmpty) PixelTile(label: 'EN COLA (${queued.length})', onTap: () => _queueMenu(id)),
            ListenableBuilder(
              listenable: conversation,
              builder: (_, _) {
                final on = conversation.active && conversation.workerId == id;
                return Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (on)
                      PixelTile(
                        leading: const PixelGlyph(_mic, size: Px.icon * 0.75),
                        label: switch (conversation.state) {
                          ConvState.speaking => 'HABLANDO... · TERMINAR',
                          ConvState.thinking => 'PENSANDO... · TERMINAR',
                          ConvState.listening =>
                            conversation.ptt && !conversation.talking
                                ? 'MIC CERRADO · TERMINAR'
                                : stt.heard
                                ? 'ESCUCHANDO ${'|' * (1 + (stt.level * 6).round())} · TERMINAR'
                                : 'ESCUCHANDO... · TERMINAR',
                        },
                        selected: true,
                        pulse: true,
                        onTap: conversation.stop,
                      )
                    else
                      PixelTile(
                        leading: const PixelGlyph(_mic, size: Px.icon * 0.75),
                        label: 'CONVERSAR',
                        onTap: () => _converse(id, cwd),
                      ),
                    // push-to-talk: un toque abre el micrófono, el siguiente lo cierra y manda
                    if (on && conversation.ptt)
                      PixelTile(
                        label: conversation.talking ? 'SOLTAR Y ENVIAR' : 'TOCAR PARA HABLAR',
                        selected: conversation.talking,
                        pulse: conversation.talking,
                        onTap: conversation.toggleTalk,
                      ),
                    PixelTile(
                      label: conversation.ptt ? 'PUSH TO TALK: SÍ' : 'PUSH TO TALK: NO',
                      selected: conversation.ptt,
                      onTap: () => conversation.setPtt(!conversation.ptt),
                    ),
                  ],
                );
              },
            ),
            PixelTile(label: '⚙', onTap: () => _settings(id)),
          ],
        ),
      ],
    );
  }

  /// Mensajes en cola de la sesión. Mientras esta vista (o el detalle de un mensaje) está abierta no sale
  /// ninguno; al cerrarla, si Claude ya terminó, sale el primero.
  Future<void> _queueMenu(String id) async {
    if ((bridge.queue[id] ?? const []).isEmpty) return;
    String short(QueuedMsg m) {
      final t = (m.text.isEmpty ? '[adjuntos]' : m.text).replaceAll('\n', ' ');
      return t.length > 60 ? '${t.substring(0, 60)}…' : t;
    }

    bridge.queueHold = true;
    try {
      await showPixelDialog<void>(
        context,
        'En cola: tocá uno para verlo',
        (ctx) => ListenableBuilder(
          listenable: bridge,
          builder: (_, _) {
            final q = bridge.queue[id] ?? const <QueuedMsg>[];
            if (q.isEmpty) {
              WidgetsBinding.instance.addPostFrameCallback((_) => ctx.mounted ? Navigator.pop(ctx) : null);
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!bridge.busy.contains(id) && q.isNotEmpty)
                  PixelTile(
                    autofocus: true,
                    label: 'ENVIAR EL PRIMERO AHORA',
                    maxLines: null,
                    onTap: () {
                      Navigator.pop(ctx);
                      bridge.sendNext(id, force: true);
                    },
                  ),
                for (final m in q)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: PixelTile(label: short(m), maxLines: 3, onTap: () => _queuedDetail(id, m)),
                  ),
              ],
            );
          },
        ),
      );
    } finally {
      bridge.queueHold = false;
    }
  }

  /// Un mensaje en cola entero (con scroll si es largo): DEJAR lo deja en la cola, ELIMINAR lo saca.
  Future<void> _queuedDetail(String id, QueuedMsg m) => showPixelDialog<void>(
    context,
    'Mensaje en cola',
    (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.5),
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: Px.box(),
              child: SingleChildScrollView(child: Text(m.text.isEmpty ? '[solo adjuntos]' : m.text, style: Px.text)),
            ),
          ),
          if (m.files.isNotEmpty) ...[
            const SizedBox(height: 4),
            _hint('Adjuntos: ${m.files.map((f) => f.name).join(', ')}'),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              PixelTile(
                label: 'EDITAR',
                onTap: () async {
                  final t = await _editText(m.text);
                  if (t != null) setLocal(() => m.text = t.trim());
                },
              ),
              PixelTile(
                label: m.voice ? 'VOZ: SÍ' : 'VOZ: NO',
                selected: m.voice,
                onTap: () => setLocal(() => m.voice = !m.voice),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: PixelTile(autofocus: true, label: 'DEJAR', onTap: () => Navigator.pop(ctx)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: PixelTile(
                  label: 'ELIMINAR',
                  onTap: () {
                    bridge.unqueue(id, m);
                    Navigator.pop(ctx);
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  /// Caja de varias líneas para reescribir un texto. Devuelve el nuevo texto, o null si se cancela.
  Future<String?> _editText(String initial) {
    final input = TextEditingController(text: initial);
    return showPixelDialog<String>(
      context,
      'Editar mensaje',
      (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: input,
            autofocus: true,
            style: Px.text,
            decoration: Px.input('escribí acá...'),
            keyboardType: TextInputType.multiline,
            textInputAction: TextInputAction.newline,
            minLines: 6,
            maxLines: 12,
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: PixelTile(label: 'CANCELAR', onTap: () => Navigator.pop(ctx)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: PixelTile(label: 'GUARDAR', onTap: () => Navigator.pop(ctx, input.text)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Engranaje: uso del plan, modo auto, voz (se expande con sus opciones) y envío automático de la cola.
  void _settings(String id) {
    loadReplyLang(); // el selector de idioma muestra lo guardado
    conversation.loadPtt();
    stt.loadModels(); // los modelos de voz a texto instalados y el elegido
    var ttsOpen = false; // sección TTS desplegada
    showPixelDialog<void>(
    context,
    'Ajustes',
    (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) {
        final cfg = tabStore.tabs[widget.tab];
        final auto = cfg['auto'] == true;
        final voice = cfg['voice'] == true;
        Future<void> change(Future<void> Function() f) async {
          await f();
          if (ctx.mounted) setLocal(() {});
        }

        Widget gap(Widget w) => Padding(padding: const EdgeInsets.only(top: 4), child: w);
        return ListenableBuilder(
          listenable: Listenable.merge([tts, replyLang, stt]),
          builder: (_, _) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PixelTile(
                autofocus: true,
                label: 'USO',
                onTap: () {
                  Navigator.pop(ctx);
                  _usage();
                },
              ),
              // sin permisos: reinicia el agente con --dangerously-skip-permissions (o sin él); la conversación sigue
              gap(
                PixelTile(
                  label: bridge.skipOf(id) ? 'SIN PERMISOS: SÍ' : 'SIN PERMISOS: NO',
                  selected: bridge.skipOf(id),
                  maxLines: null,
                  onTap: () => change(() async => bridge.setSkip(id, !bridge.skipOf(id))),
                ),
              ),
              // modo auto: el MCP permite todo sin preguntar (incluye instalar apps)
              gap(
                PixelTile(
                  label: auto ? 'AUTO: SÍ' : 'AUTO: NO',
                  maxLines: null,
                  onTap: () => change(() => tabStore.setConfig(widget.tab, {'auto': !auto})),
                ),
              ),
              // idioma en que responde Claude (va al prompt de sistema; vale desde la próxima sesión que se abra)
              gap(
                PixelTile(
                  label: 'RESPONDER EN: ${replyLangs[replyLang.value]!.$1}',
                  maxLines: null,
                  onTap: () async {
                    await loadReplyLang();
                    if (!ctx.mounted) return;
                    showPixelMenu(ctx, 'Idioma de las respuestas de Claude', [
                      for (final MapEntry(key: k, value: l) in replyLangs.entries)
                        (l.$1, () => change(() => setReplyLang(k))),
                    ]);
                  },
                ),
              ),
              // voz: lee la respuesta en voz alta y pide respuestas cortas (docs/terminal.md); al prenderla se despliegan sus opciones
              gap(
                PixelTile(
                  label: voice ? '▾ VOZ: SÍ' : '▸ VOZ: NO',
                  selected: voice,
                  maxLines: null,
                  onTap: () => change(() {
                    if (voice) tts.stop();
                    return tabStore.setConfig(widget.tab, {'voice': !voice});
                  }),
                ),
              ),
              if (voice) ...[
                gap(
                  Padding(
                    padding: const EdgeInsets.only(left: 16),
                    child: PixelTile(
                      label: 'MOTOR: ${engineLabel(tts.engine)}${tts.last == null ? '' : ' · ${tts.last}'}',
                      maxLines: null,
                      onTap: tts.cycle,
                    ),
                  ),
                ),
                gap(
                  Padding(
                    padding: const EdgeInsets.only(left: 16),
                    child: PixelTile(label: 'VELOCIDAD: ${tts.speed}x', maxLines: null, onTap: tts.cycleSpeed),
                  ),
                ),
                gap(
                  Padding(
                    padding: const EdgeInsets.only(left: 16),
                    child: PixelTile(
                      label: 'IDIOMA: ${tts.lang == 'en' ? 'ENGLISH' : 'ESPAÑOL'}',
                      maxLines: null,
                      onTap: tts.toggleLang,
                    ),
                  ),
                ),
              ],
              // TTS: voz de entrada y salida; al desplegarla salen los modelos de voz a texto (Whisper en el NPU, Vosk y Parakeet en CPU) para el dictado y la conversación
              gap(
                PixelTile(
                  label: ttsOpen ? '▾ TTS' : '▸ TTS',
                  selected: ttsOpen,
                  maxLines: null,
                  onTap: () => setLocal(() => ttsOpen = !ttsOpen),
                ),
              ),
              if (ttsOpen)
                for (final conv in [false, true])
                  gap(
                    Padding(
                      padding: const EdgeInsets.only(left: 16),
                      child: PixelTile(
                        label:
                            '${conv ? 'STT CONVERSACIÓN' : 'STT DICTADO'}: ${(conv ? stt.convModel : stt.dictModel).toUpperCase()} · ${Stt.infoOf(conv ? stt.convModel : stt.dictModel)}',
                        maxLines: null,
                        onTap: () => showPixelMenu(ctx, conv ? 'Modelo STT de la conversación' : 'Modelo STT del dictado', [
                          for (final m in stt.installed) ('${m.toUpperCase()} · ${Stt.infoOf(m)}', () => stt.setModel(m, conversation: conv)),
                        ]),
                      ),
                    ),
                  ),
              gap(
                PixelTile(
                  label: bridge.autoSendQueue ? 'ENVÍO AUTOMÁTICO DE COLA: SÍ' : 'ENVÍO AUTOMÁTICO DE COLA: NO',
                  maxLines: null,
                  onTap: () => change(() => bridge.setAutoSendQueue(!bridge.autoSendQueue)),
                ),
              ),
            ],
          ),
        );
      },
    ),
    );
  }

  /// claude.ai adentro de la pestaña (la web de las utilidades) y accesos a la app oficial:
  /// Android no deja meter la interfaz de otra app.
  Widget _app(Config c) {
    c['url'] ??= 'https://claude.ai/new'; // se guarda con el próximo cambio de pestañas
    final installed = store.apps.any((a) => a.packageName == _claudeApp);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (installed) ...[
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              PixelTile(autofocus: true, label: 'ABRIR APP OFICIAL', onTap: () => store.launch(_claudeApp)),
              PixelTile(
                label: 'MANDAR A LA APP',
                onTap: () async {
                  final t = (await askText(context, 'Mandar a Claude'))?.trim();
                  if (t == null || t.isEmpty) return;
                  await AndroidIntent(
                    action: 'android.intent.action.SEND',
                    package: _claudeApp,
                    type: 'text/plain',
                    arguments: {'android.intent.extra.TEXT': t},
                  ).launch();
                },
              ),
            ],
          ),
          const SizedBox(height: 8),
        ],
        Expanded(child: WebUtil(c)),
      ],
    );
  }
}

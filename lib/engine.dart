import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'apps.dart';
import 'claude.dart';
import 'gitgraph.dart';
import 'install.dart';
import 'lang.dart';
import 'stats.dart';
import 'stt.dart';

/// Motor de sesiones de Claude: habla el protocolo de mensajes `{op: ...}` que consume
/// `Bridge` y lanza claude por el server propio (modo stream, uid 2000).
/// Estado: registro de sesiones en SharedPreferences; transcripts y adjuntos en `$pixelRoot/home`.
const _voice =
    '\n\n<voz>Respuesta para leer en voz alta: máximo 2 oraciones cortas, la conclusión primero, sin introducción ni resumen final. '
    'Sin markdown, tablas, listas, emojis ni código; no leas rutas, URLs ni comandos. Prohibido ofrecer ampliar, preguntar si querés '
    'algo más o proponer próximos pasos (salvo que falte un dato imprescindible).</voz>';
/// Consigna del orquestador del modo conversacional (se suma a `stylePrompt`). Habla con el usuario por voz y delega el trabajo real.
const orchPrompt =
    'Sos el interlocutor de voz del usuario: una conversación hablada, como entre dos personas. El texto que recibís es la '
    'transcripción de lo que dijo (puede traer errores de reconocimiento: si algo no cierra, repreguntá corto). Respondé en 1 o 2 '
    'oraciones cortas, naturales, sin markdown, listas ni emojis; nada de leer rutas, URLs ni código. No tenés herramientas de '
    'archivos ni de comandos: para todo lo que implique mirar o cambiar código, archivos, el repo o correr algo, llamá a la tool '
    '`mcp__launcher__delegate` con una tarea que se baste sola (objetivo, contexto, qué devolver) y en `say` una frase corta que se dice en voz alta al instante (ej. "dejame mirar el clima"); '
    'no la repitas en tu texto y, tras llamar a la tool, no agregues más texto. Cuando llegue un mensaje que empiece con '
    '[RESULTADO DEL TRABAJO], contale lo esencial en 1 o 2 oraciones habladas. Nunca inventes resultados: si todavía no llegó, decí que sigue en marcha.';
const _skill = '''---
name: start-from-project-session
description: Crear una sesión nueva de Claude en un proyecto de la lista de sesiones del launcher, con un primer mensaje que resume lo necesario de esta conversación. Usar cuando el usuario pida pasar el trabajo a otra sesión o proyecto, o escriba /start-from-project-session.
argument-hint: "[nombre del proyecto] [qué debe llevar el mensaje inicial]"
---

# Empezar una sesión nueva desde esta

Argumentos del usuario: \$ARGUMENTS

1. El primer argumento es el **nombre del proyecto**. El resto indica qué tiene que llevar la sesión nueva. Si falta el nombre, preguntalo.
2. Redactá un **mensaje inicial que se baste solo**: la sesión nueva no ve esta conversación. Objetivo, contexto (decisiones, rutas, comandos, estado) y qué sigue; sin saludos ni relleno, en español rioplatense.
3. Llamá a la tool `mcp__launcher__session_new` con `project`, `message` y `description` (ej. "Crear sesión nueva"). Pasá `cwd` solo si el usuario pidió otra carpeta.
4. Confirmá en una línea que la sesión se creó. No sigas trabajando en lo que se delegó.
''';

final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', caseSensitive: false);

/// Comillas simples para `sh`.
String sq(String s) => "'${s.replaceAll("'", "'\\''")}'";

/// Las carpetas de Debian (`/root/...`) no existen en Android: se mapean a `$pixelRoot/root/...`.
String realCwd(String cwd) {
  if (cwd.isEmpty || cwd == '~' || cwd == '/root') return '$pixelRoot/root';
  if (cwd.startsWith('/root/')) return '$pixelRoot$cwd';
  return cwd;
}

/// Carpeta de transcripts de claude para un cwd: todo no-alfanumérico pasa a `-`.
String projectDir(String cwd) => cwd.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '-');

/// Argumentos de `claude` para una sesión larga (stream-json en ambos sentidos).
List<String> sessionArgs({
  required String id,
  required bool resume,
  required String mcpJson,
  required bool plugin,
  String lang = 'es',
  bool skip = false,
  bool orch = false, // orquestador del modo conversacional: Haiku, sin tools propias, solo `delegate`
}) => [
  '-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose', '--include-partial-messages',
  '--append-system-prompt', orch ? '${stylePrompt(lang)}\n\n$orchPrompt' : stylePrompt(lang),
  if (orch) ...['--model', 'haiku', '--tools', ''],
  if (plugin) ...['--plugin-dir', Engine.pluginDir],
  '--mcp-config', mcpJson, '--permission-prompt-tool', 'mcp__launcher__approve',
  '--add-dir', Engine.attachDir,
  // la sesión se eligió "sin permisos": claude no pregunta nada (los deniedTools siguen valiendo)
  if (skip) '--dangerously-skip-permissions',
  // sin el hook guard.js (necesitaba node): lo destructivo se niega acá y las lecturas se permiten
  '--allowedTools', if (orch) 'mcp__launcher__delegate' else ...['Read', 'Glob', 'Grep', 'LS'],
  '--disallowedTools', ...deniedTools,
  resume ? '--resume' : '--session-id', id,
];

/// Lo que claude no puede hacer nunca (regla del repo: nada de push forzado).
const deniedTools = [
  'Bash(git push --force:*)',
  'Bash(git push -f:*)',
  'Bash(git push --force-with-lease:*)',
];

class Engine {
  Engine(this.emit) {
    native.setMethodCallHandler((call) async {
      if (call.method == 'sttEvent') {
        sttEvents.add(Map.from(call.arguments as Map));
        return;
      }
      if (call.method != 'stream') return;
      _frame(Map<String, dynamic>.from(call.arguments as Map));
    });
  }

  final void Function(Map<String, dynamic>) emit;
  static const _prefs = 'engine_sessions';
  static const home = '$pixelRoot/home';
  static const _claudeDir = '$home/.claude';
  static const attachDir = '$home/.pixel/attachments';
  static const pluginDir = '$home/.pixel/plugin';
  static const registry = '$home/.pixel/sessions.json'; // lista de sesiones; sobrevive a limpiar la app

  final _sessions = <String, Map<String, dynamic>>{};
  final _procs = <String, bool>{}; // id → turno en curso
  final _decoders = <String, LineDecoder>{};
  final _titling = <String>{};
  final _dying = <String, Completer<void>>{}; // procesos a los que se les mandó kill y todavía no salieron
  bool _loaded = false;
  bool _pluginOk = false;

  Future<bool>? _loading;

  /// Carga el registro. Solo queda "cargado" si se pudo leer de verdad: si el server de shell todavía no está (justo
  /// después de actualizar) devuelve false y la próxima op reintenta. Mientras no cargue, [_save] no escribe, así
  /// nunca se pisa el registro bueno con una lista incompleta.
  Future<bool> _load() => _loaded ? Future.value(true) : _loading ??= _doLoad().whenComplete(() => _loading = null);

  static const _noFile = '__PIXEL_NO_REGISTRY__';

  Future<bool> _doLoad() async {
    // El registro vive en un archivo fuera de los datos de la app: limpiar la app o reinstalarla no lo borra.
    // Si de verdad no existe (distinto de "no pude leerlo"), se toma una sola vez lo de SharedPreferences.
    String text;
    try {
      final r = await runShell('if [ -e $registry ]; then cat $registry; else echo $_noFile; fi');
      if (r == null || r['code'] != 0) return false;
      text = '${r['out']}'.trim();
    } catch (_) {
      return false; // sin server todavía
    }
    final fromPrefs = text == _noFile;
    if (fromPrefs) text = await SharedPreferencesAsync().getString(_prefs) ?? '';
    final parsed = <String, Map<String, dynamic>>{};
    try {
      if (text.isNotEmpty) {
        for (final s in jsonDecode(text) as List) {
          parsed[s['id'] as String] = Map<String, dynamic>.from(s as Map);
        }
      }
    } catch (_) {
      if (!fromPrefs) return false; // registro ilegible o cortado: no se lo pisa
    }
    _sessions.addAll(parsed);
    _loaded = true;
    if (fromPrefs && parsed.isNotEmpty) await _save();
    _pluginOk = await _installPlugin();
    return true;
  }

  static const turnLog = '$home/.pixel/stats.jsonl'; // un `result` por línea (costo y duración), ver lib/stats.dart
  final _statsCache = <String, (int, List<StatEv>)>{}; // transcript → (tamaño, hechos): solo se relee lo que cambió

  /// Hechos de los últimos [days] días: transcripts tocados en esa ventana (parseados en otro isolate) + registro de turnos.
  Future<List<StatEv>> _stats(int days) async {
    final ls = await runShell(
      'find $_claudeDir/projects -maxdepth 2 -name "*.jsonl" -mtime -${days + 1} -exec stat -c "%s %n" {} + 2>/dev/null',
    );
    final evs = <StatEv>[];
    for (final l in '${ls?['out']}'.split('\n')) {
      final sp = l.indexOf(' ');
      if (sp < 0) continue;
      final size = int.tryParse(l.substring(0, sp)) ?? 0, path = l.substring(sp + 1).trim();
      final id = path.split('/').last.replaceFirst(RegExp(r'\.jsonl$'), '');
      var hit = _statsCache[path];
      if (hit == null || hit.$1 != size) {
        final r = await runShell('cat ${sq(path)}');
        final text = '${r?['out']}';
        hit = (size, await Isolate.run(() => parseTranscript(text, id)));
        _statsCache[path] = hit;
      }
      evs.addAll(hit.$2);
    }
    final log = await runShell('cat $turnLog 2>/dev/null');
    evs.addAll(parseTurnLog('${log?['out']}'));
    return evs;
  }

  void _recordTurn(String id, Map ev) {
    final rec = turnRecord(id, ev, DateTime.now().millisecondsSinceEpoch);
    if (rec == null) return;
    final b64 = base64Encode(utf8.encode(jsonEncode(rec)));
    runShell('mkdir -p $home/.pixel && echo $b64 | base64 -d >> $turnLog').ignore();
  }

  Future<void> _saving = Future.value(); // las escrituras salen de a una, en orden

  /// Escribe el registro completo (a un temporal y renombra: un corte no lo deja a medias).
  Future<void> _save() {
    if (!_loaded) return Future.value(); // sin carga exitosa se pisaría el registro con una lista parcial
    final b64 = base64Encode(utf8.encode(jsonEncode(_sessions.values.toList())));
    return _saving = _saving.then((_) async {
      try {
        await runShell('mkdir -p $home/.pixel && echo $b64 | base64 -d > $registry.tmp && mv $registry.tmp $registry');
      } catch (_) {} // sin server no se puede guardar; la cadena no tiene que quedar rota
    });
  }

  Future<bool> _installPlugin() async {
    String b64(String s) => base64Encode(utf8.encode(s));
    final manifest = jsonEncode({
      'name': 'pixel-terminal',
      'description': 'Flujos de la pestaña TERMINAL del Pixel Launcher',
      'version': '1.0.0',
    });
    final r = await runShell(
      'mkdir -p $pluginDir/.claude-plugin $pluginDir/skills/start-from-project-session $attachDir && '
      'echo ${b64(manifest)} | base64 -d > $pluginDir/.claude-plugin/plugin.json && '
      'echo ${b64(_skill)} | base64 -d > $pluginDir/skills/start-from-project-session/SKILL.md',
    );
    return r?['code'] == 0;
  }

  String _name(Map s) => (s['custom'] ?? s['auto'] ?? s['title']) as String;

  List<Map<String, dynamic>> _list() {
    final l = _sessions.values.toList()..sort((a, b) => (b['updated'] as int).compareTo(a['updated'] as int));
    return [
      for (final s in l)
        {
          'id': s['id'],
          'cwd': s['cwd'],
          'title': _name(s),
          'updated': s['updated'],
          'running': _procs.containsKey(s['id']),
          'renamed': s['custom'] != null,
          'skip': s['skip'] == true,
        },
    ];
  }

  /// Carpeta de donde se importan sesiones (copia de `~/.claude/projects` de otro entorno, p. ej. el proot de Debian).
  static const importSource = '/sdcard/Documents/claude-sessions';

  /// Copia los transcripts de `<src>/<carpeta>/<id>.jsonl` (y su carpeta `<id>/`) a `$_claudeDir/projects/<cwd real>`
  /// y registra las sesiones que falten en la lista. Solo pisa un transcript si el de origen es más grande.
  /// También recorre la carpeta propia: si la lista se perdió (reinstalar con otra firma borra las preferencias) los
  /// transcripts siguen ahí y se vuelven a registrar. Devuelve un resumen.
  Future<String> importSessions([String src = importSource]) async {
    if (!await _load()) return 'No pude leer el registro de sesiones: el server de shell no responde';
    final r = await runShell(
      r"""for f in SRC/*/*.jsonl OWN/*/*.jsonl; do [ -f "$f" ] || continue; """
      r"""printf '%s\t%s\t' "$f" "$(stat -c %Y "$f")"; """
      r"""grep -m1 -o '"cwd":"[^"]*"' "$f" | head -n1 | tr -d '\n'; printf '\t'; """
      r"""grep -m1 '"type":"user","message"' "$f" | head -c 8000 | tr -d '\n'; echo; done"""
          .replaceFirst('SRC', sq(src).replaceAll(r'$', r'\$'))
          .replaceFirst('OWN', sq('$_claudeDir/projects').replaceAll(r'$', r'\$')),
    );
    if (r == null) return 'No pude leer $src: sin shell';
    var files = 0, added = 0;
    for (final line in '${r['out']}'.split('\n')) {
      final p = line.split('\t');
      if (p.length < 4) continue;
      final f = p[0], id = f.split('/').last.replaceFirst(RegExp(r'\.jsonl$'), '');
      if (!_uuid.hasMatch(id)) continue;
      var cwd = '/root';
      final cm = RegExp(r'"cwd":"([^"]*)"').firstMatch(p[2]);
      if (cm != null) cwd = (() { try { return jsonDecode('"${cm[1]}"') as String; } catch (_) { return cm[1]!; } })();
      final dest = '$_claudeDir/projects/${projectDir(realCwd(cwd))}';
      final dir = f.substring(0, f.lastIndexOf('/'));
      final c = dir == dest ? null : await runShell(
        'mkdir -p ${sq(dest)} && '
        // el transcript se refresca si el de origen es más grande (una sesión que siguió); lo demás, solo lo que falte
        'if [ ! -e ${sq('$dest/$id.jsonl')} ] || [ \$(stat -c %s ${sq(f)}) -gt \$(stat -c %s ${sq('$dest/$id.jsonl')}) ]; '
        'then cp -f ${sq(f)} ${sq(dest)}/; fi && { [ ! -d ${sq('$dir/$id')} ] || cp -rn ${sq('$dir/$id')} ${sq(dest)}/; }',
      );
      if (c != null && c['code'] != 0) continue;
      files++;
      if (_sessions.containsKey(id)) continue;
      var title = '';
      try {
        final c = (jsonDecode(p.sublist(3).join('\t'))['message'] as Map)['content'];
        title = c is String ? c : [for (final b in c as List) if (b is Map && b['type'] == 'text') b['text']].join(' ');
      } catch (_) {}
      title = _unvoiceText(title).replaceAll(RegExp(r'\s+'), ' ').trim();
      if (title.isEmpty || title.startsWith('<')) title = 'Sesión importada';
      _sessions[id] = {
        'id': id,
        'cwd': cwd,
        'title': title.length > 60 ? title.substring(0, 60) : title,
        'updated': (int.tryParse(p[1].trim()) ?? 0) * 1000,
      };
      added++;
    }
    await _save();
    emit({'op': 'sessions', 'list': _list()});
    return files == 0 ? 'No encontré sesiones en $src' : '$files transcripts copiados, $added sesiones nuevas en la lista.';
  }

  void _error(String? id, String msg) => emit({'op': 'error', 'id': id, 'message': msg});

  Future<void> handle(Map<String, dynamic> m) async {
    if (!await _load()) {
      // típico justo después de actualizar: el server de shell tarda en volver. Se reintenta solo para que la lista
      // aparezca sin tener que reiniciar la app.
      if (m['op'] == 'sessions' && (m['_try'] as int? ?? 0) < 20) {
        Future.delayed(const Duration(seconds: 3), () => handle({...m, '_try': (m['_try'] as int? ?? 0) + 1})).ignore();
        return;
      }
      return _error(null, 'El server de shell todavía no responde: no se pudo leer la lista de sesiones');
    }
    final op = m['op'], id = m['id'] as String?;
    switch (op) {
      case 'sessions':
        return emit({'op': 'sessions', 'list': _list()});
      case 'hello':
        final u = await SharedPreferencesAsync().getString('engine_usage');
        return emit({'op': 'hello', 'version': 'engine', 'usage': u == null ? null : jsonDecode(u)});
      case 'file':
        return _file(m);
      case 'git':
        return _git(m);
      case 'stats':
        final days = (m['days'] is int ? m['days'] as int : 7).clamp(1, 90);
        final evs = await _stats(days);
        return emit({'op': 'stats', 'req': m['req'], 'events': [for (final e in evs) e.toJson()]});
    }
    if (!['open', 'send', 'stop', 'close', 'delete', 'rename', 'skip'].contains(op)) return _error(null, 'op desconocida: $op');
    if (id == null || !_uuid.hasMatch(id)) return _error(null, 'id inválido');
    final known = _sessions[id];
    switch (op) {
      case 'open':
        final cwd = realCwd('${known?['cwd'] ?? m['cwd'] ?? ''}');
        for (final o in await _history(id, cwd)) {
          emit({
            'op': 'event',
            'id': id,
            'event': {'type': o['type'], 'message': o['type'] == 'user' ? _unvoice(o['message']) : o['message']},
          });
        }
      case 'send':
        await _send(m, id, known);
      case 'stop':
        if (_procs.containsKey(id)) {
          _write(id, {
            'type': 'control_request',
            'request_id': uuid4(),
            'request': {'subtype': 'interrupt'},
          });
        }
      case 'rename':
        if (known == null) return _error(null, 'sesión desconocida');
        final t = '${m['title'] ?? ''}'.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (t.isEmpty) {
          known.remove('custom');
        } else {
          known['custom'] = t.length > 80 ? t.substring(0, 80) : t;
        }
        await _save();
        emit({'op': 'sessions', 'list': _list()});
      case 'delete':
        if (_procs.remove(id) != null) native.invokeMethod('streamKill', {'id': id}).ignore();
        final f = await _transcript(id, realCwd('${known?['cwd'] ?? ''}'));
        await runShell('${f == null ? '' : 'rm -f ${sq(f)}; '}rm -rf ${sq('$attachDir/$id')}');
        _sessions.remove(id);
        await _save();
        emit({'op': 'sessions', 'list': _list()});
      case 'skip':
        // sin la sesión en el registro todavía (no mandó nada): el launcher lo manda con el primer `send`
        if (known == null) return;
        known['skip'] = m['skip'] == true;
        await _save();
        // el proceso viejo tiene los permisos de antes: se mata y el próximo mensaje lo levanta con --resume
        if (_procs.containsKey(id)) await _kill(id);
        emit({'op': 'sessions', 'list': _list()});
      case 'close':
        if (_procs.remove(id) != null) native.invokeMethod('streamKill', {'id': id}).ignore();
    }
  }

  static String _unvoiceText(String t) => t.replaceAll(RegExp(r'\n\n<voz>[\s\S]*?</voz>'), '');
  static dynamic _unvoice(dynamic m) {
    if (m is! Map) return m;
    final c = m['content'];
    return {
      ...m,
      'content': c is List
          ? [for (final b in c) b is Map && b['type'] == 'text' ? {...b, 'text': _unvoiceText('${b['text']}')} : b]
          : (c is String ? _unvoiceText(c) : c),
    };
  }

  /// Ruta del transcript de la sesión, o null.
  Future<String?> _transcript(String id, String cwd) async {
    const root = '$_claudeDir/projects';
    final r = await runShell(
      'f=$root/${projectDir(cwd)}/$id.jsonl; [ -f "\$f" ] || f=\$(ls $root/*/$id.jsonl 2>/dev/null | head -n 1); '
      '[ -n "\$f" ] && echo "\$f"',
    );
    final p = '${r?['out']}'.trim();
    return p.isEmpty ? null : p;
  }

  Future<List<Map<String, dynamic>>> _history(String id, String cwd) async {
    final f = await _transcript(id, cwd);
    if (f == null) return [];
    final r = await runShell('cat ${sq(f)}');
    final out = <Map<String, dynamic>>[];
    for (final l in '${r?['out']}'.split('\n')) {
      try {
        final o = jsonDecode(l) as Map<String, dynamic>;
        if ((o['type'] == 'user' || o['type'] == 'assistant') && o['isMeta'] != true && o['isSidechain'] != true) {
          out.add(o);
        }
      } catch (_) {}
    }
    return out;
  }

  Future<void> _send(Map<String, dynamic> m, String id, Map<String, dynamic>? known) async {
    var text = m['text'] is String ? m['text'] as String : '';
    // adjuntos {name, data base64}: van a la carpeta de la sesión y el mensaje lleva las rutas
    final saved = <String>[];
    if (m['files'] is List) {
      for (final f in m['files'] as List) {
        if (f is! Map || f['data'] is! String) continue;
        var name = '${f['name'] ?? 'archivo'}'.split('/').last.replaceAll(RegExp(r'[^\w.\- ]'), '_');
        if (name.isEmpty) name = 'archivo';
        final file = '$attachDir/$id/${DateTime.now().millisecondsSinceEpoch}-$name';
        final r = await runShell('mkdir -p ${sq('$attachDir/$id')} && echo ${f['data']} | base64 -d > ${sq(file)}');
        if (r?['code'] == 0) saved.add(file);
      }
    }
    if (saved.isNotEmpty) text += '${text.isEmpty ? '' : '\n\n'}Archivos adjuntos:\n${saved.map((f) => '- $f').join('\n')}';
    final cwd = known?['cwd'] ?? (m['cwd'] is String && (m['cwd'] as String).isNotEmpty ? m['cwd'] : null);
    if (text.isEmpty || cwd == null) return _error(id, 'send necesita text (o files) y cwd');
    final flat = text.replaceAll(RegExp(r'\s+'), ' ');
    final s = known ?? {'id': id, 'cwd': cwd, 'title': flat.length > 60 ? flat.substring(0, 60) : flat};
    s['updated'] = DateTime.now().millisecondsSinceEpoch;
    // sesión nueva (o sin proceso): vale lo que eligió el launcher; si ya corre, se cambia con la op `skip`
    if (m['skip'] is bool && !_procs.containsKey(id)) s['skip'] = m['skip'];
    if (m['orch'] == true && !_procs.containsKey(id)) s['orch'] = true;
    _sessions[id] = s;
    await _save();
    await _dying[id]?.future; // venía de un reinicio: que el proceso viejo termine de salir
    if (!_procs.containsKey(id) && !await _start(s)) return;
    _procs[id] = true;
    _write(id, {
      'type': 'user',
      'message': {'role': 'user', 'content': m['voice'] == true ? text + _voice : text},
    });
  }

  /// Mata el proceso de [id] y espera (hasta 3 s) a que salga, para que uno nuevo no se cruce con su `X`.
  Future<void> _kill(String id) async {
    final done = _dying[id] = Completer<void>();
    native.invokeMethod('streamKill', {'id': id}).ignore();
    await done.future.timeout(const Duration(seconds: 3), onTimeout: () {
      if (!done.isCompleted) done.complete(); // que `_send` no se quede esperando un `X` que no llegó
    });
    _dying.remove(id);
    _procs.remove(id);
    _decoders.remove(id);
  }

  void _write(String id, Map msg) =>
      native.invokeMethod('streamWrite', {'id': id, 'data': Uint8List.fromList(utf8.encode('${jsonEncode(msg)}\n'))}).ignore();

  Future<bool> _start(Map<String, dynamic> s) async {
    final id = s['id'] as String, cwd = realCwd(s['cwd'] as String);
    final mcp = jsonEncode({
      'mcpServers': {
        'launcher': {
          'type': 'http',
          'url': 'http://127.0.0.1:8766/mcp?session=$id&cwd=${Uri.encodeComponent(s['cwd'] as String)}',
          'headers': {'Authorization': 'Bearer ${await claudeToken}'},
        },
      },
    });
    final args = sessionArgs(
      id: id,
      resume: await _transcript(id, cwd) != null,
      mcpJson: mcp,
      plugin: _pluginOk,
      lang: await loadReplyLang(),
      skip: s['skip'] == true,
      orch: s['orch'] == true,
    );
    final cmd =
        'mkdir -p ${sq(cwd)} && cd ${sq(cwd)} && exec '
        '${claudeCmd(args.map(sq).join(' '))}';
    _procs[id] = false;
    _decoders[id] = LineDecoder((l) => _stdoutLine(id, l));
    try {
      await native.invokeMethod('streamOpen', {'id': id, 'cmd': cmd});
      return true;
    } on PlatformException catch (e) {
      _procs.remove(id);
      _decoders.remove(id);
      _error(id, 'no pude lanzar claude: ${e.message}');
      return false;
    }
  }

  void _frame(Map<String, dynamic> f) {
    final id = f['id'] as String;
    switch (f['kind']) {
      case 'O':
        _decoders[id]?.add(f['data'] as Uint8List);
      case 'E':
        break; // stderr de claude: sin destino por ahora
      case 'X':
        final d = _dying[id];
        if (d != null && !d.isCompleted) d.complete();
        _procs.remove(id);
        _decoders.remove(id);
        final s = _sessions[id];
        if (s != null) {
          s['updated'] = DateTime.now().millisecondsSinceEpoch;
          _save();
        }
        emit({'op': 'exit', 'id': id, 'code': f['code'] ?? -1});
    }
  }

  void _stdoutLine(String id, String l) {
    final Map<String, dynamic> ev;
    try {
      ev = jsonDecode(l) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    if (ev['type'] == 'result') {
      _recordTurn(id, ev);
      if (_procs.containsKey(id)) _procs[id] = false;
      if (ev['is_error'] != true && _sessions[id] != null) _autoTitle(_sessions[id]!, '${ev['result'] ?? ''}');
    }
    if (ev['type'] == 'rate_limit_event' && ev['rate_limit_info'] != null) {
      SharedPreferencesAsync().setString(
        'engine_usage',
        jsonEncode({'ts': DateTime.now().millisecondsSinceEpoch, 'info': ev['rate_limit_info']}),
      );
    }
    emit({'op': 'event', 'id': id, 'event': ev});
  }

  /// Título corto de la sesión que arma haiku al terminar el primer turno.
  Future<void> _autoTitle(Map<String, dynamic> s, String reply) async {
    final id = s['id'] as String;
    if (s['custom'] != null || s['auto'] != null || !_titling.add(id)) return;
    final prompt =
        'Poné un título corto (2 a 5 palabras, en ${titleLangName(await loadReplyLang())}, sin comillas ni punto final) que diga de qué se trata esta conversación. '
        'Respondé SOLO el título. Mensaje del usuario: ${s['title']} Respuesta: ${reply.length > 600 ? reply.substring(0, 600) : reply}';
    try {
      final r = await runShell(
        'cd $home && ${claudeCmd('-p --model haiku --tools "" --no-session-persistence ${sq(prompt.replaceAll('\n', ' '))}')}',
      );
      final t = '${r?['out']}'.trim().split('\n').first.replaceAll(RegExp(r'''^["'`#*\s]+|["'`.*\s]+$'''), '');
      if (t.isEmpty || !_sessions.containsKey(id)) return;
      s['auto'] = t.length > 60 ? t.substring(0, 60) : t;
      await _save();
      emit({'op': 'sessions', 'list': _list()});
    } finally {
      _titling.remove(id);
    }
  }

  /// Un archivo que generó Claude, para abrirlo con otra app. Tope de 25 MB.
  Future<void> _file(Map<String, dynamic> m) async {
    void reply(Map<String, dynamic> o) => emit({'op': 'file', 'req': m['req'], 'path': m['path'], ...o});
    final p = realCwd('${m['path'] ?? ''}');
    final r = await runShell('[ -f ${sq(p)} ] || exit 3; stat -c %s ${sq(p)}');
    if (r?['code'] != 0) return reply({'error': 'no existe (¿lo borraron?)'});
    if ((int.tryParse('${r?['out']}'.trim()) ?? 0) > 25 << 20) return reply({'error': 'pesa más de 25 MB'});
    final d = await runShell('base64 -w0 ${sq(p)}');
    if (d?['code'] != 0) return reply({'error': '${d?['err']}'});
    reply({'name': p.split('/').last, 'data': '${d?['out']}'.trim()});
  }

  Future<void> _git(Map<String, dynamic> m) async {
    final cwd = realCwd('${m['cwd'] ?? ''}');
    // el git propio de pixel (no hay git en el PATH del shell de Android); safe.directory porque el repo puede ser de otro uid
    final g = 'HOME=$pixelRoot/home $pixelRoot/bin/git -c "safe.directory=*" -C ${sq(cwd)}';
    Future<Map?> git(String args) => runShell('$g $args 2>&1');
    void fail(String e) => emit({'op': 'git', 'req': m['req'], 'error': e});
    final show = m['show'];
    if (show != null) {
      // detalle de un commit (el hash se valida: va a un shell)
      if (show is! String || !RegExp(r'^[0-9a-f]{7,40}$').hasMatch(show)) return fail('hash inválido');
      final file = m['file'];
      if (file is String) {
        // diff de un archivo del commit (la ruta va entre comillas y tras `--`)
        final r = await git('show --format= $show -- ${sq(file)} | head -c 60000');
        return emit({'op': 'git', 'req': m['req'], 'diff': '${r?['out']}'.trimRight()});
      }
      final r = await git('show --numstat --date=iso --format=%H%x1f%an%x1f%ad%x1f%B%x1e $show');
      return emit({'op': 'git', 'req': m['req'], 'show': '${r?['out']}'.trimRight()});
    }
    final b = await git('rev-parse --abbrev-ref HEAD');
    if (b?['code'] != 0) return fail('${b?['out']}'.trim().split('\n').first);
    // límite de commits y rama a mostrar (null = todas); los dos se validan porque van a un shell
    final n = m['limit'] is int ? (m['limit'] as int).clamp(20, 3000) : 120;
    final ref = m['ref'];
    final scope = ref is String && RegExp(r'^[\w][\w./@+-]*$').hasMatch(ref) ? ref : '--all';
    final st = await git('status -sb'), lg = await git('log --graph --decorate --oneline --all -n 60');
    final gr = await runShell('$g log $scope --date-order -n $n --format=${sq(gitLogFormat)} 2>/dev/null');
    final br = await runShell(
      "$g for-each-ref --format='%(refname:short)' refs/heads refs/remotes 2>/dev/null",
    );
    emit({
      'op': 'git',
      'req': m['req'],
      'branch': '${b?['out']}'.trim(),
      'status': '${st?['out']}'.trimRight(),
      'log': '${lg?['out']}'.trimRight(),
      'graph': '${gr?['out']}',
      'branches': '${br?['out']}'.trim(),
    });
  }
}

/// Junta los bytes de stdout y entrega líneas completas. El '\n' (0x0A) nunca aparece dentro de un
/// carácter UTF-8 multibyte, así que se corta por bytes y cada línea se decodifica entera.
class LineDecoder {
  LineDecoder(this.onLine);
  final void Function(String) onLine;
  final _bytes = BytesBuilder();

  void add(Uint8List chunk) {
    _bytes.add(chunk);
    final all = _bytes.takeBytes();
    var start = 0;
    for (var i = 0; i < all.length; i++) {
      if (all[i] == 0x0A) {
        final line = utf8.decode(all.sublist(start, i), allowMalformed: true).trim();
        if (line.isNotEmpty) onLine(line);
        start = i + 1;
      }
    }
    if (start < all.length) _bytes.add(all.sublist(start));
  }
}

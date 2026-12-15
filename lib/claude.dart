import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'apps.dart';
import 'engine.dart';
import 'install.dart';
import 'pad.dart';
import 'projects.dart';
import 'stats.dart';
import 'tabs.dart';
import 'tts.dart';
import 'ui.dart';

// Claude Code en el teléfono (docs/terminal.md): engine propio, servidor MCP del
// launcher y política de permisos.

/// Para mostrar diálogos desde fuera del árbol (los pedidos de permiso del MCP).
final navigatorKey = GlobalKey<NavigatorState>();

final _rand = Random.secure();
String _hex(int bytes) => [for (var i = 0; i < bytes; i++) _rand.nextInt(256).toRadixString(16).padLeft(2, '0')].join();

String uuid4() {
  final h = _hex(16);
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-4${h.substring(13, 16)}-'
      '${'89ab'[_rand.nextInt(4)]}${h.substring(17, 20)}-${h.substring(20)}';
}

/// Token que comparten launcher, puente y MCP: se genera una vez y queda en prefs.
final Future<String> claudeToken = () async {
  final prefs = SharedPreferencesAsync();
  final t = await prefs.getString('claude_token');
  if (t != null) return t;
  final n = _hex(16);
  await prefs.setString('claude_token', n);
  return n;
}();


/// Un archivo elegido para adjuntar: copia en la carpeta de la app (path), nombre original y tamaño.
class Attachment {
  Attachment(this.path, this.name, this.size);
  final String path, name;
  final int size;

  /// El puente lo manda en una línea de JSON por el socket: más que esto lo ahoga.
  static const maxBytes = 20 * 1024 * 1024;
}

/// Selector de archivos del sistema (fotos, capturas, PDFs, lo que sea). Descarta los que pasan [Attachment.maxBytes].
Future<List<Attachment>> pickAttachments() async {
  final all = [
    for (final p in await native.invokeMethod<List>('pickFiles') ?? [])
      Attachment((p as Map)['path'] as String, p['name'] as String, (p['size'] as num).toInt()),
  ];
  for (final a in all.where((a) => a.size > Attachment.maxBytes)) {
    File(a.path).delete().ignore();
  }
  return all.where((a) => a.size <= Attachment.maxBytes).toList();
}

// ─── Uso del plan ────────────────────────────────────────────────────────────

/// Última info de límite para "five_hour", "seven_day" o "fable" (cualquier tipo que lo mencione).
Map<String, dynamic>? usageOf(Map<String, Map<String, dynamic>> usage, String which) => which == 'fable'
    ? usage.entries.where((e) => e.key.toLowerCase().contains('fable')).map((e) => e.value).firstOrNull
    : usage[which];

/// Ventanas de uso que trae un `rate_limit_info`, por nombre (five_hour, seven_day…). El porcentaje real viene en
/// `unifiedWindows.<ventana>.utilization` (fracción 0–1); el nivel de arriba solo trae `status` y `resetsAt`.
Map<String, Map<String, dynamic>> usageWindows(Map info) {
  final out = <String, Map<String, dynamic>>{};
  if (info['rateLimitType'] != null) {
    out['${info['rateLimitType']}'] = Map<String, dynamic>.from(info)..remove('unifiedWindows');
  }
  final w = info['unifiedWindows'];
  if (w is Map) {
    for (final e in w.entries) {
      if (e.value is Map) out['${e.key}'] = Map<String, dynamic>.from(e.value as Map);
    }
  }
  return out;
}

/// Porcentaje usado (0–100) si Claude lo informó; acepta fracción (0–1) o porcentaje.
double? usagePct(Map info) {
  final u = info['utilization'];
  return u is num ? (u <= 1 ? u * 100 : u).toDouble().clamp(0, 100) : null;
}

/// "en 2 h 5 min" hasta `resetsAt` (segundos o milisegundos desde 1970); null si no vino.
String? usageReset(Map info, DateTime now) {
  final r = info['resetsAt'];
  if (r is! num) return null;
  final at = DateTime.fromMillisecondsSinceEpoch((r > 1e12 ? r : r * 1000).toInt());
  final m = at.difference(now).inMinutes;
  if (m <= 0) return 'ya se reinició';
  return m >= 1440
      ? 'en ${m ~/ 1440} d ${m % 1440 ~/ 60} h'
      : m >= 60
      ? 'en ${m ~/ 60} h ${m % 60} min'
      : 'en $m min';
}

// ─── Puente ──────────────────────────────────────────────────────────────────

/// Estado de las sesiones de Claude: lo que manda el engine propio (`lib/engine.dart`). Las sesiones y sus eventos viven acá y no en la
/// pestaña, porque PageView destruye las páginas que no se ven.
class QueuedMsg {
  QueuedMsg(this.cwd, this.text, this.files, this.voice);
  final String cwd;
  String text; // editable mientras está en la cola
  final List<Attachment> files;
  bool voice; // idem: leer la respuesta en voz alta
}

class Bridge extends ChangeNotifier {
  Bridge() {
    _allowPrefs.getBool('auto_send_queue').then((v) {
      if (v != null) {
        autoSendQueue = v;
        notifyListeners();
      }
    });
    _allowPrefs.getBool('skip_default').then((v) {
      if (v != null) {
        skipDefault = v;
        notifyListeners();
      }
    });
    // con un turno en curso, servicio en primer plano: si Android mata al launcher, el MCP (permisos) muere
    var alive = false;
    addListener(() {
      if (busy.isNotEmpty == alive) return;
      alive = !alive;
      native.invokeMethod('keepAlive', alive).ignore();
    });
  }

  Engine? _engine; // claude corre por el server propio (lib/engine.dart)
  bool get connected => _engine != null;
  List<Map<String, dynamic>> sessions = [];
  final events = <String, List<Map<String, dynamic>>>{}; // id → eventos de stream-json
  final busy = <String>{}; // sesiones con un turno en curso
  /// Mensajes en cola por sesión: se mandan de verdad cuando termina el turno en curso (si el envío
  /// automático está activo) y mientras tanto se pueden quitar.
  final queue = <String, List<QueuedMsg>>{};
  bool autoSendQueue = true; // ajuste global (engranaje de TERMINAL)

  /// Ajuste global (SYS): las sesiones nuevas arrancan con "sin permisos" (`--dangerously-skip-permissions`) tildado.
  bool skipDefault = false;

  /// Sesiones que corren (o van a correr) con `--dangerously-skip-permissions`. Las ya registradas se leen de la
  /// lista de sesiones; las nuevas, que todavía no mandaron nada, viven solo acá y viajan con el primer `send`.
  final skipPerms = <String, bool>{};
  bool skipOf(String id) => skipPerms[id] ?? false;

  /// Borrador del mensaje por sesión: lo que había escrito si se cerró la caja sin enviar.
  final textDrafts = <String, String>{};

  /// Pedidos de permiso que se minimizaron (se tocó afuera del diálogo): siguen esperando, a la vista como aviso.
  final pendingApprovals = <PendingApproval>[];
  bool _queueHold = false; // mirando la cola: no sale nada hasta cerrarla
  bool get queueHold => _queueHold;
  set queueHold(bool v) {
    if (_queueHold == v) return;
    _queueHold = v;
    // al soltar, lo que quedó esperando (y ya no tiene un turno delante) sale
    if (!v && autoSendQueue) queue.keys.toList().forEach(sendNext);
    notifyListeners();
  }

  final voiceIds =
      <String>{}; // sesiones cuyo último mensaje se mandó con voz: al terminar el turno se lee la respuesta
  /// Modo conversacional: sesiones orquestadoras (Haiku) → la sesión de trabajo a la que delegan, y trabajos en curso (trabajo → orquestador).
  final orchIds = <String>{};
  final orchWorkers = <String, ({String id, String cwd})>{};
  final watching = <String, String>{};
  final _spoke = <String, int>{}; // orquestador: hasta dónde del texto en vivo ya se habló
  final live = <String, String>{}; // texto de la respuesta que Claude está escribiendo ahora (stream), por sesión
  final usage =
      <String, Map<String, dynamic>>{}; // última ventana de uso por nombre (five_hour, seven_day…), ver usageWindows
  List<String> commands = const []; // comandos y skills del último `system/init` (el selector "/" del mensaje)
  final approvedTurn = <String>{}; // sesiones con lo de bajo riesgo aprobado hasta el próximo mensaje
  final _open = <String, String>{}; // suscripciones id → cwd; se renuevan al reconectar
  String? status; // último aviso o error, para mostrar en la pestaña
  Future<bool>? _connecting;

  Timer? _statusTimer;

  /// Muestra un aviso (null lo borra). Se borra solo: dura más cuanto más largo es (4 a 15 s).
  void say(String? s) {
    status = s;
    _statusTimer?.cancel();
    if (s != null) {
      final ms = (3000 + s.length * 70).clamp(4000, 15000);
      _statusTimer = Timer(Duration(milliseconds: ms), () => say(null));
    }
    notifyListeners();
  }

  Future<bool> connect() => _connecting ??= _connect().whenComplete(() => _connecting = null);

  /// ¿Hay claude instalado por el instalador propio y el server andando?
  Future<bool> _ownEngineReady() async {
    if ((await shellStatus())?['backend'] != 'server') return false;
    await installer.check();
    return installer.version != null;
  }

  Future<bool> _connect() async {
    if (connected) return true;
    if (!await _ownEngineReady()) return false;
    _engine = Engine(_msg);
    _send({'op': 'hello'});
    refreshSessions();
    for (final MapEntry(key: id, value: cwd) in _open.entries) {
      events[id] = [];
      _send({'op': 'open', 'id': id, 'cwd': cwd});
    }
    say(null);
    return true;
  }

  /// Conecta por el engine propio. Si no se puede, dice qué falta.
  Future<void> connectOwn() async {
    say('Conectando…');
    if (await connect()) return;
    say('No conecté: instalá claude (INSTALAR CLAUDE) y arrancá el server propio en SYS > SHELL PROPIO.');
  }

  /// Corta y vuelve a conectar el engine. Corta las sesiones; siguen con el próximo mensaje.
  Future<void> reconnect() async {
    _drop();
    await connectOwn();
  }

  void _drop() {
    _engine = null;
    busy.clear();
    live.clear();
    notifyListeners();
  }

  void _send(Map<String, dynamic> m) => _engine?.handle(m);

  /// Un mensaje del engine propio.
  void _msg(Map<String, dynamic> m) {
    final id = m['id'] as String?;
    switch (m['op']) {
      case 'sessions':
        sessions = List<Map<String, dynamic>>.from(m['list'] as List);
        for (final s in sessions) {
          if (s['skip'] is bool) skipPerms['${s['id']}'] = s['skip'] as bool;
        }
      case 'event':
        final ev = m['event'] as Map<String, dynamic>;
        if (ev['type'] == 'stream_event') {
          // pedazos de texto en vivo: no van a events (serían cientos); se muestran hasta que llega el mensaje completo
          final e = ev['event'];
          final d = e is Map ? e['delta'] : null;
          if (e is Map && e['type'] == 'message_start') {
            live.remove(id);
            if (id != null) _spoke.remove(id);
          } else if (d is Map && d['type'] == 'text_delta') {
            live[id!] = '${live[id] ?? ''}${d['text']}';
            if (orchIds.contains(id)) _speakStream(id);
          }
          break;
        }
        if (ev['type'] == 'assistant' && orchIds.contains(id)) {
          if ((live[id] ?? '').isEmpty) live[id!] = [for (final b in blocksOf(ev)) if (b['type'] == 'text') '${b['text']}'].join(' ');
          _speakStream(id!, flush: true);
          _spoke.remove(id);
        }
        if (ev['type'] == 'assistant' || ev['type'] == 'result') live.remove(id);
        (events[id!] ??= []).add(ev);
        if (ev['type'] == 'rate_limit_event' && ev['rate_limit_info'] is Map) {
          final now = DateTime.now().millisecondsSinceEpoch;
          usageWindows(ev['rate_limit_info'] as Map).forEach((k, v) => usage[k] = v..['seen'] = now);
        }
        if (ev['type'] == 'result') {
          busy.remove(id);
          if (voiceIds.contains(id) && !orchIds.contains(id) && ev['is_error'] != true) {
            tts.speak(
              lastReply(events[id]!),
              session: sessions.where((s) => s['id'] == id).firstOrNull?['title'] as String? ?? 'sin título',
              announce: voiceIds.length > 1,
            );
          }
          // un trabajo delegado terminó: el orquestador se entera y se lo cuenta al usuario
          final orch = watching.remove(id);
          final worker = orch == null ? null : orchWorkers[orch];
          if (worker != null) {
            final r = lastReply(events[id]!);
            final ok = ev['is_error'] != true;
            enqueue(orch!, worker.cwd, '[RESULTADO DEL TRABAJO]${ok ? '' : ' (terminó con error)'} ${r.length > 1500 ? r.substring(0, 1500) : r}', voice: true);
          }
          // un turno cortado a mano (DETENER) no dispara el siguiente de la cola
          if (autoSendQueue && ev['is_error'] != true) Future.microtask(() => sendNext(id));
        }
        if (ev['type'] == 'system' && ev['subtype'] == 'init') {
          busy.add(id);
          commands = commandsFrom(ev); // para el selector "/" del mensaje
        }
      case 'exit':
        busy.remove(id);
        live.remove(id);
        refreshSessions();
      case 'hello':
        // último aviso de límite que guardó el puente: el USO muestra datos reales aunque todavía no hayas mandado nada
        final saved = m['usage'];
        if (saved is Map && saved['info'] is Map) {
          usageWindows(saved['info'] as Map).forEach((k, v) => usage.putIfAbsent(k, () => v..['seen'] = saved['ts']));
        }
      case 'file':
        _files.remove(m['req'])?.complete(m);
      case 'git':
        _git.remove(m['req'])?.complete(m);
      case 'stats':
        _stats.remove(m['req'])?.complete(m);
      case 'error':
        final msg = m['message'] as String?;
        busy.remove(id); // p. ej. no pudo lanzar claude
        live.remove(id);
        say(msg);
    }
    notifyListeners();
  }

  final _files = <String, Completer<Map>>{};

  /// Trae un archivo de Debian (lo que generó Claude) y lo deja en el caché; devuelve la ruta local.
  Future<String> fetchFile(String path) async {
    if (!connected) throw 'El puente no está conectado.';
    final req = uuid4();
    final c = _files[req] = Completer<Map>();
    _send({'op': 'file', 'req': req, 'path': path});
    final r = await c.future.timeout(const Duration(seconds: 30), onTimeout: () => {'error': 'no respondió'});
    _files.remove(req);
    if (r['error'] != null) throw '${r['error']}';
    final cache = await native.invokeMethod<String>('cacheDir');
    final dir = Directory('$cache/artifacts')..createSync(recursive: true);
    // carpeta propia por archivo: dos "index.html" distintos no se pisan
    final out = File('${dir.path}/${req.substring(0, 8)}/${r['name']}')..createSync(recursive: true);
    out.writeAsBytesSync(base64Decode(r['data'] as String));
    return out.path;
  }

  void refreshSessions() => _send({'op': 'sessions'});

  /// Importa a la lista las sesiones copiadas en [Engine.importSource] (solo con el motor propio).
  Future<String> importSessions() async {
    if (!await _connect() || _engine == null) throw 'Hace falta el motor propio (shell + claude instalado).';
    return _engine!.importSessions();
  }

  /// Pone el título de la sesión; vacío = vuelve al que arma Claude solo.
  void rename(String id, String title) => _send({'op': 'rename', 'id': id, 'title': title});

  /// Se suscribe una vez por conexión: el puente reenvía la historia y después lo nuevo.
  void open(String id, String cwd) {
    if (_open.containsKey(id)) return;
    _open[id] = cwd;
    events[id] = [];
    _send({'op': 'open', 'id': id, 'cwd': cwd});
  }

  /// Adjuntos pendientes por sesión (los elige ADJUNTAR en el mensaje; el puente los guarda en Debian).
  final drafts = <String, List<Attachment>>{};

  /// Deja un mensaje en cola; si la sesión está libre, se manda enseguida.

  /// Habla las oraciones que el orquestador ya completó en su texto en vivo, sin esperar a que termine el turno.
  void _speakStream(String id, {bool flush = false}) {
    final r = takeSentences(live[id] ?? '', _spoke[id] ?? 0, flush: flush);
    _spoke[id] = r.end;
    for (final s in r.done) {
      tts.speak(s);
    }
  }
  void enqueue(String id, String cwd, String text, {List<Attachment> files = const [], bool voice = false}) {
    if (!busy.contains(id)) return send(id, cwd, text, files: files, voice: voice);
    (queue[id] ??= []).add(QueuedMsg(cwd, text, files, voice));
    notifyListeners();
  }

  void unqueue(String id, QueuedMsg m) {
    queue[id]?.remove(m);
    for (final f in m.files) {
      File(f.path).delete().ignore();
    }
    notifyListeners();
  }

  /// Manda el primero de la cola si la sesión está libre.
  void sendNext(String id, {bool force = false}) {
    if (busy.contains(id) || (queueHold && !force)) return;
    final m = queue[id]?.firstOrNull;
    if (m == null) return;
    queue[id]!.remove(m);
    send(id, m.cwd, m.text, files: m.files, voice: m.voice);
  }

  void setPending(PendingApproval p, bool on) {
    on ? pendingApprovals.add(p) : pendingApprovals.remove(p);
    notifyListeners();
  }

  Future<void> setSkipDefault(bool v) async {
    skipDefault = v;
    notifyListeners();
    await _allowPrefs.setBool('skip_default', v);
  }

  /// Prende o apaga "sin permisos" en una sesión. Si ya tiene agente corriendo, el engine lo reinicia
  /// (con --resume, sin perder la conversación); un turno en curso se corta.
  void setSkip(String id, bool v) {
    if (skipOf(id) == v) return;
    skipPerms[id] = v;
    final restarts = busy.contains(id);
    if (restarts) {
      busy.remove(id);
      live.remove(id);
    }
    _send({'op': 'skip', 'id': id, 'skip': v});
    say(v ? 'Agente reiniciado SIN permisos.' : 'Agente reiniciado con permisos.');
    notifyListeners();
  }

  Future<void> setAutoSendQueue(bool v) async {
    autoSendQueue = v;
    notifyListeners();
    await _allowPrefs.setBool('auto_send_queue', v);
    if (v) queue.keys.toList().forEach(sendNext);
  }

  final _git = <String, Completer<Map>>{};

  /// Rama, estado e historial del repo de [cwd] (lo corre el puente en Debian): {branch, status, log, graph, branches}.
  /// [limit] commits del árbol y [ref] para ver una sola rama (null = todas).
  Future<Map> gitInfo(String cwd, {int? limit, String? ref}) => _gitReq({'cwd': cwd, 'limit': ?limit, 'ref': ?ref});

  /// Detalle de un commit (`git show --numstat`, sin parsear) del repo de [cwd].
  Future<String> gitShow(String cwd, String hash) async => '${(await _gitReq({'cwd': cwd, 'show': hash}))['show']}';

  /// Diff de un archivo dentro de un commit.
  Future<String> gitDiff(String cwd, String hash, String file) async =>
      '${(await _gitReq({'cwd': cwd, 'show': hash, 'file': file}))['diff']}';

  Future<Map> _gitReq(Map<String, dynamic> m) async {
    if (!connected) throw 'El puente no está conectado.';
    final req = uuid4();
    final c = _git[req] = Completer<Map>();
    _send({'op': 'git', 'req': req, ...m});
    final r = await c.future.timeout(const Duration(seconds: 20), onTimeout: () => {'error': 'no respondió'});
    _git.remove(req);
    if (r['error'] != null) throw '${r['error']}';
    return r;
  }

  final _stats = <String, Completer<Map>>{};

  /// Hechos de uso de Claude de los últimos [days] días (transcripts + registro de turnos), ver lib/stats.dart.
  /// Solo con el engine propio.
  Future<List<StatEv>> stats(int days) async {
    if (_engine == null) throw 'Las estadísticas necesitan CONECTAR en TERMINAL.';
    final req = uuid4();
    final c = _stats[req] = Completer<Map>();
    _send({'op': 'stats', 'req': req, 'days': days});
    final r = await c.future.timeout(const Duration(seconds: 60), onTimeout: () => {'error': 'no respondió'});
    _stats.remove(req);
    if (r['error'] != null) throw '${r['error']}';
    return [for (final e in r['events'] as List) ?StatEv.fromJson(e)];
  }

  void send(String id, String cwd, String text, {List<Attachment> files = const [], bool voice = false}) {
    if (busy.contains(id)) return; // un turno a la vez: mientras responde no se manda otro mensaje
    startMcp(); // sin él, claude arranca sin `approve` y no puede usar ninguna tool
    approvedTurn.remove(id);
    busy.add(id);
    if (voice) {
      voiceIds.add(id);
    } else {
      voiceIds.remove(id);
    }
    // claude no repite los mensajes del usuario: lo mostramos ya (la historia lo trae al reconectar)
    (events[id] ??= []).add({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [text, for (final f in files) '[adjunto: ${f.name}]'].where((t) => t.isNotEmpty).join('\n'),
      },
    });
    _send({
      'op': 'send',
      'id': id,
      'cwd': cwd,
      'text': text,
      if (skipPerms.containsKey(id)) 'skip': skipPerms[id],
      if (voice) 'voice': true, // el puente agrega la consigna de respuestas cortas
      if (orchIds.contains(id)) 'orch': true,
      if (files.isNotEmpty)
        'files': [
          for (final f in files) {'name': f.name, 'data': base64Encode(File(f.path).readAsBytesSync())},
        ],
    });
    for (final f in files) {
      File(f.path).delete().ignore(); // la copia ya está en el puente
    }
    notifyListeners();
  }


  /// Evento local (no viaja a claude ni queda en el transcript), p. ej. la charla del modo conversacional dentro de la consola.
  void addLocal(String id, Map<String, dynamic> ev) {
    (events[id] ??= []).add(ev);
    notifyListeners();
  }

  /// Quita un evento local agregado con [addLocal].
  void removeLocal(String id, Map ev) {
    events[id]?.remove(ev);
    notifyListeners();
  }

  /// Avisa un cambio de un evento local ya agregado (p. ej. el texto parcial que se va completando).
  void touchLocal() => notifyListeners();
  void stop(String id) => _send({'op': 'stop', 'id': id});

  void close(String id) => _send({'op': 'close', 'id': id});

  /// Borra la sesión del puente (proceso, registro, historia y adjuntos).
  void delete(String id) {
    events.remove(id);
    _open.remove(id);
    busy.remove(id);
    queue.remove(id);
    sessions = [
      for (final s in sessions)
        if (s['id'] != id) s,
    ];
    _send({'op': 'delete', 'id': id});
    notifyListeners();
  }

  String? cwdOf(String? id) =>
      id == null ? null : _open[id] ?? sessions.where((s) => s['id'] == id).firstOrNull?['cwd'] as String?;
}

final bridge = Bridge();

/// Bloques de contenido de un evento user/assistant (vacío si el contenido es texto plano).
Iterable<Map> blocksOf(Map ev) {
  final c = (ev['message'] as Map?)?['content'];
  return c is List ? c.whereType<Map>() : const [];
}

// ─── Política de permisos ────────────────────────────────────────────────────

enum Ask { allow, askTurn, askEach }

/// Nuestras tools llegan a approve como `mcp__launcher__<nombre>`.
String bareTool(String tool) => tool.startsWith('mcp__launcher__') ? tool.substring(15) : tool;

const _free = {
  'Read', 'Glob', 'Grep', 'LS', 'WebFetch', 'WebSearch', 'TodoWrite', 'Task', 'NotebookRead', //
  'BashOutput',
  'apps',
  'launch_app',
  'tabs_get',
  'projects_get',
  'project_new',
  'project_move',
  'session_move', // organizar la lista no destruye nada
  // ExitPlanMode no: el plan se muestra y se aprueba (_approve)
};
final _shellRead = RegExp(r'^\s*(settings\s+(get|list)|dumpsys|pm\s+(list|path)|getprop|cmd\s+package\s+list)\b');
final _chained = RegExp(r'[;&|>`\n]|\$\(');
// ponytail: heurística por texto; no ve `cd /etc && … > x`, `cp`, `tee` ni `sed -i` fuera del proyecto
final _danger = RegExp(
  r'(^|[^\w.-])(rm|mv|sudo|dd|adb)(?![\w.-])|git\s+push|git\s+reset\s+.*--hard'
  r'|(curl|wget)\b.*\|\s*(sudo\s+)?\w*sh\b|chmod\s+(-\w*R|--recursive)',
);
final _redirect = RegExp(r'>>?\s*([^\s;&|>]+)');

/// ¿[path] (absoluto o relativo a [cwd]) cae dentro de [cwd]? Sin cwd conocido, nada está adentro.
bool inside(String path, String cwd) {
  if (cwd.isEmpty || path.isEmpty || path.startsWith('~')) return false;
  final root = Uri.directory(cwd, windows: false);
  // Uri(path:) y no parse: un '?' o '#' en el nombre no corta el path
  return root.resolveUri(Uri(path: path)).path.startsWith(root.path);
}

/// Lectura libre; escribir en la carpeta y Bash sin peligro, una vez por turno; el resto, cada vez.
Ask decide(String tool, Map input, String cwd, {required bool turnApproved, Set<String> always = const {}}) {
  final t = bareTool(tool);
  final low = turnApproved ? Ask.allow : Ask.askTurn;
  if (_free.contains(t) || (always.contains(tool) && canAlwaysAllow(tool))) return Ask.allow;
  switch (t) {
    case 'Edit' || 'Write' || 'MultiEdit' || 'NotebookEdit':
      return inside('${input['file_path'] ?? input['notebook_path'] ?? ''}', cwd) ? low : Ask.askEach;
    case 'Bash':
      final c = '${input['command'] ?? ''}';
      final out = _redirect.allMatches(c).any((m) => m[1] != '/dev/null' && !inside(m[1]!, cwd));
      return _danger.hasMatch(c) || out ? Ask.askEach : low;
    case 'android_shell':
      final c = '${input['cmd'] ?? ''}';
      return _shellRead.hasMatch(c) && !_chained.hasMatch(c) ? Ask.allow : Ask.askEach;
  }
  return Ask.askEach;
}

/// Tools MCP de terceros (p. ej. de un plugin) que el usuario eligió "SIEMPRE PERMITIR". Las del propio launcher
/// (android_shell, install_apk, tabs_set, session_new…) nunca se ofrecen: siempre se confirman.
bool canAlwaysAllow(String tool) => tool.startsWith('mcp__') && !tool.startsWith('mcp__launcher__');

final alwaysAllowed = <String>{};
final _allowPrefs = SharedPreferencesAsync();
final Future<void> _allowLoaded = _allowPrefs
    .getStringList('always_allowed')
    .then((l) => alwaysAllowed.addAll(l ?? const []));

/// Comandos y skills que informa Claude Code en `system/init`: skills primero (lo que el usuario instaló), después
/// los comandos propios. Sin duplicados.
List<String> commandsFrom(Map init) {
  final skills = [for (final s in (init['skills'] as List? ?? const [])) '$s'];
  final all = [for (final c in (init['slash_commands'] as List? ?? const [])) '$c'];
  return {...skills, ...all}.toList();
}

/// Comandos que contienen [q] (sin importar mayúsculas ni la barra del principio); los que empiezan con [q] primero.
List<String> filterCommands(List<String> all, String q) {
  q = q.trim().toLowerCase().replaceFirst(RegExp('^/'), '');
  if (q.isEmpty) return all;
  final hits = [
    for (final c in all)
      if (c.toLowerCase().contains(q)) c,
  ];
  return [...hits.where((c) => c.toLowerCase().startsWith(q)), ...hits.where((c) => !c.toLowerCase().startsWith(q))];
}

/// Las últimas [n] tools que llamó Claude en [events] (de la más nueva a la más vieja).
List<({String name, Map input})> recentToolCalls(List<Map> events, {int n = 15}) {
  final out = <({String name, Map input})>[];
  for (final ev in events.reversed) {
    if (ev['type'] != 'assistant') continue;
    for (final b in blocksOf(ev).toList().reversed) {
      if (b['type'] != 'tool_use') continue;
      out.add((name: '${b['name']}', input: b['input'] is Map ? b['input'] as Map : const {}));
      if (out.length == n) return out;
    }
  }
  return out;
}

/// Qué tool, sobre qué y qué puede romper: el texto del diálogo de permiso.
String repercussions(String tool, Map input) {
  final t = bareTool(tool);
  final on = input['command'] ?? input['cmd'] ?? input['file_path'] ?? input['notebook_path'] ?? input['path'];
  final risk = switch (t) {
    'Edit' || 'Write' || 'MultiEdit' || 'NotebookEdit' =>
      'Cambia ese archivo. Fuera de la carpeta de la sesión puede tocar otros proyectos o tu configuración.',
    'Bash' => 'Corre en Debian: puede borrar o pisar archivos, instalar paquetes o subir cambios.',
    'android_shell' => 'Corre como shell de Android: puede cambiar ajustes, desinstalar o frenar apps.',
    'install_apk' => 'Instala o actualiza una app. Si es el launcher, se cierra y vuelve a abrir.',
    'tabs_set' => 'Reemplaza todas tus pestañas: las que no estén en la lista nueva se pierden.',
    'session_new' => 'Crea una sesión nueva de Claude (gasta uso de tu plan) y le manda un primer mensaje.',
    _ => 'Tool sin política conocida: no sé qué puede hacer.',
  };
  return '$t${on == null ? '' : ': $on'}\n$risk';
}

// ─── Servidor MCP ────────────────────────────────────────────────────────────

/// [why]: suma `description` (opcional): el título que el chat muestra en la caja de la tool.
Map<String, Object> _schema(Map<String, String> props, {bool why = false}) => {
  'type': 'object',
  'properties': {
    for (final MapEntry(:key, :value) in props.entries) key: {'type': value},
    if (why)
      'description': {
        'type': 'string',
        'description': 'Objetivo de esta llamada en 3 a 6 palabras en español (es el título que ve el usuario).',
      },
  },
  'required': props.keys.toList(),
};

const _whyProp = {
  'type': 'string',
  'description': 'Objetivo de esta llamada en 3 a 6 palabras en español (es el título que ve el usuario).',
};

final _tools = [
  {
    'name': 'approve',
    'description': 'Pide permiso al usuario en el launcher (es la de --permission-prompt-tool).',
    'inputSchema': _schema({'tool_name': 'string', 'input': 'object', 'tool_use_id': 'string'}),
  },
  {
    'name': 'android_shell',
    'description':
        'Corre un comando como usuario shell de Android por el shell propio (settings, pm, cmd, dumpsys, am…). '
        'Devuelve code, out y err.',
    'inputSchema': _schema({'cmd': 'string'}, why: true),
  },
  {
    'name': 'install_apk',
    'description':
        'Instala un APK con pm install -r por el shell propio. Responde antes de instalar (instalar el launcher '
        'lo cierra). La ruta tiene que estar en /sdcard: el shell no ve los archivos de Debian.',
    'inputSchema': _schema({'path': 'string'}, why: true),
  },
  {'name': 'apps', 'description': 'Apps instaladas, con cuántas veces se abrió cada una.', 'inputSchema': _schema({})},
  {
    'name': 'launch_app',
    'description': 'Abre una app por su package.',
    'inputSchema': _schema({'package': 'string'}, why: true),
  },
  {
    'name': 'tabs_get',
    'description': 'Pestañas del launcher (JSON: [{kind, name, ...config}]).',
    'inputSchema': _schema({}),
  },
  {
    'name': 'session_new',
    'description':
        'Crea una sesión nueva de Claude en el launcher y le manda el mensaje inicial. Con `project` (nombre o ruta '
        '"Padre/Hijo") la mete en ese proyecto de la lista de sesiones (lo crea, con sus padres, si no existe). El mensaje tiene que bastarse solo: la sesión nueva '
        'no ve esta conversación. `cwd` (opcional): carpeta absoluta; por defecto la de la sesión que llama.',
    'inputSchema': _schema({'message': 'string'}, why: true)
      ..['properties'] = {
        ...(_schema({'message': 'string'}, why: true)['properties']! as Map),
        'project': {'type': 'string', 'description': 'Nombre del proyecto donde va la sesión nueva (opcional).'},
        'cwd': {'type': 'string', 'description': 'Carpeta absoluta de la sesión nueva (opcional).'},
      },
  },
  {
    'name': 'delegate',
    'description':
        'Solo en el modo conversacional: le pasa una tarea a la sesión de trabajo (la que tiene herramientas, archivos y el repo). '
        '`task` tiene que bastarse sola: objetivo, contexto y qué devolver. El resultado llega después como mensaje.',
    'inputSchema': _schema({'task': 'string'})
      ..['properties'] = {
        'task': {'type': 'string', 'description': 'La tarea, que se baste sola.'},
        'say': {
          'type': 'string',
          'description': 'Frase corta (3 a 8 palabras) que se dice en voz alta YA, mientras el trabajo corre; ej. "dejame mirar el clima".',
        },
      },
  },
  {
    'name': 'projects_get',
    'description':
        'Árbol de proyectos de la lista de sesiones (JSON): cada proyecto con su `path` ("Padre/Hijo"), sus sesiones '
        '(id, title, cwd) y sus subproyectos, más las sesiones sueltas en `loose`.',
    'inputSchema': _schema({}),
  },
  {
    'name': 'project_new',
    'description':
        'Crea un proyecto vacío en la lista de sesiones; con `parent` (nombre, ruta "Padre/Hijo" o id) es un '
        'subproyecto de ese. Si ya existe uno con ese nombre en ese lugar, no duplica.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'description': 'Nombre del proyecto (sin "/").'},
        'parent': {'type': 'string', 'description': 'Proyecto padre (opcional; sin él va en la raíz).'},
        'description': _whyProp,
      },
      'required': ['name'],
    },
  },
  {
    'name': 'project_move',
    'description':
        'Mueve un proyecto (con todo lo que tiene adentro) a otro proyecto, o a la raíz si `parent` va vacío o falta. '
        'Rechaza los ciclos (un proyecto adentro de sí mismo o de un descendiente).',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'project': {'type': 'string', 'description': 'Proyecto a mover: ruta "Padre/Hijo", nombre único o id.'},
        'parent': {'type': 'string', 'description': 'Destino (ruta, nombre o id). Vacío = raíz.'},
        'description': _whyProp,
      },
      'required': ['project'],
    },
  },
  {
    'name': 'session_move',
    'description':
        'Mueve una sesión (por id, de projects_get) a un proyecto o subproyecto, o la deja suelta si `project` va '
        'vacío o falta.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'session': {'type': 'string', 'description': 'Id de la sesión.'},
        'project': {'type': 'string', 'description': 'Destino (ruta, nombre o id). Vacío = suelta.'},
        'description': _whyProp,
      },
      'required': ['session'],
    },
  },
  {
    'name': 'tabs_set',
    'description':
        'Reemplaza las pestañas del launcher; mismo formato que tabs_get. Tipos: ${tabKinds.keys.join(', ')}.',
    'inputSchema': _schema({'tabs': 'array'}, why: true),
  },
];

/// Escucha en 127.0.0.1:8766/mcp. JSON-RPC sin SSE; todo pedido lleva el token.
HttpServer? _mcp;
Future<void>? _binding;

/// Levanta el MCP si no está. Se puede llamar de más (al volver al launcher y antes de cada mensaje).
/// Tras reinstalarse, Android abre el launcher nuevo antes de que el viejo suelte el puerto: reintenta.
Future<void> startMcp() => _mcp != null ? Future.value() : _binding ??= _bind().whenComplete(() => _binding = null);

Future<void> _bind() async {
  for (var i = 0; i < 30; i++) {
    try {
      final s = _mcp = await HttpServer.bind(InternetAddress.loopbackIPv4, 8766);
      s.listen(_serve, onDone: () => _mcp = null);
      if (i > 0) bridge.say(null);
      return;
    } on SocketException catch (e) {
      bridge.say('Sin servidor de permisos (puerto 8766): $e. Reintentando…');
      await Future<void>.delayed(const Duration(seconds: 2));
    }
  }
}

Future<void> _serve(HttpRequest req) async {
  final res = req.response;
  try {
    if (req.uri.path != '/mcp') {
      res.statusCode = HttpStatus.notFound;
    } else if (req.headers.value('authorization') != 'Bearer ${await claudeToken}') {
      res.statusCode = HttpStatus.unauthorized;
    } else if (req.method != 'POST') {
      res.statusCode = HttpStatus.methodNotAllowed; // sin SSE
    } else {
      final msg = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
      final id = msg['id'];
      if (id == null) {
        res.statusCode = HttpStatus.accepted; // notificación
        return;
      }
      final params = (msg['params'] as Map?) ?? {};
      final Map<String, Object> reply = switch (msg['method']) {
        'initialize' => {
          'result': {
            'protocolVersion': params['protocolVersion'] ?? '2025-06-18',
            'capabilities': {'tools': {}},
            'serverInfo': {'name': 'launcher', 'version': '1'},
          },
        },
        'ping' => {'result': {}},
        'tools/list' => {
          'result': {'tools': _tools},
        },
        'tools/call' => {'result': await _call('${params['name']}', (params['arguments'] as Map?) ?? {}, req.uri)},
        _ => {
          'error': {'code': -32601, 'message': 'Método desconocido'},
        },
      };
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode({'jsonrpc': '2.0', 'id': id, ...reply}));
    }
  } catch (_) {
    res.statusCode = HttpStatus.badRequest;
  } finally {
    await res.close();
  }
}

Future<Map<String, Object>> _call(String name, Map args, Uri from) async {
  String text;
  var error = false;
  try {
    text = switch (name) {
      'approve' => await _approve(args, from),
      'android_shell' => jsonEncode(await runShell('${args['cmd']}')),
      'install_apk' => _install('${args['path']}'),
      'apps' => jsonEncode([
        for (final a in store.byUse) {'name': a.name, 'package': a.packageName, 'opens': store.uses(a.packageName)},
      ]),
      'launch_app' => await _launch('${args['package']}'),
      'tabs_get' => jsonEncode(tabStore.tabs),
      'tabs_set' => await _setTabs(args['tabs']),
      'session_new' => _sessionNew(args, from),
      'delegate' => _delegate(args, from),
      'projects_get' => jsonEncode(projectsTree()),
      'project_new' => _projectNew(args),
      'project_move' => _projectMove(args),
      'session_move' => _sessionMove(args),
      _ => throw 'Tool desconocida: $name',
    };
  } on PlatformException catch (e) {
    error = true;
    text = e.code == 'no-shell'
        ? 'El shell propio no está andando: andá a SYS > SHELL PROPIO y arrancalo.'
        : e.message ?? e.code;
  } catch (e) {
    error = true;
    text = '$e';
  }
  return {
    'content': [
      {'type': 'text', 'text': text},
    ],
    'isError': error,
  };
}

/// Comando como usuario shell por el server propio: {code, out, err}.
Future<Map?> runShell(String cmd) => native.invokeMethod<Map>('shell', {'cmd': cmd});

/// Estado del shell: {backend: server|none, serverAlive, uid, pid, paired, secureSettings}.
Future<Map?> shellStatus() => native.invokeMethod<Map>('shellStatus');

/// Arranca PairService (modo pair). null = ok, si no el mensaje de error.
Future<String?> shellPair() => native.invokeMethod<String>('shellPair');

/// Lanza o actualiza el server por ADB (bloquea unos segundos). true = quedó vivo.
Future<bool> shellStart() async => await native.invokeMethod<bool>('shellStart') == true;

/// Abre Ajustes de depuración inalámbrica. null = ok, si no el mensaje de error.
Future<String?> shellSettings() => native.invokeMethod<String>('shellSettings');

/// Apaga el server propio (`__quit__`). true = contestó bye.
Future<bool> shellStop() async => await native.invokeMethod<bool>('shellStop') == true;

/// Pide POST_NOTIFICATIONS (la notificación del emparejado la necesita). true = concedido.
Future<bool> notifPermission() async => await native.invokeMethod<bool>('notifPermission') == true;

/// Comando de shell que instala [path] leyéndolo con `cat` (uid shell lo puede leer en /sdcard) y pasándoselo a
/// `pm install -S <tamaño>` por stdin: así el sistema no abre la ruta y no choca con SELinux. Desacoplado
/// (setsid/nohup) porque instalar el launcher mata a la app; el resultado queda en [installLog].
String installCmd(String path) {
  final q = path.replaceAll("'", r"'\''");
  return "f='$q'; s=\$(stat -c %s \"\$f\") || exit 1; "
      "setsid nohup sh -c 'cat \"\$0\" | pm install -r -d -S \"\$1\"' \"\$f\" \"\$s\" > $installLog 2>&1 &";
}

const installLog = '/data/local/tmp/pixel-install.log';

String _install(String path) {
  // primero responde: si el APK es el launcher, instalarlo lo mata
  Future.delayed(const Duration(seconds: 1), () => runShell(installCmd(path))).catchError((_) => null);
  return 'Instalando $path en 1 s.';
}

Future<String> _launch(String pkg) async {
  if (!store.apps.any((a) => a.packageName == pkg)) throw 'No está instalada: $pkg';
  await store.launch(pkg);
  return 'Abierta.';
}

Future<String> _setTabs(Object? tabs) async {
  if (tabs is! List || tabs.any((t) => t is! Map || !tabKinds.containsKey(t['kind']) || t['name'] is! String)) {
    throw 'tabs: lista de {kind, name, ...}; kind es uno de ${tabKinds.keys.join(', ')}';
  }
  await tabStore.replace([for (final t in tabs) Map<String, dynamic>.from(t as Map)]);
  return 'Listo: ${tabs.length} pestañas.';
}

/// Pregunta de Claude (AskUserQuestion): burbuja con opciones numeradas y «Otro…».
/// Con 1–9 se elige por número. Devuelve la respuesta (varias separadas por coma si es múltiple), o null si se descarta.
Future<String?> askClaude(BuildContext ctx, Map q) {
  final opts = [
    for (final o in (q['options'] as List? ?? const []))
      if (o is Map) ('${o['label']}', '${o['description'] ?? ''}'),
  ];
  final multi = q['multiSelect'] == true;
  final chosen = <String>[];
  return showPixelDialog<String>(
    ctx,
    '${q['header'] ?? 'Claude pregunta'}',
    (c) => StatefulBuilder(
      builder: (c, setLocal) {
        void pick(String label) {
          if (!multi) return Navigator.pop(c, label);
          setLocal(() => chosen.contains(label) ? chosen.remove(label) : chosen.add(label));
        }

        Future<void> other() async {
          final t = (await askText(c, 'Otro'))?.trim();
          if (t == null || t.isEmpty || !c.mounted) return;
          pick(t);
        }

        return Focus(
          onKeyEvent: (_, e) {
            final n = e is KeyDownEvent ? int.tryParse(e.character ?? '') : null;
            if (n == null || n < 1 || n > opts.length + 1) return KeyEventResult.ignored;
            n <= opts.length ? pick(opts[n - 1].$1) : other();
            return KeyEventResult.handled;
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('${q['question']}', style: Px.text),
              const SizedBox(height: 8),
              for (final (i, (label, desc)) in opts.indexed)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: PixelTile(
                    autofocus: i == 0,
                    maxLines: 3,
                    selected: chosen.contains(label),
                    label: '${i + 1}  $label${desc.isEmpty ? '' : '\n$desc'}',
                    onTap: () => pick(label),
                  ),
                ),
              PixelTile(label: '${opts.length + 1}  Otro…', onTap: other),
              if (multi) ...[
                const SizedBox(height: 4),
                PixelTile(
                  label: 'LISTO (${chosen.length})',
                  onTap: chosen.isEmpty ? null : () => Navigator.pop(c, chosen.join(', ')),
                ),
              ],
            ],
          ),
        );
      },
    ),
  );
}

/// `delegate` (solo el orquestador del modo conversacional): manda la tarea a la sesión de trabajo. Cuando esa sesión
/// termine el turno, el resultado vuelve al orquestador (ver el hook de `result` en `Bridge`).
String _delegate(Map args, Uri from) {
  final orch = from.queryParameters['session'];
  final worker = orch == null ? null : bridge.orchWorkers[orch];
  if (worker == null) throw 'delegate solo existe en el modo conversacional.';
  final task = '${args['task'] ?? ''}'.trim();
  if (task.isEmpty) throw 'Falta `task`: la tarea, que se baste sola.';
  final say = '${args['say'] ?? ''}'.trim();
  if (say.isNotEmpty) tts.speak(say); // relleno inmediato: sin esperar otra vuelta del modelo
  bridge.watching[worker.id] = orch!;
  bridge.enqueue(worker.id, worker.cwd, task);
  return 'Delegado. Va a tardar: seguí conversando y cuando termine te llega un mensaje [RESULTADO DEL TRABAJO].';
}

/// `session_new`: sesión nueva (en un proyecto, si se pidió) con su mensaje inicial. No cambia la pestaña: la que
/// llama sigue donde está y la nueva aparece en la lista de sesiones.
String _sessionNew(Map args, Uri from) {
  final message = '${args['message'] ?? ''}'.trim();
  if (message.isEmpty) throw 'Falta `message`: el primer mensaje de la sesión nueva.';
  final given = '${args['cwd'] ?? ''}'.trim();
  final cwd = given.isNotEmpty ? given : (from.queryParameters['cwd'] ?? '/root');
  if (!cwd.startsWith('/')) throw '`cwd` tiene que ser una ruta absoluta: $cwd';
  final name = '${args['project'] ?? ''}'.trim();
  final id = uuid4();
  if (name.isNotEmpty) projects.add(projects.ensurePath(name), id);
  bridge
    ..open(id, cwd)
    ..send(id, cwd, message);
  Future<void>.delayed(const Duration(seconds: 2), bridge.refreshSessions);
  return 'Sesión creada${name.isEmpty ? '' : ' en el proyecto "$name"'} ($cwd, id $id). Ya está trabajando en el mensaje.';
}

/// El árbol de proyectos y sesiones tal como se ve en la lista (para `projects_get`).
Map<String, Object> projectsTree() {
  Map<String, Object> sess(String id) {
    final s = bridge.sessions.where((s) => s['id'] == id).firstOrNull;
    return {'id': id, 'title': s?['title'] ?? '(sin título)', 'cwd': s?['cwd'] ?? ''};
  }

  Map<String, Object> node(Map<String, dynamic> p) => {
    'id': p['id'] as String,
    'name': p['name'] as String,
    'path': projects.pathOf(p),
    'sessions': [
      for (final id in projects.idsOf(p))
        if (bridge.sessions.any((s) => s['id'] == id)) sess(id),
    ],
    'projects': [for (final c in projects.children(p['id'] as String)) node(c)],
  };

  final grouped = {for (final p in projects.list) ...projects.idsOf(p)};
  return {
    'projects': [for (final p in projects.children(null)) node(p)],
    'loose': [
      for (final s in bridge.sessions)
        if (!grouped.contains(s['id'])) sess(s['id'] as String),
    ],
  };
}

Map<String, dynamic> _needProject(Object? ref, String what) =>
    projects.resolve('${ref ?? ''}') ?? (throw 'No encuentro el proyecto $what "${ref ?? ''}". Mirá projects_get.');

/// `project_new`: proyecto vacío, en la raíz o adentro de `parent`.
String _projectNew(Map args) {
  final name = SessionProjects.clean('${args['name'] ?? ''}');
  if (name.isEmpty) throw 'Falta `name`.';
  final parentRef = '${args['parent'] ?? ''}'.trim();
  final parent = parentRef.isEmpty ? null : _needProject(parentRef, 'padre')['id'] as String;
  final dup = projects.children(parent).where((c) => '${c['name']}'.toLowerCase() == name.toLowerCase()).firstOrNull;
  if (dup != null) return 'Ya existía: "${projects.pathOf(dup)}" (id ${dup['id']}).';
  final id = projects.create(name, const [], parent: parent);
  return 'Proyecto creado: "${projects.pathOf(projects.byId(id)!)}" (id $id).';
}

/// `project_move`: un proyecto, con su contenido, adentro de otro (o a la raíz).
String _projectMove(Map args) {
  final p = _needProject(args['project'], '');
  final parentRef = '${args['parent'] ?? ''}'.trim();
  final dest = parentRef.isEmpty ? null : _needProject(parentRef, 'destino');
  if (!projects.moveProject(p['id'] as String, dest?['id'] as String?)) {
    throw 'No se puede mover "${projects.pathOf(p)}" adentro de "${dest == null ? '' : projects.pathOf(dest)}": quedaría dentro de sí mismo.';
  }
  return 'Movido: "${projects.pathOf(p)}".';
}

/// `session_move`: una sesión a un proyecto (o suelta).
String _sessionMove(Map args) {
  final id = '${args['session'] ?? ''}'.trim();
  if (!bridge.sessions.any((s) => s['id'] == id)) throw 'No existe la sesión "$id". Mirá projects_get.';
  final ref = '${args['project'] ?? ''}'.trim();
  if (ref.isEmpty) {
    projects.remove(id);
    return 'Sesión suelta (sin proyecto).';
  }
  final p = _needProject(ref, '');
  projects.add(p['id'] as String, id);
  return 'Sesión movida a "${projects.pathOf(p)}".';
}

/// ExitPlanMode: muestra el plan y pide aprobarlo (antes pasaba solo). Sin pantalla se deniega para no ejecutar a ciegas.
Future<String> _approvePlan(Map input, bool auto) async {
  final ctx = navigatorKey.currentContext;
  final ok =
      auto ||
      (ctx != null &&
          await showPixelDialog<bool>(
                ctx,
                'Plan de Claude',
                (c) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('${input['plan'] ?? '(sin texto)'}', style: Px.text),
                    const SizedBox(height: 8),
                    PixelTile(
                      autofocus: true,
                      label: '${padLabel(PadButton.ok)} APROBAR PLAN',
                      onTap: () => Navigator.pop(c, true),
                    ),
                    const SizedBox(height: 4),
                    PixelTile(
                      label: '${padLabel(PadButton.back)} SEGUIR AJUSTANDO',
                      onTap: () => Navigator.pop(c, false),
                    ),
                  ],
                ),
              ) ==
              true);
  return jsonEncode(
    ok
        ? {'behavior': 'allow', 'updatedInput': input}
        : {
            'behavior': 'deny',
            'message': 'El usuario no aprobó el plan: seguí en modo plan y ajustalo con lo que te diga.',
          },
  );
}

/// El pedido de permiso de Claude: según la política, deja pasar o pregunta con un diálogo pixel.
/// El puente pone la sesión y su carpeta en la URL del MCP (`/mcp?session=…&cwd=…`).
Future<String> _approve(Map args, Uri from) async {
  final tool = '${args['tool_name']}';
  final input = (args['input'] as Map?) ?? {};
  final id = from.queryParameters['session'];
  final cwd = from.queryParameters['cwd'] ?? bridge.cwdOf(id) ?? '';
  // el orquestador de voz solo puede delegar: sin diálogos que lo frenen en plena conversación
  if (tool == 'mcp__launcher__delegate' && bridge.orchWorkers.containsKey(id)) {
    return jsonEncode({'behavior': 'allow', 'updatedInput': input});
  }
  if (bareTool(tool) == 'AskUserQuestion') {
    // no es un permiso: es Claude preguntando. Se responde en `answers` por texto de pregunta.
    final answers = <String, String>{};
    for (final q in (input['questions'] as List? ?? const []).whereType<Map>()) {
      final ctx = navigatorKey.currentContext;
      final a = ctx == null ? null : await askClaude(ctx, q);
      if (a == null) return jsonEncode({'behavior': 'deny', 'message': 'El usuario no respondió la pregunta.'});
      answers['${q['question']}'] = a;
    }
    return jsonEncode({
      'behavior': 'allow',
      'updatedInput': {...input, 'answers': answers},
    });
  }
  await _allowLoaded;
  final ask = decide(tool, input, cwd, turnApproved: bridge.approvedTurn.contains(id), always: alwaysAllowed);
  // modo AUTO de la pestaña que muestra esta sesión: todo permitido, sin preguntar
  final auto = tabStore.tabs.any((t) => t['session'] == id && t['auto'] == true);
  if (bareTool(tool) == 'ExitPlanMode') return _approvePlan(input, auto);
  var ok = auto || ask == Ask.allow;
  if (!ok && navigatorKey.currentContext != null) {
    final title = ask == Ask.askTurn ? '¿Permitir? (vale por este turno)' : '¿Permitir?';
    Object? answer;
    // Tocar afuera (o atrás) no rechaza: minimiza el pedido a un aviso y Claude sigue esperando la respuesta.
    // Solo PERMITIR / DENEGAR deciden. Tocar el aviso vuelve a abrir el diálogo.
    while (answer == null) {
      final ctx = navigatorKey.currentContext;
      if (ctx == null || !ctx.mounted) break;
      answer = await _askPermission(ctx, title, tool, input);
      if (answer != null) break;
      final p = PendingApproval('${bareTool(tool)} espera permiso: tocá para responder', Completer<void>());
      bridge.setPending(p, true);
      await p.reopen.future;
      bridge.setPending(p, false);
    }
    if (answer == 'always') {
      alwaysAllowed.add(tool);
      _allowPrefs.setStringList('always_allowed', alwaysAllowed.toList());
    }
    ok = answer == true || answer == 'always';
    if (ok && ask == Ask.askTurn && id != null) bridge.approvedTurn.add(id);
  }
  return jsonEncode(
    ok ? {'behavior': 'allow', 'updatedInput': input} : {'behavior': 'deny', 'message': 'El usuario no lo permitió.'},
  );
}

/// Un pedido de permiso minimizado: [reopen] se completa cuando el usuario toca el aviso.
class PendingApproval {
  PendingApproval(this.label, this.reopen);
  final String label;
  final Completer<void> reopen;
}

/// Diálogo de permiso. Devuelve true / 'always' / false, o null si se cerró tocando afuera.
Future<Object?> _askPermission(BuildContext ctx, String title, String tool, Map input) =>
    showPixelDialog<Object>(
      ctx,
      title,
      (c) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(repercussions(tool, input), style: Px.text),
          const SizedBox(height: 8),
          PixelTile(autofocus: true, label: '${padLabel(PadButton.ok)} PERMITIR', onTap: () => Navigator.pop(c, true)),
          const SizedBox(height: 4),
          if (canAlwaysAllow(tool)) ...[
            const SizedBox(height: 4),
            PixelTile(label: 'SIEMPRE PERMITIR ESTA TOOL', onTap: () => Navigator.pop(c, 'always')),
          ],
          const SizedBox(height: 4),
          PixelTile(label: '${padLabel(PadButton.back)} DENEGAR', onTap: () => Navigator.pop(c, false)),
        ],
      ),
    );

import 'dart:convert';

/// Analíticas de uso de Claude en la TERMINAL (dashboard de SYS). Lógica pura, sin Flutter, con tests.
///
/// De dónde sale cada dato:
/// - Transcripts de claude (`~/.claude/projects/<carpeta>/<sesión>.jsonl`): mensajes del usuario, tools usadas y tokens por
///   respuesta (`message.usage`). Tienen todo el historial, también el de antes de esta función.
/// - Registro de turnos (`~/.pixel/stats.jsonl`, lo escribe el engine al llegar cada `result` del stream): costo en dólares y
///   duración, que los transcripts no traen. Solo cuenta desde que existe el archivo.
/// - Límites de 5 horas / semanal: el último `rate_limit_event` (ya lo guarda el Bridge en `usage`), no se acumula acá.

/// Un hecho suelto con hora y sesión. Tipos: `m` mensaje del usuario, `t` uso de una tool (name), `u` tokens de una
/// respuesta (v = entrada, salida, caché leída, caché escrita), `r` turno terminado (v = costo US$, ms, error 0/1).
class StatEv {
  const StatEv(this.kind, this.ts, this.sid, {this.name = '', this.v = const []});
  final String kind;
  final int ts; // ms desde 1970
  final String sid;
  final String name;
  final List<num> v;

  List<Object> toJson() => [kind, ts, sid, name, ...v];

  static StatEv? fromJson(Object? o) {
    if (o is! List || o.length < 4) return null;
    return StatEv(o[0] as String, (o[1] as num).toInt(), o[2] as String, name: o[3] as String, v: [for (final n in o.skip(4)) n as num]);
  }

  @override
  bool operator ==(Object other) =>
      other is StatEv && other.kind == kind && other.ts == ts && other.sid == sid && other.name == name && _same(other.v, v);
  @override
  int get hashCode => Object.hash(kind, ts, sid, name);
  @override
  String toString() => 'StatEv($kind, $ts, $sid, $name, $v)';
}

bool _same(List a, List b) => a.length == b.length && [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((e) => e);

int? _ms(Object? iso) => iso is String ? DateTime.tryParse(iso)?.millisecondsSinceEpoch : null;
int _n(Object? v) => v is num ? v.toInt() : 0;

/// Hechos de un transcript. Claude escribe una línea por bloque de contenido y repite el `usage` con el mismo
/// `message.id`: se cuenta una sola vez por id (queda el último, que trae la salida completa), y cada `tool_use` por su id.
List<StatEv> parseTranscript(String jsonl, String sid) {
  final out = <StatEv>[];
  final usageAt = <String, int>{}; // message.id → posición en [out]
  final tools = <String>{};
  for (final line in const LineSplitter().convert(jsonl)) {
    if (!line.contains('"type"')) continue;
    final Map o;
    try {
      o = jsonDecode(line) as Map;
    } catch (_) {
      continue;
    }
    final ts = _ms(o['timestamp']);
    final msg = o['message'];
    if (ts == null || msg is! Map || o['isSidechain'] == true) continue;
    if (o['type'] == 'user' && o['isMeta'] != true) {
      final c = msg['content'];
      final text = c is String ? c : (c is List ? [for (final b in c) if (b is Map && b['type'] == 'text') '${b['text']}'].join(' ') : '');
      // los tool_result y los avisos del sistema (<command-…>, <local-command-…>) no son mensajes del usuario
      if (text.trim().isNotEmpty && !text.trimLeft().startsWith('<command-') && !text.trimLeft().startsWith('<local-command')) {
        out.add(StatEv('m', ts, sid));
      }
    } else if (o['type'] == 'assistant') {
      final u = msg['usage'];
      if (u is Map) {
        final e = StatEv(
          'u',
          ts,
          sid,
          name: '${msg['model'] ?? ''}',
          v: [_n(u['input_tokens']), _n(u['output_tokens']), _n(u['cache_read_input_tokens']), _n(u['cache_creation_input_tokens'])],
        );
        final id = '${msg['id'] ?? ''}';
        final at = id.isEmpty ? null : usageAt[id];
        if (at != null) {
          out[at] = e;
        } else {
          if (id.isNotEmpty) usageAt[id] = out.length;
          out.add(e);
        }
      }
      final c = msg['content'];
      if (c is List) {
        for (final b in c) {
          if (b is Map && b['type'] == 'tool_use' && tools.add('${b['id']}')) out.add(StatEv('t', ts, sid, name: '${b['name']}'));
        }
      }
    }
  }
  return out;
}

/// Una línea del registro de turnos que escribe el engine (ver [turnRecord]).
List<StatEv> parseTurnLog(String jsonl) {
  final out = <StatEv>[];
  for (final line in const LineSplitter().convert(jsonl)) {
    try {
      final o = jsonDecode(line) as Map;
      out.add(
        StatEv('r', _n(o['ts']), '${o['sid']}', v: [(o['cost'] as num?) ?? 0, _n(o['dur']), o['err'] == true ? 1 : 0]),
      );
    } catch (_) {}
  }
  return out;
}

/// Línea del registro de turnos a partir del evento `result` del stream; null si no trae nada útil.
Map<String, Object>? turnRecord(String sid, Map ev, int now) {
  final cost = ev['total_cost_usd'], dur = ev['duration_ms'];
  if (cost is! num && dur is! num) return null;
  return {'ts': now, 'sid': sid, 'cost': cost is num ? cost : 0, 'dur': dur is num ? dur.toInt() : 0, 'err': ev['is_error'] == true};
}

class DayStat {
  int msgs = 0, tokens = 0, tools = 0; // tokens = entrada + salida (sin caché)
  double cost = 0;
}

class Stats {
  Stats(this.days);
  final List<(DateTime, DayStat)> days; // un casillero por día local, de más viejo a más nuevo
  final tools = <String, int>{};
  final hours = List<int>.filled(24, 0); // mensajes del usuario por hora local
  final sessions = <String>{};
  final models = <String, int>{}; // modelo → tokens (entrada + salida)
  int msgs = 0, tokensIn = 0, tokensOut = 0, cacheRead = 0, cacheWrite = 0, toolCalls = 0, workMs = 0, turns = 0, failed = 0;
  double cost = 0;
  bool hasCost = false; // ¿hay al menos un turno registrado? (si no, el costo es "sin datos", no 0)

  int get tokens => tokensIn + tokensOut;

  /// Herramientas de más a menos usada (nombres sin el prefijo `mcp__<server>__`).
  List<(String, int)> get topTools {
    final m = <String, int>{};
    tools.forEach((k, v) => m.update(k.replaceFirst(RegExp(r'^mcp__[^_]+(?:_[^_]+)*__'), ''), (x) => x + v, ifAbsent: () => v));
    return (m.entries.toList()..sort((a, b) => b.value != a.value ? b.value.compareTo(a.value) : a.key.compareTo(b.key)))
        .map((e) => (e.key, e.value))
        .toList();
  }
}

DateTime dayOf(DateTime t) => DateTime(t.year, t.month, t.day);

/// Junta los hechos de los últimos [days] días (contando hoy) respecto de [now], en hora local.
Stats aggregate(Iterable<StatEv> evs, {required int days, required DateTime now}) {
  final today = dayOf(now);
  final first = DateTime(today.year, today.month, today.day - (days - 1));
  final s = Stats([for (var i = 0; i < days; i++) (DateTime(first.year, first.month, first.day + i), DayStat())]);
  for (final e in evs) {
    final t = DateTime.fromMillisecondsSinceEpoch(e.ts);
    final d = dayOf(t);
    final i = DateTime.utc(d.year, d.month, d.day).difference(DateTime.utc(first.year, first.month, first.day)).inDays;
    if (i < 0 || i >= days) continue;
    final day = s.days[i].$2;
    s.sessions.add(e.sid);
    switch (e.kind) {
      case 'm':
        s.msgs++;
        day.msgs++;
        s.hours[t.hour]++;
      case 't':
        s.toolCalls++;
        day.tools++;
        s.tools.update(e.name, (x) => x + 1, ifAbsent: () => 1);
      case 'u':
        final inp = e.v[0].toInt(), outp = e.v[1].toInt();
        s.tokensIn += inp;
        s.tokensOut += outp;
        s.cacheRead += e.v[2].toInt();
        s.cacheWrite += e.v[3].toInt();
        day.tokens += inp + outp;
        if (e.name.isNotEmpty) s.models.update(e.name, (x) => x + inp + outp, ifAbsent: () => inp + outp);
      case 'r':
        s.hasCost = true;
        s.turns++;
        s.cost += e.v[0].toDouble();
        day.cost += e.v[0].toDouble();
        s.workMs += e.v[1].toInt();
        s.failed += e.v[2].toInt();
    }
  }
  return s;
}

/// 1234 → "1,2 k", 2 500 000 → "2,5 M".
String compact(num n) => n >= 1e6
    ? '${(n / 1e6).toStringAsFixed(1).replaceFirst('.', ',')} M'
    : n >= 1e3
    ? '${(n / 1e3).toStringAsFixed(n >= 1e4 ? 0 : 1).replaceFirst('.', ',')} k'
    : '${n.toInt()}';

/// 3 725 000 ms → "1 h 2 min"; menos de un minuto, en segundos.
String duration(int ms) {
  final m = ms ~/ 60000;
  if (m >= 60) return '${m ~/ 60} h ${m % 60} min';
  return m >= 1 ? '$m min' : '${ms ~/ 1000} s';
}

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/stats.dart';

String iso(DateTime t) => t.toUtc().toIso8601String();

void main() {
  final now = DateTime(2026, 12, 13, 18, 30);
  final d12 = DateTime(2026, 12, 12, 9, 5);
  final d13 = DateTime(2026, 12, 13, 17, 0);

  String line(Map m) => jsonEncode(m);

  final transcript = [
    line({'type': 'user', 'timestamp': iso(d12), 'message': {'role': 'user', 'content': 'hola'}}),
    // tool_result: no es un mensaje del usuario
    line({'type': 'user', 'timestamp': iso(d12), 'message': {'content': [{'type': 'tool_result', 'content': 'x'}]}}),
    line({'type': 'user', 'timestamp': iso(d12), 'message': {'content': '<command-name>/x</command-name>'}}),
    line({'type': 'user', 'isMeta': true, 'timestamp': iso(d12), 'message': {'content': 'meta'}}),
    // el mismo message.id escrito dos veces (un bloque por línea): cuenta una vez, con la salida final
    line({
      'type': 'assistant', 'timestamp': iso(d12),
      'message': {'id': 'm1', 'model': 'claude-x', 'usage': {'input_tokens': 10, 'output_tokens': 5, 'cache_read_input_tokens': 100, 'cache_creation_input_tokens': 7},
        'content': [{'type': 'tool_use', 'id': 't1', 'name': 'Bash'}]},
    }),
    line({
      'type': 'assistant', 'timestamp': iso(d12),
      'message': {'id': 'm1', 'model': 'claude-x', 'usage': {'input_tokens': 10, 'output_tokens': 40, 'cache_read_input_tokens': 100, 'cache_creation_input_tokens': 7},
        'content': [{'type': 'tool_use', 'id': 't1', 'name': 'Bash'}, {'type': 'tool_use', 'id': 't2', 'name': 'mcp__launcher__tabs_get'}]},
    }),
    line({'type': 'assistant', 'isSidechain': true, 'timestamp': iso(d12), 'message': {'id': 'z', 'usage': {'output_tokens': 999}}}),
    'no es json',
    line({'type': 'user', 'timestamp': iso(d13), 'message': {'content': [{'type': 'text', 'text': 'otra'}]}}),
  ].join('\n');

  test('parseTranscript: mensajes reales, tokens una vez por id y tools por id', () {
    final e = parseTranscript(transcript, 's1');
    expect(e.where((x) => x.kind == 'm').length, 2);
    final u = e.where((x) => x.kind == 'u').single;
    expect(u.v, [10, 40, 100, 7]);
    expect(u.name, 'claude-x');
    expect(e.where((x) => x.kind == 't').map((x) => x.name), ['Bash', 'mcp__launcher__tabs_get']);
  });

  test('aggregate: por día local, hora, tokens, tools y sesiones', () {
    final r = parseTurnLog(
      '${line({'ts': d12.millisecondsSinceEpoch, 'sid': 's1', 'cost': 0.25, 'dur': 90000, 'err': false})}\n'
      '${line({'ts': d13.millisecondsSinceEpoch, 'sid': 's2', 'cost': 0.5, 'dur': 30000, 'err': true})}\n'
      'basura',
    );
    final s = aggregate([...parseTranscript(transcript, 's1'), ...r], days: 3, now: now);
    expect(s.days.length, 3);
    expect(s.days.map((d) => d.$1.day), [11, 12, 13]);
    expect(s.days[0].$2.msgs, 0); // día vacío
    expect(s.days[1].$2.msgs, 1);
    expect(s.days[1].$2.tokens, 50);
    expect(s.days[2].$2.msgs, 1);
    expect(s.msgs, 2);
    expect(s.hours[9], 1);
    expect(s.hours[17], 1);
    expect((s.tokensIn, s.tokensOut, s.cacheRead, s.cacheWrite), (10, 40, 100, 7));
    expect(s.topTools, [('Bash', 1), ('tabs_get', 1)]);
    expect(s.sessions, {'s1', 's2'});
    expect(s.cost, closeTo(0.75, 1e-9));
    expect(s.days[2].$2.cost, 0.5);
    expect((s.workMs, s.turns, s.failed), (120000, 2, 1));
    expect(s.hasCost, isTrue);
    expect(s.models, {'claude-x': 50});
  });

  test('aggregate: lo que cae fuera de la ventana no cuenta, y sin turnos no hay costo', () {
    final old = DateTime(2026, 12, 1, 12);
    final s = aggregate([StatEv('m', old.millisecondsSinceEpoch, 'a')], days: 7, now: now);
    expect(s.msgs, 0);
    expect(s.sessions, isEmpty);
    expect(s.hasCost, isFalse);
  });

  test('turnRecord, StatEv.json, compact y duration', () {
    expect(turnRecord('s', {'type': 'result'}, 1), isNull);
    expect(turnRecord('s', {'total_cost_usd': 0.1, 'duration_ms': 2500.0, 'is_error': true}, 5), {'ts': 5, 'sid': 's', 'cost': 0.1, 'dur': 2500, 'err': true});
    final e = StatEv('u', 1, 's', name: 'm', v: [1, 2, 3, 4]);
    expect(StatEv.fromJson(jsonDecode(jsonEncode(e.toJson()))), e);
    expect(compact(950), '950');
    expect(compact(1234), '1,2 k');
    expect(compact(25000), '25 k');
    expect(compact(2500000), '2,5 M');
    expect(duration(3725000), '1 h 2 min');
    expect(duration(45000), '45 s');
  });
}

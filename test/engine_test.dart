import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:pixel_launcher/apps.dart' show native;
import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/engine.dart';
import 'package:pixel_launcher/lang.dart';

void main() {
  test('LineDecoder: líneas partidas entre tramas, incluso en medio de un carácter UTF-8', () {
    final got = <String>[];
    final d = LineDecoder(got.add);
    final b = utf8.encode('{"a":"ñ"}\n{"b":1}\n');
    d.add(Uint8List.fromList(b.sublist(0, 6))); // corta dentro de la ñ
    expect(got, isEmpty);
    d.add(Uint8List.fromList(b.sublist(6, 14)));
    expect(got, ['{"a":"ñ"}']);
    d.add(Uint8List.fromList(b.sublist(14)));
    expect(got, ['{"a":"ñ"}', '{"b":1}']);
  });

  test('realCwd: /root de Debian pasa a la carpeta propia, lo demás queda', () {
    expect(realCwd('/root/x/y'), endsWith('/pixel/root/x/y'));
    expect(realCwd('/root'), endsWith('/pixel/root'));
    expect(realCwd('/sdcard/p'), '/sdcard/p');
  });

  test('sq escapa comillas simples', () {
    expect(sq("a'b"), "'a'\\''b'");
  });

  test('sessionArgs: stream-json, MCP, permisos, tools negadas y --resume o --session-id', () {
    final a = sessionArgs(id: 'X', resume: false, mcpJson: '{}', plugin: true);
    expect(a, containsAll(['--input-format', 'stream-json', '--permission-prompt-tool', 'mcp__launcher__approve']));
    expect(a.sublist(a.length - 2), ['--session-id', 'X']);
    expect(a, containsAll(deniedTools));
    final r = sessionArgs(id: 'X', resume: true, mcpJson: '{}', plugin: false);
    expect(r, containsAllInOrder(['--resume', 'X']));
    expect(r, isNot(contains('--plugin-dir')));
  });

  test('stylePrompt: español queda como siempre; otro idioma lo pide sin tocar las reglas del repo', () {
    final es = stylePrompt('es');
    expect(es, contains('en español'));
    expect(es, isNot(contains('Idioma de respuesta')));
    final ja = stylePrompt('ja');
    expect(ja, contains('respondé siempre en japonés'));
    expect(ja, contains('3 a 6 palabras en japonés'));
    expect(ja, contains('CLAUDE.md'));
    expect(stylePrompt('xx'), es); // clave desconocida: español
  });

  test('sessionArgs: el idioma entra al prompt de sistema; el modo voz no cambia', () {
    final a = sessionArgs(id: 'X', resume: false, mcpJson: '{}', plugin: false, lang: 'pt');
    expect(a[a.indexOf('--append-system-prompt') + 1], contains('portugués'));
    final d = sessionArgs(id: 'X', resume: false, mcpJson: '{}', plugin: false);
    expect(d[d.indexOf('--append-system-prompt') + 1], stylePrompt('es'));
  });

  test('sessionArgs: --dangerously-skip-permissions solo si la sesión es "sin permisos"; lo negado sigue negado', () {
    final off = sessionArgs(id: 'X', resume: false, mcpJson: '{}', plugin: false);
    expect(off, isNot(contains('--dangerously-skip-permissions')));
    final on = sessionArgs(id: 'X', resume: true, mcpJson: '{}', plugin: false, skip: true);
    expect(on, contains('--dangerously-skip-permissions'));
    expect(on, containsAll(deniedTools));
  });

  group('registro de sesiones: carga tras actualizar', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const reg = '[{"id":"11111111-1111-4111-8111-111111111111","cwd":"/root/x","title":"vieja","updated":5}]';
    late List<String> cmds;
    late bool up;
    setUp(() {
      cmds = [];
      up = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(native, (c) async {
        if (c.method != 'shell') return null;
        final cmd = '${(c.arguments as Map)['cmd']}';
        cmds.add(cmd);
        if (!up) throw PlatformException(code: 'no-shell');
        if (cmd.startsWith('if [ -e')) return {'code': 0, 'out': reg};
        return {'code': 0, 'out': ''};
      });
    });

    test('sin server no se marca como cargado, no se pisa el registro y después carga', () async {
      final out = <Map<String, dynamic>>[];
      final e = Engine(out.add);
      await e.handle({'op': 'sessions', '_try': 99}); // sin reintentos programados
      expect(out.single['op'], 'error');
      expect(cmds.any((c) => c.contains('base64 -d >')), isFalse); // nada escrito
      up = true;
      out.clear();
      await e.handle({'op': 'sessions'});
      expect((out.single['list'] as List).single['title'], 'vieja');
    });
  });
}

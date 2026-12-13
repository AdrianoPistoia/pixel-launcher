import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/engine.dart';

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
}

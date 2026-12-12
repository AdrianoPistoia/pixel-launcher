import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/tts.dart';

void main() {
  test('cleanForSpeech saca código, URLs, rutas y markdown', () {
    const t = '## Listo\n- **Edité** `lib/a.dart` en /root/launcher/lib/a.dart\n```dart\nvar x = 1;\n```\nMirá https://x.com/y 👍';
    final s = cleanForSpeech(t);
    expect(s, isNot(contains('```')));
    expect(s, isNot(contains('http')));
    expect(s, isNot(contains('/root')));
    expect(s, isNot(contains('*')));
    expect(s, contains('Edité'));
    expect(s, contains('Listo'));
  });

  test('lastReply junta el texto del último turno', () {
    final evs = <Map>[
      {'type': 'user', 'message': {'content': 'viejo'}},
      {'type': 'assistant', 'message': {'content': [{'type': 'text', 'text': 'viejo'}]}},
      {'type': 'user', 'message': {'content': 'nuevo'}},
      {'type': 'assistant', 'message': {'content': [{'type': 'text', 'text': 'Uno.'}, {'type': 'tool_use', 'name': 'Bash'}]}},
      {'type': 'assistant', 'message': {'content': [{'type': 'text', 'text': 'Dos.'}]}},
      {'type': 'result'},
    ];
    expect(lastReply(evs), 'Uno.\nDos.');
  });
}

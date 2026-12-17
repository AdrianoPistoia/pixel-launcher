import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/stt.dart';

void main() {
  test('Vosk y Parakeet son modelos locales; Whisper no', () {
    expect(Stt.isLocal('vosk'), isTrue);
    expect(Stt.isLocal('parakeet'), isTrue);
    expect(Stt.isLocal('base'), isFalse);
    expect(Stt.isLocal('small'), isFalse);
  });

  test('infoOf describe los cuatro modelos y marca los desconocidos', () {
    for (final m in ['base', 'small', 'vosk', 'parakeet']) {
      expect(Stt.infoOf(m), isNot('sin medir'), reason: m);
    }
    expect(Stt.infoOf('vosk'), contains('inglés'));
    expect(Stt.infoOf('inventado'), 'sin medir');
  });

  test('mergeInstalled deja Whisper primero y suma los locales sin duplicar', () {
    expect(Stt.mergeInstalled(['base', 'small'], ['vosk', 'parakeet']), ['base', 'small', 'vosk', 'parakeet']);
    expect(Stt.mergeInstalled(['base', 'vosk'], ['vosk']), ['base', 'vosk']);
    expect(Stt.mergeInstalled(['base'], []), ['base']);
  });

  test('textFromSherpa lee el texto de la línea JSON y tolera basura', () {
    const out = 'recognizer created\n{"lang": "", "text": "ask not what your country can do", "tokens":[" a"]}\nDone';
    expect(Stt.textFromSherpa(out), 'ask not what your country can do');
    expect(Stt.textFromSherpa('{"text": "  hola  "}'), 'hola');
    expect(Stt.textFromSherpa('ERR no existe'), '');
    expect(Stt.textFromSherpa('{roto'), '');
  });

  test('los modelos locales no tienen puerto propio: no pisan a los servidores del NPU', () {
    expect(Stt.portFor('base'), 5701);
    expect(Stt.portFor('small'), 5702);
    expect(Stt.portFor('vosk'), 5709);
  });
}

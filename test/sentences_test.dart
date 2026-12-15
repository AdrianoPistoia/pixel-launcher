import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/tts.dart';

void main() {
  test('corta oraciones completas y espera la que no cerró', () {
    final r = takeSentences('Hola, ¿cómo estás? Estoy bien. Y vos', 0);
    expect(r.done, ['Hola, ¿cómo estás?', 'Estoy bien.']);
    expect(r.end, 'Hola, ¿cómo estás? Estoy bien.'.length);
  });

  test('un punto al final del buffer espera (puede ser un número)', () {
    expect(takeSentences('Son las 3.', 0).done, isEmpty);
    expect(takeSentences('Son las 3.', 0, flush: true).done, ['Son las 3.']);
  });

  test('decimales y abreviaturas no cortan', () {
    expect(takeSentences('Hay 3.5 grados. Habla con el Dr. Pérez ahora. Listo', 0).done, [
      'Hay 3.5 grados.',
      'Habla con el Dr. Pérez ahora.',
    ]);
  });

  test('retoma desde la posición consumida', () {
    const t = 'Uno. Dos. Tres';
    final a = takeSentences(t, 0);
    expect(a.done, ['Uno.', 'Dos.']);
    final b = takeSentences(t, a.end, flush: true);
    expect(b.done, ['Tres']);
  });
}

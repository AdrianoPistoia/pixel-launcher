import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/conversation.dart';

void main() {
  test('fin de turno: oración cerrada manda rápido, frase colgada espera más', () {
    expect(turnGapFor('Buscame el clima en Vicente López.'), const Duration(milliseconds: 500));
    expect(turnGapFor('¿Qué hora es?'), const Duration(milliseconds: 500));
    expect(turnGapFor('Necesito que mires el clima y'), const Duration(milliseconds: 1800));
    expect(turnGapFor('Bueno, entonces,'), const Duration(milliseconds: 1800));
    expect(turnGapFor('Buscame el clima en Vicente López'), const Duration(milliseconds: 1000));
  });
}

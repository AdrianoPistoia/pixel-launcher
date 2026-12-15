import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/progress.dart';

void main() {
  test('medianMs: mediana, y valor por defecto sin historia', () {
    expect(medianMs([]), 60000);
    expect(medianMs([30, 10, 20]), 20);
    expect(medianMs([10, 20, 30, 40]), 25);
  });

  test('estimateFraction: lineal hasta 90 %, después se frena y nunca llega a 1', () {
    expect(estimateFraction(0, 1000), 0);
    expect(estimateFraction(450, 1000), closeTo(0.45, 1e-9));
    final a = estimateFraction(2000, 1000), b = estimateFraction(20000, 1000);
    expect(a, greaterThan(0.9));
    expect(b, greaterThan(a));
    expect(b, lessThan(1));
    expect(estimateFraction(-5, 1000), 0);
  });

  test('shortName: una sola línea y tope de 40', () {
    expect(shortName('a\n  b'), 'a b');
    expect(shortName('x' * 80).length, 40);
    expect(shortName('  '), 'sesión');
  });
}

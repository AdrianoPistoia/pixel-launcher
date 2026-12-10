import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/ring_dial.dart';

void main() {
  const c = (x: 100.0, y: 100.0);
  (double, double) at(double a, [double r = 50]) => (c.x + r * cos(a), c.y + r * sin(a));

  test('unwrap cruza ±π sin saltos', () {
    expect(unwrap(0.3), closeTo(0.3, 1e-9));
    expect(unwrap(-pi + 0.1 - (pi - 0.1)), closeTo(0.2, 1e-9));
    expect(unwrap(pi - 0.1 - (-pi + 0.1)), closeTo(-0.2, 1e-9));
  });

  test('vueltas completas acumulan n canales por vuelta, horario y antihorario', () {
    for (final dir in [1, -1]) {
      final d = RingDial(center: c, channels: 8);
      d.start(at(0).$1, at(0).$2);
      for (var s = 1; s <= 360 * 3; s++) {
        final p = at(dir * s * pi / 180);
        d.update(p.$1, p.$2);
      }
      expect(d.pos, closeTo(dir * 24, 1e-6)); // 3 vueltas × 8 canales
    }
  });

  test('zona muerta: no acumula y retoma sin saltar', () {
    final d = RingDial(center: c, channels: 8);
    d.start(at(0).$1, at(0).$2);
    d.update(c.x + 1, c.y + 1);
    final p = at(pi); // reaparece al otro lado: no cuenta como media vuelta
    d.update(p.$1, p.$2);
    expect(d.pos, 0);
  });

  test('settle suma inercia acotada y redondea', () {
    final d = RingDial(center: c, channels: 8)..pos = 0.4;
    expect(d.settle(10), 10);
    d.velocity = 100;
    expect(d.settle(10), 10 + 4); // 0.4 + 4 → 14
    d.velocity = -10;
    expect(d.settle(0), -1); // 0.4 − 1.2 = −0.8
  });
}

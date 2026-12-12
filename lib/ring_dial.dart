import 'dart:math';

/// Diferencia entre dos ángulos, llevada a (-π, π]: así cruzar el ±π no da un salto
/// y se puede dar cualquier cantidad de vueltas acumulando.
double unwrap(double d) {
  d = (d + pi) % (2 * pi) - pi;
  return d == -pi ? pi : d;
}

/// Dial circular: convierte el recorrido del dedo alrededor de [center] en posición del anillo,
/// medida en canales (positivo = sentido horario en pantalla, el mismo que `pos` en `RingPage`).
class RingDial {
  RingDial({required this.center, required this.channels, this.deadZone = 24});

  final ({double x, double y}) center;
  final int channels;

  /// Radio mínimo: muy cerca del centro el ángulo es ruidoso, ahí se ignora el dedo.
  final double deadZone;

  double pos = 0; // canales acumulados desde que empezó el gesto
  double velocity = 0; // canales por segundo, suavizada
  double? _angle;
  Duration? _t;

  double _angleOf(double x, double y) => atan2(y - center.y, x - center.x);
  bool _inside(double x, double y) =>
      (x - center.x) * (x - center.x) + (y - center.y) * (y - center.y) < deadZone * deadZone;

  void start(double x, double y, [Duration? t]) {
    pos = 0;
    velocity = 0;
    _angle = _inside(x, y) ? null : _angleOf(x, y);
    _t = t;
  }

  /// Un movimiento del dedo; devuelve la posición acumulada.
  double update(double x, double y, [Duration? t]) {
    if (_inside(x, y)) {
      _angle = null; // al volver a salir se retoma sin saltar
      return pos;
    }
    final a = _angleOf(x, y), prev = _angle;
    _angle = a;
    if (prev == null) {
      _t = t;
      return pos;
    }
    final dp = unwrap(a - prev) * channels / (2 * pi);
    pos += dp;
    final last = _t;
    if (t != null && last != null && t > last) {
      final v = dp / ((t - last).inMicroseconds / 1e6);
      velocity = velocity * 0.6 + v * 0.4;
    }
    _t = t;
    return pos;
  }

  /// Canal entero donde asentar al soltar, dejando correr la inercia [coast] segundos
  /// (acotada a [maxSteps] canales para que no se vaya lejos).
  int settle(double base, {double coast = 0.12, int maxSteps = 4}) {
    final extra = (velocity * coast).clamp(-maxSteps.toDouble(), maxSteps.toDouble());
    return (base + pos + extra).round();
  }
}

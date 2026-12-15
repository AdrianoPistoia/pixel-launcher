import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'claude.dart';
import 'ui.dart';

/// Barras de progreso de procesos largos (por ahora: los turnos de Claude en curso). Lógica de estimación pura
/// ([estimateFraction]) más un store que se re-estima solo mientras el proceso corre.

/// Mediana de [history] (ms) o [fallback] si no hay historia.
int medianMs(List<int> history, {int fallback = 60000}) {
  if (history.isEmpty) return fallback;
  final s = [...history]..sort();
  return s.length.isOdd ? s[s.length ~/ 2] : ((s[s.length ~/ 2 - 1] + s[s.length ~/ 2]) ~/ 2);
}

/// Fracción 0..1 de avance a los [elapsedMs] con una duración típica de [estimateMs]. Hasta el 90 % sube lineal; si el
/// proceso se pasa de lo típico, la estimación se "corre": la barra sigue avanzando cada vez más despacio y nunca llega
/// a 1 hasta que el proceso termina de verdad.
double estimateFraction(int elapsedMs, int estimateMs) {
  if (estimateMs <= 0) return 0;
  final e = elapsedMs / estimateMs;
  if (e <= 0.9) return e < 0 ? 0 : e;
  final over = e - 0.9;
  return 0.9 + 0.09 * (1 - math.exp(-over * 2));
}


/// Nombre corto de una sesión para la barra: sin saltos de línea, hasta 40 caracteres.
String shortName(String title) {
  final t = title.replaceAll(RegExp(r'\s+'), ' ').trim();
  return t.isEmpty ? 'sesión' : (t.length > 40 ? t.substring(0, 40) : t);
}

class ProgressTask {
  ProgressTask(this.id, this.name, this.start, this.estimateMs);
  final String id;
  String name;
  final int start; // ms desde 1970
  int estimateMs;
  double? fixed; // progreso real informado por el proceso (0..1); si es null se estima por tiempo

  double fraction(int now) {
    final f = fixed;
    return f != null ? f.clamp(0.0, 1.0) : estimateFraction(now - start, estimateMs);
  }
}

class ProgressStore extends ChangeNotifier {
  ProgressStore() {
    _prefs.getString('progress_hist').then((raw) {
      if (raw == null) return;
      try {
        (jsonDecode(raw) as Map).forEach((k, v) => _hist['$k'] = [for (final n in v as List) (n as num).toInt()]);
      } catch (_) {}
    });
    bridge.addListener(_sync);
  }

  final _prefs = SharedPreferencesAsync();
  final _hist = <String, List<int>>{}; // clave (carpeta de la sesión) → últimas duraciones en ms
  final tasks = <String, ProgressTask>{};
  Timer? _tick;

  String _key(String id) => '${bridge.sessions.where((s) => s['id'] == id).firstOrNull?['cwd']}';

  /// Alta manual (otros procesos: build, instalación…).
  void begin(String id, String name, {int estimateMs = 60000}) {
    tasks[id] = ProgressTask(id, shortName(name), DateTime.now().millisecondsSinceEpoch, estimateMs);
    _ticking();
    notifyListeners();
  }

  /// Progreso real (0..1) informado por el proceso.
  void set(String id, double fraction) {
    tasks[id]?.fixed = fraction;
    notifyListeners();
  }

  void end(String id, {String? histKey}) {
    final t = tasks.remove(id);
    if (t != null && histKey != null) {
      final h = _hist[histKey] ??= [];
      h.add(DateTime.now().millisecondsSinceEpoch - t.start);
      if (h.length > 20) h.removeAt(0);
      _prefs.setString('progress_hist', jsonEncode(_hist));
    }
    _ticking();
    notifyListeners();
  }

  /// Sigue a [bridge.busy]: cada turno en curso es una barra; al terminar se guarda su duración para estimar el próximo.
  void _sync() {
    var changed = false;
    for (final id in bridge.busy) {
      final title = '${bridge.sessions.where((s) => s['id'] == id).firstOrNull?['title'] ?? ''}';
      final t = tasks[id];
      if (t == null) {
        begin(id, title, estimateMs: medianMs(_hist[_key(id)] ?? const []));
        changed = true;
      } else if (t.name != shortName(title) && title.isNotEmpty) {
        t.name = shortName(title);
        changed = true;
      }
    }
    for (final id in tasks.keys.toList()) {
      if (!bridge.busy.contains(id)) {
        end(id, histKey: _key(id));
        changed = true;
      }
    }
    if (changed) _ticking();
  }

  void _ticking() {
    if (tasks.isNotEmpty && _tick == null) {
      _tick = Timer.periodic(const Duration(milliseconds: 500), (_) => notifyListeners());
    } else if (tasks.isEmpty) {
      _tick?.cancel();
      _tick = null;
    }
  }
}

final progress = ProgressStore();

/// Una línea de texto que, si no entra, se desplaza hacia la izquierda en bucle (como un ticker).
class Ticker extends StatefulWidget {
  const Ticker(this.text, {super.key, required this.style});
  final String text;
  final TextStyle style;

  @override
  State<Ticker> createState() => _TickerState();
}

class _TickerState extends State<Ticker> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final tp = TextPainter(
        text: TextSpan(text: widget.text, style: widget.style),
        maxLines: 1,
        textDirection: TextDirection.ltr,
      )..layout();
      final w = tp.width, gap = 32.0;
      if (w <= box.maxWidth) {
        _c.stop();
        return Text(widget.text, maxLines: 1, softWrap: false, style: widget.style);
      }
      // ~40 px/s; el bucle recorre texto + hueco
      final ms = ((w + gap) / 40 * 1000).round();
      if (_c.duration?.inMilliseconds != ms || !_c.isAnimating) {
        _c.duration = Duration(milliseconds: ms);
        _c.repeat();
      }
      return ClipRect(
        child: AnimatedBuilder(
          animation: _c,
          builder: (_, _) => OverflowBox(
            alignment: Alignment.centerLeft,
            minWidth: 0,
            maxWidth: double.infinity,
            child: Transform.translate(
              offset: Offset(-_c.value * (w + gap), 0),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(widget.text, maxLines: 1, softWrap: false, style: widget.style),
                  SizedBox(width: gap),
                  Text(widget.text, maxLines: 1, softWrap: false, style: widget.style),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// Barra de bloques (estética pixel): [fraction] de 0 a 1.
class PixelBar extends StatelessWidget {
  const PixelBar(this.fraction, {super.key, this.blocks = 20});
  final double fraction;
  final int blocks;

  @override
  Widget build(BuildContext context) {
    final on = (fraction.clamp(0.0, 1.0) * blocks).floor();
    return SizedBox(
      height: 10,
      child: Row(
        children: [
          for (var i = 0; i < blocks; i++)
            Expanded(
              child: Container(
                margin: const EdgeInsets.only(right: 1),
                color: i < on ? Px.accent : Px.dim.withValues(alpha: 0.5),
              ),
            ),
        ],
      ),
    );
  }
}

/// Desplegable pegado al borde derecho: una pestañita que se abre de derecha a izquierda con una barra por proceso.
/// Se pone encima de la vista de sesiones (dentro de un Stack).
class ProgressDrawer extends StatefulWidget {
  const ProgressDrawer({super.key});

  @override
  State<ProgressDrawer> createState() => _ProgressDrawerState();
}

class _ProgressDrawerState extends State<ProgressDrawer> {
  bool open = false;
  static const width = 260.0;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: progress,
    builder: (context, _) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final tasks = progress.tasks.values.toList();
      if (tasks.isEmpty) return const SizedBox();
      final style = Px.text.copyWith(fontSize: Px.sz(17), color: Px.fg);
      return Stack(
        children: [
          AnimatedPositioned(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            top: 48,
            right: open ? 0 : -width,
            width: width,
            child: Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
              decoration: Px.box(active: true),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final t in tasks)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(child: Ticker(t.name, style: style)),
                              const SizedBox(width: 6),
                              Text('${(t.fraction(now) * 100).floor()}%', style: style.copyWith(color: Px.dimText)),
                            ],
                          ),
                          const SizedBox(height: 3),
                          PixelBar(t.fraction(now)),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
          // pestañita en el borde: toque o arrastre hacia la izquierda abre, hacia la derecha cierra
          AnimatedPositioned(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            top: 48,
            right: open ? width : 0,
            child: GestureDetector(
              onTap: () => setState(() => open = !open),
              onHorizontalDragEnd: (d) => setState(() => open = (d.primaryVelocity ?? 0) < 0),
              child: Container(
                width: 22,
                height: 56,
                alignment: Alignment.center,
                decoration: Px.box(active: open),
                child: Text(open ? '>' : '<', style: style.copyWith(color: Px.accent)),
              ),
            ),
          ),
        ],
      );
    },
  );
}

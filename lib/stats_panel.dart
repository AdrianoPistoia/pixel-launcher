import 'dart:math';

import 'package:flutter/material.dart';

import 'claude.dart';
import 'stats.dart';
import 'ui.dart';

/// Dashboard de uso de Claude en SYS: límites del plan, números grandes y tres gráficos dibujados con `Px`
/// (barras por día, tools más usadas, actividad por hora). Los datos salen de [Bridge.stats] (ver lib/stats.dart).
class StatsPanel extends StatefulWidget {
  const StatsPanel({super.key});

  @override
  State<StatsPanel> createState() => _StatsPanelState();
}

enum _Metric { msgs, tokens, cost }

class _StatsPanelState extends State<StatsPanel> {
  bool open = false;
  int days = 7;
  _Metric metric = _Metric.msgs;
  Future<List<StatEv>>? data;

  void _load() => setState(() => data = bridge.stats(days));

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      PixelTile(
        label: open ? '▾ ESTADÍSTICAS DE CLAUDE' : '▸ ESTADÍSTICAS DE CLAUDE',
        selected: open,
        onTap: () {
          setState(() => open = !open);
          if (open && data == null) _load();
        },
      ),
      if (open) ...[
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            PixelTile(
              label: days == 7 ? '7 DÍAS' : '30 DÍAS',
              onTap: () {
                days = days == 7 ? 30 : 7;
                _load();
              },
            ),
            PixelTile(
              label: switch (metric) {
                _Metric.msgs => 'POR DÍA: MENSAJES',
                _Metric.tokens => 'POR DÍA: TOKENS',
                _Metric.cost => 'POR DÍA: COSTO',
              },
              onTap: () => setState(() => metric = _Metric.values[(metric.index + 1) % _Metric.values.length]),
            ),
            PixelTile(label: 'ACTUALIZAR', onTap: _load),
          ],
        ),
        const SizedBox(height: 8),
        ListenableBuilder(listenable: bridge, builder: (_, _) => _limits()),
        FutureBuilder<List<StatEv>>(
          future: data,
          builder: (context, snap) {
            final dim = Px.text.copyWith(color: Px.dimText);
            if (snap.hasError) {
              return Padding(padding: const EdgeInsets.only(top: 8), child: Text('${snap.error}', style: dim));
            }
            if (snap.data == null) return Padding(padding: const EdgeInsets.only(top: 8), child: Text('calculando…', style: dim));
            final s = aggregate(snap.data!, days: days, now: DateTime.now());
            return _dashboard(s);
          },
        ),
      ],
    ],
  );

  /// Barras de los límites del plan (lo último que informó claude; sin datos hasta el primer mensaje).
  Widget _limits() {
    final rows = [('5 HORAS', 'five_hour'), ('SEMANA', 'seven_day'), ('FABLE', 'fable')];
    final shown = [
      for (final (name, key) in rows)
        if (usageOf(bridge.usage, key) != null) (name, usageOf(bridge.usage, key)!),
    ];
    if (shown.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(8),
      decoration: Px.box(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('LÍMITES DEL PLAN', style: Px.text.copyWith(color: Px.accent)),
          const SizedBox(height: 4),
          for (final (name, info) in shown)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: _meter(name, usagePct(info), usageReset(info, DateTime.now())),
            ),
        ],
      ),
    );
  }

  Widget _meter(String name, double? pct, String? reset) => Row(
    children: [
      SizedBox(width: 72, child: Text(name, style: Px.text)),
      Expanded(flex: 2, child: _Bar(pct == null ? 0 : pct / 100, color: pct != null && pct >= 90 ? Px.lane(3) : Px.accent)),
      const SizedBox(width: 8),
      Flexible(flex: 3, child: Text('${pct == null ? '?' : pct.round()}%${reset == null ? '' : ' · $reset'}', overflow: TextOverflow.ellipsis, style: Px.text.copyWith(color: Px.dimText, fontSize: Px.sz(16)))),
    ],
  );

  Widget _card(String label, String value, [String? sub]) => Container(
    width: 150,
    padding: const EdgeInsets.all(8),
    decoration: Px.box(),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Px.text.copyWith(color: Px.dimText, fontSize: Px.sz(16))),
        Text(value, style: Px.text.copyWith(color: Px.accent, fontSize: Px.sz(28))),
        if (sub != null) Text(sub, style: Px.text.copyWith(color: Px.dimText, fontSize: Px.sz(16))),
      ],
    ),
  );

  Widget _title(String t) => Padding(
    padding: const EdgeInsets.only(top: 12, bottom: 4),
    child: Text(t, style: Px.text.copyWith(color: Px.accent)),
  );

  Widget _dashboard(Stats s) {
    final dim = Px.text.copyWith(color: Px.dimText, fontSize: Px.sz(16));
    if (s.sessions.isEmpty) {
      return Padding(padding: const EdgeInsets.only(top: 8), child: Text('Sin actividad en estos $days días.', style: dim));
    }
    final values = [
      for (final (_, d) in s.days)
        switch (metric) {
          _Metric.msgs => d.msgs.toDouble(),
          _Metric.tokens => d.tokens.toDouble(),
          _Metric.cost => d.cost,
        },
    ];
    String fmt(double v) => metric == _Metric.cost ? 'US\$ ${v.toStringAsFixed(2)}' : compact(v);
    final peak = values.fold(0.0, max);
    String dm(DateTime d) => '${d.day}/${d.month}';
    final top = s.topTools.take(6).toList();
    final topMax = top.isEmpty ? 1 : top.first.$2;
    final hourMax = s.hours.fold(0, max);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _card('SESIONES', '${s.sessions.length}'),
            _card('MENSAJES', '${s.msgs}'),
            _card('TOKENS', compact(s.tokens), 'ent ${compact(s.tokensIn)} · sal ${compact(s.tokensOut)}'),
            _card('TOOLS', '${s.toolCalls}'),
            _card('COSTO', s.hasCost ? 'US\$ ${s.cost.toStringAsFixed(2)}' : '—', s.hasCost ? '${s.turns} turnos' : 'se registra desde ahora'),
            _card('TIEMPO', s.hasCost ? duration(s.workMs) : '—', s.failed > 0 ? '${s.failed} con error' : null),
          ],
        ),
        _title('POR DÍA · ${metric == _Metric.msgs
            ? 'MENSAJES'
            : metric == _Metric.tokens
            ? 'TOKENS'
            : 'COSTO'}'),
        Container(
          padding: const EdgeInsets.all(8),
          decoration: Px.box(),
          child: Column(
            children: [
              SizedBox(height: 110, width: double.infinity, child: CustomPaint(painter: _BarsPainter(values, [for (final (d, _) in s.days) d.weekday == 7 || d.weekday == 6])),),
              const SizedBox(height: 4),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(dm(s.days.first.$1), style: dim),
                  Text('máx ${fmt(peak)}', style: dim),
                  Text(dm(s.days.last.$1), style: dim),
                ],
              ),
            ],
          ),
        ),
        _title('TOOLS MÁS USADAS'),
        Container(
          padding: const EdgeInsets.all(8),
          decoration: Px.box(),
          child: Column(
            children: [
              if (top.isEmpty) Text('Ninguna.', style: dim),
              for (final (name, n) in top)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    children: [
                      SizedBox(width: 110, child: Text(name, style: Px.text.copyWith(fontSize: Px.sz(18)), overflow: TextOverflow.ellipsis)),
                      Expanded(child: _Bar(n / topMax)),
                      SizedBox(width: 44, child: Text('$n', textAlign: TextAlign.right, style: Px.text.copyWith(color: Px.dimText))),
                    ],
                  ),
                ),
            ],
          ),
        ),
        _title('ACTIVIDAD POR HORA'),
        Container(
          padding: const EdgeInsets.all(8),
          decoration: Px.box(),
          child: Column(
            children: [
              SizedBox(height: 70, width: double.infinity, child: CustomPaint(painter: _BarsPainter([for (final h in s.hours) h.toDouble()], const []))),
              const SizedBox(height: 4),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [Text('0 h', style: dim), Text(hourMax == 0 ? '' : 'pico: ${s.hours.indexOf(hourMax)} h', style: dim), Text('23 h', style: dim)],
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Caché: ${compact(s.cacheRead)} leídos · ${compact(s.cacheWrite)} escritos'
          '${s.models.isEmpty ? '' : '\nModelos: ${s.models.entries.map((e) => '${e.key.replaceFirst('claude-', '')} ${compact(e.value)}').join(' · ')}'}'
          '\nMensajes, tools y tokens salen de los transcripts; costo y tiempo, del registro de turnos (desde que se activó).',
          style: dim,
        ),
      ],
    );
  }
}

/// Barra horizontal de progreso en pixel-art (0–1).
class _Bar extends StatelessWidget {
  const _Bar(this.frac, {this.color});
  final double frac;
  final Color? color;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) => Container(
      height: 14,
      decoration: BoxDecoration(
        color: Px.dim.withAlpha(60),
        border: Border.all(color: Px.dim, width: Px.unit),
      ),
      alignment: Alignment.centerLeft,
      child: Container(width: max(0, (c.maxWidth - Px.unit * 2) * frac.clamp(0, 1)), color: color ?? Px.accent),
    ),
  );
}

/// Barras verticales sin suavizado; la última (hoy) en acento y los fines de semana en tono más suave.
class _BarsPainter extends CustomPainter {
  _BarsPainter(this.values, this.weekend);
  final List<double> values;
  final List<bool> weekend;

  @override
  void paint(Canvas canvas, Size size) {
    final peak = values.fold(0.0, max);
    final line = Paint()
      ..color = Px.dim
      ..isAntiAlias = false;
    canvas.drawRect(Rect.fromLTWH(0, size.height - Px.unit, size.width, Px.unit), line);
    if (values.isEmpty || peak <= 0) return;
    final slot = size.width / values.length;
    final w = max(2.0, (slot - (values.length > 14 ? 2 : 6)).floorToDouble());
    for (final (i, v) in values.indexed) {
      if (v <= 0) continue;
      final h = max(Px.unit * 2, ((size.height - Px.unit * 2) * v / peak).roundToDouble());
      final last = i == values.length - 1;
      canvas.drawRect(
        Rect.fromLTWH((i * slot + (slot - w) / 2).roundToDouble(), size.height - Px.unit - h, w, h),
        Paint()
          ..color = last ? Px.accent : (i < weekend.length && weekend[i] ? Px.lane(2) : Px.lane(1))
          ..isAntiAlias = false,
      );
    }
  }

  @override
  bool shouldRepaint(_BarsPainter old) => old.values != values || old.weekend != weekend;
}

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'apps.dart';

/// Texto de la respuesta del último turno: los bloques `text` de los mensajes del asistente
/// posteriores al último mensaje del usuario.
String lastReply(List<Map> events) {
  final parts = <String>[];
  for (final ev in events.reversed) {
    if (ev['type'] == 'user') break;
    if (ev['type'] != 'assistant') continue;
    final c = (ev['message'] as Map?)?['content'];
    if (c is! List) continue;
    parts.insertAll(0, [
      for (final b in c)
        if (b is Map && b['type'] == 'text') '${b['text']}',
    ]);
  }
  return parts.join('\n');
}

/// Saca de [t] lo que suena mal en voz alta: código, URLs, rutas largas y marcas de markdown.
String cleanForSpeech(String t) {
  var s = t
      .replaceAll(RegExp(r'```[\s\S]*?(```|$)'), ' ') // bloques de código
      .replaceAllMapped(RegExp(r'`([^`]*)`'), (m) => m[1]!.length > 30 ? ' ' : m[1]!)
      .replaceAllMapped(RegExp(r'!?\[([^\]]*)\]\([^)]*\)'), (m) => m[1]!) // [texto](url) -> texto
      .replaceAll(RegExp(r'https?://\S+'), ' ')
      .replaceAll(RegExp(r'(?<![\w.])(~|\.{0,2})?(/[\w.@-]+){2,}/?'), ' ') // rutas
      .replaceAll(RegExp(r'^\s{0,3}#{1,6}\s*', multiLine: true), '')
      .replaceAll(RegExp(r'^\s*([-*+]|\d+[.)])\s+', multiLine: true), '')
      .replaceAll(RegExp(r'^\s*\|?[\s:|-]{3,}\|?\s*$', multiLine: true), ' ') // separadores de tabla
      .replaceAll(RegExp(r'[*_~>|]+'), ' ')
      .replaceAll(RegExp(r'[\u{1F000}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE0F}]', unicode: true), '');
  s = s
      .replaceAll(RegExp(r'\s*\n\s*'), '. ')
      .replaceAll(RegExp(r'([.!?:;,])(\s*\.)+'), r'$1')
      .replaceAll(RegExp(r'[ \t]+'), ' ');
  return s.trim();
}

/// Nombre corto de un modelo para el botón (Piper).
String engineLabel(String e) => e == 'system'
    ? 'SISTEMA'
    : e.contains('piper')
    ? 'PIPER'
    : e.toUpperCase();

/// Lectura en voz alta: el TextToSpeech de Android (`system`) o un modelo neuronal de sherpa-onnx
/// (`SherpaTts.kt`, modelos en la carpeta externa de la app). Guarda las métricas de la última lectura.
class Tts extends ChangeNotifier {
  /// Tope de lo que se lee: un turno largo no tiene que hablar un minuto entero.
  static const maxChars = 600;

  static const speeds = [1.0, 1.25, 1.5, 1.75, 2.0];
  String engine = 'system';
  double speed = 1.0;
  List<String> models = const [];
  String? last; // "0.8s al primer audio · x2.1" o el error

  Future<void> init() async {
    final p = await SharedPreferences.getInstance();
    speed = p.getDouble('tts_speed') ?? 1.0;
    final saved = p.getString('tts_engine');
    engine = saved ?? 'system';
    await refresh();
    // sin elección guardada: Piper (la más liviana y en rioplatense) si está instalada
    if (saved == null) {
      final piper = models.where((m) => m.contains('piper')).firstOrNull;
      if (piper != null) engine = piper;
      notifyListeners();
    }
  }

  Future<void> refresh() async {
    try {
      models = List<String>.from(await native.invokeMethod<List>('ttsModels') ?? const []);
    } catch (_) {
      models = const [];
    }
    if (engine != 'system' && !models.contains(engine)) engine = 'system';
    notifyListeners();
  }

  /// Pasa al próximo motor: sistema, y después cada modelo instalado.
  Future<void> cycle() async {
    await refresh();
    final all = ['system', ...models];
    engine = all[(all.indexOf(engine) + 1) % all.length];
    last = null;
    (await SharedPreferences.getInstance()).setString('tts_engine', engine);
    notifyListeners();
  }

  /// Pasa a la próxima velocidad de lectura (1x a 2x).
  Future<void> cycleSpeed() async {
    speed = speeds[(speeds.indexOf(speed) + 1) % speeds.length];
    (await SharedPreferences.getInstance()).setDouble('tts_speed', speed);
    notifyListeners();
  }

  Future<void> speak(String text) async {
    var s = cleanForSpeech(text);
    if (s.isEmpty) return;
    if (s.length > maxChars) {
      final cut = s.lastIndexOf(RegExp(r'[.!?]'), maxChars);
      s = cut > 100 ? s.substring(0, cut + 1) : s.substring(0, maxChars);
    }
    try {
      if (engine != 'system') {
        final m = Map<String, dynamic>.from(
          await native.invokeMethod<Map>('ttsSherpa', {'model': engine, 'text': s, 'speed': speed}) ?? {},
        );
        if (m['error'] == null) {
          final audio = (m['audioSec'] as num).toDouble();
          final gen = (m['genMs'] as num) / 1000;
          last =
              '${((m['firstMs'] as num) / 1000).toStringAsFixed(1)}s al primer audio · x${(audio / gen).toStringAsFixed(1)}';
        } else {
          final e = 'ERROR ${m['error']}';
          last = e.length > 60 ? e.substring(0, 60) : e;
        }
        notifyListeners();
        return;
      }
      await native.invokeMethod<void>('ttsSpeak', {'text': s, 'speed': speed});
    } catch (_) {} // sin motor de voz instalado: el chat sigue andando
  }

  Future<void> stop() async {
    try {
      await native.invokeMethod<void>('ttsStop');
    } catch (_) {}
  }
}

final tts = Tts();

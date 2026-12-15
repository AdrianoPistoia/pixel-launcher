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

/// Nombre de un modelo para el botón: "PIPER AR DANIELA ALTA" (país, voz y calidad salen del nombre de la carpeta).
String engineLabel(String e) {
  if (e == 'system') return 'SISTEMA';
  final m = RegExp(r'piper-\w{2}_(\w{2})-([a-z0-9]+)-(x_low|low|medium|high)').firstMatch(e);
  if (m == null) return e.contains('piper') ? 'PIPER' : e.toUpperCase();
  const quality = {'x_low': 'MUY BAJA', 'low': 'BAJA', 'medium': 'MEDIA', 'high': 'ALTA'};
  return 'PIPER ${m[1]} ${m[2]!.toUpperCase()} ${quality[m[3]]}';
}

/// Lectura en voz alta: el TextToSpeech de Android (`system`) o un modelo neuronal de sherpa-onnx
/// (`SherpaTts.kt`, modelos en la carpeta externa de la app). Guarda las métricas de la última lectura.
class Tts extends ChangeNotifier {
  /// Tope de lo que se lee: un turno largo no tiene que hablar un minuto entero.
  static const maxChars = 600;

  static const speeds = [1.0, 1.25, 1.5, 1.75, 2.0];
  String engine = 'system';
  double speed = 1.0;
  String lang = 'es'; // idioma de lectura: 'es' o 'en' (Kokoro y TTS del sistema; Piper es_AR solo habla español)
  List<String> models = const [];
  String? last; // "0.8s al primer audio · x2.1" o el error

  Future<void> init() async {
    final p = await SharedPreferences.getInstance();
    speed = p.getDouble('tts_speed') ?? 1.0;
    lang = p.getString('tts_lang') ?? 'es';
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

  Future<void> toggleLang() async {
    lang = lang == 'es' ? 'en' : 'es';
    (await SharedPreferences.getInstance()).setString('tts_lang', lang);
    notifyListeners();
  }

  /// Pasa a la próxima velocidad de lectura (1x a 2x).
  Future<void> cycleSpeed() async {
    speed = speeds[(speeds.indexOf(speed) + 1) % speeds.length];
    (await SharedPreferences.getInstance()).setDouble('tts_speed', speed);
    notifyListeners();
  }

  int _epoch = 0; // stop() la sube y descarta lo que estaba esperando
  int pending = 0; // lecturas en curso o esperando

  /// Lee [text]. Con Piper se manda enseguida: el nativo genera el audio de la siguiente mientras suena
  /// la anterior y las reproduce en orden. Si ya hay una en curso (u otra sesión con voz) antepone
  /// "En la sesión «[session]»" para saber de cuál es.
  Future<void> speak(String text, {String? session, bool announce = false}) async {
    final announceIt = session != null && (announce || pending > 0);
    final my = _epoch;
    pending++;
    try {
      if (my == _epoch) await _speakNow(text, prefix: announceIt ? 'En la sesión «$session». ' : '');
    } finally {
      pending--;
    }
  }

  Future<void> _speakNow(String text, {String prefix = ''}) async {
    var s = cleanForSpeech(text);
    if (s.isEmpty) return;
    if (s.length > maxChars) {
      final cut = s.lastIndexOf(RegExp(r'[.!?]'), maxChars);
      s = cut > 100 ? s.substring(0, cut + 1) : s.substring(0, maxChars);
    }
    s = '$prefix$s';
    try {
      if (engine != 'system') {
        final m = Map<String, dynamic>.from(
          await native.invokeMethod<Map>('ttsSherpa', {'model': engine, 'text': s, 'speed': speed, 'lang': lang}) ?? {},
        );
        if (m['error'] == null) {
          final audio = (m['audioSec'] as num).toDouble();
          final gen = (m['genMs'] as num) / 1000;
          last =
              '${((m['firstMs'] as num) / 1000).toStringAsFixed(1)}s al primer audio · x${(audio / gen).toStringAsFixed(1)}';
        } else {
          if (m['error'] == 'stopped') return; // DETENER: no es un fallo
          final e = 'ERROR ${m['error']}';
          last = e.length > 60 ? e.substring(0, 60) : e;
        }
        notifyListeners();
        return;
      }
      await native.invokeMethod<void>('ttsSpeak', {'text': s, 'speed': speed, 'lang': lang});
    } catch (_) {} // sin motor de voz instalado: el chat sigue andando
  }

  Future<void> stop() async {
    _epoch++;
    try {
      await native.invokeMethod<void>('ttsStop');
    } catch (_) {}
  }
}

final tts = Tts();

/// Abreviaturas que terminan en punto sin cerrar la oración.
const _abbr = {'sr', 'sra', 'srta', 'dr', 'dra', 'ej', 'aprox', 'núm', 'vs', 'ud', 'uds', 'av', 'tel', 'pág', 'cap', 'ing', 'lic'};

/// Oraciones completas de [text] desde la posición [from] (para hablar mientras Claude todavía escribe).
/// Un punto cierra la oración solo si lo sigue un espacio (no "3.5" ni "v1.2") y no es una abreviatura; `?`, `!`, `…` y
/// los saltos de línea cierran enseguida. Con [flush] lo que queda sin cerrar también sale. `end` es hasta dónde se consumió.
({List<String> done, int end}) takeSentences(String text, int from, {bool flush = false}) {
  final out = <String>[];
  var start = from;
  for (var i = from; i < text.length; i++) {
    final c = text[i];
    var ends = false;
    if (c == '?' || c == '!' || c == '…' || c == '\n') {
      ends = true;
    } else if (c == '.') {
      final next = i + 1 < text.length ? text[i + 1] : null;
      if (next == null) {
        ends = flush; // un punto al final del buffer todavía puede ser "3." o "Sr."
      } else if (RegExp(r'\s').hasMatch(next)) {
        final w = RegExp(r'([A-Za-zÁÉÍÓÚáéíóúñÑ]+)$').firstMatch(text.substring(start, i))?[1]?.toLowerCase();
        ends = w == null || !_abbr.contains(w);
      }
    }
    if (!ends) continue;
    // los cierres pegados ("?!", "...", comillas) van con la oración
    while (i + 1 < text.length && '.?!…"»)'.contains(text[i + 1]) && c != '\n') {
      i++;
    }
    final s = text.substring(start, i + 1).trim();
    if (s.length > 1 || RegExp(r'\w').hasMatch(s)) out.add(s);
    start = i + 1;
  }
  if (flush) {
    final rest = text.substring(start).trim();
    if (rest.isNotEmpty) out.add(rest);
    start = text.length;
  }
  return (done: out, end: start);
}

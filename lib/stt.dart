import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'apps.dart';
import 'claude.dart';
import 'install.dart';
import 'lang.dart';

/// Eventos del micrófono nativo (`SttMic.kt`): {type: level|speech|end, v}. El handler único del canal
/// vive en `Engine`, que los reenvía acá.
final sttEvents = StreamController<Map>.broadcast();

enum SttState { idle, listening, transcribing }

/// Voz a texto en la caja de mensajes. Whisper base corre en el NPU dentro de `sttsrv` (proceso nativo del shell,
/// localhost [port]); se arranca recién al tocar el micrófono, en paralelo a la grabación, y se va solo tras
/// 120 s sin uso (`STT_IDLE`). El idioma es el de las respuestas de Claude (`replyLang`, SYS): los nueve que
/// ofrece SYS existen en Whisper; si algún día falta uno, el servidor responde `unsupported_lang` y se usa español.
class Stt extends ChangeNotifier {
  /// base (5701) para el dictado de un toque; small (5702) para el modo continuo: casi la mitad de errores (5,5 % vs 11 %), 0,6 s por trozo.
  static const _sttRoot = '$pixelRoot/work/stt-npu';

  /// Puerto de cada modelo (un servidor por modelo: así uno no pisa al otro y salen solos al quedar sin uso).
  static int portFor(String m) => switch (m) { 'base' => 5701, 'small' => 5702, 'medium' => 5703, 'turbo' => 5704, _ => 5709 };

  /// Lo medido en el NPU (docs: stt-npu/README_MIC.md); los que no están salen como "sin medir".
  static const modelInfo = {
    'base': '0,25 GB · error 10,6 %',
    'small': '0,67 GB · error 5,5 %',
    'vosk': '0,06 GB · CPU · solo inglés · RTF 0,09',
    'parakeet': '0,13 GB · CPU · solo inglés · RTF 0,02',
  };
  static String infoOf(String m) => modelInfo[m] ?? 'sin medir';

  /// Vosk y Parakeet CTC no usan servidor del NPU: sherpa-onnx corre en el shell sobre un WAV por frase (`tools/stt-sherpa`).
  static const localModels = ['vosk', 'parakeet'];
  static bool isLocal(String m) => localModels.contains(m);
  static const _sherpaRoot = '$pixelRoot/work/stt-sherpa';
  static const sherpaScript = '$_sherpaRoot/scripts/stt_sherpa.sh';

  /// Lista de modelos de la selección: los Whisper instalados primero y después los locales que estén instalados.
  static List<String> mergeInstalled(List<String> whisper, List<String> local) => [...whisper.where((m) => !isLocal(m)), ...local];

  /// Texto de la línea JSON que imprime `stt_sherpa.sh` ('' si no se pudo leer).
  static String textFromSherpa(String out) {
    for (final l in out.split('\n')) {
      if (!l.startsWith('{')) continue;
      try {
        return '${(jsonDecode(l) as Map)['text'] ?? ''}'.trim();
      } catch (_) {}
    }
    return '';
  }

  /// Modelo del dictado de un toque y del modo continuo/conversación (SYS > TTS); se guardan.
  String dictModel = 'base', convModel = 'small';
  List<String> installed = const ['base', 'small'];

  bool _loaded = false;
  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    await loadModels();
  }

  Future<void> loadModels() async {
    final p = SharedPreferencesAsync();
    dictModel = await p.getString('stt_model_dict') ?? 'base';
    convModel = await p.getString('stt_model_conv') ?? 'small';
    // instalado = tiene los context binaries del NPU y el tokenizer
    final r = await runShell(
      'for d in $_sttRoot/models/*/; do [ -f \$d/enc_lns.onnx.ctx.onnx ] && [ -f \$d/dec_step_S224_head_kv16.onnx.ctx.onnx ] && [ -f \$d/tok.bin ] && basename \$d; done',
    );
    final l = '${r?['out'] ?? ''}'.split('\n').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    final loc = await runShell(
      '[ -f $_sherpaRoot/models/vosk/am/final.int8.onnx ] && echo vosk; [ -f $_sherpaRoot/models/parakeet/model.int8.onnx ] && echo parakeet;',
    );
    final lo = '${loc?['out'] ?? ''}'.split('\n').map((s) => s.trim()).where(isLocal).toList();
    if (l.isNotEmpty || lo.isNotEmpty) installed = mergeInstalled(l.isNotEmpty ? l : installed, lo);
    notifyListeners();
  }

  /// Transcribe en el shell el WAV que dejó el micrófono con [model] (Vosk o Parakeet) y borra el archivo. {text, totalMs} o {error}.
  Future<Map<String, Object?>> localTranscribe(String model, String wav) async {
    final t0 = DateTime.now();
    try {
      final r = await runShell('sh -c "$sherpaScript $model $wav"; rm -f $wav');
      final out = '${r?['out'] ?? ''}';
      if (r == null) return {'error': 'sin respuesta del shell'};
      if (out.contains('ERR ')) return {'error': out.trim()};
      return {'text': textFromSherpa(out), 'totalMs': DateTime.now().difference(t0).inMilliseconds};
    } catch (e) {
      return {'error': '$e'};
    }
  }

  Future<void> setModel(String m, {required bool conversation}) async {
    if (conversation) {
      convModel = m;
    } else {
      dictModel = m;
    }
    await SharedPreferencesAsync().setString(conversation ? 'stt_model_conv' : 'stt_model_dict', m);
    notifyListeners();
  }
  int port = 5701;
  static const upScript = '$pixelRoot/work/stt-npu/scripts/stt_up.sh';

  SttState state = SttState.idle;
  double level = 0; // 0..1
  bool heard = false; // ya detectó voz
  String? last; // métricas de la última transcripción o el error
  Future<void>? _up;
  StreamSubscription<Map>? _sub;
  Completer<String?>? _done;

  void _end() {
    final d = _done;
    if (d != null && !d.isCompleted) d.complete(null);
  }

  void _set(SttState s) {
    state = s;
    notifyListeners();
  }

  /// Empieza a grabar. Devuelve null si anduvo o el mensaje de error.
  Future<String?> start() async {
    if (state != SttState.idle) return null;
    await _ensureLoaded();
    last = null;
    heard = false;
    level = 0;
    port = portFor(dictModel);
    _up = isLocal(dictModel) ? Future<void>.value() : runShell('sh -c "$upScript $port $dictModel" ').then<void>((_) {}, onError: (_) {}); // en paralelo al habla
    final err = await native.invokeMethod<String>('sttStart');
    if (err != null) {
      last = err;
      notifyListeners();
      return err;
    }
    _sub = sttEvents.stream.listen((e) {
      switch (e['type']) {
        case 'level':
          level = (e['v'] as num).toDouble();
          notifyListeners();
        case 'speech':
          heard = true;
          notifyListeners();
        case 'end':
          _end(); // el VAD cortó
      }
    });
    _set(SttState.listening);
    return null;
  }

  /// Espera el corte automático (VAD) o un [stop] manual y devuelve el texto transcripto ('' si no hubo voz).
  Future<String> finish() async {
    _done = Completer<String?>();
    await _done!.future;
    return stop();
  }

  /// Segundo toque: corta ya; el [finish] que está esperando sigue con la transcripción.
  void endNow() => _end();

  /// Corta la grabación y transcribe. Se puede llamar a mano (segundo toque) o por el VAD.
  Future<String> stop() async {
    if (state != SttState.listening) return '';
    _end();
    await _sub?.cancel();
    _set(SttState.transcribing);
    try {
      await _up;
      var lang = replyLang.value;
      final local = isLocal(dictModel);
      var r = await native.invokeMethod<Map>('sttFinish', {'port': port, 'lang': lang, 'waitMs': 20000, 'local': local});
      if (local && r?['wav'] != null) {
        // Vosk/Parakeet: el micrófono dejó un WAV y el shell lo transcribe con sherpa-onnx
        final t = await localTranscribe(dictModel, '${r!['wav']}');
        last = t['error'] == null ? '[$dictModel] ${((r['audioMs'] as num?) ?? 0).round()} ms de audio → ${t['totalMs']} ms' : null;
        r = {...r, ...t};
      }
      if (r?['error'] == 'unsupported_lang' && lang != 'es') {
        // sin voz en ese idioma: se reintenta en español (el idioma por defecto del launcher)
        lang = 'es';
        r = await native.invokeMethod<Map>('sttFinish', {'port': port, 'lang': lang});
      }
      if (r == null || r['error'] != null) {
        last = '${r?['error'] ?? 'sin respuesta'}';
        return '';
      }
      if (r['noSpeech'] == true) {
        last = 'no se oyó voz';
        return '';
      }
      if (local) return '${r['text']}'.trim();
      String f(String k) => ((r![k] as num?) ?? 0).round().toString();
      last = '[$lang] ${f('audioMs')} ms de audio → ${f('totalMs')} ms (mel ${f('melMs')}, enc ${f('encMs')}, decoder ${f('stepsMs')}, conexión ${f('connectMs')})';
      return '${r['text']}'.trim();
    } catch (e) {
      last = "error: $e";
      return "";
    } finally {
      _set(SttState.idle);
    }
  }

  /// Descarta la grabación sin transcribir (cerrar el diálogo).
  Future<void> cancel() async {
    if (streaming) return stopStream();
    if (state != SttState.listening) return;
    await _sub?.cancel();
    _end();
    await native.invokeMethod('sttCancel');
    _set(SttState.idle);
  }

  // ── Modo continuo (base del modo conversacional): trozos por pausa, transcriptos mientras sigue grabando ──
  bool streaming = false;
  int pending = 0; // trozos cortados que todavía no volvieron transcriptos
  final _chunks = StreamController<String>.broadcast();

  /// Texto de cada trozo, en orden, ya sin las alucinaciones típicas de Whisper con ruido.
  Stream<String> get chunks => _chunks.stream;

  static final _junk = RegExp(
    r'^(gracias( por (ver|mirar|escuchar)( el video)?)?|subt[ií]tulos.*|suscr[ií]be(te)?.*|thanks for watching|thank you|you|\.+|)$',
    caseSensitive: false,
  );

  Future<void> _localChain = Future<void>.value();

  void _onChunk(Map e) {
    pending = pending > 0 ? pending - 1 : 0;
    if (e['error'] != null) {
      last = '${e['error']}';
      return;
    }
    final t = '${e['text'] ?? ''}'.trim();
    final ms = ((e['totalMs'] as num?) ?? 0).round();
    last = '[${isLocal(convModel) ? convModel : replyLang.value}] trozo de ${((e['audioMs'] as num?) ?? 0).round()} ms → $ms ms';
    if (!_junk.hasMatch(t.replaceAll(RegExp(r'[¡!¿?.,]+$'), '').trim())) _chunks.add(t);
  }

  /// Empieza a escuchar sin cortar: cada pausa de ~0,6 s emite un trozo en [chunks]. Devuelve null o el error.
  Future<String?> startStream() async {
    if (state != SttState.idle) return null;
    await _ensureLoaded();
    last = null;
    heard = false;
    level = 0;
    pending = 0;
    port = portFor(convModel);
    final local = isLocal(convModel);
    _up = local ? Future<void>.value() : runShell('sh -c "$upScript $port $convModel" ').then<void>((_) {}, onError: (_) {});
    final err = await native.invokeMethod<String>('sttStart', {'stream': true, 'port': port, 'lang': replyLang.value, 'local': local});
    if (err != null) {
      last = err;
      notifyListeners();
      return err;
    }
    streaming = true;
    _sub = sttEvents.stream.listen((e) {
      switch (e['type']) {
        case 'level':
          level = (e['v'] as num).toDouble();
        case 'speech':
          heard = true;
        case 'chunkEnd':
          heard = false;
          pending++;
        case 'chunk':
          if (e['wav'] != null) {
            // local: se transcriben de a uno, en orden, en el shell
            _localChain = _localChain.then((_) async {
              final t = await localTranscribe(convModel, '${e['wav']}');
              _onChunk({...e, ...t});
              notifyListeners();
            });
            return;
          }
          _onChunk(e);
        default:
          return;
      }
      notifyListeners();
    });
    _set(SttState.listening);
    return null;
  }

  /// Mientras habla el TTS el micrófono se ignora (sin eco); al terminar se vuelve a escuchar.
  Future<void> flush() => native.invokeMethod('sttFlush');

  Future<void> setPaused(bool p) => native.invokeMethod('sttPause', {'paused': p});

  /// Deja de escuchar. Los trozos que ya se cortaron igual llegan a [chunks] si el servidor los alcanza.
  Future<void> stopStream() async {
    if (!streaming) return;
    streaming = false;
    await _sub?.cancel();
    await native.invokeMethod('sttCancel');
    _set(SttState.idle);
  }
}

final stt = Stt();

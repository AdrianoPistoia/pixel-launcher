import 'dart:async';

import 'package:flutter/foundation.dart';

import 'claude.dart';
import 'stt.dart';
import 'tts.dart';

enum ConvState { listening, thinking, speaking }

/// Modo conversacional: el usuario habla (STT continuo por trozos) y un orquestador liviano (sesión Haiku oculta, ver
/// `orchPrompt`) le contesta en voz alta (TTS) mientras delega el trabajo real a la sesión de la pestaña (`delegate`).
/// Cuando esa sesión termina, el resultado vuelve al orquestador, que se lo cuenta. La charla se ve en la consola de la
/// sesión de trabajo (eventos locales `conv`). Mientras suena el TTS el micrófono se ignora (sin eco); en esta primera
/// versión no hay interrupción por voz.
class Conversation extends ChangeNotifier {
  /// Silencio tras el último trozo para dar por terminado el turno del usuario.
  static const turnGap = Duration(milliseconds: 1300);

  bool active = false;
  String partial = ''; // lo que el usuario viene diciendo y todavía no se mandó
  String? orchId, workerId, cwd;
  Timer? _commit, _tick;
  StreamSubscription<String>? _chunks;
  bool _muted = false;
  DateTime _quietAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _seen = 0; // eventos del orquestador ya reflejados en la consola
  Map<String, dynamic>? _partialEv; // línea en vivo de lo que se va diciendo

  ConvState get state {
    if (tts.pending > 0) return ConvState.speaking;
    if (orchId != null && (bridge.busy.contains(orchId) || (bridge.queue[orchId] ?? const []).isNotEmpty)) return ConvState.thinking;
    return ConvState.listening;
  }

  /// Arranca la conversación con [worker] (la sesión de la pestaña) como sesión de trabajo. Devuelve null o el error.
  Future<String?> start(String worker, String cwdOfWorker) async {
    if (active) return null;
    final err = await stt.startStream();
    if (err != null) return err;
    active = true;
    workerId = worker;
    cwd = cwdOfWorker;
    orchId = uuid4();
    partial = '';
    _seen = 0;
    bridge.orchIds.add(orchId!);
    bridge.orchWorkers[orchId!] = (id: worker, cwd: cwdOfWorker);
    _chunks = stt.chunks.listen(_onChunk);
    _tick = Timer.periodic(const Duration(milliseconds: 250), (_) => _step());
    stt.addListener(notifyListeners);
    bridge.addListener(_sync);
    tts.addListener(notifyListeners);
    notifyListeners();
    return null;
  }

  /// Refleja en la consola de la sesión de trabajo lo que dijeron el usuario y el orquestador.
  void _sync() {
    final o = orchId, w = workerId;
    if (!active || o == null || w == null) return;
    final evs = bridge.events[o] ?? const <Map>[];
    while (_seen < evs.length) {
      final ev = evs[_seen++];
      final c = (ev['message'] as Map?)?['content'];
      if (ev['type'] == 'user' && c is String) {
        if (c.startsWith('[RESULTADO')) {
          bridge.addLocal(w, {'type': 'conv', 'user': false, 'text': '· trabajo terminado, contándotelo'});
        } else {
          bridge.addLocal(w, {'type': 'conv', 'user': true, 'text': c});
        }
      } else if (ev['type'] == 'assistant' && c is List) {
        final t = [for (final b in c) if (b is Map && b['type'] == 'text') '${b['text']}'].join(' ').trim();
        if (t.isNotEmpty) bridge.addLocal(w, {'type': 'conv', 'user': false, 'text': t});
      }
    }
    notifyListeners();
  }

  void _showPartial() {
    final w = workerId;
    if (w == null) return;
    if (partial.isEmpty) {
      if (_partialEv != null) bridge.removeLocal(w, _partialEv!);
      _partialEv = null;
    } else if (_partialEv == null) {
      _partialEv = {'type': 'conv', 'user': true, 'text': '$partial…'};
      bridge.addLocal(w, _partialEv!);
    } else {
      _partialEv!['text'] = '$partial…';
      bridge.touchLocal();
    }
  }

  void _onChunk(String t) {
    if (_muted || t.isEmpty) return; // llegó de antes de que hablara el TTS
    partial = partial.isEmpty ? t : '$partial $t';
    _showPartial();
    _commit?.cancel();
    _commit = Timer(turnGap, _flush);
    notifyListeners();
  }

  void _flush() {
    if (!active) return;
    if (stt.heard || stt.pending > 0) { // sigue hablando o falta un trozo: se espera un poco más
      _commit = Timer(const Duration(milliseconds: 400), _flush);
      return;
    }
    final text = partial.trim();
    if (text.isEmpty) return;
    partial = '';
    _showPartial(); // saca la línea en vivo: el mensaje definitivo entra por _sync
    bridge.enqueue(orchId!, cwd!, text, voice: true);
    notifyListeners();
  }

  /// Silencia el micrófono mientras habla el TTS (y 0,6 s después, por el eco) y lo reactiva al terminar.
  void _step() {
    final now = DateTime.now();
    if (tts.pending > 0) _quietAt = now.add(const Duration(milliseconds: 600));
    final speaking = tts.pending > 0 || now.isBefore(_quietAt);
    if (speaking != _muted) {
      _muted = speaking;
      stt.setPaused(speaking);
      if (speaking) {
        partial = '';
        _showPartial();
        _commit?.cancel();
      }
    }
  }

  /// Termina: corta el micrófono y la voz y borra la sesión del orquestador (la de trabajo queda como estaba).
  Future<void> stop() async {
    if (!active) return;
    active = false;
    _tick?.cancel();
    _commit?.cancel();
    await _chunks?.cancel();
    stt.removeListener(notifyListeners);
    bridge.removeListener(_sync);
    tts.removeListener(notifyListeners);
    partial = '';
    _showPartial();
    await stt.stopStream();
    tts.stop();
    final o = orchId;
    if (o != null) {
      bridge.stop(o);
      bridge.orchIds.remove(o);
      bridge.orchWorkers.remove(o);
      bridge.watching.removeWhere((_, v) => v == o);
      bridge.delete(o);
    }
    orchId = null;
    notifyListeners();
  }
}

final conversation = Conversation();

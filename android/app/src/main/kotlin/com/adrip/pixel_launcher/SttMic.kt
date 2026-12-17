package com.adrip.pixel_launcher

import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.max
import kotlin.math.sqrt

/**
 * Micrófono + cliente del `sttsrv` (Whisper base en el NPU, proceso nativo del shell en localhost).
 * Graba 16 kHz mono; un VAD de energía corta solo tras un silencio (o Dart corta con un segundo toque).
 * El audio crudo se manda al servidor, que calcula el log-mel, decodifica en el NPU y devuelve el texto.
 */
object SttMic {
    private const val SR = 16000
    private const val FRAME = 320 // 20 ms
    private const val MAX_SAMPLES = SR * 30 // la ventana de Whisper es de 30 s
    private const val END_SILENCE_FRAMES = 60 // 1,2 s de silencio tras hablar
    private const val NO_SPEECH_FRAMES = 400 // 8 s sin hablar: se da por vencido

    private var rec: AudioRecord? = null
    private var thread: Thread? = null
    @Volatile private var running = false
    private var pcm = ShortArray(MAX_SAMPLES)
    private var n = 0
    private var speechStart = -1
    private var lastLoud = 0

    /** [onEvent]: ("level", 0..1) ~10 veces por segundo, ("speech", 1) al empezar a hablar, ("end", 0 sin voz | 1 con voz). */
    @Volatile var paused = false // modo continuo: el micrófono se ignora si Dart lo pide...
    @Volatile var ttsBusy: () -> Boolean = { false } // ...o si suena algún TTS (lo conecta MainActivity)
    @Volatile private var quietUntil = 0L
    @Volatile var flushReq = false // modo continuo: corta ya el trozo en curso (al soltar el push-to-talk)
    private const val CHUNK_SILENCE_FRAMES = 30 // 0,6 s de pausa corta un trozo en modo continuo
    private const val CHUNK_MAX_FRAMES = 1250 // 25 s hablando sin pausa: se corta igual

    /** [onChunk] != null = modo continuo: cada pausa entrega el audio de un trozo y la grabación sigue hasta [finish]. */
    fun start(onEvent: (String, Double) -> Unit, onChunk: ((ShortArray) -> Unit)? = null): String? {
        stopRec()
        val min = AudioRecord.getMinBufferSize(SR, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val r = try {
            AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION, SR, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, max(min, SR))
        } catch (e: Exception) { return "no se pudo abrir el micrófono: ${e.message}" }
        if (r.state != AudioRecord.STATE_INITIALIZED) { r.release(); return "el micrófono no se inicializó (¿permiso o en uso?)" }
        n = 0; speechStart = -1; lastLoud = 0
        rec = r; running = true
        r.startRecording()
        thread = Thread {
            val f = ShortArray(FRAME)
            var noise = 0.0; var calib = 0; var loudRun = 0; var silent = 0; var frames = 0; var lvlAcc = 0.0; var spoke = false
            while (running) {
                var got = 0
                while (got < FRAME && running) { val k = r.read(f, got, FRAME - got); if (k <= 0) { running = false; break }; got += k }
                if (got < FRAME) break
                if (onChunk != null) {
                    val now = System.currentTimeMillis()
                    if (paused || ttsBusy()) quietUntil = now + 700
                    if (now < quietUntil) { n = 0; spoke = false; loudRun = 0; silent = 0; speechStart = -1; continue } // habla el TTS: se descarta
                    if (!spoke && n > SR * 2) { // sin voz: solo se guarda el aire previo (0,4 s) para no perder el inicio
                        val keep = SR * 4 / 10; System.arraycopy(pcm, n - keep, pcm, 0, keep); n = keep
                    }
                }
                if (n + FRAME > MAX_SAMPLES) { onEvent("end", if (spoke) 1.0 else 0.0); break }
                System.arraycopy(f, 0, pcm, n, FRAME); n += FRAME; frames++
                var s = 0.0; for (v in f) s += v.toDouble() * v; val rms = sqrt(s / FRAME)
                if (calib < 12) { noise += rms / 12; calib++; continue } // primeros 240 ms: piso de ruido
                val th = max(noise * 3.0, 350.0)
                lvlAcc = max(lvlAcc, rms)
                if (frames % 5 == 0) { onEvent("level", (lvlAcc / 6000.0).coerceIn(0.0, 1.0)); lvlAcc = 0.0 }
                if (rms > th) {
                    loudRun++; silent = 0; lastLoud = n
                    if (!spoke && loudRun >= 3) { spoke = true; speechStart = n - 3 * FRAME; onEvent("speech", 1.0) }
                } else { loudRun = 0; if (spoke) silent++ else if (onChunk == null && frames > NO_SPEECH_FRAMES) { onEvent("end", 0.0); break } }
                if (onChunk != null) {
                    // modo continuo: una pausa (o 25 s seguidos) entrega el trozo y sigue escuchando
                    if (flushReq && !spoke) flushReq = false
                    if (spoke && (silent >= CHUNK_SILENCE_FRAMES || (n - speechStart) / FRAME >= CHUNK_MAX_FRAMES || flushReq)) {
                        flushReq = false
                        val pad = SR * 3 / 10; val a = max(0, speechStart - pad); val b = minOf(n, lastLoud + pad)
                        if (b - a >= SR / 5) onChunk(pcm.copyOfRange(a, b))
                        n = 0; spoke = false; loudRun = 0; silent = 0; speechStart = -1; onEvent("chunkEnd", 0.0)
                    }
                } else if (spoke && silent >= END_SILENCE_FRAMES) { onEvent("end", 1.0); break }
            }
        }.also { it.isDaemon = true; it.start() }
        return null
    }

    private fun stopRec() {
        running = false
        runCatching { rec?.stop() }; runCatching { rec?.release() }; rec = null
        runCatching { thread?.join(300) }; thread = null
    }

    /** Corta la grabación y devuelve el audio útil (con 0,3 s de aire a cada lado) o null si no hubo voz. */
    fun finish(): ShortArray? {
        stopRec()
        if (speechStart < 0) return null
        val pad = SR * 3 / 10
        val a = max(0, speechStart - pad); val b = minOf(n, lastLoud + pad)
        return if (b - a < SR / 5) null else pcm.copyOfRange(a, b)
    }

    /** Sube el volumen hasta un pico de ~0,7 (máx. x8): Whisper rinde peor con voz baja y el log-mel no es invariante a la ganancia. */
    private fun normalized(a: ShortArray): ShortArray {
        var peak = 1
        for (v in a) { val m = if (v < 0) -v.toInt() else v.toInt(); if (m > peak) peak = m }
        val g = (0.7 * 32767 / peak).coerceIn(1.0, 8.0)
        if (g < 1.05) return a
        return ShortArray(a.size) { (a[it] * g).toInt().coerceIn(-32768, 32767).toShort() }
    }

    /** Modelos locales (Vosk, Parakeet con sherpa-onnx en el shell): deja el audio normalizado en un WAV 16 kHz mono que el shell lee. Devuelve {wav, audioMs} o {error}. */
    fun saveWav(dir: java.io.File, raw: ShortArray): Map<String, Any?> {
        val audio = normalized(raw)
        return try {
            dir.mkdirs()
            val f = java.io.File(dir, "utt-${System.nanoTime()}.wav")
            val b = ByteBuffer.allocate(44 + audio.size * 2).order(ByteOrder.LITTLE_ENDIAN)
            b.put("RIFF".toByteArray()); b.putInt(36 + audio.size * 2); b.put("WAVEfmt ".toByteArray())
            b.putInt(16); b.putShort(1); b.putShort(1); b.putInt(SR); b.putInt(SR * 2); b.putShort(2); b.putShort(16)
            b.put("data".toByteArray()); b.putInt(audio.size * 2)
            for (v in audio) b.putShort(v)
            f.writeBytes(b.array()); f.setReadable(true, false)
            mapOf("wav" to f.absolutePath, "audioMs" to audio.size * 1000 / SR)
        } catch (e: Exception) { mapOf("error" to "no se pudo guardar el audio: ${e.message}") }
    }

    /** Manda [audio] al servidor y devuelve {text, ms...} o {error}. Reintenta la conexión mientras el servidor carga. */
    fun transcribe(port: Int, lang: String, raw: ShortArray, connectTimeoutMs: Int): Map<String, Any?> {
        val audio = normalized(raw)
        val t0 = System.nanoTime()
        var sock: Socket? = null
        val deadline = System.currentTimeMillis() + connectTimeoutMs
        var last = ""
        while (sock == null) {
            try { sock = Socket().also { it.connect(InetSocketAddress("127.0.0.1", port), 500) } }
            catch (e: Exception) { last = e.message ?: ""; if (System.currentTimeMillis() > deadline) return mapOf("error" to "el servidor de voz no responde ($last)"); Thread.sleep(150) }
        }
        val tConn = (System.nanoTime() - t0) / 1e6
        sock.use { s ->
            s.tcpNoDelay = true; s.soTimeout = 30000
            val out = DataOutputStream(s.getOutputStream().buffered(1 shl 16)); val inp = DataInputStream(s.getInputStream())
            val le = ByteBuffer.allocate(16 + audio.size * 2).order(ByteOrder.LITTLE_ENDIAN)
            le.putInt(2); val lb = lang.toByteArray().copyOf(4); le.put(lb); le.putInt(200); le.putInt(audio.size)
            for (v in audio) le.putShort(v)
            out.write(le.array()); out.flush()
            val head = ByteArray(4); inp.readFully(head)
            val len = ByteBuffer.wrap(head).order(ByteOrder.LITTLE_ENDIAN).int
            if (len == -1) return mapOf("error" to "unsupported_lang")
            val txt = ByteArray(len); inp.readFully(txt)
            val tb = ByteArray(24); inp.readFully(tb)
            val t = ByteBuffer.wrap(tb).order(ByteOrder.LITTLE_ENDIAN)
            val ms = DoubleArray(6) { t.float.toDouble() } // enc, cross, steps, copy, total, mel
            return mapOf(
                "text" to String(txt, Charsets.UTF_8).trim(),
                "audioMs" to audio.size * 1000 / SR, "connectMs" to tConn,
                "melMs" to ms[5], "encMs" to ms[0], "stepsMs" to ms[2], "serverMs" to ms[4] + ms[5],
                "totalMs" to (System.nanoTime() - t0) / 1e6,
            )
        }
    }
}

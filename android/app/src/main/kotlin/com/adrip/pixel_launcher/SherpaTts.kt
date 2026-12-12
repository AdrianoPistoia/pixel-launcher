package com.adrip.pixel_launcher

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import com.k2fsa.sherpa.onnx.GenerationConfig
import com.k2fsa.sherpa.onnx.OfflineTts
import com.k2fsa.sherpa.onnx.OfflineTtsConfig
import com.k2fsa.sherpa.onnx.OfflineTtsModelConfig
import com.k2fsa.sherpa.onnx.OfflineTtsVitsModelConfig
import java.io.File

/**
 * TTS neuronal offline con sherpa-onnx. Los modelos viven en
 * <externo de la app>/files/tts/<modelo>/ (solo Piper/VITS).
 * Reproduce en streaming: el audio empieza a sonar con el primer trozo que genera el modelo.
 */
private class Chunks(private val f: (FloatArray) -> Int) : (FloatArray) -> Int {
    override fun invoke(p1: FloatArray): Int = f(p1)
}

object SherpaTts {
    private var tts: OfflineTts? = null
    private var loaded: String? = null
    @Volatile private var gen = 0 // cada speak/stop lo incrementa: el trabajo viejo ve que ya no es el actual

    private fun root(ctx: Context) = File(ctx.getExternalFilesDir(null), "tts")

    fun models(ctx: Context): List<String> =
        root(ctx).listFiles { f -> f.isDirectory && !File(f, "voices.bin").exists() && !File(f, "vector_estimator.onnx").exists() && !File(f, "vector_estimator.int8.onnx").exists() }
            ?.map { it.name }?.sorted() ?: emptyList() // solo Piper: Kokoro y Supertonic se sacaron

    private fun cfg(dir: File): OfflineTtsConfig {
        fun f(n: String) = File(dir, n).absolutePath
        val m = OfflineTtsModelConfig()
        m.numThreads = 4
        m.vits = OfflineTtsVitsModelConfig().also {
            it.model = dir.listFiles { x -> x.name.endsWith(".onnx") }!!.first().absolutePath
            it.tokens = f("tokens.txt"); it.dataDir = f("espeak-ng-data")
        }
        return OfflineTtsConfig().also { it.model = m }
    }

    @Synchronized
    private fun load(ctx: Context, name: String): OfflineTts {
        if (loaded != name) {
            tts?.release(); tts = null; loaded = null
            tts = OfflineTts(null, cfg(File(root(ctx), name)))
            loaded = name
        }
        return tts!!
    }

    /** Habla [text] con el modelo [name]. [done] recibe métricas: ms hasta el primer audio, ms totales y segundos de audio. */
    fun speak(ctx: Context, name: String, text: String, speed: Float, done: (Map<String, Any>) -> Unit) {
        val my = ++gen
        Thread {
            var track: AudioTrack? = null
            try {
                log(ctx, "speak $name '${text.take(40)}' speed=$speed")
                val t0 = System.currentTimeMillis()
                val e = load(ctx, name)
                val loadMs = System.currentTimeMillis() - t0
                val rate = e.sampleRate()
                log(ctx, "cargado en ${loadMs}ms rate=$rate")
                val c = GenerationConfig()
                c.speed = speed
                c.sid = 0
                c.extra = mapOf("lang" to "es")
                track = AudioTrack.Builder()
                    .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ASSISTANT).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                    .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_FLOAT).setSampleRate(rate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                    .setBufferSizeInBytes(AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT) * 4)
                    .setTransferMode(AudioTrack.MODE_STREAM).build()
                track.play()
                val t1 = System.currentTimeMillis()
                var first = -1L
                var samples = 0
                // Clase con nombre, no lambda: el JNI busca invoke([F)Ljava/lang/Integer; y D8 no lo genera en las lambdas
                e.generateWithConfigAndCallback(text, c, Chunks { chunk ->
                    if (gen != my) return@Chunks 0
                    if (first < 0) { first = System.currentTimeMillis() - t1; log(ctx, "primer audio ${first}ms n=${chunk.size}") }
                    samples += chunk.size
                    track.write(chunk, 0, chunk.size, AudioTrack.WRITE_BLOCKING)
                    1
                })
                val genMs = System.currentTimeMillis() - t1
                log(ctx, "generado ${genMs}ms samples=$samples gen=$gen my=$my")
                // dejar que termine de sonar lo ya escrito
                while (gen == my && track.playbackHeadPosition < samples) Thread.sleep(50)
                log(ctx, "fin")
                done(mapOf("model" to name, "loadMs" to loadMs, "firstMs" to first, "genMs" to genMs, "audioSec" to samples.toDouble() / rate))
            } catch (t: Throwable) {
                log(ctx, "ERROR $t")
                try { File(root(ctx), "last-error.txt").writeText(android.util.Log.getStackTraceString(t)) } catch (_: Throwable) {}
                done(mapOf("error" to (t.javaClass.simpleName + ": " + (t.message ?: ""))))
            } finally {
                try { track?.stop(); track?.release() } catch (_: Throwable) {}
            }
        }.start()
    }

    fun stop() { gen++ }

    /** Registro de pasos en <tts>/log.txt (logcat no se puede leer desde el shell). */
    private fun log(ctx: Context, m: String) {
        try { File(root(ctx), "log.txt").appendText("${java.text.SimpleDateFormat("HH:mm:ss.SSS").format(java.util.Date())} $m\n") } catch (_: Throwable) {}
    }
}

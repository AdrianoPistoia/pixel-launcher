package com.adrip.pixel_launcher

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import com.k2fsa.sherpa.onnx.GenerationConfig
import com.k2fsa.sherpa.onnx.OfflineTts
import com.k2fsa.sherpa.onnx.OfflineTtsConfig
import com.k2fsa.sherpa.onnx.OfflineTtsKokoroModelConfig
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
    private const val WORKERS = 2
    @Volatile private var gen = 0 // stop() lo incrementa: el trabajo de una época anterior se descarta

    private fun root(ctx: Context) = File(ctx.getExternalFilesDir(null), "tts")

    fun models(ctx: Context): List<String> =
        root(ctx).listFiles { f -> f.isDirectory && !File(f, "vector_estimator.onnx").exists() && !File(f, "vector_estimator.int8.onnx").exists() }
            ?.map { it.name }?.sorted() ?: emptyList() // Piper y Kokoro (voices.bin); Supertonic no

    private fun cfg(dir: File): OfflineTtsConfig {
        fun f(n: String) = File(dir, n).absolutePath
        val m = OfflineTtsModelConfig()
        m.numThreads = 3 // 3 hilos × 2 bloques en paralelo = 6 de los 8 núcleos (SM8650), sin ahogar al reproductor
        val onnx = dir.listFiles { x -> x.name.endsWith(".onnx") }!!.first().absolutePath
        if (File(dir, "voices.bin").exists()) {
            m.kokoro = OfflineTtsKokoroModelConfig().also {
                it.model = onnx; it.voices = f("voices.bin"); it.tokens = f("tokens.txt"); it.dataDir = f("espeak-ng-data")
                it.dictDir = f("dict"); it.lexicon = f("lexicon-us-en.txt") + "," + f("lexicon-gb-en.txt")
            }
        } else m.vits = OfflineTtsVitsModelConfig().also {
            it.model = onnx; it.tokens = f("tokens.txt"); it.dataDir = f("espeak-ng-data")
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

    private class Job(val ctx: Context, val name: String, val text: String, val speed: Float, val lang: String, val epoch: Int, val done: (Map<String, Any>) -> Unit)
    private class Play(val job: Job, val futures: List<java.util.concurrent.Future<FloatArray>>, val rate: Int, val t1: Long, val loadMs: Long)

    private val workers = java.util.concurrent.Executors.newFixedThreadPool(WORKERS)
    private val jobs = java.util.concurrent.LinkedBlockingQueue<Job>()
    private val plays = java.util.concurrent.LinkedBlockingQueue<Play>()
    private var started = false
    @Volatile private var playing = false
    @Volatile private var generating = false

    /** Hay audio sonando, generándose o en cola (lo usa el micrófono del modo conversacional para no oírse). */
    fun busy() = playing || generating || jobs.isNotEmpty() || plays.isNotEmpty()

    private fun stopped(j: Job) = j.done(mapOf("error" to "stopped"))

    /**
     * Encola [text]. Dos etapas en hilos propios: el generador prepara el audio del trabajo siguiente
     * mientras el reproductor todavía habla el anterior (así entre sesiones no hay silencio de espera).
     * [done] recibe métricas al terminar de sonar (o {error}).
     */
    @Synchronized
    fun speak(ctx: Context, name: String, text: String, speed: Float, lang: String, done: (Map<String, Any>) -> Unit) {
        if (!started) {
            started = true
            Thread { generator() }.apply { isDaemon = true }.start()
            Thread { player() }.apply { isDaemon = true }.start()
        }
        log(ctx, "encolado $name '${text.take(40)}' speed=$speed")
        jobs.put(Job(ctx, name, text, speed, lang, gen, done))
    }

    private fun generator() {
        while (true) {
            val job = jobs.take()
            generating = true
            if (job.epoch != gen) { generating = false; stopped(job); continue }
            try {
                val t0 = System.currentTimeMillis()
                val e = load(job.ctx, job.name)
                val loadMs = System.currentTimeMillis() - t0
                val c = GenerationConfig()
                c.speed = job.speed
                c.sid = if (File(File(root(job.ctx), job.name), "voices.bin").exists()) 3 else 0 // Kokoro: 3 = af_heart
                c.extra = mapOf("lang" to if (job.lang == "en") "en-us" else "es")
                val blocks = split(job.text)
                log(job.ctx, "generando ${blocks.size} bloques: ${blocks.map { it.length }} (carga ${loadMs}ms)")
                val futures = blocks.map { b ->
                    workers.submit<FloatArray> { if (gen != job.epoch) FloatArray(0) else e.generateWithConfig(b, c).samples }
                }
                plays.put(Play(job, futures, e.sampleRate(), System.currentTimeMillis(), loadMs))
                generating = false
            } catch (t: Throwable) {
                generating = false
                log(job.ctx, "ERROR $t")
                try { File(root(job.ctx), "last-error.txt").writeText(android.util.Log.getStackTraceString(t)) } catch (_: Throwable) {}
                job.done(mapOf("error" to (t.javaClass.simpleName + ": " + (t.message ?: ""))))
            }
        }
    }

    private fun player() {
        while (true) {
            val p = plays.take()
            playing = true
            val job = p.job
            if (job.epoch != gen) { playing = false; p.futures.forEach { it.cancel(true) }; stopped(job); continue }
            var track: AudioTrack? = null
            try {
                track = AudioTrack.Builder()
                    .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ASSISTANT).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                    .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_FLOAT).setSampleRate(p.rate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                    .setBufferSizeInBytes(AudioTrack.getMinBufferSize(p.rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT) * 4)
                    .setTransferMode(AudioTrack.MODE_STREAM).build()
                track.play()
                var first = -1L
                var samples = 0
                for (f in p.futures) {
                    if (gen != job.epoch) break
                    val chunk = f.get()
                    if (chunk.isEmpty()) continue
                    if (first < 0) { first = System.currentTimeMillis() - p.t1; log(job.ctx, "primer audio ${first}ms n=${chunk.size}") }
                    samples += chunk.size
                    track.write(chunk, 0, chunk.size, AudioTrack.WRITE_BLOCKING)
                }
                val genMs = System.currentTimeMillis() - p.t1
                log(job.ctx, "generado ${genMs}ms samples=$samples")
                // dejar que termine de sonar lo ya escrito
                while (gen == job.epoch && track.playbackHeadPosition < samples) Thread.sleep(50)
                log(job.ctx, "fin")
                if (gen != job.epoch) stopped(job)
                else job.done(mapOf("model" to job.name, "loadMs" to p.loadMs, "firstMs" to first, "genMs" to genMs, "audioSec" to samples.toDouble() / p.rate))
            } catch (t: Throwable) {
                log(job.ctx, "ERROR $t")
                job.done(mapOf("error" to (t.javaClass.simpleName + ": " + (t.message ?: ""))))
            } finally {
                try { track?.stop(); track?.release() } catch (_: Throwable) {}
                playing = false
            }
        }
    }

    /** Corta lo que suena y descarta lo encolado (cada uno recibe {error: stopped}). */
    fun stop() {
        gen++
        val j = ArrayList<Job>(); jobs.drainTo(j); j.forEach { stopped(it) }
        val p = ArrayList<Play>(); plays.drainTo(p); p.forEach { it.futures.forEach { f -> f.cancel(true) }; stopped(it.job) }
    }

    /** Corta en bloques de oraciones: el primero corto (arranca rápido), los demás de hasta ~220 caracteres. */
    private fun split(text: String): List<String> {
        val units = Regex("[^.!?;:]+[.!?;:]*").findAll(text).map { it.value.trim() }.filter { it.isNotEmpty() }
            .flatMap { u -> if (u.length <= 220) sequenceOf(u) else u.split(Regex("(?<=,)\\s+")).asSequence() }.toList()
        val out = ArrayList<String>()
        var cur = StringBuilder()
        for (u in units) {
            val max = if (out.isEmpty()) 90 else 220
            if (cur.isNotEmpty() && cur.length + u.length + 1 > max) { out.add(cur.toString()); cur = StringBuilder() }
            if (cur.isNotEmpty()) cur.append(' ')
            cur.append(u)
        }
        if (cur.isNotEmpty()) out.add(cur.toString())
        return out.ifEmpty { listOf(text) }
    }

    /** Registro de pasos en <tts>/log.txt (logcat no se puede leer desde el shell). */
    private fun log(ctx: Context, m: String) {
        try { File(root(ctx), "log.txt").appendText("${java.text.SimpleDateFormat("HH:mm:ss.SSS").format(java.util.Date())} $m\n") } catch (_: Throwable) {}
    }
}

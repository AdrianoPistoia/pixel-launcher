package com.adrip.pixel_launcher.shell

import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket

/** Resultado de un comando: mismo formato que el `{code,out,err}` que devolvía Shizuku. */
data class ShellResult(val code: Int, val out: String, val err: String)

/** Lo que contesta `__info__`. */
data class ServerInfo(val uid: Int, val pid: Int, val uptimeS: Long, val versionCode: String, val transport: String)

/** Una trama del modo stream: `O`/`E` = stdout/stderr (data), `X` = el proceso terminó (code). */
data class Frame(val kind: Char, val data: ByteArray = ByteArray(0), val code: Int = 0)

/** La respuesta no respeta el protocolo (cabecera mala o cuerpo truncado). */
class ProtocolException(msg: String) : Exception(msg)

/**
 * Cliente del server uid 2000 (`Server.java`). Una conexion por comando: manda `token\ncomando\n` y lee
 * `code=N out=L err=M\n` + stdout + stderr. Solo habla con 127.0.0.1.
 * Lanzar el server (por ADB) NO es cosa de esta clase: ver `ensureVersion`, que recibe el relanzamiento como funcion.
 */
class ShellClient(private val port: Int, private val token: String) {

    /** Corre `cmd` con `sh -c` en el server. Lanza IOException si no hay server o la conexion falla. */
    fun exec(cmd: String, timeoutMs: Int = 130_000): ShellResult {
        require('\n' !in cmd) { "el comando no puede tener saltos de linea; usar ; o &&" }
        return parseResponse(roundTrip(cmd, timeoutMs))
    }

    /** Lanza `cmd` en modo stream (ver Server.java): conexión viva con stdin/stdout en vivo. */
    fun stream(cmd: String): ShellStream {
        require('\n' !in cmd) { "el comando no puede tener saltos de linea; usar ; o &&" }
        val s = Socket()
        s.connect(InetSocketAddress("127.0.0.1", port), 2_000)
        s.getOutputStream().apply {
            write("$token\n__stream__ $cmd\n".toByteArray(Charsets.UTF_8))
            flush()
        }
        return ShellStream(s)
    }

    /** `__info__`, o null si el server no responde. */
    fun info(): ServerInfo? = try {
        val r = exec("__info__", 5_000)
        if (r.code == 0) parseInfo(r.out) else null
    } catch (e: Exception) {
        null
    }

    fun alive(): Boolean = info() != null

    /** Apaga el server. Devuelve true si contesto `bye`. */
    fun quit(): Boolean = try {
        exec("__quit__", 5_000).out == "bye"
    } catch (e: Exception) {
        false
    }

    /**
     * Si el server vivo es de otro build (versionCode distinto) lo apaga y llama a `relaunch` para lanzar el nuevo
     * (el launcher lo hace por ADB). Devuelve true si al final hay un server con la version esperada.
     * Si no hay server vivo no hace nada y devuelve false: arrancar desde cero tambien es cosa de `relaunch`/el llamador.
     */
    fun ensureVersion(expected: String, relaunch: () -> Boolean): Boolean {
        val i = info() ?: return false
        if (i.versionCode == expected) return true
        quit()
        // El server hace halt(0) justo despues de contestar: esperar a que suelte el puerto antes de relanzar.
        for (n in 0 until 20) {
            if (!alive()) break
            Thread.sleep(100)
        }
        return relaunch() && info()?.versionCode == expected
    }

    private fun roundTrip(cmd: String, timeoutMs: Int): ByteArray {
        Socket().use { s ->
            s.connect(InetSocketAddress("127.0.0.1", port), 2_000)
            s.soTimeout = timeoutMs
            s.getOutputStream().apply {
                write("$token\n$cmd\n".toByteArray(Charsets.UTF_8))
                flush()
            }
            val buf = ByteArrayOutputStream()
            s.getInputStream().copyTo(buf)
            return buf.toByteArray()
        }
    }

    companion object {
        /** Lee una trama (`O<len>\n`+bytes, `E<len>\n`+bytes, `X<code>\n`); null = fin de la conexión sin `X`. */
        fun readFrame(inp: InputStream): Frame? {
            val head = StringBuilder()
            while (true) {
                val c = inp.read()
                if (c < 0) return if (head.isEmpty()) null else throw ProtocolException("trama cortada")
                if (c == '\n'.code) break
                head.append(c.toChar())
                if (head.length > 16) throw ProtocolException("cabecera de trama larga")
            }
            if (head.isEmpty()) throw ProtocolException("trama vacia")
            val n = head.substring(1).toIntOrNull() ?: throw ProtocolException("trama invalida: $head")
            return when (head[0]) {
                'X' -> Frame('X', code = n)
                'O', 'E' -> {
                    if (n < 0) throw ProtocolException("largo negativo")
                    val b = ByteArray(n)
                    var got = 0
                    while (got < n) {
                        val r = inp.read(b, got, n - got)
                        if (r < 0) throw ProtocolException("cuerpo de trama truncado")
                        got += r
                    }
                    Frame(head[0], b)
                }
                else -> throw ProtocolException("tipo de trama desconocido: ${head[0]}")
            }
        }

        private val HEADER = Regex("""^code=(-?\d+) out=(\d+) err=(\d+)$""")

        /** Parsea `code=N out=L err=M\n` + L bytes de stdout + M bytes de stderr (L y M son BYTES, no caracteres). */
        fun parseResponse(raw: ByteArray): ShellResult {
            val nl = raw.indexOf('\n'.code.toByte())
            if (nl < 0) throw ProtocolException("sin cabecera")
            val m = HEADER.matchEntire(String(raw, 0, nl, Charsets.UTF_8))
                ?: throw ProtocolException("cabecera invalida")
            val code = m.groupValues[1].toIntOrNull() ?: throw ProtocolException("code invalido")
            val outLen = m.groupValues[2].toIntOrNull() ?: throw ProtocolException("out invalido")
            val errLen = m.groupValues[3].toIntOrNull() ?: throw ProtocolException("err invalido")
            val start = nl + 1
            if (raw.size - start < outLen.toLong() + errLen) throw ProtocolException("cuerpo truncado")
            return ShellResult(
                code,
                String(raw, start, outLen, Charsets.UTF_8),
                String(raw, start + outLen, errLen, Charsets.UTF_8),
            )
        }

        /** Parsea `uid=2000 pid=1 uptime_s=2 versionCode=7 transport=tcp`; null si falta algo. */
        fun parseInfo(text: String): ServerInfo? {
            val kv = text.trim().split(' ').mapNotNull {
                val i = it.indexOf('=')
                if (i > 0) it.substring(0, i) to it.substring(i + 1) else null
            }.toMap()
            return ServerInfo(
                kv["uid"]?.toIntOrNull() ?: return null,
                kv["pid"]?.toIntOrNull() ?: return null,
                kv["uptime_s"]?.toLongOrNull() ?: return null,
                kv["versionCode"] ?: return null,
                kv["transport"] ?: "tcp",
            )
        }
    }
}

/** Conexión de un comando en modo stream: [write] = stdin, [closeStdin], [next] = siguiente trama, [close] mata el proceso. */
class ShellStream(private val s: Socket) {
    fun write(b: ByteArray) = s.getOutputStream().apply { write(b); flush() }
    fun closeStdin() = s.shutdownOutput()

    /** Bloquea hasta la próxima trama; null si el server cortó sin `X`. */
    fun next(): Frame? = ShellClient.readFrame(s.getInputStream())
    fun close() = s.close()
}

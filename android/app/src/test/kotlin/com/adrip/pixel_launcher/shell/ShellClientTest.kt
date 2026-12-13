package com.adrip.pixel_launcher.shell

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class ShellClientTest {
    private fun parse(s: String) = ShellClient.parseResponse(s.toByteArray(Charsets.UTF_8))

    @Test fun separaStdoutYStderr() {
        assertEquals(ShellResult(3, "hola\n", "mal"), parse("code=3 out=5 err=3\nhola\nmal"))
    }

    @Test fun salidaVacia() {
        assertEquals(ShellResult(0, "", ""), parse("code=0 out=0 err=0\n"))
    }

    @Test fun codigoNegativoYSoloStderr() {
        assertEquals(ShellResult(-1, "", "uid no permitido"), parse("code=-1 out=0 err=16\nuid no permitido"))
    }

    @Test fun lasLongitudesSonBytesNoCaracteres() {
        // "ñ" son 2 bytes: out=2, y lo que sigue es stderr.
        assertEquals(ShellResult(0, "ñ", "e"), parse("code=0 out=2 err=1\nñe"))
    }

    @Test fun saltosDeLineaEnElCuerpo() {
        assertEquals(ShellResult(0, "a\nb\n", ""), parse("code=0 out=4 err=0\na\nb\n"))
    }

    @Test fun cuerpoTruncadoEsError() {
        assertThrows(ProtocolException::class.java) { parse("code=0 out=10 err=0\nabc") }
    }

    @Test fun sinCabeceraOMalaEsError() {
        assertThrows(ProtocolException::class.java) { parse("") }
        assertThrows(ProtocolException::class.java) { parse("code=0 out=1\nx") }
        assertThrows(ProtocolException::class.java) { parse("hola\nmundo") }
    }

    @Test fun info() {
        val i = ShellClient.parseInfo("uid=2000 pid=17499 uptime_s=2 versionCode=7 transport=tcp")!!
        assertEquals(ServerInfo(2000, 17499, 2, "7", "tcp"), i)
        assertNull(ShellClient.parseInfo("uid=2000"))
        assertNull(ShellClient.parseInfo("basura"))
    }

    private fun frames(s: String): List<Frame> {
        val i = java.io.ByteArrayInputStream(s.toByteArray(Charsets.UTF_8))
        return generateSequence { ShellClient.readFrame(i) }.toList()
    }

    @Test fun tramasDeStream() {
        val f = frames("O5\nhola\nE3\nmalX0\n")
        assertEquals(listOf('O', 'E', 'X'), f.map { it.kind })
        assertEquals("hola\n", String(f[0].data))
        assertEquals("mal", String(f[1].data))
        assertEquals(0, f[2].code)
    }

    @Test fun tramaConBytesYSaltosDentro() {
        // el largo es en bytes: "ñ\nX" son 4
        val f = frames("O4\nñ\nXX7\n")
        assertEquals("ñ\nX", String(f[0].data))
        assertEquals(7, f[1].code)
    }

    @Test fun streamSinFinEsNull() {
        assertEquals(0, frames("").size)
        assertEquals(1, frames("O1\na").size)
    }

    @Test fun tramasMalasSonError() {
        assertThrows(ProtocolException::class.java) { frames("O10\nabc") }
        assertThrows(ProtocolException::class.java) { frames("Z1\na") }
        assertThrows(ProtocolException::class.java) { frames("Oabc\n") }
        assertThrows(ProtocolException::class.java) { frames("O5") }
    }
}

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
}

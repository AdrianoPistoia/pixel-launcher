package com.adrip.pixel_launcher.shell;

import android.system.Os;

import java.io.ByteArrayOutputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.List;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;

/**
 * Server propio uid 2000 (reemplazo de Shizuku). Corre con app_process, no con la JVM de la app: Java puro, sin stdlib de Kotlin.
 *
 * Lanzamiento (el launcher lo hace por ADB una vez):
 *   (PXTOKEN=... PXUID=... PXVER=... PXLOG=/data/local/tmp/pxshell.log CLASSPATH=<apk> setsid nohup \
 *     app_process /system/bin --nice-name=pxshell com.adrip.pixel_launcher.shell.Server <PUERTO|0> \
 *     >/dev/null 2>&1 </dev/null &); sleep 2
 *
 * Transporte: TCP loopback. Medido (2026-12-12): un socket unix abstracto (LocalServerSocket) del shell NO es alcanzable desde apps,
 * connect da EACCES por SELinux (probado desde el launcher via run-as y desde Termux). Por eso TCP + uid del cliente via /proc/net/tcp{,6}.
 *
 * Seguridad: el token va por entorno (no argv), se compara en tiempo constante, y ademas se verifica que el UID del cliente sea PXUID
 * (columna uid de /proc/net/tcp{,6}, que llena el kernel y no se falsifica). Solo 127.0.0.1.
 * Protocolo (una conexion por comando): linea 1 = token, linea 2 = comando. Respuesta: "code=N out=L err=M\n" + stdout + stderr.
 * Comandos especiales: __info__ (uid, pid, uptime, versionCode), __quit__ y `__stream__ <cmd>`.
 *
 * Modo stream (sesiones largas, p. ej. claude --input-format stream-json): tras la autenticacion la conexion queda abierta.
 * Cliente -> server: bytes crudos = stdin del proceso; cerrar solo la escritura (shutdownOutput) cierra su stdin.
 * Server -> cliente: tramas "O<len>\n"+bytes (stdout), "E<len>\n"+bytes (stderr) y al final "X<code>\n". Sin timeout.
 * Si el cliente corta la conexion, el proceso se mata.
 */
public class Server {
    static final long START = System.currentTimeMillis();
    static final int MAX_CONN = 16;
    static final int MAX_OUT = 16 << 20;
    static final int MAX_LINE = 1 << 20;

    static byte[] token;
    static int allowedUid;
    static String version = "0";
    static long timeoutMs = 120_000;
    static String transport;
    static int tcpPort;
    static int proxyPort;
    static FileOutputStream log;
    static final Semaphore slots = new Semaphore(MAX_CONN);

    public static void main(String[] a) throws Exception {
        String t = System.getenv("PXTOKEN");
        String u = System.getenv("PXUID");
        if (t == null || t.length() < 16 || u == null || a.length < 1) {
            System.err.println("uso: PXTOKEN(>=16) PXUID [PXVER PXLOG PXTIMEOUT] Server PUERTO");
            System.exit(2);
        }
        token = t.getBytes(StandardCharsets.UTF_8);
        allowedUid = Integer.parseInt(u);
        if (System.getenv("PXVER") != null) version = System.getenv("PXVER");
        if (System.getenv("PXTIMEOUT") != null) timeoutMs = Long.parseLong(System.getenv("PXTIMEOUT")) * 1000;
        String lp = System.getenv("PXLOG");
        if (lp != null) {
            log = new FileOutputStream(lp, true);
            Os.chmod(lp, 0600);
        }
        transport = "tcp";
        Runtime.getRuntime().addShutdownHook(new Thread(() ->
                log("saliendo tras " + (System.currentTimeMillis() - START) / 1000 + " s")));
        ServerSocket ss = new ServerSocket(Integer.parseInt(a[0]), 8, InetAddress.getByName("127.0.0.1"));
        tcpPort = ss.getLocalPort();
        startProxy();
        log("listo tcp:" + tcpPort + " uid=" + android.os.Process.myUid() + " pid=" + android.os.Process.myPid() + " ver=" + version);
        while (true) spawn(ss.accept());
    }

    /**
     * Proxy HTTP CONNECT en loopback para los procesos del shell. Los binarios glibc (claude) no pueden resolver
     * nombres sin /etc/resolv.conf: medido, se cuelgan. Aca resuelve el resolver de Android. Solo acepta al uid del shell.
     */
    static void startProxy() throws IOException {
        final ServerSocket ps = new ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"));
        proxyPort = ps.getLocalPort();
        Thread t = new Thread(() -> {
            while (true) {
                try {
                    final Socket c = ps.accept();
                    new Thread(() -> proxy(c)).start();
                } catch (IOException e) { return; }
            }
        });
        t.setDaemon(true);
        t.start();
    }

    static void proxy(Socket c) {
        Socket r = null;
        try {
            if (tcpPeerUid(c.getPort(), proxyPort) != android.os.Process.myUid()) { c.close(); return; }
            c.setSoTimeout(15000);
            InputStream in = c.getInputStream();
            String first = readLine(in);
            String h;
            while ((h = readLine(in)) != null && !h.trim().isEmpty()) { /* cabeceras: se ignoran */ }
            if (first == null) { c.close(); return; }
            String[] p = first.trim().split(" ");
            if (p.length < 2 || !p[0].equals("CONNECT")) {
                c.getOutputStream().write("HTTP/1.1 405 Method Not Allowed\r\n\r\n".getBytes(StandardCharsets.UTF_8));
                c.close(); return;
            }
            int i = p[1].lastIndexOf(':');
            r = new Socket();
            r.connect(new java.net.InetSocketAddress(InetAddress.getByName(p[1].substring(0, i)), Integer.parseInt(p[1].substring(i + 1))), 10000);
            c.getOutputStream().write("HTTP/1.1 200 Connection Established\r\n\r\n".getBytes(StandardCharsets.UTF_8));
            c.setSoTimeout(0);
            final Socket rr = r, cc = c;
            Thread up = new Thread(() -> tunnel(cc, rr));
            up.setDaemon(true);
            up.start();
            tunnel(rr, c);
        } catch (Exception e) {
            try { c.getOutputStream().write("HTTP/1.1 502 Bad Gateway\r\n\r\n".getBytes(StandardCharsets.UTF_8)); } catch (Exception ignored) {}
        } finally {
            try { c.close(); } catch (Exception ignored) {}
            try { if (r != null) r.close(); } catch (Exception ignored) {}
        }
    }

    static void tunnel(Socket from, Socket to) {
        try {
            InputStream i = from.getInputStream();
            OutputStream o = to.getOutputStream();
            byte[] b = new byte[16384];
            int n;
            while ((n = i.read(b)) != -1) { o.write(b, 0, n); o.flush(); }
        } catch (Exception ignored) {
        } finally {
            try { to.shutdownOutput(); } catch (Exception ignored) {}
        }
    }

    static void spawn(final Socket c) {
        if (!slots.tryAcquire()) { try { c.close(); } catch (Exception ignored) {} return; }
        new Thread(() -> { try { handle(c); } finally { slots.release(); } }).start();
    }

    /** uid del dueño del socket cliente (puerto origen clientPort hacia nuestro puerto), leido del kernel. */
    static int tcpPeerUid(int clientPort) { return tcpPeerUid(clientPort, tcpPort); }

    static int tcpPeerUid(int clientPort, int serverPort) {
        String lport = String.format("%04X", clientPort);
        for (String f : new String[]{"/proc/net/tcp6", "/proc/net/tcp"}) {
            try {
                List<String> rows = java.nio.file.Files.readAllLines(java.nio.file.Paths.get(f));
                for (int k = 1; k < rows.size(); k++) {
                    String[] c = rows.get(k).trim().split("\\s+");
                    if (c.length > 7 && c[1].endsWith(":" + lport) && c[2].endsWith(":" + String.format("%04X", serverPort)))
                        return Integer.parseInt(c[7]);
                }
            } catch (Exception ignored) {}
        }
        return -1;
    }

    static String readLine(InputStream in) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        int ch;
        while ((ch = in.read()) != -1 && ch != '\n') {
            b.write(ch);
            if (b.size() > MAX_LINE) throw new IOException("linea larga");
        }
        if (ch == -1 && b.size() == 0) return null;
        return b.toString("UTF-8");
    }

    static void reply(OutputStream o, int code, String out, String err) throws IOException {
        byte[] ob = out.getBytes(StandardCharsets.UTF_8), eb = err.getBytes(StandardCharsets.UTF_8);
        o.write(("code=" + code + " out=" + ob.length + " err=" + eb.length + "\n").getBytes(StandardCharsets.UTF_8));
        o.write(ob); o.write(eb); o.flush();
    }

    static void handle(Socket cc) {
        try (Socket c = cc) {
            c.setSoTimeout(5000);
            OutputStream o = c.getOutputStream();
            int uid = tcpPeerUid(c.getPort());
            // Se leen las dos lineas antes de responder: si el server cierra con datos sin leer, el RST pisa la respuesta.
            String tk = readLine(c.getInputStream());
            String cmd = readLine(c.getInputStream());
            if (uid != allowedUid) { log("rechazado uid=" + uid); reply(o, -1, "", "uid no permitido"); return; }
            if (tk == null || !MessageDigest.isEqual(token, tk.getBytes(StandardCharsets.UTF_8))) {
                log("token malo uid=" + uid); reply(o, -1, "", "token invalido"); return;
            }
            if (cmd == null) return;
            if (cmd.equals("__quit__")) { reply(o, 0, "bye", ""); log("__quit__"); Runtime.getRuntime().halt(0); }
            if (cmd.equals("__info__")) {
                reply(o, 0, "uid=" + android.os.Process.myUid() + " pid=" + android.os.Process.myPid()
                        + " uptime_s=" + (System.currentTimeMillis() - START) / 1000 + " versionCode=" + version
                        + " transport=" + transport + " proxy=" + proxyPort, "");
                return;
            }
            if (cmd.startsWith("__stream__ ")) { stream(c, cmd.substring(11)); return; }
            final Process p = launch(cmd);
            p.getOutputStream().close();
            final ByteArrayOutputStream out = new ByteArrayOutputStream(), err = new ByteArrayOutputStream();
            Thread to = new Thread(() -> pump(p.getInputStream(), out));
            Thread te = new Thread(() -> pump(p.getErrorStream(), err));
            to.start(); te.start();
            boolean done = p.waitFor(timeoutMs, TimeUnit.MILLISECONDS);
            int code;
            if (done) { code = p.exitValue(); }
            else { p.destroyForcibly(); code = 124; err.write(("\n[timeout " + timeoutMs / 1000 + " s]").getBytes()); }
            to.join(2000); te.join(2000);
            o.write(("code=" + code + " out=" + out.size() + " err=" + err.size() + "\n").getBytes(StandardCharsets.UTF_8));
            out.writeTo(o); err.writeTo(o); o.flush();
        } catch (Exception e) {
            log("error: " + e);
        }
    }

    /** `sh -c cmd` con el proxy CONNECT en el entorno. */
    static Process launch(String cmd) throws IOException {
        ProcessBuilder pb = new ProcessBuilder("sh", "-c", cmd);
        String px = "http://127.0.0.1:" + proxyPort;
        pb.environment().put("HTTPS_PROXY", px);
        pb.environment().put("HTTP_PROXY", px);
        return pb.start();
    }

    /** Escribe una trama del modo stream; synchronized porque stdout y stderr comparten el socket. */
    static void frame(OutputStream o, char kind, byte[] b, int n) throws IOException {
        synchronized (o) {
            o.write((kind + "" + n + "\n").getBytes(StandardCharsets.UTF_8));
            o.write(b, 0, n);
            o.flush();
        }
    }

    static void stream(final Socket c, String cmd) throws Exception {
        c.setSoTimeout(0);
        final Process p = launch(cmd);
        final OutputStream o = c.getOutputStream();
        log("stream: " + cmd);
        Thread in = new Thread(() -> {
            try {
                InputStream ci = c.getInputStream();
                OutputStream pi = p.getOutputStream();
                byte[] b = new byte[8192]; int n;
                while ((n = ci.read(b)) > 0) { pi.write(b, 0, n); pi.flush(); }
                pi.close(); // EOF del cliente: stdin cerrado, el proceso sigue
            } catch (Exception e) { p.destroyForcibly(); }
        });
        in.setDaemon(true);
        in.start();
        Thread to = framePump('O', p.getInputStream(), o, p);
        Thread te = framePump('E', p.getErrorStream(), o, p);
        int code = p.waitFor();
        to.join(2000); te.join(2000);
        synchronized (o) { o.write(("X" + code + "\n").getBytes(StandardCharsets.UTF_8)); o.flush(); }
        log("stream fin code=" + code);
    }

    static Thread framePump(final char kind, final InputStream in, final OutputStream o, final Process p) {
        Thread t = new Thread(() -> {
            try {
                byte[] b = new byte[8192]; int n;
                while ((n = in.read(b)) > 0) frame(o, kind, b, n);
            } catch (Exception e) { p.destroyForcibly(); } // el cliente se fue
        });
        t.start();
        return t;
    }

    static void pump(InputStream in, ByteArrayOutputStream out) {
        try {
            byte[] buf = new byte[8192]; int n;
            while ((n = in.read(buf)) > 0) synchronized (out) { if (out.size() < MAX_OUT) out.write(buf, 0, n); }
        } catch (Exception ignored) {}
    }

    static synchronized void log(String m) {
        if (log == null) return;
        try { log.write((new java.util.Date() + " " + m + "\n").getBytes(StandardCharsets.UTF_8)); } catch (IOException ignored) {}
    }
}

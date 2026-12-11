package ar.spike.adb;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;

/**
 * S6: server mínimo que corre como shell (uid 2000) lanzado por ADB con app_process.
 * Protocolo (una conexión por comando): línea 1 = token, línea 2 = comando. Respuesta: línea "code=N out=L err=M" (L y M en bytes) y
 * luego stdout y stderr por separado (igual que el {code,out,err} de Shizuku). Comando especial "__quit__" apaga el server. Solo escucha en 127.0.0.1.
 * Uso: CLASSPATH=<apk> app_process /system/bin --nice-name=s6srv ar.spike.adb.Server <puerto> <token>
 */
public class Server {
    static final long START = System.currentTimeMillis();

    public static void main(String[] a) throws Exception {
        int port = Integer.parseInt(a[0]);
        final String token = a[1];
        ServerSocket ss = new ServerSocket(port, 8, InetAddress.getByName("127.0.0.1"));
        Runtime.getRuntime().addShutdownHook(new Thread(() ->
                System.out.println("s6 saliendo (señal o System.exit) tras " + (System.currentTimeMillis() - START) / 1000 + " s")));
        System.out.println("s6 inicio " + new java.util.Date());
        System.out.println("s6 listo uid=" + android.os.Process.myUid() + " pid=" + android.os.Process.myPid());
        while (true) {
            final Socket s = ss.accept();
            new Thread(() -> handle(s, token)).start();
        }
    }

    static void handle(Socket s, String token) {
        try (Socket c = s) {
            c.setSoTimeout(5000);
            BufferedReader r = new BufferedReader(new InputStreamReader(c.getInputStream(), "UTF-8"));
            OutputStream o = c.getOutputStream();
            if (!token.equals(r.readLine())) { o.write("code=-1 out=0 err=9\nbad token".getBytes()); return; }
            String cmd = r.readLine();
            if (cmd == null) return;
            if (cmd.equals("__quit__")) { o.write("code=0 out=3 err=0\nbye".getBytes()); o.flush(); System.exit(0); }
            if (cmd.equals("__info__")) {
                String t = "uid=" + android.os.Process.myUid() + " pid=" + android.os.Process.myPid()
                        + " uptime_s=" + (System.currentTimeMillis() - START) / 1000;
                o.write(("code=0 out=" + t.length() + " err=0\n" + t).getBytes()); return;
            }
            final Process p = new ProcessBuilder("sh", "-c", cmd).start();
            p.getOutputStream().close();
            final ByteArrayOutputStream out = new ByteArrayOutputStream(), err = new ByteArrayOutputStream();
            Thread te = new Thread(() -> pump(p.getErrorStream(), err));
            te.start();
            pump(p.getInputStream(), out);
            te.join();
            int code = p.waitFor();
            o.write(("code=" + code + " out=" + out.size() + " err=" + err.size() + "\n").getBytes());
            o.write(out.toByteArray());
            o.write(err.toByteArray());
        } catch (Exception ignored) {}
    }

    static void pump(InputStream in, ByteArrayOutputStream out) {
        try {
            byte[] buf = new byte[4096]; int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
        } catch (Exception ignored) {}
    }
}

package com.adrip.pixel_launcher.shell;

import android.content.Context;
import android.content.SharedPreferences;
import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import android.os.SystemClock;
import android.provider.Settings;
import io.github.muntashirakon.adb.AdbStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.security.SecureRandom;

/**
 * Lanzamiento del server uid 2000 sin código de emparejado. Token y puerto son EFÍMEROS: se generan en cada
 * lanzamiento y se guardan en prefs privadas (allowBackup=false). El token viaja al server por entorno (PXTOKEN), no por argv.
 */
public final class Auto {
    private Auto() {}

    static final String PREFS = "pxshell";
    static final String LOG_REMOTO = "/data/local/tmp/pxshell.log";
    private static final int ESPERA_SERVER_MS = 2000;

    static synchronized void log(Context c, String s) {
        File f = new File(c.getFilesDir(), "shell.log");
        try (FileOutputStream o = new FileOutputStream(f, true)) {
            o.write((new java.text.SimpleDateFormat("HH:mm:ss").format(new java.util.Date()) + " " + s + "\n").getBytes("UTF-8"));
        } catch (Exception ignored) {}
        f.setReadable(false, false); f.setReadable(true, true);
    }

    static String setting(Context c, String k) {
        try { return Settings.Global.getString(c.getContentResolver(), k); } catch (Throwable t) { return "ERR " + t; }
    }

    static boolean putSetting(Context c, String k, int v) {
        try { return Settings.Global.putInt(c.getContentResolver(), k, v); }
        catch (Throwable t) { log(c, "putInt " + k + "=" + v + " FALLÓ: " + t); return false; }
    }

    static boolean wifiUp(Context c) {
        ConnectivityManager cm = c.getSystemService(ConnectivityManager.class);
        NetworkCapabilities nc = cm.getNetworkCapabilities(cm.getActiveNetwork());
        return nc != null && nc.hasTransport(NetworkCapabilities.TRANSPORT_WIFI);
    }

    /** versionCode del launcher, como string (es lo que el server devuelve en __info__). */
    public static String versionCode(Context c) {
        try { return String.valueOf(c.getPackageManager().getPackageInfo(c.getPackageName(), 0).getLongVersionCode()); }
        catch (Exception e) { return "0"; }
    }

    /** Cliente del server del último lanzamiento, o null si nunca se lanzó. */
    public static ShellClient client(Context c) {
        SharedPreferences p = c.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        int port = p.getInt("port", 0);
        String tok = p.getString("token", null);
        return port == 0 || tok == null ? null : new ShellClient(port, tok);
    }

    static String sh(AdbBridge m, String cmd) throws Exception {
        try (AdbStream s = m.openStream("shell:" + cmd)) {
            InputStream in = s.openInputStream();
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[4096]; int n;
            try { while ((n = in.read(buf)) > 0) out.write(buf, 0, n); }
            catch (java.io.IOException e) { if (!String.valueOf(e.getMessage()).contains("Stream closed")) throw e; }
            return out.toString("UTF-8").trim();
        }
    }

    private static int puertoLibre() throws Exception {
        try (ServerSocket s = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) { return s.getLocalPort(); }
    }

    private static String tokenNuevo() {
        byte[] b = new byte[32];
        new SecureRandom().nextBytes(b);
        StringBuilder sb = new StringBuilder();
        for (byte x : b) sb.append(String.format("%02x", x));
        return sb.toString();
    }

    /**
     * Conecta por ADB (TLS) y lanza un server nuevo con puerto y token nuevos. Devuelve true si responde con nuestra versión.
     * Reintenta connectTls hasta ~2 min (al arrancar el teléfono el Wi-Fi tarda).
     */
    static boolean lanzar(Context c, String why) {
        long t0 = SystemClock.elapsedRealtime();
        try {
            if (!"1".equals(setting(c, "adb_wifi_enabled"))) {
                boolean ok = putSetting(c, "adb_wifi_enabled", 1);
                log(c, "AUTO[" + why + "] put adb_wifi_enabled=1 -> " + ok + " (+" + (SystemClock.elapsedRealtime() - t0) + " ms)");
            }
            AdbBridge m = AdbBridge.get(c);
            boolean conn = false;
            for (int i = 0; i < 40 && !conn; i++) {
                try { conn = m.connectTls(c, 8000); }
                catch (Throwable e) { log(c, "AUTO[" + why + "] connectTls #" + i + " " + e + " wifi=" + wifiUp(c)
                        + " adb_wifi=" + setting(c, "adb_wifi_enabled") + " (+" + (SystemClock.elapsedRealtime() - t0) + " ms)"); }
                if (!conn) SystemClock.sleep(3000);
            }
            log(c, "AUTO[" + why + "] connectTls=" + conn + " (+" + (SystemClock.elapsedRealtime() - t0) + " ms)");
            if (!conn) return false;

            int port = puertoLibre();
            String tok = tokenNuevo(), ver = versionCode(c);
            // Primero prefs (commit síncrono) y recién después el server: así nunca hay un server vivo con token que no conocemos.
            c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putInt("port", port).putString("token", tok).commit();
            // pkill: por si quedó un server colgado de un lanzamiento anterior cuyo token se perdió.
            String r = sh(m, "pkill -x pxshell; (PXTOKEN=" + tok + " PXUID=" + android.os.Process.myUid() + " PXVER=" + ver
                    + " PXLOG=" + LOG_REMOTO + " CLASSPATH=" + c.getPackageCodePath()
                    + " setsid nohup app_process /system/bin --nice-name=pxshell " + Server.class.getName() + " " + port
                    + " >/dev/null 2>&1 </dev/null &); sleep " + (ESPERA_SERVER_MS / 1000) + "; ps -A | grep pxshell; echo FIN");
            log(c, "AUTO[" + why + "] lanzado puerto=" + port + " ver=" + ver + ": " + r.replace('\n', '|'));
            ShellClient cl = client(c);
            ServerInfo i = cl == null ? null : cl.info();
            boolean ok = i != null && ver.equals(i.getVersionCode());
            log(c, "AUTO[" + why + "] server ok=" + ok + " TOTAL " + (SystemClock.elapsedRealtime() - t0) + " ms");
            return ok;
        } catch (Throwable e) {
            log(c, "AUTO[" + why + "] ERROR " + e + " (+" + (SystemClock.elapsedRealtime() - t0) + " ms)");
            return false;
        }
    }

    /** Flujo completo sin código: ¿vive el server (y es de este build)? si no, lo (re)lanza por ADB. Bloquea: llamar en un hilo. */
    public static synchronized boolean run(Context c, String why) {
        long t0 = SystemClock.elapsedRealtime();
        log(c, "AUTO[" + why + "] inicio adb_wifi_enabled=" + setting(c, "adb_wifi_enabled") + " adb_enabled="
                + setting(c, "adb_enabled") + " wifi=" + wifiUp(c));
        ShellClient cl = client(c);
        ServerInfo i = cl == null ? null : cl.info();
        if (i == null) return lanzar(c, why);
        if (cl.ensureVersion(versionCode(c), () -> lanzar(c, why + "/versión"))) {
            log(c, "AUTO[" + why + "] server vivo y al día (+" + (SystemClock.elapsedRealtime() - t0) + " ms)");
            return true;
        }
        return false;
    }
}

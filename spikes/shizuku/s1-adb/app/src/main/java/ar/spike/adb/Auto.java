package ar.spike.adb;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import android.os.SystemClock;
import android.provider.Settings;
import io.github.muntashirakon.adb.AdbStream;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;

/** Relanzamiento del server sin código (ítem 4 de "Sin código de emparejado"): usable desde receiver, servicio o acción. */
final class Auto {
    private Auto() {}

    static synchronized void log(Context c, String s) {
        try (java.io.FileOutputStream o = new java.io.FileOutputStream(new java.io.File(c.getFilesDir(), "spike.log"), true)) {
            o.write((new java.text.SimpleDateFormat("HH:mm:ss").format(new java.util.Date()) + " " + s + "\n").getBytes("UTF-8"));
        } catch (Exception ignored) {}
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

    static boolean alive(Context c) {
        android.content.SharedPreferences p = c.getSharedPreferences("s6", Context.MODE_PRIVATE);
        int port = p.getInt("port", 0);
        if (port == 0) return false;
        try (java.net.Socket s = new java.net.Socket()) {
            s.connect(new java.net.InetSocketAddress("127.0.0.1", port), 1500);
            s.setSoTimeout(2000);
            s.getOutputStream().write((p.getString("token", "") + "\n__info__\n").getBytes("UTF-8"));
            s.getOutputStream().flush();
            return s.getInputStream().read() >= 0;
        } catch (Exception e) { return false; }
    }

    static String sh(Mgr m, String cmd) throws Exception {
        try (AdbStream s = m.openStream("shell:" + cmd)) {
            InputStream in = s.openInputStream();
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[4096]; int n;
            try { while ((n = in.read(buf)) > 0) out.write(buf, 0, n); }
            catch (java.io.IOException e) { if (!String.valueOf(e.getMessage()).contains("Stream closed")) throw e; }
            return out.toString("UTF-8").trim();
        }
    }

    /** Flujo completo sin código: ¿vive el server? si no, reenciende adb_wifi, espera Wi-Fi, connectTls y lo relanza. */
    static void run(Context c, String why) {
        long t0 = SystemClock.elapsedRealtime();
        log(c, "AUTO[" + why + "] inicio adb_wifi_enabled=" + setting(c, "adb_wifi_enabled") + " adb_enabled="
                + setting(c, "adb_enabled") + " wifi=" + wifiUp(c));
        try {
            if (alive(c)) { log(c, "AUTO[" + why + "] server ya vivo, nada que hacer"); return; }
            if (!"1".equals(setting(c, "adb_wifi_enabled"))) {
                boolean ok = putSetting(c, "adb_wifi_enabled", 1);
                log(c, "AUTO[" + why + "] put adb_wifi_enabled=1 -> " + ok + " (+" + (SystemClock.elapsedRealtime() - t0) + " ms)");
            }
            Mgr m = Mgr.get(c);
            boolean conn = false;
            for (int i = 0; i < 40 && !conn; i++) {
                try { conn = m.connectTls(c, 8000); }
                catch (Throwable e) { log(c, "AUTO[" + why + "] connectTls #" + i + " " + e + " wifi=" + wifiUp(c)
                        + " adb_wifi=" + setting(c, "adb_wifi_enabled") + " (+" + (SystemClock.elapsedRealtime() - t0) + " ms)"); }
                if (!conn) SystemClock.sleep(3000);
            }
            log(c, "AUTO[" + why + "] connectTls=" + conn + " (+" + (SystemClock.elapsedRealtime() - t0) + " ms)");
            if (!conn) return;
            android.content.SharedPreferences p = c.getSharedPreferences("s6", Context.MODE_PRIVATE);
            if (!p.contains("port")) p.edit().putInt("port", 40000 + new java.util.Random().nextInt(20000))
                    .putString("token", java.util.UUID.randomUUID().toString()).apply();
            int port = p.getInt("port", 0); String tok = p.getString("token", "");
            String r = sh(m, "(CLASSPATH=" + c.getPackageCodePath() + " setsid nohup app_process /system/bin --nice-name=s6srv "
                    + "ar.spike.adb.Server " + port + " " + tok + " >/data/local/tmp/s6.log 2>&1 </dev/null &); sleep 2; ps -A | grep s6srv; echo FIN");
            log(c, "AUTO[" + why + "] lanzado: " + r.replace('\n', '|'));
            log(c, "AUTO[" + why + "] server vivo=" + alive(c) + " TOTAL " + (SystemClock.elapsedRealtime() - t0) + " ms");
        } catch (Throwable e) {
            log(c, "AUTO[" + why + "] ERROR " + e + " (+" + (SystemClock.elapsedRealtime() - t0) + " ms)");
        }
    }
}

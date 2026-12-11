package ar.spike.adb;

import android.app.Activity;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.Bundle;
import android.os.SystemClock;
import android.text.InputType;
import android.view.View;
import android.view.ViewGroup;
import android.widget.*;
import io.github.muntashirakon.adb.AdbStream;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.InetAddress;

/** S1 (emparejar/conectar/correr comando, con tiempos) + S2 (NSD). Todo se loguea en pantalla. */
public class MainActivity extends Activity {
    private TextView log;
    private EditText portE, codeE, cmdE;
    private NsdManager nsd;
    private NsdManager.DiscoveryListener pairL;

    private android.app.Dialog menu;
    private ScrollView logScroll;

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        installCrashLog();
        // --- pantalla: barra con ☰ + consola que ocupa casi todo ---
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(0xFF101010);
        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setPadding(8, 8, 8, 8);
        Button burger = new Button(this);
        burger.setText("☰  MENÚ");
        burger.setTextSize(16);
        burger.setOnClickListener(v -> menu.show());
        TextView title = new TextView(this);
        title.setText("  S1 ADB · spike");
        title.setTextColor(0xFFB0FFB0);
        title.setGravity(android.view.Gravity.CENTER_VERTICAL);
        bar.addView(burger);
        bar.addView(title, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f));
        root.addView(bar);
        log = new TextView(this);
        log.setTextIsSelectable(true);
        log.setTypeface(android.graphics.Typeface.MONOSPACE);
        log.setTextSize(11);
        log.setTextColor(0xFFB0FFB0);
        log.setPadding(12, 8, 12, 8);
        logScroll = new ScrollView(this);
        logScroll.addView(log);
        root.addView(logScroll, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
        insets(root);
        setContentView(root);

        // --- menú (inputs + botones), pantalla completa ---
        portE = edit("puerto de EMPAREJADO (o NSD lo completa)", InputType.TYPE_CLASS_NUMBER);
        codeE = edit("código de 6 dígitos", InputType.TYPE_CLASS_NUMBER);
        cmdE = edit("comando", InputType.TYPE_CLASS_TEXT);
        cmdE.setText("getprop ro.build.version.sdk");
        LinearLayout m = new LinearLayout(this);
        m.setOrientation(LinearLayout.VERTICAL);
        m.setPadding(24, 24, 24, 24);
        m.addView(portE); m.addView(codeE);
        m.addView(btn("1. Buscar puerto de emparejado (NSD)", () -> discoverPair(), false));
        m.addView(btn("2. Emparejar (127.0.0.1)", () -> bg(this::pair)));
        m.addView(btn("3. Conectar (NSD autoconnect)", () -> bg(this::connect)));
        m.addView(cmdE);
        m.addView(btn("4. Correr comando (ADB)", () -> bg(this::run)));
        m.addView(btn("Estado", () -> bg(this::status)));
        m.addView(btn("5. S6: arrancar server (por ADB)", () -> bg(this::srvStart)));
        m.addView(btn("6. S6: consultar server (info)", () -> bg(() -> srvCall("__info__"))));
        m.addView(btn("7. S6: comando por server", () -> bg(() -> srvCall(cmdE.getText().toString()))));
        m.addView(btn("S5a: shell {code,out,err}", () -> bg(this::s5Shell)));
        m.addView(btn("S5b: instalar APK dummy y desinstalar", () -> bg(this::s5Install)));
        m.addView(btn("S5c: procesos fantasma (get, put, get)", () -> bg(this::s5Phantom)));
        m.addView(btn("8. S6: parar server", () -> bg(() -> srvCall("__quit__"))));
        m.addView(btn("Guardar log en Descargas", () -> bg(this::saveLog)));
        m.addView(btn("Limpiar consola", () -> log.setText("")));
        m.addView(btn("Cerrar menú", () -> {}));
        ScrollView ms = new ScrollView(this);
        ms.addView(m);
        insets(ms);
        menu = new android.app.Dialog(this, android.R.style.Theme_Material_Light_NoActionBar_Fullscreen);
        menu.setContentView(ms);

        nsd = getSystemService(NsdManager.class);
        say("Build SDK " + android.os.Build.VERSION.SDK_INT);
        handleAction(getIntent());
        String prev = readTail();
        if (!prev.isEmpty()) say("--- log de la sesión anterior (últimas líneas) ---\n" + prev + "\n--- fin ---");
    }

    /** Android 16 (targetSdk 36) dibuja bajo las barras del sistema: devolver ese espacio como padding. */
    private void insets(View v) {
        v.setOnApplyWindowInsetsListener((x, w) -> {
            android.graphics.Insets i = w.getInsets(android.view.WindowInsets.Type.systemBars()
                    | android.view.WindowInsets.Type.ime());
            x.setPadding(i.left, i.top, i.right, i.bottom);
            return android.view.WindowInsets.CONSUMED;
        });
    }

    /** Guarda todo el log persistido en Descargas (MediaStore: no pide permisos). */
    private void saveLog() throws Exception {
        String body = "s1-adb log · " + new java.util.Date() + " · SDK " + android.os.Build.VERSION.SDK_INT + "\n\n";
        java.io.File f = logFile();
        if (f.exists()) body += new String(java.nio.file.Files.readAllBytes(f.toPath()), "UTF-8");
        String name = "s1-adb-log-" + new java.text.SimpleDateFormat("yyyyMMdd-HHmmss").format(new java.util.Date()) + ".txt";
        android.content.ContentValues v = new android.content.ContentValues();
        v.put(android.provider.MediaStore.MediaColumns.DISPLAY_NAME, name);
        v.put(android.provider.MediaStore.MediaColumns.MIME_TYPE, "text/plain");
        v.put(android.provider.MediaStore.MediaColumns.RELATIVE_PATH, "Download/");
        android.net.Uri u = getContentResolver().insert(android.provider.MediaStore.Downloads.EXTERNAL_CONTENT_URI, v);
        if (u == null) throw new java.io.IOException("MediaStore no creó el archivo");
        try (java.io.OutputStream o = getContentResolver().openOutputStream(u)) { o.write(body.getBytes("UTF-8")); }
        say("Log guardado: /sdcard/Download/" + name + " (" + body.length() + " caracteres)");
    }

    /**
     * Control sin tocar botones: am start -n ar.spike.adb/.MainActivity --es action <acción> [--es port N --es code C --es cmd "..."]
     * Acciones: pair (port, code) · connect · start · info · stop · exec (cmd) · s5 (a, b y c) · savelog.
     * Todo se escribe en filesDir/spike.log entre "ACTION x START" y "ACTION x END" (leer con run-as).
     */
    private void handleAction(android.content.Intent i) {
        final String a = i == null ? null : i.getStringExtra("action");
        if (a == null) return;
        final String port = i.getStringExtra("port"), code = i.getStringExtra("code"), cmd = i.getStringExtra("cmd");
        bg(() -> {
            say("ACTION " + a + " START");
            try {
                switch (a) {
                    case "pair": pair(Integer.parseInt(port), code); break;
                    case "connect": connect(); break;
                    case "start": srvStart(); break;
                    case "info": srvCall("__info__"); break;
                    case "stop": srvCall("__quit__"); break;
                    case "exec": srvCall(cmd); break;
                    case "s5": s5Shell(); s5Install(); s5Phantom(); break;
                    case "savelog": saveLog(); break;
                    case "auto": Auto.run(this, "accion"); break;
                    case "wifi": say("put adb_wifi_enabled=" + cmd + " -> " + Auto.putSetting(this, "adb_wifi_enabled", Integer.parseInt(cmd))
                            + " ahora=" + Auto.setting(this, "adb_wifi_enabled")); break;
                    case "adbusb": say("put adb_enabled=" + cmd + " -> " + Auto.putSetting(this, "adb_enabled", Integer.parseInt(cmd))); break;
                    case "pairsvc": startForegroundService(new android.content.Intent(this, PairService.class).putExtra("mode", "pair")); break;
                    default: say("acción desconocida: " + a);
                }
            } finally { say("ACTION " + a + " END"); }
        });
    }

    // --- log persistente: sobrevive a un crash/kill del proceso ---
    private java.io.File logFile() { return new java.io.File(getFilesDir(), "spike.log"); }
    private void persist(String line) {
        try (java.io.FileOutputStream o = new java.io.FileOutputStream(logFile(), true)) {
            o.write((new java.text.SimpleDateFormat("HH:mm:ss").format(new java.util.Date()) + " " + line + "\n")
                    .getBytes("UTF-8"));
        } catch (Exception ignored) {}
    }
    private String readTail() {
        try {
            java.io.File f = logFile();
            if (!f.exists()) return "";
            String all = new String(java.nio.file.Files.readAllBytes(f.toPath()), "UTF-8");
            String[] ls = all.split("\n");
            StringBuilder sb = new StringBuilder();
            for (int i = Math.max(0, ls.length - 25); i < ls.length; i++) sb.append(ls[i]).append('\n');
            if (f.length() > 400_000) f.delete();
            return sb.toString().trim();
        } catch (Exception e) { return ""; }
    }
    private void installCrashLog() {
        final Thread.UncaughtExceptionHandler old = Thread.getDefaultUncaughtExceptionHandler();
        Thread.setDefaultUncaughtExceptionHandler((t, e) -> {
            persist("CRASH en " + t.getName() + ": " + android.util.Log.getStackTraceString(e));
            if (old != null) old.uncaughtException(t, e);
        });
    }

    private EditText edit(String hint, int type) { EditText e = new EditText(this); e.setHint(hint); e.setInputType(type); return e; }
    private Button btn(String t, Runnable r) { return btn(t, r, true); }
    private Button btn(String t, Runnable r, boolean closeMenu) {
        Button x = new Button(this); x.setText(t);
        x.setOnClickListener(v -> { if (closeMenu) menu.dismiss(); r.run(); });
        return x;
    }
    private void say(String s) {
        persist(s);
        runOnUiThread(() -> { log.append(s + "\n"); logScroll.post(() -> logScroll.fullScroll(View.FOCUS_DOWN)); });
    }
    private void bg(ThrowingRunnable r) {
        new Thread(() -> { try { r.run(); } catch (Throwable t) { say("ERROR: " + t); } }).start();
    }
    interface ThrowingRunnable { void run() throws Exception; }

    // S2: descubrir puerto de emparejado
    private void discoverPair() {
        if (pairL != null) { try { nsd.stopServiceDiscovery(pairL); } catch (Exception ignored) {} }
        final long t0 = SystemClock.elapsedRealtime();
        pairL = new NsdManager.DiscoveryListener() {
            public void onDiscoveryStarted(String s) { say("NSD pairing: buscando…"); }
            public void onServiceFound(NsdServiceInfo i) {
                nsd.resolveService(i, new NsdManager.ResolveListener() {
                    public void onResolveFailed(NsdServiceInfo s, int e) { say("resolve falló " + e); }
                    public void onServiceResolved(NsdServiceInfo s) {
                        say("NSD pairing: puerto " + s.getPort() + " (" + (SystemClock.elapsedRealtime() - t0) + " ms)");
                        runOnUiThread(() -> portE.setText(String.valueOf(s.getPort())));
                    }
                });
            }
            public void onServiceLost(NsdServiceInfo i) {}
            public void onDiscoveryStopped(String s) {}
            public void onStartDiscoveryFailed(String s, int e) { say("NSD falló " + e); }
            public void onStopDiscoveryFailed(String s, int e) {}
        };
        nsd.discoverServices("_adb-tls-pairing._tcp", NsdManager.PROTOCOL_DNS_SD, pairL);
    }

    private void pair() throws Exception {
        pair(Integer.parseInt(portE.getText().toString().trim()), codeE.getText().toString().trim());
    }

    private void pair(int port, String code) throws Exception {
        Mgr m = Mgr.get(this);
        say("clave " + (m.loadedFromDisk ? "cargada de disco" : "generada nueva"));
        long t0 = SystemClock.elapsedRealtime();
        boolean ok = m.pair("127.0.0.1", port, code);
        say("pair=" + ok + " en " + (SystemClock.elapsedRealtime() - t0) + " ms");
    }

    // S2 (connect) + S1: connectTls descubre host:puerto solo por NSD (_adb-tls-connect._tcp)
    private void connect() throws Exception {
        Mgr m = Mgr.get(this);
        long t0 = SystemClock.elapsedRealtime();
        boolean ok = m.connectTls(this, 10_000);
        say("connectTls=" + ok + " en " + (SystemClock.elapsedRealtime() - t0) + " ms");
    }

    private void run() throws Exception {
        long t0 = SystemClock.elapsedRealtime();
        String r = sh(cmdE.getText().toString());
        say("[" + (SystemClock.elapsedRealtime() - t0) + " ms] " + (r.isEmpty() ? "(vacío)" : r));
    }

    /** Corre un comando por ADB. "Stream closed" sin datos (quirk de libadb) = salida vacía. Reintenta 1 vez reconectando. */
    private String sh(String cmd) throws Exception {
        Mgr m = Mgr.get(this);
        for (int intento = 0; ; intento++) {
            try {
                if (!m.isConnected()) m.connectTls(this, 10_000);
                try (AdbStream s = m.openStream("shell:" + cmd)) {
                    InputStream in = s.openInputStream();
                    ByteArrayOutputStream out = new ByteArrayOutputStream();
                    byte[] buf = new byte[4096]; int n;
                    try {
                        while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                    } catch (java.io.IOException e) {
                        if (!String.valueOf(e.getMessage()).contains("Stream closed")) throw e;
                    }
                    return out.toString("UTF-8").trim();
                }
            } catch (java.io.IOException | IllegalStateException e) {
                if (intento >= 1) throw e;
                say("reintento tras: " + e);
                try { m.disconnect(); } catch (Exception ignored) {}
                m.connectTls(this, 10_000);
            }
        }
    }

    private void status() throws Exception {
        Mgr m = Mgr.get(this);
        say("conectado=" + m.isConnected() + " clave=" + (m.loadedFromDisk ? "de disco" : "nueva")
                + " t=" + new java.util.Date());
    }

    // ---- S6 ----
    private android.content.SharedPreferences prefs() { return getSharedPreferences("s6", MODE_PRIVATE); }

    private void srvStart() throws Exception {
        android.content.SharedPreferences p = prefs();
        if (!p.contains("port")) {
            p.edit().putInt("port", 40000 + new java.util.Random().nextInt(20000))
                    .putString("token", java.util.UUID.randomUUID().toString()).apply();
        }
        int port = p.getInt("port", 0); String tok = p.getString("token", "");
        // subshell + setsid + nohup + sleep: medido que así sobrevive al cierre de la sesión ADB
        String cmd = "(CLASSPATH=" + getPackageCodePath() + " setsid nohup app_process /system/bin --nice-name=s6srv "
                + "ar.spike.adb.Server " + port + " " + tok + " >/data/local/tmp/s6.log 2>&1 </dev/null &); sleep 2; "
                + "ps -A | grep s6srv; echo FIN";
        long t0 = SystemClock.elapsedRealtime();
        String r = sh(cmd);
        say("start [" + (SystemClock.elapsedRealtime() - t0) + " ms] puerto " + port + "\n" + r);
    }

    /** Devuelve {code, out, err} como Shizuku. Lanza IOException si el server no responde. */
    private String[] srvExec(String cmd, int timeoutMs) throws Exception {
        android.content.SharedPreferences p = prefs();
        int port = p.getInt("port", 0);
        if (port == 0) throw new java.io.IOException("server nunca arrancado");
        try (java.net.Socket s = new java.net.Socket()) {
            s.connect(new java.net.InetSocketAddress("127.0.0.1", port), 3000);
            s.setSoTimeout(timeoutMs);
            s.getOutputStream().write((p.getString("token", "") + "\n" + cmd + "\n").getBytes("UTF-8"));
            s.getOutputStream().flush();
            ByteArrayOutputStream all = new ByteArrayOutputStream();
            InputStream in = s.getInputStream();
            byte[] buf = new byte[4096]; int n;
            while ((n = in.read(buf)) > 0) all.write(buf, 0, n);
            byte[] b = all.toByteArray();
            int nl = 0; while (nl < b.length && b[nl] != '\n') nl++;
            String[] h = new String(b, 0, nl, "UTF-8").split(" ");
            int code = Integer.parseInt(h[0].substring(5)), lo = Integer.parseInt(h[1].substring(4)),
                    le = Integer.parseInt(h[2].substring(4));
            String o = new String(b, nl + 1, lo, "UTF-8"), e = new String(b, nl + 1 + lo, le, "UTF-8");
            return new String[]{String.valueOf(code), o, e};
        }
    }

    private void srvCall(String cmd) throws Exception {
        long t0 = SystemClock.elapsedRealtime();
        try {
            String[] r = srvExec(cmd, 8000);
            say("srv [" + (SystemClock.elapsedRealtime() - t0) + " ms] code=" + r[0] + " out=" + r[1].trim()
                    + (r[2].isEmpty() ? "" : " err=" + r[2].trim()));
        } catch (java.io.IOException e) {
            say("srv SIN RESPUESTA: " + e);
        }
    }

    // ---- S5: paridad con lo que hoy hace Shizuku, todo POR EL SERVER (sin red ni sesión ADB) ----
    private void s5Shell() throws Exception {
        for (String c : new String[]{"id", "ls /no/existe", "settings get global adb_wifi_enabled"}) {
            long t0 = SystemClock.elapsedRealtime();
            String[] r = srvExec(c, 8000);
            say("S5a `" + c + "` [" + (SystemClock.elapsedRealtime() - t0) + " ms] code=" + r[0]
                    + " out=" + r[1].trim() + " err=" + r[2].trim());
        }
    }

    private void s5Install() throws Exception {
        String apk = "/sdcard/Download/s5-dummy.apk", tmp = "/data/local/tmp/s5-dummy.apk";
        String[] c = {
            // 0) como hoy: ruta directa en /sdcard (system_server tiene que leer el archivo)
            "pm install -r " + apk,
            // A) copiar a /data/local/tmp (lo sugiere el propio error) y instalar desde ahí
            "cp " + apk + " " + tmp + " && pm install -r " + tmp + "; r=$?; rm -f " + tmp + "; exit $r",
            "pm path ar.spike.adbdummy", "pm uninstall ar.spike.adbdummy",
            // B) por stdin: lo lee el proceso shell, no system_server
            "cat " + apk + " | pm install -r -S $(stat -c %s " + apk + ")",
            "pm path ar.spike.adbdummy", "pm uninstall ar.spike.adbdummy"};
        String[] tag = {"0 directo", "A cp a tmp", "A path", "A desinstalar", "B stdin", "B path", "B desinstalar"};
        for (int k = 0; k < c.length; k++) {
            say("S5b[" + tag[k] + "] → " + c[k]);
            long t0 = SystemClock.elapsedRealtime();
            String[] r = srvExec(c[k], 60000);
            say("S5b[" + tag[k] + "] [" + (SystemClock.elapsedRealtime() - t0) + " ms] code=" + r[0]
                    + " out=" + r[1].trim() + " err=" + firstLines(r[2], 3));
        }
    }

    private static String firstLines(String s, int n) {
        String[] l = s.trim().split("\n");
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < Math.min(n, l.length); i++) sb.append(l[i]).append(" | ");
        return sb.toString();
    }

    private void s5Phantom() throws Exception {
        String[] c = {
            "settings get global settings_enable_monitor_phantom_procs",
            "device_config get activity_manager max_phantom_processes",
            "settings put global settings_enable_monitor_phantom_procs false",
            "device_config put activity_manager max_phantom_processes 2147483647",
            "settings get global settings_enable_monitor_phantom_procs",
            "device_config get activity_manager max_phantom_processes"};
        for (String x : c) {
            String[] r = srvExec(x, 8000);
            say("S5c `" + x.replace("global ", "").replace("activity_manager ", "") + "` code=" + r[0]
                    + " out=" + r[1].trim() + " err=" + r[2].trim());
        }
    }
}

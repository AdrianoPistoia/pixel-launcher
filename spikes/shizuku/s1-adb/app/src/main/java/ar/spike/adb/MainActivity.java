package ar.spike.adb;

import android.app.Activity;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.Bundle;
import android.os.SystemClock;
import android.text.InputType;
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

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(24, 48, 24, 24);
        portE = edit("puerto de EMPAREJADO (o esperá que NSD lo complete)", InputType.TYPE_CLASS_NUMBER);
        codeE = edit("código de 6 dígitos", InputType.TYPE_CLASS_NUMBER);
        cmdE = edit("comando", InputType.TYPE_CLASS_TEXT);
        cmdE.setText("getprop ro.build.version.sdk");
        root.addView(portE); root.addView(codeE);
        root.addView(btn("1. Buscar puerto de emparejado (NSD)", () -> discoverPair()));
        root.addView(btn("2. Emparejar (127.0.0.1)", () -> bg(this::pair)));
        root.addView(btn("3. Conectar (NSD autoconnect)", () -> bg(this::connect)));
        root.addView(cmdE);
        root.addView(btn("4. Correr comando", () -> bg(this::run)));
        root.addView(btn("Estado", () -> bg(this::status)));
        root.addView(btn("5. S6: arrancar server (por ADB)", () -> bg(this::srvStart)));
        root.addView(btn("6. S6: consultar server (info)", () -> bg(() -> srvCall("__info__"))));
        root.addView(btn("7. S6: comando por server", () -> bg(() -> srvCall(cmdE.getText().toString()))));
        root.addView(btn("8. S6: parar server", () -> bg(() -> srvCall("__quit__"))));
        log = new TextView(this);
        log.setTextIsSelectable(true);
        ScrollView sv = new ScrollView(this);
        sv.addView(log);
        root.addView(sv);
        setContentView(root);
        nsd = getSystemService(NsdManager.class);
        say("Build SDK " + android.os.Build.VERSION.SDK_INT);
    }

    private EditText edit(String hint, int type) { EditText e = new EditText(this); e.setHint(hint); e.setInputType(type); return e; }
    private Button btn(String t, Runnable r) { Button x = new Button(this); x.setText(t); x.setOnClickListener(v -> r.run()); return x; }
    private void say(String s) { runOnUiThread(() -> log.append(s + "\n")); }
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
        Mgr m = Mgr.get(this);
        say("clave " + (m.loadedFromDisk ? "cargada de disco" : "generada nueva"));
        long t0 = SystemClock.elapsedRealtime();
        boolean ok = m.pair("127.0.0.1", Integer.parseInt(portE.getText().toString().trim()), codeE.getText().toString().trim());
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

    private void srvCall(String cmd) throws Exception {
        android.content.SharedPreferences p = prefs();
        int port = p.getInt("port", 0);
        if (port == 0) { say("server nunca arrancado"); return; }
        long t0 = SystemClock.elapsedRealtime();
        try (java.net.Socket s = new java.net.Socket()) {
            s.connect(new java.net.InetSocketAddress("127.0.0.1", port), 3000);
            s.setSoTimeout(8000);
            s.getOutputStream().write((p.getString("token", "") + "\n" + cmd + "\n").getBytes("UTF-8"));
            s.getOutputStream().flush();
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            InputStream in = s.getInputStream();
            byte[] buf = new byte[4096]; int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            say("srv [" + (SystemClock.elapsedRealtime() - t0) + " ms] " + out.toString("UTF-8").trim());
        } catch (java.io.IOException e) {
            say("srv SIN RESPUESTA: " + e);
        }
    }
}

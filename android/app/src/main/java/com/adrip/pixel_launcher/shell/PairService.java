package com.adrip.pixel_launcher.shell;

import android.app.*;
import android.content.Context;
import android.content.Intent;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.IBinder;

/**
 * Servicio en primer plano. mode=auto: relanza el server sin código (Auto.run).
 * mode=pair: espera el diálogo "Vincular con código", publica una notificación con RemoteInput para escribir el código
 * ahí mismo (como Shizuku) y empareja. Al terminar relanza el server.
 */
public class PairService extends Service {
    private static final String CH = "pair";
    private NsdManager nsd;
    private NsdManager.DiscoveryListener dl;

    @Override public IBinder onBind(Intent i) { return null; }

    @Override public int onStartCommand(Intent i, int f, int id) {
        NotificationManager nm = getSystemService(NotificationManager.class);
        nm.createNotificationChannel(new NotificationChannel(CH, "Emparejado", NotificationManager.IMPORTANCE_HIGH));
        String mode = i == null ? "pair" : i.getStringExtra("mode");
        Notification n0 = base("Shell del launcher", "modo " + mode).build();
        if (android.os.Build.VERSION.SDK_INT >= 34) startForeground(1, n0, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        else startForeground(1, n0);
        if ("auto".equals(mode) && dl != null) {
            Auto.log(this, "PAIRSVC ignoro modo auto: ya hay búsqueda de emparejado en curso");
        } else if ("auto".equals(mode)) {
            new Thread(() -> { Auto.run(this, "boot"); if (dl == null) stopSelf(); }).start();
        } else if (i != null && i.getBooleanExtra("reply", false)) {
            android.os.Bundle r = RemoteInput.getResultsFromIntent(i);
            final String code = r == null ? "" : String.valueOf(r.getCharSequence("code")).trim();
            final int port = i.getIntExtra("port", -1);
            new Thread(() -> {
                long t0 = android.os.SystemClock.elapsedRealtime();
                try {
                    boolean ok = AdbBridge.get(this).pair("127.0.0.1", port, code);
                    Auto.log(this, "PAIRSVC pair=" + ok + " en " + (android.os.SystemClock.elapsedRealtime() - t0) + " ms");
                    nm.notify(1, base("Emparejado", ok ? "OK, lanzando server…" : "falló").build());
                    if (ok) Auto.run(this, "post-pair");
                } catch (Throwable e) { Auto.log(this, "PAIRSVC ERROR " + e); }
                stopForeground(STOP_FOREGROUND_REMOVE); stopSelf();
            }).start();
        } else {
            discover(nm);
        }
        return START_NOT_STICKY;
    }

    private Notification.Builder base(String t, String s) {
        return new Notification.Builder(this, CH).setSmallIcon(android.R.drawable.stat_sys_data_bluetooth).setContentTitle(t).setContentText(s);
    }

    private void discover(NotificationManager nm) {
        nsd = getSystemService(NsdManager.class);
        final long t0 = android.os.SystemClock.elapsedRealtime();
        Auto.log(this, "PAIRSVC buscando _adb-tls-pairing…");
        dl = new NsdManager.DiscoveryListener() {
            public void onDiscoveryStarted(String s) {}
            public void onServiceFound(NsdServiceInfo si) {
                nsd.resolveService(si, new NsdManager.ResolveListener() {
                    public void onResolveFailed(NsdServiceInfo s, int e) { Auto.log(PairService.this, "PAIRSVC resolve falló " + e); }
                    public void onServiceResolved(NsdServiceInfo s) {
                        int port = s.getPort();
                        Auto.log(PairService.this, "PAIRSVC puerto " + port + " a los " + (android.os.SystemClock.elapsedRealtime() - t0) + " ms; publico notificación");
                        Intent ri = new Intent(PairService.this, PairService.class).putExtra("reply", true).putExtra("port", port).putExtra("mode", "pair");
                        PendingIntent pi = PendingIntent.getForegroundService(PairService.this, port, ri, PendingIntent.FLAG_MUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
                        RemoteInput in = new RemoteInput.Builder("code").setLabel("Código de 6 dígitos").build();
                        Notification.Action a = new Notification.Action.Builder(null, "Escribir código", pi).addRemoteInput(in).build();
                        nm.notify(1, base("Emparejar", "Escribí el código del diálogo").addAction(a).build());
                    }
                });
            }
            public void onServiceLost(NsdServiceInfo si) {}
            public void onDiscoveryStopped(String s) {}
            public void onStartDiscoveryFailed(String s, int e) { Auto.log(PairService.this, "PAIRSVC NSD falló " + e); }
            public void onStopDiscoveryFailed(String s, int e) {}
        };
        nsd.discoverServices("_adb-tls-pairing._tcp", NsdManager.PROTOCOL_DNS_SD, dl);
    }

    @Override public void onDestroy() {
        if (nsd != null && dl != null) { try { nsd.stopServiceDiscovery(dl); } catch (Exception ignored) {} }
    }
}

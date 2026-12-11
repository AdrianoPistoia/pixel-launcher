package ar.spike.adb;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

public class BootReceiver extends BroadcastReceiver {
    @Override public void onReceive(Context c, Intent i) {
        Auto.log(c, "BOOT recibido: " + i.getAction());
        try { c.startForegroundService(new Intent(c, PairService.class).putExtra("mode", "auto")); }
        catch (Throwable t) { Auto.log(c, "BOOT no pudo iniciar el servicio: " + t); }
    }
}

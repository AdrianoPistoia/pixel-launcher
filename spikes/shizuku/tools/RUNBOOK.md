# Pipeline de pruebas del spike (para correrla sin tocar botones)

Quién puede qué desde esta sesión (Debian/proot en Termux, mismo teléfono):
- `mcp__launcher__android_shell` (Shizuku): shell uid 2000 — sirve para `run-as`, `am start`, `ps`, `kill`. Parámetro `cmd`.
- `tools/s6.py`: habla **directo** con el server S6 (127.0.0.1:<puerto>, token) desde el proot, sin app ni ADB.
- `adb` del SDK (`/root/android-sdk`) es x86-64: **no corre** acá. No se usa.

## 1. Preparar (una vez por arranque del server)
1. Leer puerto/token: `android_shell cmd="run-as ar.spike.adb cat shared_prefs/s6.xml"` y pasarlo por stdin a `tools/setcfg.sh`
   (deja `/tmp/s6.cfg`). Requiere el APK debug (debuggable) instalado.
2. Ver si el server vive: `python3 -I tools/s6.py --time __info__` (→ `uid=2000 pid=… uptime_s=…`; exit 255 = sin server).

## 2. Tests
- `tools/s5.sh`: paridad S5 completa (shell code/out/err, instalar APK dummy por 2 caminos, procesos fantasma). Exit ≠0 si falla.
  Necesita `/sdcard/Download/s5-dummy.apk` (se compila con `gradlew -p s1-adb assembleDebug -PappId=ar.spike.adbdummy`).
- S4 (supervivencia): `s6.py __info__` cada tanto; `uptime_s` sube si es el mismo server.
- Modo avión: lo activa el usuario; yo verifico con `s6.py --time __info__` (debe seguir respondiendo).

## 3. Lo que sí necesita el usuario (una vez)
- Instalar el APK a mano (`/sdcard/Download/s1-adb.apk`).
- Emparejar: abrir "Vincular con código" y pasarme **puerto y código**. Yo lo disparo con
  `android_shell cmd="am start -n ar.spike.adb/.MainActivity --es action pair --es port <P> --es code <C>"`.
- Tras un reinicio del teléfono (el server muere): con Wi-Fi y depuración inalámbrica activos, yo hago
  `am start … --es action start` y releo `/tmp/s6.cfg` si cambió el puerto.

## 4. Controlar la app sin botones (`am start`)
`android_shell cmd="am start -n ar.spike.adb/.MainActivity --es action <a> [--es port P --es code C --es cmd '...']"`
Acciones: `pair` (port, code) · `connect` · `start` · `info` · `stop` · `exec` (cmd) · `s5` · `savelog`.
Leer el resultado: `android_shell cmd="run-as ar.spike.adb tail -n 60 files/spike.log"` (entre `ACTION x START/END`).

## Notas de seguridad
La única protección del server es el token (guardado en el prefs de la app; con APK debug lo lee `run-as`). Desde el proot
(otra app) se conecta igual si se tiene el token. Para producción: no debug, y mejor un socket local con verificación de
UID del cliente (`SO_PEERCRED`) además del token.

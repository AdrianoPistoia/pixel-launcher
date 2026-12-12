# Spike: recrear Shizuku dentro del launcher

## Para qué usamos Shizuku hoy
`MainActivity.kt` (`shell()`, métodos `shizuku*`) corre `sh -c <cmd>` como usuario **shell (uid 2000)** y devuelve
`{code, out, err}`. Lo usan: la tool MCP `android_shell` (settings, pm, cmd, dumpsys, am…), `install_apk`
(`pm install -r`), y PERMISO SHIZUKU en TERMINAL (apaga el límite de procesos fantasma:
`settings put global settings_enable_monitor_phantom_procs false` y `device_config put activity_manager
max_phantom_processes 2147483647`). `newProcess` es privado desde la API 13 (reflexión; ver `ponytail`).
Eso es todo: **un shell con uid 2000**. No usamos nada más de la API de Shizuku.

## Cómo funciona Shizuku (resumen verificado contra la fuente)
1. Un proceso Java, `shizuku_server`, corre con privilegios de **shell (vía ADB)** o **root**. Se arranca con
   `app_process` y la clase `rikka.shizuku.server.ShizukuService` (el *starter* es un binario nativo que hace
   `execvp /system/bin/app_process` con `CLASSPATH` apuntando al APK de Shizuku).
2. Para llegar a ese uid sin PC: Android 11+ permite **depuración inalámbrica** con un código de
   emparejamiento. La app de Shizuku hace de **cliente ADB de sí mismo** (se conecta a `adbd` en el propio
   teléfono por TLS) y por ese canal ejecuta el starter.
3. El server le entrega su *binder* a cada app cliente por un ContentProvider (`<paquete>.shizuku`,
   `ShizukuProvider`, el que está en nuestro `AndroidManifest.xml`) con
   `ActivityManager.getContentProviderExternal`.
4. La app cliente pide permiso (diálogo de Shizuku) y desde ahí hace llamadas binder con los privilegios del
   server (`newProcess`, o un `UserService` propio).
5. **No sobrevive al reinicio** del teléfono (sin root): hay que volver a arrancarlo. Mientras corre, no
   necesita Wi-Fi, pero arrancarlo por la vía inalámbrica sí.

Fuentes: [RikkaApps/Shizuku](https://github.com/RikkaApps/Shizuku), [manual de uso](https://shizuku.rikka.app/guide/setup/).
Detalles de nombres de clases salen de resúmenes automáticos: confirmar leyendo el repo antes de copiar nada.

## Qué significa "sin Shizuku"
No se puede evitar el escalón: **solo `adbd` (o root) da uid 2000**. Lo que sí se puede es que el *launcher*
sea el cliente ADB de sí mismo y no dependa de la app de Shizuku. Tres caminos:

| | Idea | Pros | Contras |
|---|---|---|---|
| **A. ADB propio** | El launcher se empareja con la depuración inalámbrica local y abre `shell:` por ADB (TLS) cuando lo necesita. Librerías: [libadb-android](https://github.com/MuntashirAkon/libadb-android) (soporta emparejado con código, Conscrypt) y [dadb](https://github.com/mobile-dev-inc/dadb) (cliente puro Kotlin/Java, sin emparejado propio). | Sin instalar otra app, sin binder, cambio chico (reemplaza `shell()`). | Cada comando = sesión ADB; depende de que la depuración inalámbrica esté prendida y de mDNS para hallar el puerto; en Android 16 puede pedir re-emparejar tras reiniciar *(sin confirmar)*. |
| **B. Server propio estilo Shizuku** | A + dejar un proceso `app_process` de larga vida (uid 2000) con un binder/socket al que el launcher se conecta. | Pide ADB una vez por arranque, después es instantáneo y sin Wi-Fi; permite una API fina (no solo `sh -c`). | Es reescribir lo que hace Shizuku: más código nativo/Java a mantener. Mirar la licencia de Shizuku (Apache-2.0, *a verificar*) antes de reutilizar el starter. |
| **C. Permisos puntuales** | Dar por ADB una sola vez los permisos que realmente hacen falta (`pm grant … WRITE_SECURE_SETTINGS`, `DUMP`, etc.) y llamar a las APIs directo. | Cero procesos extra, sobrevive a reinicios. | Cubre solo `settings put` y poco más; **no** `pm install` de terceros ni `device_config`. Complementa a A/B, no los reemplaza. |

Descartado: root (no es el caso), Device Owner / Accessibility (no dan shell).

## Hipótesis a probar (cada una es un spike)
- **S1 — ¿Podemos hablar ADB con el propio `adbd`?** Mini app/Activity de prueba con libadb-android: emparejar con
  código, conectar a `127.0.0.1:<puerto>`, correr `getprop ro.build.version.sdk`. Éxito: devuelve `36`. Medir
  cuánto tarda conectar y si anda con Wi-Fi apagado / en modo avión.
- **S2 — Descubrir el puerto sin mDNS manual.** `NsdManager` con `_adb-tls-connect._tcp` (y `_adb-tls-pairing._tcp`
  para el emparejado). Éxito: el launcher halla el puerto solo.
- **S3 — Sobrevive a reinicios?** Reiniciar, ver si el emparejado persiste y si la depuración inalámbrica vuelve
  sola (hoy está prendida: `settings get global adb_wifi_enabled` = 1). Ver qué hace Android 16 *(hay reportes sin
  confirmar de que pide re-emparejar)*.
- **S4 — Estabilidad.** Dejar la conexión abierta horas / con pantalla apagada; contar caídas (la depuración
  inalámbrica se apaga sola por inactividad en algunas versiones; Google anunció ADB Wi-Fi 2.0 para Android 17).
- **S5 — Paridad.** Re-implementar `shell()` sobre A y correr: `android_shell`, `install_apk` (¿`pm install` por
  ADB con un APK en `/sdcard`?) y la línea de procesos fantasma. Éxito: los tres iguales que con Shizuku.
- **S6 — (si S4 falla) Server tipo B.** Arrancar un `app_process` mínimo desde ADB que abra un socket local con
  token y devuelva `{code,out,err}`; medir latencia y si sobrevive al cierre de la sesión ADB.

## Decisión provisoria
Probar **A** (S1→S5). Si la estabilidad (S3/S4) es mala, ir a **B**. **C** como complemento barato.
Mientras tanto, Shizuku se queda: es lo que funciona hoy.

## Estado
Datos del equipo: Android 16 (SDK 36), RedMagic NX779J, depuración inalámbrica activa (`adb_wifi_enabled` = 1).

### Verificado (2026-12-10, leyendo los repos por la API de GitHub)
- **Shizuku: Apache-2.0** (spdx de RikkaApps/Shizuku). Último push al repo: 2025-06-18.
- **libadb-android: licencia dual GPL-3.0-or-later OR Apache-2.0** (README, sección de contribuciones; la API de
  GitHub la marca NOASSERTION). Se puede usar bajo Apache-2.0. Versión del README: `3.1.1` por JitPack; necesita
  `sun-security-android` (para generar el certificado) y `conscrypt-android:2.5.3` (TLS 1.3 del emparejado).
- **dadb: Apache-2.0**, activo (último push 2026-06-22).
- API de libadb-android: `pair(host, puerto, código)`, `connectTls(Context, timeout)` (descubre host:puerto por
  mDNS solo), `openStream("shell:<cmd>")`. Esto cubre S1 y la mitad de S2 sin escribir el NSD a mano.
- Los nombres de clase de Shizuku (`rikka.shizuku.server.ShizukuService`) **siguen sin confirmar** contra el repo.

### Hecho en esta sesión
- `s1-adb/`: proyecto Android descartable (Java, AGP 8.9.1, minSdk 30) con una pantalla: buscar puerto de
  emparejado por NSD, emparejar a 127.0.0.1, conectar con `connectTls`, correr un comando, ver estado. Loguea
  tiempos en ms. Guarda clave y certificado en `filesDir` para medir S3. **Compila** (`assembleDebug` OK, 2026-12-11; hubo que corregir
  el paquete a `android.sun.security.x509` y activar AndroidX), pero probado en el teléfono: ver "Medido".
  APK de 17 MB en `/sdcard/Download/s1-adb.apk` para instalar a mano.
- Compilar: `/root/launcher/android/gradlew -p /root/launcher/spikes/shizuku/s1-adb assembleDebug`
  (reusa el wrapper del launcher; no toca su proyecto).

### Medido en el teléfono (2026-12-11, RedMagic NX779J, Android 16, app `s1-adb`)
- **S1 OK:** emparejar con código, `connectTls` y `getprop ro.build.version.sdk` devolvió **36**. Todo desde la app,
  sin Shizuku ni PC. Wi-Fi: encendido (aún no se probó apagado).
- Tiempos (una sola corrida, sin repetir): `pair` 117 ms, `connectTls` 119 ms, comando 35 ms.
- **S2 parcial:** NSD halló el puerto de emparejado (37313) solo. Primera vez 13866 ms (puede ser que el diálogo de
  vincular estuviera abierto hace poco o tarde en anunciarse: no se separó la causa); segunda vez 9 ms. `connectTls`
  halló host y puerto de conexión por su cuenta (anduvo sin escribir el puerto).
- Primer intento sin emparejar: `connectTls` lanzó `AdbPairingRequiredException`, o sea que el `adbd` exige el
  emparejado y el flujo es el esperado.
- Ojo con el log de la app: "clave generada nueva" se repite porque el flag es del singleton del proceso; no prueba
  nada sobre persistencia. S3 se mide cerrando la app (o reiniciando) y viendo si dice "cargada de disco" y si
  `connectTls` conecta sin volver a emparejar.

- **S1 sin red: NO anda.** Con modo avión (y también con solo el Wi-Fi apagado, según el usuario) `connectTls` falló
  con `Timed out while trying to find a valid host address and port` y luego `Not connected to ADB`. La
  depuración inalámbrica depende de que haya Wi-Fi: sin red no hay conexión ADB propia. *Sin separar* si Android
  apaga el toggle o si `adbd` sigue vivo pero no se anuncia por mDNS (no se leyó `adb_wifi_enabled` en ese momento).
  Consecuencia: el camino A (ADB propio cada vez) **no sirve sin Wi-Fi**; solo el camino B (server de larga vida
  que ya arrancó) seguiría andando sin red, *hipótesis a medir en S6*.
- **S3 parte 1 (cerrar la app): clave persistida OK.** Tras reabrir la app el log dijo "clave cargada de disco".
  Falta ver si conecta sin re-emparejar con Wi-Fi prendido, y el reinicio del teléfono.

### S6 — server tipo B (código escrito y compilado, sin probar)
`s1-adb` ahora tiene `Server.java` (main que corre con `app_process`, escucha en 127.0.0.1:<puerto aleatorio>, exige
token, ejecuta `sh -c` y devuelve `code=N` + salida) y 4 botones: 5 arrancar (lo lanza por ADB con
`nohup setsid app_process … &`), 6 info (uid/pid/uptime), 7 comando por el server, 8 parar. Se mide: latencia del
comando, si el server sigue vivo al cerrar la sesión ADB, con Wi-Fi apagado/modo avión, con pantalla apagada y
tras cerrar la app. **Hipótesis sin medir:** que SELinux deje a la app conectar por TCP a un server de uid 2000 y
que el proceso sobreviva al cierre de la sesión ADB.

### Medido: primer intento del S6 y S3 parcial (2026-12-11, 16:30)
- **S3 (app reinstalada encima + reabierta):** `connectTls` = true en **197 ms sin volver a emparejar** y el estado dice
  "clave de disco". Sobrevive a cerrar la app y a reinstalarla encima. Falta el reinicio del teléfono.
- **S6 falló al arrancar:** botón 5 dio `IOException: Stream closed` y el botón 6 `ECONNREFUSED` en 127.0.0.1:45734 →
  nada escuchaba en ese puerto: el server no llegó a levantar (o murió). Causa **sin determinar**: pudo ser que el
  comando no se ejecutó, que `app_process` falló (el log iría a `/data/local/tmp/s6.log`) o que el proceso fue
  matado al cerrarse la sesión ADB. El "Stream closed" puede ser también solo el fin de stream de la librería.
  Diagnóstico pendiente: leer `s6.log` y `ps -A | grep s6srv` por el botón 4 (ADB directo).

### Medido: S6 (2026-12-11, 17:08) — el server arranca como uid 2000; falla al sobrevivir
- **Quirk de libadb-android (leído en el código de `AdbStream.read`):** si el remoto cierra el stream sin haber
  mandado datos, `read` lanza `IOException("Stream closed.")` en vez de devolver -1. Un comando con salida vacía
  (`grep` sin coincidencias, `cat` de un archivo vacío) parece error. Solución: tratarlo como salida vacía, o
  agregar `; echo FIN` al comando.
- Con eso se entiende el log vacío: `/data/local/tmp/s6.log` estaba **vacío** (los `cat`/`ps` fallaban por ese quirk).
- **Medido:** correr el server en primer plano (`timeout 5 app_process /system/bin ar.spike.adb.Server 45999 x`)
  imprimió `s6 listo uid=2000 pid=21434`. Es decir, el código del server **funciona y corre como shell (uid 2000)**.
- **Medido:** lanzado en segundo plano con `nohup setsid … &` (botón 5, el shell termina a los ~36 ms) el server
  no escucha después (`ECONNREFUSED`) y el log queda vacío → el proceso muere antes de imprimir. Causa probable
  (hipótesis): lo matan al cerrarse el shell de ADB antes de que arranque la JVM. Se prueba esperando (`sleep`)
  dentro del mismo comando y con doble fork.
- `connectTls` reconectó en 117 ms tras cerrar y reabrir la app, sin re-emparejar (S3 parte 1 confirmada de nuevo).

### Medido: el server SÍ sobrevive a la sesión ADB (2026-12-11, 17:11–17:12)
- Lanzado con `(CLASSPATH=… setsid nohup app_process /system/bin --nice-name=s6srv … >log 2>&1 </dev/null &); sleep 2`
  el proceso quedó vivo: usuario `shell`, PPID 1, estado S (`do_sys_poll`), pid 22194. Un `ps` en una **sesión ADB
  posterior** (≈1 min después, app reabierta) lo seguía mostrando. Sobrevive al cierre de la sesión y de la app.
- No se separó qué parte del cambio lo arregló (subshell, `sleep 2` o ambos). El intento anterior, sin subshell ni
  `sleep`, murió antes de imprimir nada. El ahorro de batería no aparece como causa (sin icono de ahorro activo);
  hipótesis: se mataba al terminar el shell antes de que la JVM arrancara.
- Pendiente: SELinux (¿la app puede conectar por TCP al server?), modo avión, pantalla apagada, tiempo largo, reinicio.
- `s1-adb` actualizado (botón 5 usa este método; `sh()` trata `Stream closed` vacío como salida vacía y reintenta
  reconectando; el server loguea inicio y salida).

### Medido: S4 parcial y S6 completo con Wi-Fi (2026-12-11, 17:17 a 18:59)
- **Supervivencia del server (pid 22194, lanzado ≈17:10):** vivo a las 17:17 y **todavía vivo a las 18:57**
  (≈1 h 47 min) con: pantalla apagada y encendida, ≈1 h de uso alternativo del teléfono y la app cerrada. Sin Wi-Fi
  apagado ni reinicio. Batería 71 % → 58 % en ese lapso (no atribuible al server; no se midió su consumo).
- **Emparejado persistente:** tras ≈1 h 45 min y con la app cerrada, `connectTls` conectó en 102–249 ms sin
  re-emparejar (build nuevo instalado encima, sin pedir pairing).
- **SELinux no bloquea:** la app (untrusted_app) conectó por TCP a 127.0.0.1:45734 al server (uid 2000), con token.
  `__info__` → `uid=2000 pid=10116 uptime_s=33` en **7 ms**; `getprop ro.build.version.sdk` por el server → `36` en
  **44 ms** (vs. 35–116 ms por ADB directo, que además necesita conexión ADB viva).
- Lanzamiento por botón 5: **2158 ms** (incluye el `sleep 2` del comando). Con dos servers vivos a la vez
  (pids 22194 y 10116): conviene que el server verifique si el puerto está ocupado.
- **Aún sin medir:** server con modo avión / Wi-Fi apagado; reinicio del teléfono (hipótesis: muere);
  >2 h; qué pasa si Android 16 apaga la depuración inalámbrica sola.

### Medido: modo avión y reinicio (2026-12-11, reportado por el usuario)
- **Modo avión con el server ya vivo: FUNCIONA.** La app habla con el server (uid 2000) por 127.0.0.1 sin red.
  Es la ventaja decisiva del camino B sobre el A puro (que sin Wi-Fi no puede ni conectar).
- **Reinicio del teléfono:** el server **no persiste** (esperado: es un proceso). La **clave sí persiste**
  (`filesDir`). *Sin detalle:* no se anotó si `connectTls` reconectó sin re-emparejar después del reinicio ni si la
  depuración inalámbrica volvió sola; el usuario solo confirmó "persistió la clave". Para el relanzamiento tras
  reinicio hace falta Wi-Fi y depuración inalámbrica activas (ver conclusión del S3 abajo cuando se complete).

### S5 — paridad (código compilado, sin probar)
`s1-adb` ahora: el server devuelve `code=N out=L err=M` + stdout y stderr **por separado** (como el `{code,out,err}` de
Shizuku) y hay tres botones que corren todo **por el server** (sin sesión ADB):
- **S5a:** `id`, `ls /no/existe` (debe dar code≠0 y err), `settings get global adb_wifi_enabled`.
- **S5b:** `pm install -r /sdcard/Download/s5-dummy.apk` (APK con otro applicationId, `ar.spike.adbdummy`, para no
  pisar la app de prueba), `pm path` y `pm uninstall`. Compara con `install_apk` de hoy.
- **S5c:** lee, aplica y relee las dos líneas de procesos fantasma (`settings put global
  settings_enable_monitor_phantom_procs false`, `device_config put activity_manager max_phantom_processes 2147483647`).
  Son los mismos valores que ya aplica PERMISO SHIZUKU en TERMINAL (idempotente).
Para que valga hay que parar los servers viejos (protocolo anterior) y relanzar: botón 8, `kill 22194`, botón 5.

### S5b crasheó la app de prueba (reportado por el usuario) — causa sin determinar
- Al tocar S5b (`pm install -r` del dummy) la app crasheó. Con `logcat` desde el shell no quedó rastro (buffer
  rotado, 13477 líneas sin ninguna de `ar.spike`), y el dummy no quedó instalado. No sé si el crash vino del
  `pm install`, del parseo de la respuesta o de otra cosa: **hipótesis ninguna confirmada**.
- Se agregó a `s1-adb`: log persistente en `filesDir/spike.log` (cada línea de consola + stack trace de
  cualquier excepción no atrapada + "S5b → <comando>" antes de cada paso) que se muestra al abrir la app, y la
  pantalla se rehízo (consola grande, ☰ con inputs y botones).

### Medido: S5 por el server (2026-12-11, 20:03, capturas del usuario)
- **S5a paridad de `shell()`: OK.** `id` → `uid=2000(shell) … context=u:r:shell:s0` en 24 ms, code=0; `ls /no/existe` → code=1,
  out vacío, err `No such file or directory` (31 ms): code/out/err **separados** como el `{code,out,err}` de Shizuku;
  `settings get global adb_wifi_enabled` → `1` (58 ms). `__info__` 5 ms.
- **S5c procesos fantasma: OK.** `settings get … phantom_procs` = `false` y `device_config get … max_phantom_processes`
  = `2147483647` ya **antes** del put (el usuario los tenía aplicados); `put` de ambos code=0; se releen igual.
- **S5b instalar APK: FALLÓ con `pm install -r /sdcard/Download/s5-dummy.apk` (code=255).** Causa **medida**: denegación de
  SELinux, `system_server` no puede leer el archivo en `/sdcard` (contexto `fuse`): «Consider using a file under
  /data/local/tmp/». `pm path` code=1 (no quedó instalado), `pm uninstall` → `DELETE_FAILED_INTERNAL_ERROR` (esperado).
  El crash de la app visto antes **no se reprodujo** con el build actual (S5a/b/c corrieron enteros); causa del crash
  anterior: sin determinar (hipótesis: respuesta de un server viejo, con el protocolo anterior, parseada por el cliente nuevo).
- Ojo: el `install_apk` de hoy usa el mismo `pm install -r -d <ruta>` (`lib/claude.dart:770`). No se probó si hoy
  falla igual con Shizuku en este teléfono; si falla, el arreglo sirve para ambos.
- Siguiente (compilado, sin probar): S5b prueba 0) directo, A) copiar a `/data/local/tmp` e instalar desde ahí,
  B) `pm install -S <tamaño> < archivo` por stdin (lo lee el shell, no `system_server`).
- Hay servers viejos vivos (pids 16821 y otros): conviene `kill` antes de relanzar.

### Medido: pipeline de pruebas desde la sesión de Claude (2026-12-11, 23:10)
- **Desde el proot (Termux, otra app) se conecta al server S6 por 127.0.0.1 y se corre código como uid 2000**
  (`tools/s6.py`): sin app, sin ADB, sin botones. Confirma otra vez que SELinux permite TCP loopback a ese server.
  Lectura del puerto/token con `run-as` (APK debug). Ver `tools/RUNBOOK.md`.
- **`tools/s5.sh` (paridad S5): 14/14 OK** (tras corregir una expectativa mía: `pm` devuelve 255 al fallar).
  - `pm install -r <ruta en /sdcard>`: **falla** por SELinux (system_server no lee `fuse`), code 255. **Reproducido también por Shizuku**
    (`android_shell`): el `install_apk` de hoy (`lib/claude.dart:770`) falla igual con APKs en `/sdcard/Download` en este teléfono.
  - A) `cp` a `/data/local/tmp` + `pm install -r -d`: **Success**, ≈1,1–1,8 s.
  - B) `cat <apk> | pm install -r -d -S <tamaño>`: **Success**, ≈1,1 s (una corrida tardó 40 s: outlier sin explicar;
    `pm install -S <tamaño> < archivo` con redirección falló con «Failed transaction»).
  - Latencias por el server: `id` 88 ms, `settings get` 97 ms, `pm path` 38 ms, `pm uninstall` 70–137 ms.
- **S5 conclusión:** paridad funcional con Shizuku en `android_shell` y procesos fantasma; en instalación, el server
  hace lo mismo y además hay un arreglo (copiar a `/data/local/tmp`) que serviría para el `install_apk` actual.
- `s1-adb` ahora se controla con `am start --es action …` (pair, connect, start, info, stop, exec, s5, savelog);
  compilado, **sin probar** (requiere que el usuario instale el APK nuevo).

### Límites de esta sesión (no se pudo medir)
- El `adb` de `/root/android-sdk/platform-tools` es x86-64 y este proot es aarch64: **no corre**. No hay adb
  desde acá. Todo lo que dependa de emparejar, conectar y reiniciar lo tiene que correr el usuario en el
  teléfono con la app de prueba.
- Sin mediciones todavía: S3 (reconectar sin re-emparejar, reinicio), S4, S5, S6. Nada de eso es
  resultado: son hipótesis.

### Próximo paso
1. El usuario da OK para compilar `s1-adb` e instalarlo a mano.
2. Probar en el teléfono: botones 1→4; anotar `pair`, `connectTls`, ms, y repetir con Wi-Fi apagado y tras reiniciar.
3. Con esos números decidir A vs B (ver "Decisión provisoria", sin cambios).

## Sin código de emparejado (investigación 2026-12-11)

Pregunta: ¿cómo evitar el ir y venir Ajustes ↔ app del código de 6 dígitos, o conseguir uid 2000 sin depuración inalámbrica?
Marcas: **MEDIDA** (corrí algo en este teléfono), **VERIFICADA EN FUENTE** (leí el código/doc), **HIPÓTESIS**, **DESCARTADA**.

### 1. Asistir el emparejado — notificación con RemoteInput (Shizuku)
- **VERIFICADA EN FUENTE:** `AdbPairingService.kt` de Shizuku (master) crea el canal `adb_pairing`, busca `_adb-tls-pairing._tcp`
  con `AdbMdns`, y al hallar el puerto publica una notificación con `RemoteInput` (`paring_code`) y `PendingIntent.getForegroundService`
  (`FLAG_MUTABLE`). Al responder, empareja contra el puerto descubierto. Con eso el usuario **no sale del diálogo de Ajustes**:
  abre "Vincular con código", baja la barra y escribe el código en la notificación. Sigue habiendo que mirar el código y escribirlo,
  pero no hay que volver a la app. La app lleva al usuario a Ajustes con
  `Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS` + extra `:settings:fragment_args_key=toggle_adb_wireless`
  (`AdbPairingTutorialActivity.kt`). Doc de usuario: <https://shizuku.rikka.app/guide/setup/>. Problemas conocidos (según el manual
  y reportes): ColorOS "monitoreo de permisos", MIUI estilo de notificación, y GrapheneOS donde la notificación queda en "buscando".
- **MEDIDA:** ese intent abre Ajustes en Opciones de programador (aparece "Depuración inalámbrica" en pantalla) en este equipo;
  **no** abre el diálogo de código (es un diálogo interno del fragmento, no hay intent para él; no hay actividad dedicada:
  `dumpsys package com.android.settings` solo lista el tile `DevelopmentTiles$WirelessDebugging`).
- **Implementado, compilado, SIN PROBAR:** `PairService` en `s1-adb` (acción `pairsvc`): NSD → notificación con RemoteInput →
  `pair` → `Auto.run` (relanza el server). Falta que el usuario lo pruebe (ver "Pruebas pendientes").
- Accessibility/overlay para leer el código: **DESCARTADA como camino principal** (hipótesis de fragilidad, no medida): depende del árbol de
  vistas de Ajustes de cada fabricante, exige habilitar un servicio de accesibilidad (en Android 13+ las apps instaladas fuera de tienda
  tienen "configuración restringida") y CLAUDE.md ya la descartó como fuente de shell; aquí solo leería texto, pero cuesta más que la notificación.
- QR (`cmd adb is-wifi-qr-supported` → **MEDIDA: true**): el teléfono escanea un QR con la cámara, el cliente elige la clave. Con un solo
  teléfono no hay dónde mostrar el QR mientras se escanea: **DESCARTADA** (salvo con segunda pantalla).
- LADB / modo pantalla dividida: **VERIFICADA EN FUENTE solo de forma indirecta** (guía de terceros, no se leyó el repo de LADB): el
  patrón es app + Ajustes en pantalla dividida, escribiendo el código en la app. Es la otra forma de evitar el ir y venir; no se probó.

### 2. Alternativas a la depuración inalámbrica con uid 2000
- **ADB TCP clásico (puerto 5555):** **MEDIDA:** `setprop service.adb.tcp.port 5555` desde el shell (uid 2000) **falla** ("Failed to set
  property", SELinux). Solo lo habilita `adbd` cuando recibe `adb tcpip 5555` por un canal ya autorizado (USB o inalámbrico).
  Es decir: necesita un emparejado/USB previo igualmente. No evita nada. En este equipo `service.adb.tcp.port` está vacío.
- **USB / OTG:** **HIPÓTESIS** (no medida). Un cliente ADB en el teléfono necesita ser *host* USB de otro dispositivo; para hablarle al
  `adbd` de *este* teléfono hace falta un segundo dispositivo o un cable que lo cierre en lazo, y aun así el diálogo "¿Permitir depuración
  USB?" (tocar OK, sin código) se mostraría una vez. No sirve para un launcher de un solo teléfono.
- **Termux + `adb` de Debian:** **HIPÓTESIS**: `apt-cache policy adb` → candidato `1:34.0.5-12` (arm64, Debian trixie), así que existe e
  instalaría. Pero `adb pair` pide el mismo código: no quita el emparejado, solo cambia quién es el cliente. Ventaja marginal: ya
  tendría un `adb` real en el proot (hoy el del SDK es x86-64 y no corre). No probado.
- **ADB sobre Ethernet / otras interfaces:** **HIPÓTESIS sin fuente**: no encontré documentación; no lo afirmo.
- **Android 16 / ADB Wi-Fi 2.0 (Android 17):** **fuente secundaria** (prensa, no la doc de Google):
  [Android Authority](https://www.androidauthority.com/android-17-adb-wi-fi-2-0-3678411/),
  [AndroidLab](https://androidlab.it/en/adb-wifi-2-android-17-wireless-debugging/). Dicen: se reescribió el stack (adb server, adbd, Android
  Studio, mDNS), la depuración inalámbrica se apaga en redes no confiables y vuelve en las confiables, hay auto-conexión; **el emparejado
  con código o QR sigue siendo obligatorio**. Requiere Android 17 y platform-tools 37; este teléfono es Android 16: no aplica todavía.
  Relevante para S4: confirma que el toggle puede apagarse por red no confiable (en Android 16 ya hay un `wifiAP bssid` en el keystore, ver 3).

### 3. Emparejado de una sola vez y robusto
- **MEDIDA:** `dumpsys adb` (como shell) muestra el keystore de claves confiables: la de Shizuku, dos del spike (`pixel-launcher-spike`,
  una por reinstalación/borrado de datos, ambas con `lastConnection`), la de la PC, y `<wifiAP bssid="…"/>`: **la autorización de
  depuración inalámbrica está atada al BSSID del AP** (el nombre de red no aparece). *Inferencia, no medida:* cambiar de router/AP
  puede exigir reautorizar; falta medir con otra red.
- **MEDIDA:** apagar y prender `adb_wifi_enabled` (0 → 1) **desde el server uid 2000** funciona (`settings put global`, lee 0 y luego 1).
  Eso confirma que con WRITE_SECURE_SETTINGS (mismos permisos efectivos para `Settings.Global.putInt`) el reencendido es posible.
  Reconectar después con la app: **pendiente** (la app instalada es vieja, no entiende `--es action`).
- **MEDIDA:** `pm grant ar.spike.adb WRITE_SECURE_SETTINGS` con la app vieja **no hizo nada** (el permiso no estaba declarado en el
  manifest; `pm grant` falló en silencio). La app nueva lo declara.
- Pendiente (necesita al usuario): "Olvidar" la autorización en Ajustes y ver que se pida código; cambiar de Wi-Fi; si el toggle se apaga solo.

### 4. Relanzar el server tras reinicio sin código
- **Implementado, compilado, SIN PROBAR:** `BootReceiver` (BOOT_COMPLETED) → `PairService mode=auto` (FGS `specialUse`) → `Auto.run`:
  mira si el server vive; si no, `Settings.Global.putInt(adb_wifi_enabled,1)` si estaba en 0, reintenta `connectTls` cada 3 s hasta 2 min
  y relanza con el comando medido. Loguea cada paso en `filesDir/spike.log` con milisegundos (`AUTO[boot] …`).
  Riesgos a medir: que Android no entregue BOOT_COMPLETED a una app nunca abierta tras reinstalar (stopped state: hay que abrirla una vez),
  que el FGS desde boot sea rechazado, que `adb_wifi_enabled` vuelva a 0 en el arranque, que no haya Wi-Fi aún, y la clave persistida tras reinicio.
- También hay acciones `auto`, `wifi` (cmd 0/1) y `adbusb` para probar sin reiniciar.

### 5. Otras vías a uid 2000 (verificadas por existencia)
- **DESCARTADA:** permisos por `pm grant` no dan `pm install` de terceros ni `device_config` ni shell (ya en el camino C). WRITE_SECURE_SETTINGS
  sí alcanza para `adb_wifi_enabled`, `adb_enabled`, `development_settings_enabled` y la línea de `settings put … phantom_procs`, pero **no**
  para `device_config put … max_phantom_processes` (otra API, necesita `WRITE_DEVICE_CONFIG`, permiso de firma/privilegiado: *no medido aquí*).
- Cobertura por alternativa: server tipo B (medido) cubre `android_shell`, procesos fantasma e instalar APK (S5, 14/14); WRITE_SECURE_SETTINGS
  solo cubre `settings put`; ninguna otra vía sin `adbd` da shell.

### Pruebas pendientes con el APK nuevo (`/sdcard/Download/s1-adb.apk`, ya compilado)
Instalar encima (sin desinstalar, para conservar la clave); abrir la app una vez; luego yo hago `pm grant … WRITE_SECURE_SETTINGS` y
`POST_NOTIFICATIONS`, y pruebo: `wifi 0`/`wifi 1` + `connect`; `auto` con el server matado; `pairsvc` (con "Olvidar" previo, el usuario
escribe el código en la notificación); y un reinicio para el boot.

### Medido con el APK nuevo (2026-12-12)
- **WRITE_SECURE_SETTINGS dado una vez con `pm grant`: MEDIDO OK.** La app apaga y enciende `adb_wifi_enabled` (0→1) con `Settings.Global.putInt`; `connectTls` reconecta sin código (185 ms).
  Hizo falta declarar también `ACCESS_NETWORK_STATE` (sin eso `Auto` crasheaba con SecurityException).
- **Relanzar el server sin código, sin reinicio: MEDIDO OK.** Con el server muerto y `adb_wifi_enabled=0`, `Auto.run` lo reenciende, `connectTls` conecta (+1,2 s)
  y el server vuelve vivo en **3,4 s en total**, sin intervención. Ojo: el log muestra dos corridas simultáneas (`AUTO[accion]` y `AUTO[boot]`); la de `boot` no tengo explicado qué la disparó.
- **Pendiente (necesita al usuario):** reinicio real del teléfono (¿llega BOOT_COMPLETED, FGS desde boot, Wi-Fi a tiempo?), `pairsvc` con "Olvidar" previo, cambio de red.

### Medido: emparejado por notificación (2026-12-12, 00:20–00:21)
- Tras "Olvidar" todas las autorizaciones, `connectTls` lanzó `AdbPairingRequiredException` (el revocado exige código de nuevo: **MEDIDO**).
- **Pairing por notificación RemoteInput: MEDIDO OK.** El servicio halló el puerto por NSD y publicó la notificación; el usuario escribió el código ahí y `pair=true` en **136 ms**, sin volver a la app.
  La notificación tardó 48 s en publicarse porque dependió de cuándo el usuario abrió el diálogo de código (el puerto solo se anuncia con el diálogo abierto).
- Hallazgo de ROM: en este equipo, tras `force-stop` + abrir la app, **llega BOOT_COMPLETED** (se logueó 23 veces). Hizo que el modo `auto` pisara la búsqueda de emparejado (corregido). No es un reinicio real: el boot real sigue sin medir.

# Shell propio (reemplazo de Shizuku): plan de integración
> **Histórico.** Los `spikes/` y `termux/` citados acá se borraron del repo (siguen en el historial de git); Shizuku y el puente de Termux ya no existen.

Estado (2026-12-12): **hitos 1 y 2 hechos**; **hitos 3, 4 y 5 escritos, sin compilar ni probar en el teléfono** (ver "Hito 3", "Hito 4" y "Hito 5"). Hitos 6–7 pendientes.
Origen de todo lo medido: `spikes/shizuku/README.md` (secciones Estado y "Sin código de emparejado") y `spikes/shizuku/tools/RUNBOOK.md`.
Código de referencia: `spikes/shizuku/s1-adb/app/src/main/java/ar/spike/adb/` (`Server`, `Mgr`, `Auto`, `PairService`, `BootReceiver`).

## Versionado por hitos (Alfa)
`versionName` ya no es semver en las compilaciones de esta línea: **"Alfa N"** marca un hito de independencia, no una compilación.
- **Alfa 1** = el launcher deja de depender de Shizuku (esta rama, `pc/shell-propio`; Shizuku queda solo como respaldo hasta medir el reinicio).
- **Alfa 2** = deja de depender de Termux. Los siguientes números, sin definir todavía.
- No hay +1 por compilación: el número solo cambia al cumplir el hito. Las compilaciones anteriores a la rama conservan su `0.x.y`, así se distinguen.
- Vive en `android/app/build.gradle.kts` (`versionName`); `versionCode` sigue saliendo de `pubspec.yaml`.

## Qué reemplaza
Hoy Shizuku da un solo servicio: `shell()` en `MainActivity.kt` (`sh -c` como uid 2000 → `{code,out,err}`), expuesto al Dart como el método
`shizuku` (`shizuku()` en `lib/claude.dart:861`). Lo usan `android_shell` (MCP), `install_apk` (`lib/claude.dart:~867`), `installBuiltApk`
(`lib/files.dart`) y PERMISO SHIZUKU (`lib/terminal.dart:~413`). **Truco para tocar poco:** el método de canal `shizuku` conserva su nombre y
firma, y por dentro elige backend (server propio → Shizuku). Ningún llamador en Dart cambia salvo la UI de estado.

## Diseño (todo medido en el spike salvo lo marcado)
1. **Server** Java (no Kotlin: en `app_process` no hay stdlib de Kotlin) en `android/app/src/main/java/com/adrip/pixel_launcher/shell/Server.java`,
   lanzado con `(CLASSPATH=<apk> setsid nohup app_process /system/bin --nice-name=pxshell …Server <puerto> >log 2>&1 </dev/null &); sleep 2`.
   Sobrevive a ADB y a la app, anda en modo avión, 7 ms info / 44 ms comando. No sobrevive al reinicio.
2. **Cliente ADB** `AdbBridge` (libadb-android 3.1.1 bajo Apache-2.0 + sun-security-android + conscrypt): `pair`, `connectTls`, clave/cert en
   `filesDir`. Solo para *lanzar* el server; los comandos van por el server, no por ADB.
3. **Emparejado una vez** por `PairService` (FGS `specialUse`, notificación con `RemoteInput`), atajo a Ajustes con
   `ACTION_APPLICATION_DEVELOPMENT_SETTINGS` + `:settings:fragment_args_key=toggle_adb_wireless`.
4. **Relanzar sin código** (`Auto.run`): con `WRITE_SECURE_SETTINGS` reenciende `adb_wifi_enabled`, `connectTls`, relanza (3,4 s medidos).
   El permiso se lo da el propio server una vez: `pm grant com.adrip.pixel_launcher android.permission.WRITE_SECURE_SETTINGS`.
5. **Instalar APK:** `install_apk`/`installBuiltApk` pasan a `cat <apk> | pm install -r -d -S <tamaño>` (o `cp` a `/data/local/tmp`): arregla el
   fallo actual de SELinux con rutas en `/sdcard` (medido también con Shizuku).

## Cambios al diseño del spike (seguridad)
El spike deja el token en `SharedPreferences` y lo pasa por argv. Para producción:
- **Token efímero por lanzamiento**, no persistente: el launcher genera uno nuevo cada vez que lanza el server y lo guarda en prefs privadas
  (`allowBackup=false`; hoy el manifest del launcher no lo declara: agregarlo). Se pasa al server por **variable de entorno**
  (`PXTOKEN=… app_process …`), no por argv (argv lo ve cualquier `ps` con permisos; el entorno solo el mismo uid/root). Comparar en tiempo constante.
- **Verificar el UID del cliente** además del token, y que sea el del launcher (se pasa por env `PXUID`). Dos opciones, a medir en este orden:
  1. `LocalServerSocket` (abstracto) + `LocalSocket.getPeerCredentials().getUid()` (SO_PEERCRED). **Hipótesis sin medir:** SELinux podría
     negar `connectto` de `untrusted_app` a un socket del dominio `shell`; el TCP loopback sí está medido OK, el socket unix no.
  2. Si (1) falla: seguir con TCP 127.0.0.1 y que el server busque el puerto origen del cliente en `/proc/net/tcp6` (columna uid, la llena el
     kernel, no se falsifica) y rechace si no es el UID del launcher. **Hipótesis sin medir:** que el shell pueda leer `/proc/net/tcp6` en Android 16.
- **Versión en `__info__`** (`versionCode` del APK): si el server vivo es de otro build, el launcher lo apaga (`__quit__`) y lanza el nuevo.
  Sin esto, tras actualizar el launcher queda corriendo código del APK viejo (el archivo reemplazado sigue mapeado).
- Log del server en `/data/local/tmp` con `chmod 600` y sin el token. Puerto aleatorio, máx. de conexiones y timeout de comando (hoy ilimitado).
- **APK de release** para el uso diario: hoy `release` firma con la clave debug (`android/app/build.gradle.kts`, TODO): definir un keystore propio
  antes (si no, reinstalar desde otra máquina exige desinstalar y se pierde el emparejado). Con debug `run-as` lee el token, pero solo lo
  invoca el shell, que ya es uid 2000; el riesgo real es otra app con el token, y eso lo cubren el UID y el token efímero.
- Herramienta `tools/s6.py` del proot deja de poder hablar con el server (otro UID): para pruebas, build debug con `PXUID` extra permitido.
  Nunca en release.

## Hitos (cada uno: `flutter analyze && flutter test`, commit chico, push)
| # | Hito | Archivos | Cómo se prueba |
|---|---|---|---|
| 0 ✅ | **Tree limpio**: resolver el bloqueo (abajo) | — | `git status` |
| 1 ✅ | `Server.java` con token+UID+versión, y `ShellClient` (Kotlin: conecta, manda, parsea `code/out/err`) | `android/.../shell/*` | test JVM del parser; server real con `app_process` desde `android_shell` |
| 2 ✅ | `AdbBridge`+`PairService`+`BootReceiver`+`Auto` portados; deps y repo JitPack en gradle; permisos en el manifest (`WRITE_SECURE_SETTINGS`, `ACCESS_NETWORK_STATE`, `POST_NOTIFICATIONS`, `RECEIVE_BOOT_COMPLETED`, `CHANGE_WIFI_MULTICAST_STATE`, `ACCESS_WIFI_STATE`) | `android/app/*` | build **con aviso al usuario**; relanzar sin código (3,4 s) |
| 3 ✍️ | `shell()` elige backend: server propio si vive, si no Shizuku; canal `shellStatus` (`{backend, serverAlive, paired, secureSettings}`) | `MainActivity.kt`, `lib/claude.dart` | `android_shell` por el server; matar el server → cae a Shizuku |
| 4 ✍️ | UI en SYS: estado + botón EMPAREJAR (abre Ajustes y arranca `PairService`) + ARRANCAR/PARAR; pedir `POST_NOTIFICATIONS` | `lib/pages.dart` (SYS), `lib/ui.dart` | a mano; `PixelTile`, sin diálogos Material, colores de `Px` |
| 5 ✍️ | `install_apk`/`installBuiltApk` por stdin/`/data/local/tmp`; PERMISO SHIZUKU → "procesos fantasma" por el server | `lib/claude.dart`, `lib/files.dart`, `lib/terminal.dart` | instalar un APK de `/sdcard/Download` |
| 6 ✅ | Medir reinicio / cambio de red / toggle (abajo) | `docs/shell-propio.md` | procedimiento abajo |
| 7 ✍️ | Sacar Shizuku: deps, provider, `<queries>`, proguard, `ensureShizuku`, listener de permiso, fallback de `shell()`. Canal `shizuku` → `shell` (error `no-shell`), Dart `shizuku()` → `runShell()`; `shizukuAlive`/`shizukuPermission` eliminados; `shellStatus.backend` ahora `server\|none`. Sin server: «andá a SYS > SHELL PROPIO». Las tools MCP (`android_shell`, `install_apk`) no cambian | varios | `flutter analyze && flutter test` OK; falta compilar e instalar (split-per-abi arm64) y probar `android_shell` por el server |

Las pruebas Dart de la UI/estado van en `test/` (ya hay `test/claude_test.dart`); lo nativo se prueba en el teléfono. Abrir apps sigue por `store.launch`
(este trabajo no abre apps salvo el atajo a Ajustes, que es un `Intent` de sistema, no una app del usuario).

## Sin medir (hay que medirlo; no se afirma nada)
- **(a) Reinicio real.** Procedimiento: build con el hito 2, abrir una vez, emparejar, verificar `s6`/server vivo, **reiniciar**; al volver (sin abrir la app)
  leer `filesDir/*.log` y `ps -A | grep pxshell`. Anotar: ¿llegó `BOOT_COMPLETED` (el spike vio que *sin reinicio* llega tras force-stop+abrir, 23 veces)?,
  ¿Android 16 permitió el FGS `specialUse` desde boot?, ¿había Wi-Fi a tiempo y cuántos reintentos de `connectTls`?, ¿volvió el server solo y en cuánto?
  Si el FGS desde boot se rechaza, el plan B es relanzar al primer abrir el launcher (es el launcher: se abre siempre tras el boot).
- **(b) Cambio de red Wi-Fi.** `dumpsys adb` muestra la autorización atada al BSSID del AP (medido). Falta: conectarse a otra red/AP y ver si `connectTls`
  pide código otra vez (`AdbPairingRequiredException`). Mientras el server esté vivo no importa; solo afecta al relanzar.
- **(c) ¿`adb_wifi_enabled` se apaga solo?** Instantánea de hoy (2026-12-12): vale `1`, server `pxshell`/`s6srv` vivo (pid 16247). Una foto no prueba nada:
  hace falta que `Auto`/el launcher registre el valor cada vez que abre y en los cambios de red. Por eso `Auto.run` ya lo reenciende si lo encuentra en 0.

## Hito 1: medido (2026-12-12, RedMagic NX779J, Android 16)
Archivos: `android/.../shell/Server.java`, `android/.../shell/ShellClient.kt`, test `android/app/src/test/kotlin/.../ShellClientTest.kt`
(+ `testImplementation junit` en `app/build.gradle.kts`). Nada de MainActivity ni manifest.
- **Socket unix: DESCARTADO.** `LocalServerSocket` abstracto del shell: `connect` da `EACCES` (Permission denied) desde el launcher (vía `run-as`) y desde
  Termux (app real). Shell→shell sí anda. O sea SELinux niega `connectto` al dominio `shell`; `getPeerCredentials` no llega a usarse.
- **TCP loopback + `/proc/net/tcp6`: ANDA.** El shell (uid 2000) puede leer `/proc/net/tcp6`; el server busca la fila con puerto local = puerto origen del cliente
  y remoto = el suyo, y toma la columna uid. Medido: cliente con uid del launcher (10609, vía `run-as`) → aceptado; otro app (el proot, uid 10612) y el propio
  shell → `uid no permitido`; token malo → `token invalido`. El server lee las dos líneas antes de responder (si no, el RST pisa la respuesta).
- Token por `PXTOKEN` (entorno; `/proc/<pid>/cmdline` queda sin token), comparación `MessageDigest.isEqual`. Log (`PXLOG`) creado por el server con `chmod 600`,
  sin el token. Máx. 16 conexiones, `PXTIMEOUT` s por comando (default 120; vencido → `code=124` + `[timeout N s]`), salida máx. 16 MB por flujo.
- `__info__` → `uid=2000 pid=.. uptime_s=.. versionCode=<PXVER> transport=tcp`; `__quit__` → `bye` y `halt`. El versionCode lo pasa el launcher por `PXVER`
  (en app_process no hay PackageManager cómodo). Probado: `ensureVersion("8")` contra un server `ver=7` lo apaga y llama a `relaunch`.
- Salida de 3 MB y 1,3 MB, 6 clientes en paralelo y exit codes OK. Parser: 8 tests JVM (compilados con kotlinc del gradle, no con gradle del proyecto) OK.
- **Límite de la prueba:** `run-as` corre en el dominio `runas_app`, no `untrusted_app`; el uid es el del launcher pero el contexto SELinux no es idéntico.
  El TCP desde un `untrusted_app` real sí quedó medido (el proot). La verificación final con el APK del launcher queda para el hito 3.
- Lanzamiento esperado (hito 2/3): `(PXTOKEN=.. PXUID=<uid launcher> PXVER=<versionCode> PXLOG=/data/local/tmp/pxshell.log CLASSPATH=<apk> setsid nohup
  app_process /system/bin --nice-name=pxshell com.adrip.pixel_launcher.shell.Server <puerto> >/dev/null 2>&1 </dev/null &); sleep 2`. El puerto lo elige el launcher.
- El server `s6srv` del spike no se tocó.

## Hito 2: hecho (2026-12-12)
Archivos: `android/app/src/main/java/com/adrip/pixel_launcher/shell/{AdbBridge,Auto,PairService,BootReceiver}.java` (portados de `Mgr/Auto/PairService/BootReceiver` del spike),
manifest (6 permisos + `PairService` + `BootReceiver` + `allowBackup=false`), gradle (libadb-android 3.1.1, sun-security-android 1.1, conscrypt 2.5.3, annotation; JitPack
solo para `com.github.MuntashirAkon.*`: `spake2-java` es otro grupo y sin el regex el build falla con "Could not find spake2-android").
- **Compila** (`flutter build apk --debug`, 55 s) e **instala**; `flutter analyze && flutter test` OK. Solo un aviso de API deprecada en `PairService`.
- **Seguridad respecto al spike:** `Auto.lanzar` genera token (32 bytes, hex) y puerto (libre en loopback, elegido por el launcher) NUEVOS en cada lanzamiento, los guarda en prefs `pxshell`
  (con `commit()` antes de lanzar) y pasa `PXTOKEN`/`PXUID`(= `Process.myUid()`)/`PXVER`(= versionCode)/`PXLOG=/data/local/tmp/pxshell.log` por entorno; nada de token en argv del server.
  Límite: el comando `sh -c` que va por ADB sí lleva el token en su línea de comandos los ~2 s que dura (solo lo ve uid 2000/root). `pkill -x pxshell` antes de lanzar evita servers huérfanos cuyo token se perdió (no toca `s6srv`).
- **Versión:** `Auto.run` = si no hay server → lanzar; si hay de otro versionCode → `ShellClient.ensureVersion(ver, relaunch=lanzar)`. API pública: `Auto.client(ctx)`, `Auto.run(ctx, why)` (bloquea: hilo aparte), `Auto.versionCode(ctx)`.
- Log del lado launcher: `filesDir/shell.log` (chmod 600). Clave ADB `filesDir/adb.key`/`adb.crt`.
- **SIN PROBAR en el teléfono:** emparejar y relanzar en ~3,4 s. El paquete es el mismo del launcher, pero la clave ADB es NUEVA (el spike tenía otro paquete), así que hace falta emparejar una vez
  y todavía no hay UI que arranque `PairService` (no es exportado, el shell no puede iniciarlo): se prueba con la UI del hito 4 (o un botón temporal en el hito 3).
  Tampoco pude verificar con `android_shell` el APK instalado (la tool devolvió `sh: null: inaccessible or not found`, probable server Shizuku caído tras reinstalar).
- `MethodChannel shizuku` y `shell()` de `MainActivity` siguen intactos (hito 3).

## Hito 3: escrito (2026-12-12), SIN COMPILAR NI PROBAR
`MainActivity.kt` + `lib/claude.dart`. `flutter analyze && flutter test` OK (eso no compila el Kotlin: falta un build, con aviso al usuario).
- `shellAuto(cmd)`: si `Auto.client(ctx)` existe, `exec` por el server; si falla la conexión, cae a Shizuku (`shell()` de antes, sin cambios). Sin ninguno → error `no-shizuku`
  (mismo código que antes, así el texto de `claude.dart` no cambia). El método `shizuku` conserva nombre y firma `{code,out,err}`.
- El protocolo del server es de una línea: un comando con `\n` va como `eval "$(echo <base64> | base64 -d)"` (equivale a `sh -c`). Sin probar con comandos multilínea reales.
- Canales nuevos: `shellStatus` → `{backend: server|shizuku|none, serverAlive, paired (filesDir/adb.key), secureSettings}`; `shellPair` → `startForegroundService(PairService, mode=pair)`
  (null = ok); `shellStart` → `Auto.run(ctx,"canal")` en hilo, bool. Dart: `shellStatus()`, `shellPair()`, `shellStart()`. Sin UI hasta el hito 4.
- `android_shell` mostró hoy `sh: null` tras reinstalar, pero un rato después Shizuku anda (uid 2000, `shizuku_server` y `s6srv` vivos): fue pasajero.
- Falta probar: emparejar (`shellPair` + notificación), `shellStart`, `android_shell` por el server, `__quit__` → cae a Shizuku.

## Hito 4: escrito (2026-12-12), SIN COMPILAR NI PROBAR
`lib/pages.dart` (`ShellPanel`, debajo de "Copiar datos de uso" en SYS), `lib/claude.dart`, `MainActivity.kt`. `flutter analyze && flutter test` OK (no compila el Kotlin).
- Panel SHELL PROPIO: líneas Backend / Server vivo / Emparejado / WRITE_SECURE_SETTINGS (acento si sí, `dimText` si no) y tiles `PixelTile`: EMPAREJAR, ARRANCAR/Reiniciar server
  (solo si hay clave ADB), PARAR server (solo si vive). Se refresca al volver a la app (`didChangeAppLifecycleState`).
- EMPAREJAR: `notifPermission()` → `shellPair()` (PairService espera el diálogo) → `shellSettings()` (Ajustes con `toggle_adb_wireless`). El usuario toca "Vincular con código" y escribe el código en la notificación.
- Canales nuevos: `shellSettings` (`ACTION_APPLICATION_DEVELOPMENT_SETTINGS` + `:settings:fragment_args_key`), `shellStop` (`Auto.client().quit()` = `__quit__`), `notifPermission` (request code 7).
- Falta (con aviso al usuario, build): compilar, emparejar, ARRANCAR, y cerrar las pruebas del hito 3: `android_shell` por el server; PARAR/matar el server → cae a Shizuku.

## Hito 5: escrito (2026-12-12), SIN PROBAR EN EL TELÉFONO
`lib/claude.dart`, `lib/files.dart`, `lib/terminal.dart`. `flutter analyze && flutter test` OK.
- `installCmd(path)` (claude.dart): `f='<ruta>'; s=$(stat -c %s "$f") || exit 1; setsid nohup sh -c 'cat "$0" | pm install -r -d -S "$1"' "$f" "$s" > /data/local/tmp/pixel-install.log 2>&1 &`.
  El shell lee la ruta con `cat` y `pm` recibe los bytes por stdin: el sistema no abre `/sdcard` (fallo de SELinux). Desacoplado porque instalar el launcher mata la app.
- `install_apk` (MCP) usa `installCmd`. `installBuiltApk` (recuadro ▣ del chat) ya no usa `am start VIEW file://`: instala con `installCmd`, espera 6 s, lee el log y lo dice;
  si el comando falla, abre Descargas como antes.
- TERMINAL > pasos: PERMISO SHIZUKU pasó a **PROCESOS FANTASMA**: exige `backend == server` en `shellStatus()` (si no, manda a SYS > SHELL PROPIO) y corre los `settings put`/`device_config` por `shizuku()` (= server).
  Ya no llama a `shizukuPermission`.
- **Compila** (`flutter build apk --debug`, 85 s, con el Kotlin de los hitos 3–5; no se instaló). Falta: instalarlo y probar emparejar, ARRANCAR, `android_shell` por el server e instalar un APK de `/sdcard/Download` (con aviso).

## Bloqueo (resuelto en el hito 0; historia)
El working tree tiene cambios sin commitear de otras sesiones en **todos** los archivos que este trabajo tiene que editar: `MainActivity.kt`,
`AndroidManifest.xml`, `android/app/build.gradle.kts`, `lib/claude.dart`, `lib/files.dart`, `lib/terminal.dart`, `lib/pages.dart`, `lib/ui.dart` y
`docs/features.md`. Se pidió no tocarlos, así que no se editó ninguno (y `git pull --rebase` no se puede correr con el tree sucio; `origin/main` no
tiene commits nuevos, así que no hacía falta). Los hitos 1–2 podrían empezar en archivos nuevos, pero no se compilan ni se prueban sin gradle de
todo el proyecto, y no se compila sin avisar. Cuando esas sesiones commitseen, se arranca por el hito 1. Falta además actualizar el estado en
`docs/features.md` (fila "Independizarse de Shizuku y de Termux"): se hace en el hito 0/1, cuando el archivo esté limpio.

## Hito 6: PENDIENTE DE MEDIR (2026-12-12) — nada medido todavía
No se instaló el APK (instalarlo cierra el launcher y la sesión de Claude; el usuario eligió instalar él). Solo hay procedimiento, **ningún resultado**.
APK listo: `build/app/outputs/flutter-apk/app-debug.apk` (hito 5, compilado 04:42). Sin `adb` en el teléfono: usar `android_shell` / Terminal.
**0. Cerrar pruebas de los hitos 3–5** (anotar OK/falla de cada una):
1. Instalar el APK. SYS > SHELL PROPIO > EMPAREJAR (notificación "Vincular con código", escribir el código).
2. ARRANCAR; `android_shell id` debe dar `uid=2000` y el panel `Backend: server`.
3. PARAR → `android_shell id` debe seguir andando (cae a Shizuku, panel `Backend: shizuku`).
4. Instalar un APK de `/sdcard/Download` (nuevo `installCmd`); leer `/data/local/tmp/pixel-install.log`.
**(a) Reinicio:** con server vivo, `date +%s; settings get global adb_wifi_enabled`, reiniciar, y SIN abrir la app esperar ~60 s; después (desde Terminal/Shizuku o adb)
`ps -A | grep pxshell`, `cat /data/data/com.adrip.pixel_launcher/files/shell.log` (o `run-as`), `cat /data/local/tmp/pxshell.log`, `logcat -d | grep -iE "BootReceiver|PairService|pixel_launcher"`.
Anotar: ¿`BOOT_COMPLETED`?, ¿FGS `specialUse` aceptado o `ForegroundServiceStartNotAllowedException`?, ¿Wi-Fi a tiempo, reintentos de `connectTls`?, ¿server vuelto solo y a los cuántos s?
Repetir abriendo el launcher (plan B si el FGS se rechazó). **(b) Red:** con server muerto (PARAR) y emparejado, cambiar a otro Wi-Fi/AP, ARRANCAR, ver si pide código (`AdbPairingRequiredException` en `shell.log`).
**(c) Toggle:** anotar `settings get global adb_wifi_enabled` antes/después de reinicio, cambio de red y modo avión; ver en `shell.log` si `Auto.run` lo reencendió.
- **(a) Reportado por el usuario (2026-12-12, sin logs):** apagó y prendió el teléfono, abrió Termux (no el launcher) y "el puente funcionó sin Shizuku". `uptime` confirmó reinicio reciente (2 min).
  NO verificado por mí: `android_shell` respondió "Shizuku no está corriendo" justo después, y no pude leer `shell.log`/`pxshell.log` desde el proot (uid 10612). Faltan: `BOOT_COMPLETED`, FGS desde boot, reintentos de `connectTls`, tiempo hasta que vuelve el server, y (b) y (c).
- **(a)/(c) Observado por el usuario tras reiniciar (captura 02:33, SYS recién abierto el launcher):** Backend none, Server vivo no, Emparejado sí, WRITE_SECURE_SETTINGS **no**. La depuración inalámbrica
  estaba APAGADA tras el reinicio y eso bloqueaba el arranque del server; al activarla a mano, el intento de arranque que estaba pendiente **sí corrió** y el server quedó vivo.
  Conclusión (observada, sin logs): el reinicio apaga `adb_wifi_enabled` y, sin `WRITE_SECURE_SETTINGS` (el launcher no lo tiene: se lo daba el server, que murió), el launcher no puede reencenderlo solo;
  hay que activar la depuración inalámbrica a mano tras cada reinicio. Pendiente decidir: que el launcher pida/otorgue `WRITE_SECURE_SETTINGS` cuando el server esté vivo (`pm grant`) para poder reencender el toggle.
- **WRITE_SECURE_SETTINGS (2026-12-12):** `pm grant com.adrip.pixel_launcher android.permission.WRITE_SECURE_SETTINGS` por el server propio: `granted=true` (medido). El usuario reporta que "todo funcionó bien" (sin detalle: no verificado si el panel pasó a `sí` ni si sobrevive a un reinicio).
  Falta medir: tras reiniciar, ¿el permiso sigue y el launcher reenciende solo la depuración inalámbrica y arranca el server?

### Hito 6: MEDIDO desde `files/shell.log` (2026-12-12, vía `run-as` por el server propio; reinicio ≈02:51, `uptime` 6 min a las 02:57)
- **(a) `BOOT_COMPLETED` NO llegó:** `shell.log` (41 líneas, todo el día) no tiene ni una línea `BOOT recibido` ni `BOOT no pudo iniciar…`, y `PairService` no arrancó en el boot. Como `Auto.log` es lo primero que hace el receiver,
  el receiver no se ejecutó (o se bloqueó antes: probable "inicio automático" del OEM RedMagic/Nubia; la causa exacta NO está medida). `logcat` ya no tenía rastro del boot. Estado del paquete: `stopped=false`.
  Al no llegar el broadcast, no se pudo medir FGS `specialUse` desde boot ni los reintentos de `connectTls` en boot. **Plan B vigente:** relanzar al abrir el launcher. Hoy NO existe: `shellStart` solo se llama desde el botón ARRANCAR.
- **(c) `adb_wifi_enabled` vuelve a 0 tras el reinicio** (02:52:09 y 02:45:27: `inicio adb_wifi_enabled=0`). No se midió que se apague solo con el teléfono encendido (falta registrar en cambios de red).
- **`WRITE_SECURE_SETTINGS` sobrevive al reinicio y resuelve el toggle:** sin el permiso (02:33:54) `put adb_wifi_enabled=1` falló con `SecurityException` y `connectTls` reintentó 7 veces ~80 s hasta que el usuario lo activó a mano (TOTAL 80596 ms);
  con el permiso (02:52:09, tras reiniciar) `put -> true`, `connectTls=true` a los 2,9 s y server vivo en **5,0 s** (TOTAL 5047 ms), sin tocar nada más que ARRANCAR.
- Sin Wi-Fi caído en ninguna medición (`wifi=true` siempre): (b) cambio de red sigue sin medir.
- **Plan B escrito y compilado, SIN PROBAR:** `MainActivity.onCreate` lanza `Auto.run(ctx,"abrir")` en un hilo, una vez por proceso, si existe `filesDir/adb.key`. APK: Descargas/`pixel-launcher-hito6-arm64.apk`.
  Prueba: reiniciar, abrir el launcher SIN tocar ARRANCAR, y leer en `shell.log` `AUTO[abrir] … TOTAL … ms` y si el server quedó vivo.
- **Plan B MEDIDO (2026-12-12, `shell.log`, reinicio ≈03:12, `uptime` 3 min a las 03:16):** al abrir el launcher tras el reinicio, sin tocar nada: `AUTO[abrir] inicio adb_wifi_enabled=0 … wifi=true` → `put adb_wifi_enabled=1 -> true` →
  `connectTls=true (+7370 ms)` → `lanzado … ver=2002` → `server ok=true TOTAL 9496 ms`. Captura de SYS: Backend server, Server vivo sí, Emparejado sí, WRITE_SECURE_SETTINGS sí.
  Sin pedir código, con un solo `connectTls` (sin reintentos). Otra vez ninguna línea `BOOT recibido` (2 reinicios medidos sin `BOOT_COMPLETED`). Una apertura con el server ya vivo (03:11:45): `vivo y al día (+18 ms)`.
  Queda sin medir: (b) cambio de Wi-Fi/AP y que `adb_wifi_enabled` se apague solo sin reiniciar.

## Hito 7: Shizuku fuera (2026-12-12, escrito; analyze+test OK, sin compilar ni probar en el teléfono)
- Eliminado: deps `dev.rikka.shizuku`, `ShizukuProvider`, `<package moe.shizuku.privileged.api>`, `proguard-rules.pro` (solo tenía la regla de Shizuku y no estaba referenciado), `newProcess` por reflexión, `shell()` de Shizuku, `ensureShizuku` y su aviso en `connectOrStart`.
- `shellAuto` solo usa el server propio; errores `NoShell` con el texto «andá a SYS > SHELL PROPIO». `android_shell` e `install_apk` muestran ese mensaje si no hay server.
- Pendiente: compilar, instalar, probar `android_shell`/`install_apk` por el server; y las 2 mediciones de red del hito 6 (cambio de Wi-Fi/AP, toggle sin reiniciar).
- **Compilado (2026-12-12):** `app-arm64-v8a-debug.apk` (606 MB) copiado a `/sdcard/Download/pixel-launcher-hito7.apk`. Instalación y prueba de `android_shell` por el server: pendientes del usuario.
- **`install_apk` / `installBuiltApk` (`installCmd`): DEJADO DE LADO.** El usuario indica que el flujo de instalar APK no está funcionando bien; no se prueba ni se arregla ahora, se retoma después. Ya no hay fallback a Shizuku. Ver el log `/data/local/tmp/pixel-install.log` y la falla de SELinux con rutas en `/sdcard` (copiar a `/data/local/tmp`).

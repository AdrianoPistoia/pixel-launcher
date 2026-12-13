# Alfa 2: dejar Termux y proot (rama `pc/alfa2`)
Opciones y costo/beneficio: `docs/termux-opciones.html`. Se descarta la opción B (proot propio). Plan: C (claude sin Debian) + D (shell propio como entorno).

## S1/C medido (2026-12-12): claude corre SIN proot, por el shell propio
- El binario de Claude Code (`~/.local/share/claude/versions/2.1.331`, 397 MB) es **ELF glibc dinámico** (necesita `ld-linux-aarch64.so.1`, libc, libm, libdl, libpthread, librt: ~2,7 MB). En bionic puro no arranca.
- Prueba: copiar esos 6 `.so` + `claude` a `/data/local/tmp/s1` y, como uid 2000 (server propio): `./ld-linux-aarch64.so.1 --library-path . ./claude --version` → `2.1.331 (Claude Code)`, code 0.
- `claude -p "decí hola"` con `HOME` en un dir propio: arranca en 0,48 s y responde `Not logged in · Please run /login`. O sea ejecuta de verdad y llega hasta la autenticación.
- Por qué anda: el dominio `shell` puede ejecutar archivos de `/data/local/tmp` (no aplica W^X de las apps) y el loader glibc se invoca explícito, sin proot.
- NO medido: login (OAuth Pro/Max) y red/DNS sin `/etc/resolv.conf`; una sesión `-p` completa con stream-json; herramientas (bash, git, rg); sobrevivir con pantalla apagada; reemplazar `bridge.js`.
- Sobras de la prueba: `/sdcard/Download/s1` (397 MB) y `/data/local/tmp/s1`.

## Siguiente
1. Login: ¿`claude /login` o copiar credenciales? ¿Anda la red/DNS?
2. Sesión `-p` completa con stream-json desde el server (reemplaza `bridge.js`).
3. bash/git/rg: binarios estáticos o toybox del sistema.
4. Cómo distribuir los ~400 MB (descarga en el primer uso, no en el APK).

## Repo/app aparte: terminal sin launcher (propuesta)
Para quien conserva su launcher. El server de shell (Java + ShellClient.kt) ya es independiente; terminal/claude/files/tts importan tabs, projects, apps, utilities y views y hay que desacoplarlos. Camino recomendado: paquete compartido `pixel_core` y dos apps; alternativa barata: flavor con otro applicationId en este repo. Riesgo: el emparejado del server es por app. Detalle en `docs/termux-opciones.html` §8.

## S2 medido (2026-12-13): red desde claude sin proot — NO anda todavía
- El shell propio sí tiene red: `ping api.anthropic.com` resuelve (160.79.104.10) y responde; existen `curl`, `nc`, `toybox` en /system/bin.
- `claude -p "hola"` con `ANTHROPIC_API_KEY` falso se cuelga sin imprimir nada (timeout 15-40 s, stdin cerrado). Pasa también con `ANTHROPIC_BASE_URL=http://127.0.0.1:1` y con `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, así que no está confirmado que sea DNS (glibc no tiene `/etc/resolv.conf`; bionic lo resuelve por netd).
- Hipótesis a probar: (a) resolución glibc sin resolv.conf, (b) claude espera algo del entorno (TTY, /tmp, TMPDIR, SSL certs). Pruebas: `TMPDIR` propio, `SSL_CERT_FILE` con los CA de Android, `strace` si existe, y un proxy HTTP CONNECT en el server (resuelve con el resolver de Android; claude respeta `HTTPS_PROXY`).

### S2b: causa confirmada y arreglo escrito (2026-12-13)
- Con `HTTPS_PROXY=http://127.0.0.1:<puerto>` numérico, claude manda `CONNECT api.anthropic.com:443`: el cuelgue era DNS (glibc sin `/etc/resolv.conf`). El proceso es Bun, sin sockets abiertos mientras espera.
- Arreglo: `Server.java` abre un proxy HTTP CONNECT en loopback (solo acepta el uid del shell), resuelve con el resolver de Android, y exporta `HTTPS_PROXY`/`HTTP_PROXY` a todo comando que corre por el server. El puerto sale en `__info__` (`proxy=`).
- Compilado, SIN probar: el server corre desde el APK instalado, hay que instalarlo y reiniciar el server para medir `claude -p` con API key falsa (esperado: error 401 en vez de colgarse).

## Login de claude sin pantalla de shell (diseño, 2026-12-13)
Medido: `claude auth login` existe (`--claudeai` por defecto, `--console`, `--sso`, `--email`), no abre TUI y sin red imprime:
`Opening browser to sign in…` / `If the browser didn't open, visit:` / `https://claude.ai/oauth/authorize?...` / `Paste code here if prompted >` (espera el código por stdin). Además existe `claude auth status` y `claude setup-token` (token largo, requiere suscripción).

Flujo propuesto, todo desde un botón LOGIN y un diálogo del launcher (el server actual alcanza: comandos de una sola vuelta, sin streaming):
1. `mkfifo $H/login.in; claude auth login < $H/login.in > $H/login.log 2>&1 &` con `HOME` persistente (`/data/local/tmp/pixel-home`) y el proxy del server para el intercambio del token.
2. El launcher lee `login.log` cada ~500 ms hasta ver la línea `https://claude.ai/oauth/...` y la abre con un Intent en el navegador del teléfono.
3. Si el navegador vuelve solo con el código (callback), `claude auth status` pasa a logueado: el diálogo se cierra. Si pide código, el diálogo ofrece pegarlo: `echo <código> > $H/login.in`.
4. Se confirma con `claude auth status`; las credenciales quedan en `$HOME/.claude/`. LOGOUT = `claude auth logout`.
Por medir: si el redirect del navegador llega a un puerto local o solo da código para pegar, y el tiempo del intercambio con el proxy (necesita el server reiniciado con el APK nuevo).

## S3 medido (2026-12-13): login y sesión completa SIN proot ni Termux
- Con el server reiniciado (proxy CONNECT): `claude -p` con API key falsa responde `Invalid API key` en 12 s (antes se colgaba).
- Login por el flujo de arriba: `tail -f in.txt | claude auth login > login.log` (mkfifo da Permission denied en /data/local/tmp; `tail -f` de un archivo sirve de stdin). El navegador del teléfono NO vuelve solo: muestra un código `<code>#<state>` que se pega en `in.txt`. Tras eso `claude auth status` → `loggedIn: true`, claude.ai, vence en ~4 semanas.
- `claude -p "…" --output-format stream-json --verbose`: init, respuesta "hola", rate_limit_event y result en 8 s, con tools y plugins cargados. Es lo que hoy hace `bridge.js`.
- Con `$HOME` en /data/local/tmp/s1/h (por ahora). Falta: HOME definitivo, ejecutar desde el launcher en vez de a mano, `--input-format stream-json` interactivo, bash/git/rg, persistencia tras reinicio, pantalla apagada.

## S4 medido (2026-12-13): ubicación definitiva `/data/local/tmp/pixel`
- Layout: `pixel/lib` (claude + loader y 5 libs glibc), `pixel/bin` (bash/git/rg, pendiente), `pixel/home` (HOME: `.claude`, credenciales).
- Con `HOME=/data/local/tmp/pixel/home`: `claude --version` → 2.1.331 y `auth status` → loggedIn true (credenciales copiadas de la prueba S1; se borró `/data/local/tmp/s1` y `/sdcard/Download/s1`).
- Dueño `shell:shell` fuera de `/data/user/0/<app>`: limpiar datos de la app no lo toca (por diseño de Android; no se probó a mano para no romper el server). Reinicio del teléfono: pendiente de pedir al usuario (paso 8).
- Ojo: el espacio libre en /data es ~84 GB; el binario ocupa 397 MB.

## S5 medido (2026-12-13): descarga de primer uso
- `curl` de Android (BoringSSL) en el shell propio baja de `https://downloads.claude.ai/claude-code-releases/<ver>/linux-arm64/claude`; `<ver>` sale de `.../latest` y el sha256 de `.../<ver>/manifest.json` (plataforma `linux-arm64`, glibc; también hay `linux-arm64-musl`).
- 2.1.346: 327 739 136 bytes en 24 s (~14 MB/s), sha256 `da5e5a2b…9efb` igual al manifest; con las libs glibc de 2.1.331 corre (`--version` → 2.1.346).
- En el teléfono no hay `ar` ni `xz`: el `.deb` de libc6 (2,4 MB, `deb.debian.org/.../glibc/`) se extrae en Dart con el paquete `archive` (excepción a "paquetes nuevos solo si hace falta": no hay decodificador xz en Flutter ni en el shell). Probado en `test/install_test.dart` con libc6 2.41-12+deb13u5.
- `lib/install.dart` (`Installer`) orquesta todo: libs → copia al shell por la carpeta externa de la app → claude por curl en segundo plano con progreso (tamaño del archivo) → sha256 → `claude.version`. Botón "INSTALAR CLAUDE (SIN TERMUX)" en los pasos de TERMINAL.
- SIN probar en el teléfono: hace falta APK nuevo (se compila con varios cambios juntos). Duda abierta: que las libs glibc 2.41 de Debian 13 sirvan igual que las 2.36 de la prueba.

## S6 (2026-12-13): modo stream en el server propio
- `Server.java`: nuevo comando `__stream__ <cmd>`. La conexión queda abierta: bytes del cliente = stdin; `shutdownOutput` cierra stdin; el server contesta tramas `O<len>\n`+bytes (stdout), `E<len>\n`+bytes (stderr) y `X<code>\n` al final. Sin timeout; si el cliente corta, mata el proceso. Mismo `HTTPS_PROXY` que los comandos de un tiro.
- `ShellClient.stream(cmd)` devuelve un `ShellStream` (`write`, `closeStdin`, `next`, `close`); `readFrame` es testeable sin Android.
- Test JVM: 12 tests en `ShellClientTest` (4 nuevos de tramas), todos pasan (`./gradlew :app:testDebugUnitTest`, sin `--offline`: necesita bajar junit).
- SIN medir en vivo: `Server.java` corre desde el APK instalado, hace falta APK nuevo + reiniciar el server.

## S7 (2026-12-13): Bridge contra el server propio (paso 5)
- `lib/engine.dart` es el port a Dart de `termux/bridge.js`: mismos mensajes `{op: …}` (sessions, hello, open, send, stop, rename, delete, close, file, git), así `Bridge` casi no cambió. Lanza claude con `streamOpen` (MainActivity → `ShellClient.stream`) y recibe las tramas como `chan.invokeMethod("stream", …)`.
- `Bridge._connect` usa el engine si el server propio está andando y `claude --version` responde desde `$pixelRoot`; si no, cae al puente de Termux (se saca en el paso 9).
- Cambios de comportamiento: (a) registro de sesiones en SharedPreferences (`engine_sessions`), no en `sessions.json`; (b) cwd `/root/...` de Debian se mapea a `$pixelRoot/root/...`, las sesiones viejas no tienen transcript acá; (c) SIN hook `guard.js` (necesitaba node, que no existe): lecturas con `--allowedTools Read Glob Grep LS` y push forzado negado con `--disallowedTools`; (d) solo la skill start-from-project-session en el plugin (build-apk era de Termux); (e) `NO_PROXY=127.0.0.1` para que claude llegue al MCP del launcher (puerto 8766, medido: el shell lo alcanza, 401 sin token).
- Pendiente de medir en vivo (necesita APK + server reiniciado): sesión completa con `send`, permisos por el MCP, adjuntos, `--resume`, DETENER (control_request interrupt), stderr (hoy se descarta).

## S8 (2026-12-13): LOGIN/LOGOUT desde el launcher (paso 6)
- `lib/login.dart`: `claudeLogin` arranca `tail -f in.txt | claude auth login > login.log` por el server, espera la URL (medido: aparece en <6 s), la abre con un Intent VIEW, pide el código con `askText` y lo agrega a `in.txt`; confirma con `claude auth status` (hasta 30 s). `claudeLogout` = `claude auth logout`. Botones en los pasos de TERMINAL.
- Medido: al matar el `tail`, `claude auth login` queda vivo; hay que matar también `lib/claude auth login`. Y `pkill -f PATRON` dentro de `sh -c` se mata a sí mismo (el sh contiene el patrón): usar `[t]ail`, `[l]ib/…`.
- El flujo completo (pegar código → loggedIn) ya se midió a mano en S3; desde la UI queda por probar con el APK.

## S9 (2026-12-13): bash, ripgrep y git (paso 7)
- Sin shell POSIX propio la tool Bash de claude falla: "No suitable shell found. Claude CLI requires a Posix shell environment" (`$SHELL=/bin/sh` no alcanza). Con `SHELL=$pixelRoot/bin/bash` responde `echo`, `uname -m` → aarch64 y `rg --version` por la tool Bash.
- bash estático (robxu9/bash-static 5.2.015, musl aarch64, 2,4 MB, sha256 `8877ad33…54ca`) y ripgrep 16.0.0 musl (tar.gz, binario 4,4 MB, sha256 del tar `374f1886…0110`): bajan por `curl` del sistema desde GitHub. Los instala `Installer._tools`; `claudeCmd` ahora arranca con `env HOME=… SHELL=… PATH=… NO_PROXY=…` (sirve con `exec`, así matar el sh mata a claude).
- toybox del sistema (210 comandos: find, grep, sed, awk, tar, curl, …) ya cubre lo básico; no hay jq/node/python.
- **git: PENDIENTE.** No hay binario estático arm64 oficial. Opciones: (a) git de Debian con el loader glibc + wrapper (libcurl arrastra ~15 libs para HTTPS); (b) git de Alpine (apk = tar.gz, musl dinámico, también muchas libs); (c) dejar git como parte del módulo opcional de Termux. Mientras tanto, claude sin git no puede commitear/pushear desde el teléfono.

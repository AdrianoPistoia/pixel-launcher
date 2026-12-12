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

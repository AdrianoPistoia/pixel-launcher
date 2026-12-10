# Spike: reemplazar Termux dentro del launcher

## Para qué usamos Termux hoy
Termux es el **motor** de la pestaña TERMINAL: `RUN_COMMAND` (`MainActivity.kt`, método `termux`) le manda
`bash` con argumentos; `termux/setup.sh` instala `proot-distro` + Debian + node + git + Claude Code (y con
`--toolchain`, JDK, Android SDK, Flutter); `termux/start.sh` levanta `bridge.js` dentro de Debian, que lanza
`claude -p` (stream-json). Requiere `allow-external-apps=true` en `~/.termux/termux.properties`.
Lo que necesitamos de verdad: **un userland Linux (glibc, arm64) donde corran node, git, claude y el toolchain,
con procesos largos que sobrevivan en segundo plano.** Termux por sí solo ni siquiera corre Claude Code
(es bionic): por eso el Debian en proot.

## Restricciones de Android que condicionan todo
- **W^X (Android 10+)**: una app con `targetSdk ≥ 29` no puede `exec()` archivos de su propio directorio de datos.
  Termux se queda en **targetSdk 28** para eludirlo (verificado en este equipo: Termux 0.118.3, `targetSdk=28`)
  y lo documenta como temporal. El launcher usa `flutter.targetSdkVersion` (36): **no podemos ejecutar binarios
  descargados** como hace Termux. [Termux y Android 10](https://github.com/termux/termux-packages/wiki/Termux-and-Android-10).
- Lo que sí se puede ejecutar: binarios **empaquetados en el APK** como librerías nativas (`jniLibs/arm64-v8a/lib*.so`,
  quedan en `nativeLibraryDir`). Truco conocido: ejecutar el resto vía `/system/bin/linker64 <ruta>`
  (lo que hace `termux-exec`). *Hipótesis: hay que confirmarla en Android 16 con targetSdk 36 (S1).*
- **Prefijo fijo**: los paquetes de Termux están compilados para `/data/data/com.termux/files/usr`; con otro
  nombre de paquete hay que recompilarlos (termux-packages acepta `TERMUX_APP__PACKAGE_NAME`). Para nosotros no
  aplica si usamos solo un rootfs Debian, donde las rutas son internas de proot.
- **Procesos fantasma (Android 12+)**: matan procesos hijos en segundo plano; hoy se apaga con Shizuku
  (`settings put …`). Sin Termux seguimos necesitando ese permiso (ver spike `shizuku/`) y un servicio en
  primer plano (`KeepAlive` ya existe).
- Licencias: `termux-app` es GPLv3 (copiarlo contagia el launcher); `proot` es GPL-2.0; el rootfs de Debian y
  `claude` tienen las suyas. Revisar antes de empaquetar.

## Caminos
| | Idea | Pros | Contras |
|---|---|---|---|
| **A. Seguir con Termux** | Lo de hoy. | Anda. | Dos apps, permiso `RUN_COMMAND`, `allow-external-apps`, F-Droid, fricción de instalación. |
| **B. proot propio en el launcher** | Empaquetar `proot` (+ `loader`) como `libproot.so` en `jniLibs`; bajar el rootfs de Debian arm64 a `files/`; ejecutar todo con `proot -r <rootfs> …` vía `ProcessBuilder`. Un `Service` en primer plano mantiene vivo el puente. | Una sola app; es lo que ya usamos (proot-distro es un wrapper de proot); sin terminal completa. | Compilar proot para arm64 con el NDK (o sacarlo de Termux: GPL); confirmar W^X (S1/S2); rootfs de ~150–300 MB a bajar; ptrace bajo SELinux de Android 16. |
| **C. Terminal embebida (termux-app `terminal-emulator`)** | B + usar la vista de terminal de Termux. | Terminal real, lo hace Termux. | GPLv3; no la necesitamos: ya tenemos UI propia sobre `stream-json`. |
| **D. Sin Linux: Claude por API** | El launcher habla directo con la API de Claude, sin Claude Code. | Sin proot, sin 300 MB. | Perdemos Claude Code (herramientas, sesiones, MCP, login Pro/Max). Fuera del objetivo. |

## Spikes (en orden)
- **S1 — ¿Corre un binario desde `nativeLibraryDir` con targetSdk 36?** Meter un binario de prueba como
  `libhello.so`, `ProcessBuilder(nativeLibraryDir/libhello.so)`. Éxito: imprime. Después `linker64` con otro
  binario copiado a `files/`. Define si B es viable.
- **S2 — ¿Corre proot?** Compilar/obtener `proot` arm64 + `loader`, empaquetarlos como `.so`, y correr
  `proot -r <mini-rootfs> /bin/echo hola` desde la app. Ver errores de SELinux (`logcat`/`avc`).
- **S3 — Rootfs de Debian.** Descargar y descomprimir (`tar`/`xz` desde Dart o Kotlin, ya que no hay `tar`
  fuera de proot), correr `node --version`, `claude --version`. Medir tamaño y tiempo de instalación.
- **S4 — Vida en segundo plano.** `bridge.js` bajo proot dentro de un servicio en primer plano: ¿sobrevive con la
  pantalla apagada y a los procesos fantasma? Con y sin el ajuste de Shizuku.
- **S5 — Migración.** Mover `setup.sh`/`start.sh` a "instalar rootfs + arrancar puente" desde el launcher y
  mantener TCP 8765 / MCP 8766 igual (el resto de la app no cambia).
- **S6 — Toolchain Flutter.** ¿Compila el APK debug (hoy solo arm64 debug) en este proot igual que en Termux?

## Decisión provisoria
Apuntar a **B**. Todo depende de S1 y S2 (W^X + proot bajo SELinux en Android 16): si fallan, B no existe y
nos quedamos en **A**. Hasta entonces, Termux sigue siendo el motor.

## Estado
Solo investigación. Este mismo teléfono ya corre Debian en proot dentro de Termux, así que S3/S6 se pueden
adelantar *ahí* para medir tamaños y tiempos antes de tocar el launcher.

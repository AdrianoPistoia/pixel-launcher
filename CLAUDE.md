# Pixel Launcher

Launcher Android en Flutter con estética pixel-art. El usuario escribe en español rioplatense; respondé igual.

- TrinketOS (ismslv/trinketos) es closed-source: usalo solo como referencia de features. No copies sus assets, sprites, textos ni nombres.
- Roadmap y estado: `docs/features.md`. Cuando implementes una feature, actualizá su estado ahí.
- Todo lo visual sale de `Px` (`lib/ui.dart`). No hardcodees colores ni fuentes en otros archivos.
- `Px` tiene dos estilos (pixel y G.U., `Px.style`): sus colores y fuentes son getters, no `const`, así que no van en expresiones `const`. Tamaños de letra pensados para VT323: `Px.sz(n)`.
- Abrir apps siempre con `store.launch(pkg)` (registra el uso que alimenta Terminal, Consola y Órbita), nunca `InstalledApps.startApp` directo.
- Tipos de pestaña en `tabKinds` (`lib/tabs.dart`); todas las pestañas del usuario son borrables, solo SYS y "+" son fijas.
- Diálogos: `showPixelMenu` / `askText` / `showPixelDialog` de `ui.dart`, nunca diálogos Material crudos.
- Utilidades de pestañas: entradas del mapa `utilities`; el estado vive en su config (JSON), no en un State, porque `PageView` destruye las páginas que no se ven. Cada una guarda `slot` (0–3, grilla 2×2) y `size` (`1x1`, `2x1`, `1x2`, `2x2`); cambiá posiciones solo con `moveTo`/`fits` de `tabs.dart`.
- Atajos de gamepad globales (como L1/R1) van en `HardwareKeyboard`, no en `Shortcuts`: al cambiar de pestaña se destruye el widget con foco.
- Botones del mando por función, nunca `gameButtonA` directo: `padKey`/`padLabel`/`isOk` de `lib/pad.dart` (el layout Xbox/Nintendo/PlayStation se elige en SYS). Lo que tenga long-press se abre también con el botón de menú (`MenuIntent`).
- Al probar teclas con `adb shell input keyevent`: si Android está en modo táctil se pierden; mandá antes una flecha del D-pad.
- Todo lo clickeable es un `PixelTile`, así anda con D-pad/gamepad. Nada de ripples Material ni bordes redondeados.
- Para verificar: `flutter analyze && flutter test`. Para probar en el emulador: `.\dev.ps1 emu`, después `.\dev.ps1 run`. Para sacar captura: `adb exec-out screencap -p` desde Bash.
- Paquetes nuevos: solo si Flutter puro no alcanza. Si hace falta código nativo, va en `MainActivity.kt` con un MethodChannel (referencia: FLauncher/LtvLauncher).

## Git: se trabaja desde la PC y desde el teléfono (pestaña TERMINAL)

El repo de verdad es GitHub (`AdrianoPistoia/pixel-launcher`, rama `main`); la PC y el teléfono son copias.

- Antes de tocar código: `git pull --rebase`. Al terminar algo que compila y pasa los tests: commit chico y `git push` enseguida. Nada de trabajo sin pushear de un día para el otro.
- Si el push se rechaza: `git pull --rebase`, `flutter analyze && flutter test`, y push de nuevo. Si el rebase tiene conflictos, resolvelos entendiendo los dos cambios; si no está claro qué gana, pará y preguntá.
- Nunca `push --force` ni `reset --hard` sobre algo pusheado.
- Trabajo largo o en paralelo con el otro lado: rama propia (`pc/<tema>` o `cel/<tema>`) y merge a `main` cuando esté listo.
- Commits viejos de `launcher.bundle` (`98ccdaf`, `2656fe4`, …) eran fotos de prueba: todo su contenido ya está en `main`. Ignoralos.

## Capas del Sandbox (consolidación 2026-12-14)

Contrato completo: `/sdcard/Documents/sandbox/CONTRACT.md`. Esta app es la capa 3.

- Runtime vs Sandbox: `/data/local/tmp/pixel` (bin, lib, git, home, root, build) es runtime: permite exec, se reconstruye y se pierde en un wipe. `/sdcard/Documents/sandbox` (keys, claude, mcp, tools, scripts, sessions-archive, status) es la fuente persistente.
- Nada de exec ni symlinks ni hard links en `/sdcard` (FUSE, noexec): los scripts del sandbox se corren con `sh script`, nunca directo. El shell uid 2000 lee `/sdcard` solo como datos.
- Copiar, nunca mover; no tocar `/data/data/com.termux` ni borrar `/sdcard/Documents/root-mudanza` (lo borra solo el usuario).
- Firma: el APK instalado está firmado con la debug keystore de `sandbox/keys/debug.keystore` (SHA-256 `4aa3bca5…5b88aa`, alias `androiddebugkey`, pass `android`). Todo build debe usar esa clave, si no la actualización obliga a desinstalar y se pierden los datos de la app.
- Build: solo con el `build-launcher.sh` de la capa 4 (`sandbox/scripts/`, se corre con `sh`), que entra al Ubuntu proot (`pixel/build/run.sh`). Mientras ese script no exista, no inventar otro camino de build.
- Rutas que el código asume (constantes): `pixelRoot=/data/local/tmp/pixel` (`lib/install.dart`), HOME de Claude `pixel/home`, proyectos `pixel/root` (`realCwd` mapea `/root/...` → `pixel/root/...`), sesiones en `pixel/home/.claude/projects`, registro en `pixel/home/.pixel/sessions.json`. Si la consolidación mueve algo de esto, cambiar la constante, no parchear en cada uso.

## Tools and skills index (one line each; details load on demand)

- `flutter-verify` skill: how to run analyze, tests and the APK build (flutter lives in the Ubuntu proot, not on the Android PATH).

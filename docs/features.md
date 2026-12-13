# Mapa de features

Inspiración: [TrinketOS](https://github.com/ismslv/trinketos) (capítulos I–III) más otros launchers open source.
TrinketOS es **closed-source y sin licencia**: tomamos ideas de features, **no** código, sprites, íconos, sonidos ni nombres propios (Merlin, glyphs, etc.).

Estado: ✅ en el esqueleto · 🔜 siguiente (fácil, Flutter puro o un paquete) · 🧭 más adelante (requiere código nativo o mucho trabajo) · 💤 descartado por ahora

## Estructura

| Feature (TrinketOS) | También en | Estado | Cómo |
|---|---|---|---|
| Pestañas modulares con páginas | — (único de TrinketOS) | ✅ | lista `tabs` en `lib/main.dart` |
| Swipe entre pestañas | Kvaesitso, Olauncher | ✅ | `PageView` |
| Pestaña de ajustes fija | todos | ✅ | `SystemPage` |
| Pestaña "+": crear cualquier tipo de pestaña; renombrar, mover y borrar (también manteniendo apretada la pestaña) | — | ✅ | `AddTabPage`, `showTabMenu`; SYS y "+" no se borran |
| Vistas Terminal, Bitácora, Consola y Órbita (de las propuestas de UX). La Terminal de búsqueda ahora es la vista "buscar" de la pestaña TERMINAL | — | ✅ | `lib/views.dart` |
| Pestaña TERMINAL: Claude Code (login Pro/Max) en Termux → Debian, con chat pixel por sesión (D-pad, ESCRIBIR/DETENER), pasos de instalación, permisos con diálogo según riesgo y servidor MCP del launcher (Shizuku, apps, pestañas); vistas claude.ai (web + app oficial) y buscar; Y o menú cambia de vista | — | ✅ | `lib/terminal.dart`, `lib/claude.dart`, `termux/`. Probada en el emulador x86_64 (puente, MCP, permisos, Shizuku); falta el handheld arm64, con login real y compilando el launcher. Ver `docs/terminal.md` |
| Adjuntar archivos al mensaje de Claude (fotos, capturas, PDFs, lo que sea) con selector del sistema; el mensaje es una caja grande de varias líneas; el aviso de Y se muestra una sola vez para todas las vistas de TERMINAL | — | ✅ | `lib/terminal.dart` (`_compose`), `lib/claude.dart` (`Attachment`), `MainActivity.kt` (`pickFiles`), `termux/bridge.js`. Falta probarlo en el teléfono |
| Archivos que Claude genera (Write) aparecen en el chat como `▣ nombre / ABRIR CON <app>`: tocar abre con la última app usada para ese tipo (html, imagen, pdf…); mantener o el botón de menú = elegir otra app, olvidarla o copiar la ruta. Borrar sesión desde el menú de la lista. El launcher reinicia solo un puente de versión vieja (`VERSION` en `bridge.js`) | — | ✅ | `lib/files.dart`, `lib/terminal.dart`, `lib/claude.dart` (`fetchFile`, `_restartOld`), `termux/bridge.js` (`file`, `delete`, `hello`), `MainActivity.kt` (`appsFor`, `openFile`). Falta probarlo en el teléfono. Cada archivo trae vista previa cuando se puede (html en miniatura viva, imágenes, texto, primera página de PDF y primer cuadro de video con `thumb` nativo); tocarla la agranda a pantalla completa con ABRIR CON arriba |
| APK compilado: cuando un Bash deja un `.apk` en `/sdcard` o `/storage/emulated/0`, el chat muestra `▣ nombre / TOCAR PARA INSTALAR`; tocar instala por el shell con `cat | pm install -S` (sin `file://`) y, si no se puede, abre la app Descargas; mantener = instalar o copiar la ruta. Un mismo APK recompilado deja solo el último recuadro | — | 🟡 | `lib/files.dart` (`ApkCard`, `installBuiltApk`), `lib/terminal.dart` (`_builtApk`), `MainActivity.kt` (`openDownloads`). Falta probar en el teléfono la instalación por stdin desde `/sdcard/Download` |
| TERMINAL: cola de mensajes (con Claude respondiendo, ESCRIBIR deja el mensaje en cola; al terminar el turno sale el siguiente, salvo que lo hayas cortado con DETENER; `EN COLA (n)` los lista y tocar uno lo quita), engranaje ⚙ con USO, AUTO, VOZ, MOTOR, VELOCIDAD y ENVÍO AUTOMÁTICO DE COLA (ajuste global), y botón `VISTA` junto a SESIONES que cicla CONSOLA → WEB (html que armó Claude, en un navegador interno) → GIT (rama, estado e historial; op `git` del puente, versión 11) | — | 🟡 | `lib/claude.dart` (`queue`, `enqueue`, `sendNext`, `gitInfo`), `lib/terminal.dart` (`_settings`, `_queueMenu`), `lib/files.dart` (`HtmlPane`, `GitPane`), `termux/bridge.js`. Falta probar en el teléfono; el launcher reinicia solo el puente viejo. Otros sistemas de versiones, más adelante |
| TERMINAL: título de cada sesión = nombre corto que arma Claude (haiku) al terminar el primer turno, en vez del primer mensaje; menú de la sesión → «Renombrar sesión» lo pisa a mano (vacío = vuelve al automático). Puente versión 12 (`rename`, `autoTitle`) | — | 🟡 | `termux/bridge.js` (`nameOf`, `autoTitle`, `rename`), `lib/terminal.dart`, `lib/claude.dart` (`rename`). Falta probar en el teléfono; el título automático gasta un llamado chico a haiku por sesión |
| SYS: dashboard «ESTADÍSTICAS DE CLAUDE» (no el uso de apps): límites 5 h / semana / Fable, tarjetas (sesiones, mensajes, tokens, tools, costo, tiempo) y gráficos con `Px` (barras por día con selector mensajes/tokens/costo, tools más usadas, actividad por hora), 7 o 30 días. Mensajes, tools y tokens salen de los transcripts (`~/.claude/projects`, dedup por `message.id`); costo y tiempo, del registro `pixel/home/.pixel/stats.jsonl` que escribe el engine con cada `result` (solo desde que existe); los límites, del último `rate_limit_event`. Reemplaza el plan de `docs/analiticas.md` (queda sin hacer: pestañas, compilaciones, líneas, commits, precios por modelo) | — | 🟡 | `lib/stats.dart` (puro, con tests), `lib/stats_panel.dart`, `lib/engine.dart` (op `stats`, `_recordTurn`), `lib/claude.dart` (`stats`). Solo con el engine propio. Sin probar en el teléfono |
| TERMINAL: vista GIT con el árbol de commits dibujado con `Px` (carriles, merges, HEAD/ramas/tags; el acomodo se calcula de los padres, no del ASCII de `--graph`); refs como chips por tipo (HEAD, rama, remota, tag), autor y "hace N" por fila, marca ↑ en lo no pusheado, carriles que se angostan (hasta 120 px), CARGAR MÁS, filtro por rama (`VER`), cabecera con ahead/behind y estado (tocar lista archivos), detalle con archivos +/− (tocar uno = diff resaltado) y COPIAR HASH | — | 🟡 | `lib/gitgraph.dart` (puro, con tests), `lib/files.dart` (`GitPane`), `lib/engine.dart` (`_git`: `graph` y `show`). Sin probar en el teléfono; con el puente viejo de Termux cae al historial en texto |
| Respuestas de Claude con markdown propio de marca: títulos, listas (anidadas, numeradas, tareas), citas, enlaces como botones, separadores, tablas (se deslizan de costado), tachado, código con resaltado (comentarios, cadenas, números, palabras clave; diff con +/−). Sin paquete: un paquete traería su tema Material | — | 🟡 | `lib/markdown.dart` (`mdBlocks`, `mdLine`, `highlight`, `MdView`), con tests. Sin probar en el teléfono |
| Diagramas mermaid dibujados dentro del chat (sin botón): un webview sin toques los dibuja una vez, devuelve un PNG que se cachea y de ahí se muestra la imagen; AMPLIAR abre el interactivo. Necesita red la primera vez (mermaid de jsdelivr) | — | 🟡 | `lib/files.dart` (`MermaidInline`, `mermaidHtml(inline: true)`). Sin probar en el teléfono: si el PNG falla queda el webview a la vista |
| Idioma de respuesta de Claude configurable (⚙ → RESPONDER EN: español, inglés, portugués, japonés, francés, alemán, italiano, coreano, chino); persistido y va al prompt de sistema; vale para las sesiones que se abran después. La voz (`<voz>`) y las reglas del repo no cambian | — | 🟡 | `lib/lang.dart` (`stylePrompt`), `lib/engine.dart` (`sessionArgs`), `lib/terminal.dart` (`_settings`). Sin probar en el teléfono |
| Chat de Claude: panel de tareas (último `TodoWrite`) con barra y pasos en línea de tiempo, tocar uno abre el detalle; preguntas del modelo (`AskUserQuestion`) como burbuja con opciones numeradas y «Otro…» (se responde por `approve` con `answers`); botón USO con 5 horas, semanal y Fable con el porcentaje real del plan (`rate_limit_event` → `unifiedWindows`, guardado en el puente); plugin `pixel-terminal` (guarda de permisos y skill build-apk, ver `docs/terminal.md`) | — | 🟡 | `lib/terminal.dart` (`_todos`, `_usage`), `lib/claude.dart` (`askClaude`, `usageOf`). Formato de `rate_limit_event` confirmado con una sesión real (utilization en `unifiedWindows`); falta ver si aparece una ventana de Fable y probar el plugin en el teléfono |
| Voz (TTS) en la pestaña TERMINAL: botón VOZ lee la respuesta con el TextToSpeech de Android y le pide a Claude respuestas de 1 a 3 oraciones sin markdown (consigna `<voz>` por mensaje, la historia la oculta) | — | 🟡 | `lib/tts.dart`, `lib/terminal.dart`, `lib/claude.dart` (`voiceIds`), `termux/bridge.js` (`VOICE`, VERSION 9), `MainActivity.kt` (`ttsSpeak`). Sin compilar ni probar en el teléfono. Ver `docs/terminal.md` |
| Grill-me en el chat: si se invocó la skill y Claude arma una lista numerada de preguntas sin responder, el mensaje sale enmarcado; tocarlo abre un modal con una pregunta por vez y su input (ATRÁS/SIGUIENTE) y al contestar la última se manda todo como mensaje de la sesión | — | 🟡 | `lib/terminal.dart` (`isGrillMe`, `grillQuestions`, `grillReply`, `_grillFrame`, `_grill`), con tests en `test/claude_test.dart`. Sin probar en el teléfono |
| Sesiones desde otra sesión y proyectos vacíos: la skill `/start-from-project-session` (o pedirlo con palabras) crea una sesión en un proyecto con un mensaje inicial sintetizado (tool MCP `session_new`); `+ NUEVO PROYECTO` crea proyectos vacíos; `/ COMANDOS` lista skills y comandos del `init`; el plan de `ExitPlanMode` se aprueba en un diálogo; SIEMPRE PERMITIR para tools MCP de terceros | — | 🟡 | `lib/claude.dart` (`_sessionNew`, `_approvePlan`, `commandsFrom`), `lib/terminal.dart`, `lib/projects.dart`, `termux/bridge.js` (plugin). Con tests de política; `session_new` y los diálogos sin probar en el teléfono |
| **Alfa 2: Claude sin Termux ni proot** (rama `pc/alfa2`): claude (ELF glibc) corre por el server propio uid 2000 con el loader explícito, en `/data/local/tmp/pixel/{bin,lib,home}` (sobrevive a limpiar la app). Instalador de primer uso (claude ~330 MB con sha256 del manifest, libs glibc del `.deb` de Debian, bash y rg estáticos), modo stream del server (`__stream__`), `Engine` en Dart (port de `bridge.js`, sesiones en `pixel/home/.pixel/sessions.json`), LOGIN/LOGOUT desde el launcher, importar sesiones de Termux, avisos enmarcados (`ToastTile`) y pasos de TERMINAL sin Termux (Termux queda como módulo opcional para compilar). Compilar sin Termux: proot + Ubuntu en `/data/local/tmp/pixel/build` (ver `docs/termux-propio.md` S11) | — | 🟡 | `lib/install.dart`, `lib/engine.dart`, `lib/login.dart`, `Server.java` (`__stream__`), `ShellClient.kt`, `MainActivity.kt` (`streamOpen/Write/Kill`). Medido en el teléfono: sesión por el engine, pantalla apagada 2 min, tamaños y compilación (S10, S11); **falta**: git para claude, reinicio del teléfono, `--resume` e importación en vivo. Mediciones y decisiones en `docs/termux-propio.md` |
| Independizarse de Shizuku y de Termux: spikes de investigación (cómo funciona Shizuku; ADB propio del launcher; proot empaquetado en lugar de Termux), con criterios de éxito y orden de pruebas | — | 🔬 | `spikes/` (docs + `spikes/shizuku/s1-adb/` S1 OK en el teléfono (empareja, conecta, devuelve 36); sin Wi-Fi NO conecta; S6: server uid 2000 sobrevive a la sesión ADB (medido); app→server por TCP OK (7 ms), vivo ≥1h47; modo avión OK; reinicio mata el server (clave persiste); S5 14/14 OK por el server (pipeline `tools/`); `pm install` desde /sdcard falla por SELinux (también hoy con Shizuku): copiar a /data/local/tmp lo arregla; investigación "Sin código de emparejado" (README del spike): pairing por notificación RemoteInput verificado en fuente de Shizuku, `service.adb.tcp.port` no se puede setear desde shell (medido), toggle `adb_wifi_enabled` reencendible por el server (medido); relanzar tras reinicio sin código y pairing por notificación compilados, SIN PROBAR (esperan que el usuario instale el APK nuevo); **Rama `pc/shell-propio`, hito 1 hecho:** `Server.java` (token por env, UID del cliente por `/proc/net/tcp6`, `__info__`/`__quit__`, timeout) y `ShellClient.kt` con test JVM, medidos en el teléfono (socket unix negado por SELinux; TCP + uid OK); **hito 2 hecho:** `AdbBridge`/`Auto`/`PairService`/`BootReceiver` portados con token y puerto efímeros, deps libadb + JitPack y permisos; compila e instala, emparejar y relanzar sin código SIN PROBAR (falta UI, hito 4); **hito 3 escrito (sin compilar ni probar):** `shell()` del canal `shizuku` elige server propio → Shizuku; canales `shellStatus`/`shellPair`/`shellStart` (`lib/claude.dart`); **hito 4 escrito (sin compilar ni probar):** panel SHELL PROPIO en SYS (estado, EMPAREJAR, ARRANCAR, PARAR; `ShellPanel` en `lib/pages.dart`); **hito 5 escrito (sin compilar ni probar):** `installCmd` (`cat <apk> | pm install -r -d -S <tamaño>`, desacoplado, log en `/data/local/tmp/pixel-install.log`) en `install_apk` y `installBuiltApk`; PERMISO SHIZUKU → PROCESOS FANTASMA por el server propio; **hito 6 medido casi todo (2026-12-12):** `BOOT_COMPLETED` NO llega (2 reinicios); plan B (`Auto.run` al abrir el launcher) anda: server vivo solo en 9,5 s sin código, con `WRITE_SECURE_SETTINGS` otorgado por el server (sobrevive al reinicio); `adb_wifi_enabled` vuelve a 0 tras reiniciar; sin medir: cambio de Wi-Fi y si el toggle se apaga solo; **hito 7 escrito (sin compilar ni probar):** Shizuku eliminado del código (deps, provider, `ensureShizuku`, fallback de `shell()`); `android_shell`/`install_apk` solo por el server propio; faltan compilar/instalar y las 2 mediciones de red; ver `docs/shell-propio.md`) |
| Subproyectos y tools de organización: un proyecto puede ir adentro de otro (`parent`, sangría por profundidad; menú del proyecto → Nuevo subproyecto / Mover a otro proyecto, sin ciclos; al borrar uno sus subproyectos suben). Tools MCP `projects_get`, `project_new`, `project_move`, `session_move` (libres, no borran) y `session_new` con ruta `Padre/Hijo`; skill `/organize-projects`. En el modal de COMANDOS: buscador con lupa y RECIENTES (últimas 15 tools de la sesión) | — | 🟡 | `lib/projects.dart`, `lib/claude.dart` (`projectsTree`, `filterCommands`, `recentToolCalls`), `lib/terminal.dart` (`_projectTree`, `_commands`), plugin `organize-projects`. Con tests; sin probar en el teléfono |
| Proyectos en la lista de sesiones de TERMINAL: mantener apretado y arrastrar una sesión sobre otra arma un proyecto (carpeta con nombre), sobre un proyecto la mete; en el borde de arriba/abajo de una fila (línea de inserción) la acomoda antes/después sin agrupar (orden manual de las sueltas en `SessionProjects.order`); mientras se arrastra las demás se inclinan (skew) de un lado a otro. Proyectos renombrables/borrables (las sesiones quedan sueltas), nueva sesión adentro, sesiones con sangría al expandir; mantener sin mover o botón de menú = menú de la sesión (mover, sacar, nuevo proyecto) | — | 🟡 | `lib/projects.dart`, `lib/terminal.dart` (`_sessions`, `_sessionRow`). Sin probar en el teléfono |
| Vista Anillo: canales elegidos por pestaña (menú → Elegir canales; sin elegir, hasta 8: fijadas y después las más usadas) en una órbita inclinada; gira con flechas, tocando o dibujando un círculo con el dedo (sigue al dedo, vueltas ilimitadas, inercia y asienta en un canal; un swipe recto abajo también gira; lógica en `lib/ring_dial.dart`, en esta pestaña el swipe horizontal entre pestañas está bloqueado: se cambia con la barra o L1/R1), el de adelante abre; panel ancho con nombre, canal y detalle | ALTIMIT Mine OS (.hack//G.U.) | ✅ | `RingPage` en `lib/gu.dart` |
| Vistas animadas: Órbita viva (anillos que giran, estrellas, apertura con caída a la luna), Consola arcade (flote, brillo, rebote, persianas al abrir) y Terminal que bootea (booteo tipeado, cascada, coincidencias resaltadas, barra al abrir) | — | ✅ | `docs/animaciones.md` |
| Registro de uso: aperturas por app y por hora, exportable | — | ✅ | `store.launch`, SYS → "Copiar datos de uso" |
| Barra de pestañas arriba o abajo, en un renglón deslizable | — | ✅ | SYS → "Pestañas" |
| Pestañas de utilidades en grilla 2×2: mover entre las 4 posiciones, tamaño (1 casillero, fila, columna o todo), pantalla completa momentánea (MAX/MIN) y quitar | — | ✅ | `CustomTabPage`; lógica pura en `cellsOf`/`moveTo`/`fits` (con tests) |
| Utilidades: reloj, cronómetro, cuenta arriba, web, accesos a apps | Kvaesitso (widgets) | ✅ | `lib/utilities.dart` |
| Utilidad Fotos: cuadro que pasa fotos cada 15 s, pixeladas o no; agregar, quitar (la original queda), borrar del teléfono, siguiente | — | ✅ | `PhotosUtil`; selector del sistema por `MainActivity.kt` (copia las fotos a la app, sin permisos) |
| Web: recargar y cambiar dirección desde su menú | — | ✅ | `_webs` (controller por config) |
| Utilidades: notas, lista de tareas, cuenta regresiva, clima | — | 🔜 | una entrada más en `utilities` |
| Pestaña de 2 páginas / modo una página | — | 🔜 | `Row` de 2 páginas en landscape |
| Página: lista de apps | todos | ✅ | `AppsPage` |
| Página: apps fijadas (INICIO). En las dos orientaciones llena filas y suma filas hacia abajo; en vertical, 2 columnas | — | ✅ | `PinnedPage`, se fija con long-press |
| Página: íconos grandes (carrusel horizontal) | — | 🔜 | `PageView` horizontal |
| Página: notas de texto / markdown | — | 🔜 | `Text` de un archivo, después `flutter_markdown` |
| Página: lista de tareas | — | 🔜 | lista + `shared_preferences` |
| Página: imágenes | — | ✅ | utilidad Fotos (en pantalla completa con MAX) |
| Consola: vista carrusel o panorámica (grilla de tarjetas, 2 filas a la vista) | Steam, Playnite | ✅ | Y o menú de la pestaña; se guarda en la pestaña (`view`) |
| Página: explorador de archivos | — | 🧭 | `dart:io` + permiso de almacenamiento |
| Página: web / navegador (cap. III) | — | ✅ | utilidad Web (`webview_flutter`). Al tocarla toma el foco y se lleva todos los gestos hasta "atrás" (`webFocus`) |
| Abrir la web en un navegador elegido | — | ✅ | SYS → Navegador; menú de la Web → "Abrir en navegador" |
| Tapps: mini-apps HTML/JS como pestaña | Kvaesitso (SDK de plugins) | 🧭 | `webview_flutter` + carpeta local |
| Lector de libros, reproductor de cassettes (cap. III) | — | 🧭 | páginas propias |
| Links a RetroArch | ES-DE, Pegasus | 🧭 | `android_intent_plus` con extras |

## Apps

| Feature | También en | Estado | Cómo |
|---|---|---|---|
| Abrir apps, orden alfabético | todos | ✅ | `installed_apps` |
| Búsqueda | KISS, Kvaesitso (lo ponen primero) | ✅ | filtro en `AppsPage` |
| Menú de app (long-press): fijar en INICIO, info | todos | ✅ | `showAppMenu`, persistido en `shared_preferences` |
| Íconos pixelados | — | ✅ | `PixelIcon` (`Px.iconRes`) |
| Ocultar apps | todos | 🔜 | set de packages en prefs |
| Renombrar apps | Olauncher, TrinketOS | 🔜 | mapa package→nombre en prefs |
| Colorear íconos | — | 🔜 | `ColorFiltered` |
| Detectar instalaciones al instante | FLauncher | 🧭 | hoy recarga al volver al launcher; canal nativo `PACKAGE_ADDED` |
| Icon packs | Kvaesitso, Lawnchair, KISS | 🧭 | leer `appfilter.xml` del pack (nativo) |
| Badges de notificaciones | Kvaesitso, Lawnchair | 🧭 | `NotificationListenerService` nativo |
| Carpetas | Lawnchair, Discreet | 💤 | las pestañas cumplen ese rol |

## Trinkets (widgets propios)

| Feature | También en | Estado | Cómo |
|---|---|---|---|
| Reloj y fecha | todos | ✅ | `ClockTrinket` |
| Fase lunar, como ícono pixel-art de cada fase (vista desde el hemisferio sur) | — | ✅ | `moonPhase()` + `moonGlyph()` (con test), dibujado con `PixelGlyph` |
| Signo del zodíaco, dados, texto/imagen custom | — | 🔜 | Dart puro |
| Batería, Wi-Fi, Bluetooth | — | 🔜 | `battery_plus`, `connectivity_plus` |
| Brillo y volumen con barra | — | 🧭 | canal nativo |
| Reproductor de música | Kvaesitso | 🧭 | MediaSession vía listener nativo |
| Calendario, clima | Kvaesitso | 🧭 | `device_calendar` / API de clima |
| Widgets de Android | Kvaesitso, Lawnchair | ✅ | utilidad Widget: selector del sistema + `AppWidgetHost` en `MainActivity.kt`, mostrado con `AndroidView`. Sin D-pad adentro del widget |

## Controles

| Feature | También en | Estado | Cómo |
|---|---|---|---|
| Navegar con D-pad o gamepad, A para activar | FLauncher, Pegasus | ✅ | `FocusableActionDetector` en `PixelTile` |
| Todo con mando: confirmar, volver (cierra diálogos, suelta la web), menú (= mantener apretado), vista; la web se entra y se scrollea; cada pestaña toma el foco al entrar | consolas | ✅ | `lib/pad.dart`, `_PageScope` en la shell |
| Layout del mando Xbox (por defecto), Nintendo (confirma el de la derecha) o PlayStation (✕ ○ □ △); las ayudas en pantalla usan sus nombres | ES-DE, RetroArch | ✅ | SYS → Mando; `padLayouts` |
| Cursor de selección propio | — | ✅ | `>` y colores invertidos |
| L1/R1 cambian de pestaña | consolas | ✅ | `HardwareKeyboard` en la shell |
| Botón de apagado (ícono ⏻ pixel-art) al lado de la hora: apagar, reiniciar, cancelar | — | ✅ | con root, `svc power`; sin root, menú de apagado de Android vía servicio de accesibilidad (`PowerService.kt`) |
| Remapear botones a acciones | μLauncher (gestos→acciones) | 🔜 | `Shortcuts` armado desde config |
| Gestos (swipe, doble tap) | Olauncher, μLauncher | 🔜 | `GestureDetector` en `Shell` |
| Teclado en pantalla propio | — | 💤 | el del sistema alcanza en un celular |

## Diseño

| Feature | Estado | Cómo |
|---|---|---|
| Fuente pixel, bordes rectos, sombra dura | ✅ | `Px` en `lib/ui.dart` |
| Estilos: pixel o G.U. (navy, líneas cian, acentos ámbar, paneles biselados, fondo de panal, fuente Space Grotesk, íconos lisos) | ✅ | `Px.style` (SYS → Estilo); los valores de `Px` son getters por estilo. Panal y espada en `lib/gu.dart` |
| SYS en G.U.: menú corrido a la derecha con una espada de sierra y cadena cruzando de fondo | ✅ | `SwordBackdrop` (dibujo propio, `CustomPainter`) |
| Más paletas con nombre | 🔜 | otro valor de `PxStyle` |
| Fondos propios, incluso GIF animados | 🔜 | `Image` (Flutter anima GIF solo) |
| Pixelar fondos | 🔜 | el mismo truco de `cacheWidth` que los íconos |
| Efectos de pantalla (CRT, scanlines, ruido) | 🔜 | `CustomPainter` encima de todo |
| Márgenes, escala de UI, asimetría | 🔜 | constantes de `Px` → prefs |
| Cursores y glifos propios | 🧭 | editor de grillas |

## Personalidad

| Feature | Estado | Cómo |
|---|---|---|
| Sprite animado acompañante | 🔜 | spritesheet propio + `Ticker` |
| Sonidos de UI, música ambiente | 🧭 | `audioplayers` |
| Skills, gorros, logros | 🧭 | contadores en prefs |
| Bloqueo con glifo | 💤 | — |

## Launchers comparados (base posible)

| Launcher | Licencia | Stack | Fuerte en | Reskin pixel |
|---|---|---|---|---|
| TrinketOS | cerrado | ? | personalidad, pestañas, gamepad | — |
| Kvaesitso | GPL-3.0 | Kotlin/Compose | búsqueda, widgets, plugins | medio (Material 3 en todos lados) |
| Olauncher | GPL-3.0 | Kotlin/Views | minimalismo, solo texto | fácil |
| KISS | GPL-3.0 | Java/Views | búsqueda, historial | medio |
| μLauncher | MIT | Kotlin/Views | gestos → acciones | fácil–medio |
| PieLauncher | MIT | Java/Canvas | todo dibujado a mano | fácil |
| Lawnchair / Neo | Apache-2.0 / GPL-3.0 | Launcher3 | todo lo de Pixel | muy difícil |
| FLauncher / LtvLauncher | GPL-3.0 | **Flutter** | navegación con D-pad (TV) | fácil |
| Pegasus | GPL-3.0 | Qt/QML | frontend de juegos | solo QML |

**Por qué Flutter desde un esqueleto:** controlamos cada pixel (fuente, bordes, `FilterQuality.none`), hay hot reload en el celu y la licencia la elegís vos. FLauncher es la referencia para el canal nativo y la navegación con D-pad. Si alguna vez querés un fork en Kotlin, conviene Olauncher (look de terminal) o Kvaesitso (widgets y plugins).

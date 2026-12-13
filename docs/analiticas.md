> **Estado (2026-12-13):** el plan de ANALÍTICAS de este archivo quedó cubierto en parte por el dashboard de SYS (`lib/stats.dart`, `lib/stats_panel.dart`); lo que sigue sin hacer son pestañas, compilaciones, líneas de código, commits, precios por modelo y el histórico de límites.

# Pestaña ANALÍTICAS (plan, sin implementar)

Una vista más de TERMINAL (junto a CONSOLA / WEB / GIT, o como `terminalViews` propia) que junta cuánto se usó Claude
en la semana y en el mes: uso de la suscripción, lo que habría costado por API, y qué se hizo con eso.

## Qué mostrar

Selector SEMANA / MES (con flechas para ir a períodos anteriores) y, por período:

| Dato | De dónde sale |
|---|---|
| Uso de la suscripción: % de la ventana de 5 horas, semanal y Fable | `rate_limit_event` (`unifiedWindows`), ya guardado por el puente (`usage` en `hello`). Para el histórico hay que guardar una muestra por turno |
| Costo equivalente por API (lo que habría costado sin suscripción) | Tokens de cada mensaje del asistente (`message.usage`: input, output, cache read, cache write) × tabla de precios por modelo |
| Tokens totales, desglosados por modelo y por tipo (entrada, salida, caché) | `message.usage` + `message.model` en los `.jsonl` de `~/.claude/projects/` |
| Sesiones creadas, mensajes enviados y turnos | `~/.pixel/sessions.json` + transcripts |
| Pestañas del launcher creadas (y borradas) | Registro nuevo en el launcher: contador en `tabStore` al crear/borrar |
| Compilaciones (y cuántas fallaron) | `tool_use` de Bash con `flutter build` / `gradlew`; éxito según el `tool_result` |
| Líneas de código escritas | `Write`: líneas del `content`; `Edit`/`MultiEdit`: líneas nuevas menos viejas; sumar agregadas y quitadas por separado |
| Llamadas a tools | Conteo de `tool_use` por nombre (Bash, Read, Edit, Write, Grep, MCP…) y total |
| Tiempo de trabajo | Suma de la duración de los turnos (primer evento a `result`; el `result` trae `duration_ms`) |
| Mensajes en cola y turnos cortados con DETENER | Contadores del launcher |
| Sesión más cara, proyecto con más uso, hora del día más activa | Agregados sobre lo anterior |
| Commits y push | `git log --since` de los repos de las sesiones (op `git` del puente) |

## Cómo se calcula

- **Un solo lugar que agrega**: el puente (`bridge.js`) ya vive pegado a los transcripts. Nueva op `stats` `{from, to}` que
  recorre los `.jsonl` y devuelve un resumen ya agregado (no mandar transcripts al launcher). Cachear por archivo
  (tamaño + mtime) en `~/.pixel/stats-cache.json`: solo se relee lo que cambió.
- **Lo que no está en los transcripts** (pestañas, DETENER, cola, uso de la suscripción en el tiempo) lo registra el
  launcher en un archivo propio y se manda junto al resumen, o lo muestra directo.
- **Precios**: tabla en un solo archivo (`lib/prices.dart`) con USD por millón de tokens por modelo y tipo; modelo
  desconocido = se cuenta el uso pero el costo sale como «?». Mostrar la fecha de la tabla para que se note si quedó vieja.
- **Períodos**: semana (lunes a domingo) y mes calendario, en hora local.

## Pantalla

- Arriba: período y flechas; debajo, tarjetas pixel con los números grandes (costo API, % suscripción, líneas, compilaciones).
- Después, barras horizontales pixel por día (costo o tokens) y listas cortas (tools más usadas, modelos, proyectos).
- Todo con `Px` y `PixelTile`, enfocable con D-pad; tocar una tarjeta abre el detalle.
- Un botón para copiar el resumen como texto.

## Orden sugerido

1. Op `stats` del puente con tokens, costo, tools y líneas (lo más valioso, todo sale de transcripts) + tests con un `.jsonl` de ejemplo.
2. Vista básica en TERMINAL con semana/mes y tarjetas.
3. Registro propio del launcher: pestañas, DETENER, cola, muestras de la suscripción.
4. Compilaciones, commits y tiempo de trabajo.
5. Barras por día y agregados (sesión más cara, hora más activa).

## Preguntas abiertas

- ¿El costo por API se muestra por modelo o solo el total?
- ¿Se cuentan también las sesiones de Claude Code que no pasaron por el launcher (las de `~/.claude/projects/` de la PC)? Acá solo se ven las del teléfono.
- ¿Guardar el histórico más de 12 meses o recortar?

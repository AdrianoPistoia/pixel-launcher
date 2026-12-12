// Puente launcher <-> Claude Code (corre dentro de proot Debian, como root).
// Protocolo y contrato: docs/terminal.md, sección "Puente". Solo stdlib de Node (>=18).
const net = require('net'), fs = require('fs'), os = require('os'), path = require('path');
const { spawn, execFile } = require('child_process');
const { randomUUID, timingSafeEqual } = require('crypto');

// Las env vars son solo para probar en otro lado (PC); en producción valen los defaults.
const DIR = process.env.PIXEL_DIR || path.join(os.homedir(), '.pixel');
const CLAUDE_DIR = process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
const PORT = +process.env.PORT || 8765;
// El chat del launcher muestra `description` como título de cada tool: que siempre diga el objetivo, cortito.
// Modo voz (TTS): se agrega a cada mensaje (no al system prompt) para poder prenderlo y apagarlo sin reiniciar claude.
// La historia lo saca (stripVoice) para que el chat no lo muestre.
const VOICE = '\n\n<voz>Respuesta para leer en voz alta: máximo 2 oraciones cortas, la conclusión primero, sin introducción ni resumen final. Sin markdown, tablas, listas, emojis ni código; no leas rutas, URLs ni comandos. Prohibido ofrecer ampliar, preguntar si querés algo más o proponer próximos pasos (salvo que falte un dato imprescindible).</voz>';
const unvoice = m => !m ? m : { ...m, content: Array.isArray(m.content) ? m.content.map(b => b && b.type === 'text' ? { ...b, text: stripVoice(b.text) } : b) : stripVoice(m.content) };
const stripVoice = t => typeof t === 'string' ? t.replace(/\n\n<voz>[\s\S]*?<\/voz>/g, '') : t;
const STYLE = 'En este chat cada comando se muestra como una caja con un TÍTULO. Al usar Bash (o cualquier tool con campo `description`) completá siempre `description` con 3 a 6 palabras en español que digan el OBJETIVO del comando, no qué hace (ej. "Instalar dependencias", "Ver qué ocupa espacio"). Ese título es lo que ve el usuario: no empieces los scripts con comentarios que expliquen para qué son.';
const EXTRA = (process.env.CLAUDE_BRIDGE_ARGS || '').split(/\s+/).filter(Boolean); // ej. "--model haiku" (solo test)
// Sube este número cuando cambie el protocolo: el launcher reinicia solo el puente viejo.
const VERSION = 12;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

fs.mkdirSync(DIR, { recursive: true });
const log = fs.createWriteStream(path.join(DIR, 'bridge.log'), { flags: 'a' });
const say = (...a) => log.write(`${new Date().toISOString()} ${a.join(' ')}\n`);
process.on('uncaughtException', e => say('uncaught', e.stack || e)); // un bug no tiene que tirar las sesiones

let TOKEN;
try { TOKEN = fs.readFileSync(path.join(DIR, 'token'), 'utf8').trim(); } catch { TOKEN = ''; }
if (!TOKEN) { say('falta', path.join(DIR, 'token')); console.error('falta el token'); process.exit(1); }
const tokenOk = t => {
  const a = Buffer.from(String(t)), b = Buffer.from(TOKEN);
  return a.length === b.length && timingSafeEqual(a, b);
};

// Registro de sesiones {id,cwd,title,updated} en ~/.pixel/sessions.json.
const REG = path.join(DIR, 'sessions.json');
const sessions = new Map();
try { for (const s of JSON.parse(fs.readFileSync(REG, 'utf8'))) sessions.set(s.id, s); } catch {}
const save = () => {
  try { fs.writeFileSync(REG + '.tmp', JSON.stringify([...sessions.values()])); fs.renameSync(REG + '.tmp', REG); }
  catch (e) { say('no pude guardar sessions.json', e.message); }
};

const procs = new Map(); // id -> { child }
const subs = new Map();  // id -> Set<socket> suscriptos

const send = (sock, msg) => {
  try { if (sock.writable) sock.write(JSON.stringify(msg) + '\n'); } catch (e) { say('write', e.message); }
}; // ponytail: sin backpressure; si un cliente lento se atrasa, Node bufferea en memoria
const broadcast = (id, msg) => subs.get(id)?.forEach(s => send(s, msg));
const subscribe = (id, sock) => {
  if (!subs.has(id)) subs.set(id, new Set());
  subs.get(id).add(sock);
};

// Parte un stream en líneas (maneja líneas partidas entre chunks). Las streams van en utf8.
const lines = cb => {
  let buf = '';
  return chunk => {
    buf += chunk;
    for (let i; (i = buf.indexOf('\n')) >= 0;) {
      const l = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
      if (l) cb(l);
    }
  };
};

// ─── Plugin "pixel-terminal" ─────────────────────────────────────────────────
// Va embebido acá para que el launcher siga mandando un solo archivo (bridge.js). Se reescribe en cada arranque
// del puente y se carga con --plugin-dir (en el lugar, sin red ni caché). Corre dentro de `claude -p`: hooks y skills
// sí; monitores y mods no (la interfaz es la del launcher).
const PLUGIN_DIR = path.join(DIR, 'plugin');
const USAGE_FILE = path.join(DIR, 'usage.json'); // último rate_limit_info: el USO del launcher muestra datos reales al abrir
const PLUGIN_FILES = {
  '.claude-plugin/plugin.json': JSON.stringify({
    name: 'pixel-terminal',
    description: 'Guardas y flujos de la pestaña TERMINAL del Pixel Launcher',
    version: '1.0.0',
  }, null, 2),
  'hooks/hooks.json': JSON.stringify({
    hooks: {
      PreToolUse: [{
        matcher: 'Bash|Read|Glob|Grep|LS',
        hooks: [{ type: 'command', command: 'node', args: ['${CLAUDE_PLUGIN_ROOT}/hooks/guard.js'], timeout: 10 }],
      }],
    },
  }, null, 2),
  // Decide sin depender del launcher (si Android lo mata, `approve` falla): lecturas libres y lo claramente destructivo
  // se niega antes del diálogo. Lo demás sigue por `approve` (política de riesgo en lib/claude.dart, `decide`).
  'hooks/guard.js': String.raw`let d = '';
process.stdin.on('data', c => (d += c)).on('end', () => {
  let e = {};
  try { e = JSON.parse(d); } catch {}
  const out = (permissionDecision, permissionDecisionReason) =>
    console.log(JSON.stringify({ hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision, permissionDecisionReason } }));
  const t = e.tool_name, c = String((e.tool_input || {}).command || '');
  if (t === 'Bash') {
    if (/git\s+push\b[^;&|\n]*(--force\b|--force-with-lease|\s-f\b)/.test(c))
      return out('deny', 'Nunca git push --force (regla del repo). Usá git pull --rebase y push normal, o preguntale al usuario.');
    if (/\brm\s+-[a-zA-Z]*[rR][a-zA-Z]*\s+(--\s+)?(\/|~|\$HOME|\/sdcard|\/storage|\/data)\/?\*?(\s|$|[;&|])/.test(c))
      return out('deny', 'rm -r sobre la raíz, el HOME o el almacenamiento del teléfono está bloqueado. Borrá archivos concretos.');
    return;
  }
  if (['Read', 'Glob', 'Grep', 'LS'].includes(t)) out('allow', 'lectura libre');
});
`,
  'skills/start-from-project-session/SKILL.md': `---
name: start-from-project-session
description: Crear una sesión nueva de Claude en un proyecto de la lista de sesiones del launcher, con un primer mensaje que resume lo necesario de esta conversación. Usar cuando el usuario pida pasar el trabajo a otra sesión o proyecto, o escriba /start-from-project-session.
argument-hint: "[nombre del proyecto] [qué debe llevar el mensaje inicial]"
---

# Empezar una sesión nueva desde esta

Argumentos del usuario: $ARGUMENTS

1. El primer argumento es el **nombre del proyecto** (una palabra, o varias entre comillas). El resto es una indicación de qué tiene que llevar la sesión nueva. Si falta el nombre, preguntalo.
2. Redactá un **mensaje inicial que se baste solo**: la sesión nueva no ve esta conversación. Incluí el objetivo, el contexto necesario (decisiones tomadas, rutas de archivos, comandos, estado actual) y qué sigue. Es una síntesis, no un volcado: sin saludos ni relleno, en español rioplatense.
3. Llamá a la tool \`mcp__launcher__session_new\` con \`project\` (el nombre), \`message\` (el texto del paso 2) y \`description\` (ej. "Crear sesión nueva"). Pasá \`cwd\` solo si el usuario pidió otra carpeta: por defecto usa la de esta sesión.
4. Confirmá en una línea que la sesión se creó y en qué proyecto. No sigas trabajando en lo que se delegó.
`,
  'skills/build-apk/SKILL.md': `---
name: build-apk
description: Compilar el APK debug de un proyecto Flutter desde el teléfono (Termux/Debian arm64) y mandarlo a instalar. Usar solo cuando el usuario pida compilar o instalar el APK, nunca después de cada cambio.
---

# Compilar e instalar desde el teléfono

Compilá solo si el usuario lo pidió o si hay varios cambios acumulados y te dijo que sí. Cada build tarda minutos.

1. Antes: \`flutter analyze && flutter test\`.
2. En arm64 solo sale debug: \`flutter build apk --debug --split-per-abi --target-platform android-arm64\`.
   Los comandos largos van desacoplados: \`setsid nohup <comando> > /tmp/build.log 2>&1 &\`, y mirás \`tail /tmp/build.log\`.
3. Copiá \`build/app/outputs/flutter-apk/app-arm64-v8a-debug.apk\` a \`/sdcard/Download/\`.
4. Instalalo con la tool \`install_apk\` del launcher (path dentro de /sdcard). Responde antes de instalar: el usuario confirma en el teléfono.
5. Si falla por la firma, la keystore debug tiene que ser la misma que la de la PC (\`~/.android/debug.keystore\`).
`,
};

function installPlugin() {
  try {
    for (const [rel, body] of Object.entries(PLUGIN_FILES)) {
      const f = path.join(PLUGIN_DIR, rel);
      fs.mkdirSync(path.dirname(f), { recursive: true });
      fs.writeFileSync(f, body);
    }
    return true;
  } catch (e) { say('-', 'plugin', e.message); return false; }
}
const pluginOk = installPlugin();

function savedUsage() { try { return JSON.parse(fs.readFileSync(USAGE_FILE, 'utf8')); } catch { return undefined; } }

// Transcript de Claude: ~/.claude/projects/<cwd con todo no-alfanumérico -> '-'>/<id>.jsonl.
// Si el escapado no coincide (paths largos, symlinks) busca el id en todas las carpetas.
const transcript = (id, cwd) => {
  const root = path.join(CLAUDE_DIR, 'projects'), f = id + '.jsonl';
  const p = path.join(root, cwd.replace(/[^a-zA-Z0-9]/g, '-'), f);
  if (fs.existsSync(p)) return p;
  try { for (const d of fs.readdirSync(root)) if (fs.existsSync(path.join(root, d, f))) return path.join(root, d, f); } catch {}
};

// Nombre de la sesión: el que puso el usuario (custom), si no uno corto que arma Claude (haiku) al terminar el
// primer turno (auto). Mientras no haya, el primer mensaje recortado (title).
const nameOf = s => s.custom || s.auto || s.title;
const titling = new Set();
function autoTitle(s, reply) {
  if (s.custom || s.auto || titling.has(s.id)) return;
  titling.add(s.id);
  const prompt = 'Poné un título corto (2 a 5 palabras, en español, sin comillas ni punto final) que diga de qué se trata esta conversación. ' +
    'Respondé SOLO el título.\n\nMensaje del usuario:\n' + s.title + '\n\nRespuesta:\n' + String(reply || '').slice(0, 600);
  const c = spawn('claude', ['-p', '--model', 'haiku', '--tools', '', '--no-session-persistence', prompt], { cwd: DIR, stdio: ['ignore', 'pipe', 'ignore'] });
  let out = '';
  c.stdout.on('data', d => { out += d; });
  const end = () => {
    titling.delete(s.id);
    const t = out.trim().split('\n')[0].replace(/^["'`#*\s]+|["'`.*\s]+$/g, '').slice(0, 60);
    if (!t || !sessions.has(s.id)) return;
    s.auto = t; save();
    for (const sock of subs.get(s.id) || []) send(sock, { op: 'sessions', list: sessionList() });
  };
  c.on('error', end); c.on('close', end);
  setTimeout(() => c.kill(), 60000).unref();
}

function start(s) {
  fs.mkdirSync(s.cwd, { recursive: true });
  const mcp = { mcpServers: { launcher: { type: 'http', url: `http://127.0.0.1:8766/mcp?session=${s.id}&cwd=${encodeURIComponent(s.cwd)}`, headers: { Authorization: 'Bearer ' + TOKEN } } } };
  const args = ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose', '--include-partial-messages', // texto en vivo (stream_event)
    '--append-system-prompt', STYLE,
    ...(pluginOk ? ['--plugin-dir', PLUGIN_DIR] : []),
    '--mcp-config', JSON.stringify(mcp), '--permission-prompt-tool', 'mcp__launcher__approve',
    '--add-dir', path.join(DIR, 'attachments'), // adjuntos: Claude los lee desde ahí sin pedir permiso de carpeta
    ...(transcript(s.id, s.cwd) ? ['--resume', s.id] : ['--session-id', s.id]), ...EXTRA];
  const child = spawn('claude', args, { cwd: s.cwd, stdio: ['pipe', 'pipe', 'pipe'] });
  const p = { child, busy: false }; // busy: turno en curso
  procs.set(s.id, p);
  const gone = () => { if (procs.get(s.id) === p) procs.delete(s.id); };
  child.stdin.on('error', e => say(s.id, 'stdin', e.message));
  child.stderr.pipe(log, { end: false });
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', lines(l => {
    let event; try { event = JSON.parse(l); } catch { return say(s.id, 'stdout no-JSON:', l.slice(0, 200)); }
    if (event.type === 'result') { p.busy = false; if (!event.is_error) autoTitle(sessions.get(s.id) || s, event.result); }
    if (event.type === 'rate_limit_event' && event.rate_limit_info)
      fs.writeFile(USAGE_FILE, JSON.stringify({ ts: Date.now(), info: event.rate_limit_info }), () => {});
    broadcast(s.id, { op: 'event', id: s.id, event });
    if (event.type === 'result' && p.stale) child.kill(); // ver el reconectar del launcher, abajo
  }));
  child.on('error', e => { gone(); say(s.id, 'spawn', e.message); broadcast(s.id, { op: 'error', id: s.id, message: 'no pude lanzar claude: ' + e.message }); });
  child.on('close', (code, sig) => {
    gone(); say(s.id, 'exit', code, sig || '');
    code ??= -1; // muerto por señal (close): que el cliente reciba siempre un entero
    const r = sessions.get(s.id); if (r) { r.updated = Date.now(); save(); }
    broadcast(s.id, { op: 'exit', id: s.id, code });
  });
  return p;
}

const sessionList = () => [...sessions.values()].sort((a, b) => b.updated - a.updated)
  .map(s => ({ id: s.id, cwd: s.cwd, title: nameOf(s), updated: s.updated, running: procs.has(s.id), renamed: !!s.custom }));

function handle(sock, m) {
  const { op, id } = m;
  if (op === 'sessions') {
    return send(sock, { op: 'sessions', list: sessionList() });
  }
  if (op === 'hello') return send(sock, { op: 'hello', version: VERSION, usage: savedUsage() });
  if (op === 'file') {
    // Un archivo que generó Claude (en Debian), para que el launcher lo abra con otra app. Tope de 25 MB.
    const reply = o => send(sock, { op: 'file', req: m.req, path: m.path, ...o });
    try {
      const f = path.resolve(os.homedir(), String(m.path || ''));
      const st = fs.statSync(f);
      if (!st.isFile()) return reply({ error: 'no es un archivo' });
      if (st.size > 25 << 20) return reply({ error: 'pesa más de 25 MB' });
      return reply({ name: path.basename(f), data: fs.readFileSync(f).toString('base64') });
    } catch (e) { return reply({ error: e.code === 'ENOENT' ? 'no existe (¿lo borraron?)' : e.message }); }
  }
  if (op === 'git') {
    // Rama, estado e historial del repo de la sesión (git; otros sistemas de versiones, más adelante).
    const cwd = path.resolve(os.homedir(), String(m.cwd || ''));
    const git = args => new Promise(res => execFile('git', ['-C', cwd, ...args], { timeout: 10000, maxBuffer: 1 << 20 }, (e, out, err) => res(e ? { error: (err || e.message).trim() } : { out: out.trimEnd() })));
    Promise.all([git(['rev-parse', '--abbrev-ref', 'HEAD']), git(['status', '-sb']), git(['log', '--graph', '--decorate', '--oneline', '--all', '-n', '60'])]).then(([b, st, lg]) => {
      if (b.error) return send(sock, { op: 'git', req: m.req, error: b.error.split('\n')[0] });
      send(sock, { op: 'git', req: m.req, branch: b.out, status: st.out || '', log: lg.out || '' });
    });
    return;
  }
  if (!['open', 'send', 'stop', 'close', 'delete', 'rename'].includes(op)) return send(sock, { op: 'error', message: 'op desconocida: ' + op });
  if (!UUID.test(id)) return send(sock, { op: 'error', message: 'id inválido' });
  const known = sessions.get(id);
  if (op === 'open') {
    const f = transcript(id, path.resolve(os.homedir(), known?.cwd || m.cwd || ''));
    if (f) for (const l of fs.readFileSync(f, 'utf8').split('\n')) {
      let o; try { o = JSON.parse(l); } catch { continue; }
      if ((o.type === 'user' || o.type === 'assistant') && !o.isMeta && !o.isSidechain)
        send(sock, { op: 'event', id, event: { type: o.type, message: o.type === 'user' ? unvoice(o.message) : o.message } });
    }
    subscribe(id, sock); // en el mismo tick que la historia: no se pierde ningún evento en vivo
  } else if (op === 'send') {
    let text = typeof m.text === 'string' ? m.text : '';
    // Adjuntos {name, data: base64}: se guardan en ~/.pixel/attachments/<id>/ y el mensaje lleva las rutas
    // (Claude lee imágenes y PDFs con Read). Solo el nombre base: nada de rutas que vengan del cliente.
    const saved = [];
    if (Array.isArray(m.files)) for (const f of m.files) {
      if (!f || typeof f.data !== 'string') continue;
      const dir = path.join(DIR, 'attachments', id);
      fs.mkdirSync(dir, { recursive: true });
      const name = path.basename(String(f.name || 'archivo')).replace(/[^\w.\- ]/g, '_') || 'archivo';
      const file = path.join(dir, Date.now() + '-' + name);
      fs.writeFileSync(file, Buffer.from(f.data, 'base64'));
      saved.push(file);
    }
    if (saved.length) text += (text ? '\n\n' : '') + 'Archivos adjuntos:\n' + saved.map(f => '- ' + f).join('\n');
    const cwd = known?.cwd || (typeof m.cwd === 'string' && m.cwd && path.resolve(os.homedir(), m.cwd));
    if (!text || !cwd) return send(sock, { op: 'error', id, message: 'send necesita text (o files) y cwd' });
    const s = known || { id, cwd, title: text.replace(/\s+/g, ' ').slice(0, 60), updated: 0 };
    s.updated = Date.now(); sessions.set(id, s); save();
    subscribe(id, sock); // quien manda sin haber hecho open igual ve las respuestas
    const p = procs.get(id) || start(s);
    p.busy = true;
    p.child.stdin.write(JSON.stringify({ type: 'user', message: { role: 'user', content: m.voice === true ? text + VOICE : text } }) + '\n');
  } else if (op === 'stop') {
    procs.get(id)?.child.stdin.write(JSON.stringify({ type: 'control_request', request_id: randomUUID(), request: { subtype: 'interrupt' } }) + '\n');
  } else if (op === 'rename') {
    // Título de la sesión a mano; vacío = vuelve al automático.
    if (!known) return send(sock, { op: 'error', message: 'sesión desconocida' });
    const t = String(m.title || '').replace(/\s+/g, ' ').trim().slice(0, 80);
    if (t) known.custom = t; else delete known.custom;
    save();
    handle(sock, { op: 'sessions' });
  } else if (op === 'delete') {
    // Borra la sesión: mata el proceso, la saca del registro y borra transcript y adjuntos.
    const p = procs.get(id);
    if (p) { p.child.kill(); procs.delete(id); }
    const f = transcript(id, path.resolve(os.homedir(), known?.cwd || ''));
    try { if (f) fs.rmSync(f); } catch (e) { say('delete transcript', e.message); }
    try { fs.rmSync(path.join(DIR, 'attachments', id), { recursive: true, force: true }); } catch {}
    sessions.delete(id); subs.delete(id); save();
    handle(sock, { op: 'sessions' });
  } else {
    procs.get(id)?.child.kill(); // la sesión queda en disco; el 'close' del hijo avisa con op:exit
  }
}

net.createServer(sock => {
  sock.setEncoding('utf8');
  sock.on('error', e => say('cliente', e.message));
  sock.on('close', () => subs.forEach(set => set.delete(sock)));
  let ok = false;
  const feed = lines(l => {
    let m; try { m = JSON.parse(l); } catch { m = null; }
    if (!ok) {
      if (!m || !tokenOk(m.token)) return sock.destroy();
      ok = true;
      // Volvió el launcher (lo mataron o se reinstaló): su MCP es otro proceso y los claude ya no lo
      // ven ("mcp__launcher__approve not found"). Se cierran (los que están en un turno, al terminarlo);
      // el próximo send los retoma con --resume y un MCP nuevo.
      for (const p of procs.values()) if (p.busy) p.stale = true; else p.child.kill();
      return;
    }
    if (!m || typeof m !== 'object') return send(sock, { op: 'error', message: 'JSON inválido' });
    try { handle(sock, m); } catch (e) { say('handle', e.stack); send(sock, { op: 'error', id: m.id, message: e.message }); }
  });
  sock.on('data', c => { feed(c); if (!ok && sock.bytesRead > 4096) sock.destroy(); }); // sin token no hay buffer infinito
}).on('error', e => { say('server', e.message); process.exit(1); })
  .listen(PORT, '127.0.0.1', () => say('escuchando en 127.0.0.1:' + PORT));

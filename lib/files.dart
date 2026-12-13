import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'apps.dart';
import 'claude.dart';
import 'gitgraph.dart';
import 'markdown.dart' show highlight;
import 'ui.dart';

// Archivos que genera Claude en la sesión (Write): se traen del puente y se abren con otra app.
// Por tipo de archivo se recuerda la última app usada, y esa es la que abre al tocar.

const _kinds = {
  'html': ['html', 'htm', 'svg'],
  'imagen': ['png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp'],
  'pdf': ['pdf'],
  'video': ['mp4', 'mkv', 'webm', 'mov'],
  'audio': ['mp3', 'wav', 'ogg', 'm4a', 'flac'],
  'apk': ['apk'],
  'texto': ['txt', 'md', 'json', 'csv', 'log', 'xml', 'yaml', 'yml', 'dart', 'js', 'py', 'kt', 'sh'],
};

String baseName(String path) => path.split('/').last;

/// Tipo de archivo por su extensión ('html', 'imagen', 'pdf'…); una extensión rara es su propio tipo.
String fileKind(String path) {
  final n = baseName(path);
  final ext = n.contains('.') ? n.split('.').last.toLowerCase() : '';
  for (final MapEntry(key: k, value: exts) in _kinds.entries) {
    if (exts.contains(ext)) return k;
  }
  return ext.isEmpty ? 'archivo' : ext;
}

/// Última app usada por tipo de archivo: {tipo: {pkg, label}}.
class FileOpeners extends ChangeNotifier {
  FileOpeners() {
    SharedPreferences.getInstance().then((p) {
      _prefs = p;
      final raw = p.getString('fileOpeners');
      if (raw != null) {
        _map = (jsonDecode(raw) as Map).map((k, v) => MapEntry('$k', Map<String, String>.from(v as Map)));
        notifyListeners();
      }
      _ask = (p.getStringList('fileAsk') ?? const []).toSet();
      notifyListeners();
    });
  }

  bool asks(String kind) => _ask.contains(kind);

  void setAsk(String kind, bool ask) {
    ask ? _ask.add(kind) : _ask.remove(kind);
    _prefs?.setStringList('fileAsk', _ask.toList());
    notifyListeners();
  }

  SharedPreferences? _prefs;
  Map<String, Map<String, String>> _map = {};
  Set<String> _ask = {}; // tipos donde se pregunta con qué abrir cada vez

  /// App con la que abrir [kind] sin preguntar; null si hay que preguntar (o si era Termux para un APK).
  Map<String, String>? of(String kind) {
    final a = _map[kind];
    if (_ask.contains(kind) || (kind == 'apk' && '${a?['pkg']}'.startsWith('com.termux'))) return null;
    return a;
  }

  Map<String, String>? stored(String kind) => _map[kind];

  void set(String kind, Map<String, String>? app) {
    app == null ? _map.remove(kind) : _map[kind] = app;
    _prefs?.setString('fileOpeners', jsonEncode(_map));
    notifyListeners();
  }
}

final fileOpeners = FileOpeners();

/// Abre [path] (de Debian). Sin [choose] usa la app recordada de su tipo; si no hay (o con [choose]),
/// pregunta con cuál y la recuerda.
/// Tipos de archivo configurables, en el orden de la lista.
List<String> get fileKindNames => _kinds.keys.toList();

/// Menú de ajustes: con qué abrir cada tipo de archivo, o preguntar cada vez.
void showFileKindSettings(BuildContext context) => showPixelMenu(context, 'Abrir archivos de tipo…', [
  for (final k in fileKindNames)
    (
      '$k: ${fileOpeners.asks(k) ? 'preguntar' : fileOpeners.stored(k)?['label'] ?? 'preguntar (sin elegir)'}',
      () => _pickKindApp(context, k),
    ),
]);

Future<void> _pickKindApp(BuildContext context, String kind) async {
  final apps = List<Map>.from(await native.invokeMethod<List>('appsForExt', {'ext': _kinds[kind]!.first}) ?? const [])
    ..sort((a, b) => '${a['label']}'.toLowerCase().compareTo('${b['label']}'.toLowerCase()));
  if (!context.mounted) return;
  showPixelMenu(context, 'Abrir $kind con…', [
    ('Preguntar cada vez${fileOpeners.asks(kind) ? '  ✓' : ''}', () => fileOpeners.setAsk(kind, true)),
    for (final a in apps)
      (
        '${a['label']}${!fileOpeners.asks(kind) && a['pkg'] == fileOpeners.stored(kind)?['pkg'] ? '  ✓' : ''}',
        () {
          fileOpeners.set(kind, {'pkg': '${a['pkg']}', 'label': '${a['label']}'});
          fileOpeners.setAsk(kind, false);
        },
      ),
  ]);
}

Future<void> openGenerated(BuildContext context, String path, {bool choose = false}) async {
  final kind = fileKind(path);
  final saved = fileOpeners.of(kind);
  try {
    bridge.say('Trayendo ${baseName(path)}…');
    final local = await bridge.fetchFile(path);
    bridge.say(null);
    if (saved != null && !choose) {
      final err = await native.invokeMethod<String>('openFile', {'path': local, 'pkg': saved['pkg']});
      if (err == null) return;
      bridge.say('No pude abrirlo con ${saved['label']}: $err');
    }
    final apps = List<Map>.from(
      await native.invokeMethod<List>('appsForExt', {'ext': local.split('.').last}) ?? const [],
    )..sort((a, b) => '${a['label']}'.toLowerCase().compareTo('${b['label']}'.toLowerCase()));
    if (!context.mounted) return;
    if (apps.isEmpty) return bridge.say('No hay ninguna app que abra .$kind.');
    showPixelMenu(context, 'Abrir $kind con…', [
      for (final a in apps)
        (
          '${a['label']}${a['pkg'] == saved?['pkg'] ? '  (última)' : ''}',
          () async {
            if (!fileOpeners.asks(kind)) fileOpeners.set(kind, {'pkg': '${a['pkg']}', 'label': '${a['label']}'});
            final err = await native.invokeMethod<String>('openFile', {'path': local, 'pkg': a['pkg']});
            if (err != null) bridge.say('No pude abrirlo: $err');
          },
        ),
    ]);
  } catch (e) {
    // un PlatformException trae todo el stack de Java: solo la primera línea del mensaje
    bridge.say(e is PlatformException ? (e.message ?? e.code).split('\n').first : '$e');
  }
}

/// Menú de un archivo generado (long-press o botón de menú del mando).
void showFileMenu(BuildContext context, String path) {
  final kind = fileKind(path);
  final saved = fileOpeners.of(kind);
  showPixelMenu(context, baseName(path), [
    if (saved != null) ('Abrir con ${saved['label']}', () => openGenerated(context, path)),
    ('Abrir con…', () => openGenerated(context, path, choose: true)),
    if (saved != null) ('Olvidar app de $kind', () => fileOpeners.set(kind, null)),
    ('Copiar ruta', () => Clipboard.setData(ClipboardData(text: path))),
  ]);
}

// ─── Tarjeta con vista previa ────────────────────────────────────────────────

/// Copias locales por archivo generado (clave: id del tool_use), para no traerlas de nuevo al scrollear.
final _local = <String, Future<String>>{};
final _thumbs = <String, Future<String?>>{};

const _previewable = {'html', 'imagen', 'pdf', 'video'};

Future<String> _fetch(String id, String path) => _local[id] ??= bridge.fetchFile(path)
  ..ignore()
  ..catchError((_) {
    _local.remove(id); // que un fallo (puente caído) se pueda reintentar
    return '';
  });

/// Miniatura PNG de un PDF o video (con Android); null si no se pudo.
Future<String?> _thumb(String id, String local) =>
    _thumbs[id] ??= native.invokeMethod<String>('thumb', {'path': local, 'out': '$local.png'});

/// Archivo que generó Claude: vista previa (cuando se puede) y abajo ABRIR CON. Tocar la vista previa
/// la agranda; ABRIR CON abre con la última app de su tipo (mantener o menú: elegir otra).
class FileCard extends StatelessWidget {
  const FileCard({super.key, required this.path, required this.id});

  final String path;
  final String id;

  @override
  Widget build(BuildContext context) {
    final kind = fileKind(path);
    final app = fileOpeners.of(kind);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_previewable.contains(kind))
          FutureBuilder<String>(
            future: _fetch(id, path),
            builder: (context, snap) {
              final local = snap.data;
              return GestureDetector(
                onTap: local == null || local.isEmpty ? null : () => _expand(context, local, kind),
                child: Container(
                  height: 150,
                  clipBehavior: Clip.hardEdge,
                  decoration: Px.box(),
                  child: switch (snap) {
                    AsyncSnapshot(hasError: true) => _msg('sin vista previa: ${snap.error}'),
                    _ when local == null => _msg('cargando…'),
                    _ when local.isEmpty => _msg('sin vista previa'),
                    _ => _Preview(local: local, kind: kind, id: id, thumb: true),
                  },
                ),
              );
            },
          ),
        if (_previewable.contains(kind)) const SizedBox(height: 4),
        PixelTile(
          maxLines: 2,
          label: '▣ ${baseName(path)}\nABRIR CON ${app == null ? '…' : app['label']!.toUpperCase()}',
          onTap: () => openGenerated(context, path),
          onLongPress: () => showFileMenu(context, path),
        ),
      ],
    );
  }

  Widget _msg(String t) => Center(
    child: Padding(
      padding: const EdgeInsets.all(8),
      child: Text(
        t,
        style: Px.text.copyWith(color: Px.dimText),
        textAlign: TextAlign.center,
      ),
    ),
  );

  /// Vista grande: interactiva (el html se puede usar), con ABRIR CON arriba.
  void _expand(BuildContext context, String local, String kind) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (ctx) => Scaffold(
        backgroundColor: Px.bg,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    PixelTile(autofocus: true, label: '< VOLVER', onTap: () => Navigator.pop(ctx)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: PixelTile(
                        label: 'ABRIR CON…',
                        onTap: () => openGenerated(ctx, path),
                        onLongPress: () => showFileMenu(ctx, path),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: Container(
                    clipBehavior: Clip.hardEdge,
                    decoration: Px.box(),
                    child: _Preview(local: local, kind: kind, id: id, thumb: false),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// Contenido de la vista previa: [thumb] es la miniatura (sin interacción); si no, la vista grande.
class _Preview extends StatefulWidget {
  const _Preview({required this.local, required this.kind, required this.id, required this.thumb});

  final String local;
  final String kind;
  final String id;
  final bool thumb;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  WebViewController? web;

  @override
  void initState() {
    super.initState();
    if (widget.kind == 'html') {
      web = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(Colors.white)
        ..loadHtmlString(File(widget.local).readAsStringSync());
    }
  }

  @override
  Widget build(BuildContext context) {
    switch (widget.kind) {
      case 'html':
        final w = WebViewWidget(controller: web!);
        // miniatura: se ve la página pero no se toca (el toque es para agrandar)
        return widget.thumb ? IgnorePointer(child: w) : w;
      case 'imagen':
        return _image(FileImage(File(widget.local)));
      case 'pdf' || 'video':
        return FutureBuilder<String?>(
          future: _thumb(widget.id, widget.local),
          builder: (context, s) => s.data == null
              ? Center(
                  child: Text(
                    s.connectionState == ConnectionState.done ? 'sin vista previa' : 'cargando…',
                    style: Px.text.copyWith(color: Px.dimText),
                  ),
                )
              : _image(FileImage(File(s.data!))),
        );
      default:
        return const SizedBox.shrink(); // los demás tipos no tienen vista previa
    }
  }

  Widget _image(ImageProvider p) => widget.thumb
      ? Image(image: p, fit: BoxFit.cover, alignment: Alignment.topCenter, width: double.infinity)
      : InteractiveViewer(
          maxScale: 6,
          child: Center(child: Image(image: p)),
        );
}

/// Instala un APK del almacenamiento compartido por el shell (`cat | pm install -S`, ver [installCmd]).
/// Si no se puede, abre la app Descargas para que lo toque ahí.
Future<void> installBuiltApk(String path) async {
  try {
    final r = await runShell(installCmd(path));
    if (r?['code'] == 0) {
      bridge.say('Instalando ${baseName(path)}…');
      // si el APK no es el launcher, el resultado se alcanza a leer
      await Future.delayed(const Duration(seconds: 6));
      final log = await runShell('cat $installLog');
      final out = '${log?['out']}'.trim();
      if (out.isNotEmpty) bridge.say(out);
      return;
    }
  } catch (_) {}
  final err = await native.invokeMethod<String>('openDownloads');
  bridge.say(err == null ? 'Tocá ${baseName(path)} en Descargas para instalarlo.' : 'No pude abrir Descargas: $err');
}

/// Recuadro de un APK recién compilado: tocar = instalar; mantener = copiar la ruta.
class ApkCard extends StatelessWidget {
  const ApkCard({super.key, required this.path});

  final String path;

  @override
  Widget build(BuildContext context) => PixelTile(
    maxLines: 2,
    label: '▣ ${baseName(path)}\nTOCAR PARA INSTALAR',
    onTap: () => installBuiltApk(path),
    onLongPress: () => showPixelMenu(context, baseName(path), [
      ('Instalar', () => installBuiltApk(path)),
      ('Copiar ruta', () => Clipboard.setData(ClipboardData(text: path))),
    ]),
  );
}

/// Vista WEB de TERMINAL: los html que armó Claude en la sesión, abiertos en un navegador interno
/// que ocupa el lugar de la consola. [paths] va del más nuevo al más viejo.
class HtmlPane extends StatefulWidget {
  const HtmlPane({super.key, required this.paths});

  final List<String> paths;

  @override
  State<HtmlPane> createState() => _HtmlPaneState();
}

class _HtmlPaneState extends State<HtmlPane> {
  final controller = WebViewController()..setJavaScriptMode(JavaScriptMode.unrestricted);
  String? shown; // ruta (de Debian) cargada ahora
  String? error;
  String? loading;

  @override
  void initState() {
    super.initState();
    if (widget.paths.isNotEmpty) _open(widget.paths.first);
  }

  Future<void> _open(String path) async {
    setState(() {
      loading = path;
      error = null;
    });
    try {
      final local = await bridge.fetchFile(path);
      await controller.loadFile(local);
      if (mounted) setState(() => shown = path);
    } catch (e) {
      if (mounted) setState(() => error = e is PlatformException ? (e.message ?? e.code).split('\n').first : '$e');
    } finally {
      if (mounted) setState(() => loading = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.paths.isEmpty) {
      return Center(
        child: Text(
          'Claude todavía no armó ningún html en esta sesión.',
          style: Px.text.copyWith(color: Px.dimText),
          textAlign: TextAlign.center,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final p in widget.paths)
              PixelTile(label: '${p == shown ? '▶ ' : ''}${baseName(p)}', selected: p == shown, onTap: () => _open(p)),
            if (shown != null)
              PixelTile(label: 'ABRIR CON…', onTap: () => openGenerated(context, shown!, choose: true)),
          ],
        ),
        if (loading != null || error != null)
          Text(error ?? 'Trayendo ${baseName(loading!)}…', style: Px.text.copyWith(color: Px.accent)),
        const SizedBox(height: 8),
        Expanded(
          child: Container(
            clipBehavior: Clip.hardEdge,
            decoration: Px.box(),
            child: WebViewWidget(controller: controller),
          ),
        ),
      ],
    );
  }
}

/// Lo que la vista GIT dibuja de una respuesta del engine: se parsea y acomoda una sola vez.
class _GitView {
  _GitView(Map r)
    : branch = '${r['branch']}',
      status = parseStatus('${r['status']}'),
      log = '${r['log']}',
      graph = r['graph'] is String ? layoutGraph(parseGitLog(r['graph'] as String)) : const [],
      branches = '${r['branches'] ?? ''}'.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty && !e.endsWith('/HEAD')).toList() {
    pushed = pushedHashes([for (final g in graph) g.commit]);
    lanes = graphWidth(graph);
  }
  final String branch, log;
  final GitStatus status;
  final List<GraphRow> graph;
  final List<String> branches;
  late final Set<String> pushed;
  late final int lanes;
}

/// Vista GIT de TERMINAL: rama, estado y árbol de commits del repo de la sesión (lo corre el engine).
class GitPane extends StatefulWidget {
  const GitPane({super.key, required this.cwd});

  final String cwd;

  @override
  State<GitPane> createState() => _GitPaneState();
}

class _GitPaneState extends State<GitPane> {
  static const _page = 120; // commits por tanda
  static const _gitRow = 56.0; // alto de una fila del árbol
  static const _gitGraphMax = 120.0; // ancho máximo del dibujo; con más carriles se angostan

  int limit = _page;
  String? ref; // una sola rama (null = todas)
  String? selected; // hash del commit abierto
  late Future<_GitView> view = _load();

  Future<_GitView> _load() => bridge.gitInfo(widget.cwd, limit: limit, ref: ref).then(_GitView.new);

  void _reload() => setState(() => view = _load());

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      FutureBuilder<_GitView>(
        future: view,
        builder: (context, snap) => Row(
          children: [
            PixelTile(label: 'REFRESCAR', onTap: _reload),
            const SizedBox(width: 8),
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: PixelTile(
                  label: 'VER: ${ref ?? 'TODAS'}',
                  onTap: () => _pickRef(snap.data?.branches ?? const []),
                ),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 8),
      Expanded(
        child: FutureBuilder<_GitView>(
          future: view,
          builder: (context, snap) {
            if (snap.hasError) {
              final e = snap.error;
              return Text(
                e is PlatformException ? (e.message ?? e.code) : '$e',
                style: Px.text.copyWith(color: Px.dimText),
              );
            }
            final v = snap.data;
            if (v == null) return Text('cargando…', style: Px.text.copyWith(color: Px.dimText));
            final small = Px.text.copyWith(fontSize: Px.sz(16));
            final more = v.graph.length >= limit; // si vino justo el límite, puede haber más
            return ListView.builder(
              padding: const EdgeInsets.only(right: Px.unit * 2, bottom: Px.unit * 2),
              // sin árbol (puente viejo): el historial en texto de siempre
              itemCount: 1 + (v.graph.isEmpty ? 1 : v.graph.length + (more ? 1 : 0)),
              itemBuilder: (context, i) {
                if (i == 0) return _header(v);
                if (v.graph.isEmpty) return Text(v.log, style: small);
                if (i > v.graph.length) {
                  return Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: PixelTile(
                      label: 'CARGAR MÁS (+$_page)',
                      onTap: () {
                        limit += _page;
                        _reload();
                      },
                    ),
                  );
                }
                return _row(v, v.graph[i - 1]);
              },
            );
          },
        ),
      ),
    ],
  );

  /// Rama actual, cuánto adelanta/atrasa respecto de origin y resumen de archivos; tocarlo lista los archivos.
  Widget _header(_GitView v) {
    final s = v.status;
    final nMod = s.files.where((f) => f.modified || f.staged).length, nNew = s.files.where((f) => f.untracked).length;
    final sync = [
      if (s.ahead > 0) '↑${s.ahead}',
      if (s.behind > 0) '↓${s.behind}',
    ].join(' ');
    final summary = s.clean
        ? 'LIMPIO'
        : [if (nMod > 0) '$nMod CON CAMBIOS', if (nNew > 0) '$nNew SIN SEGUIMIENTO'].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: PixelTile(
        label: 'RAMA ${s.branch.isEmpty ? v.branch : s.branch}${s.upstream == null ? '' : ' → ${s.upstream}'}'
            '${sync.isEmpty ? '' : '  $sync'}\n$summary',
        maxLines: 2,
        onTap: () => _statusDialog(s),
      ),
    );
  }

  Widget _chip(GitRef r) {
    final (bg, label) = switch (r.kind) {
      RefKind.head => (Px.accent, r.name == 'HEAD' ? 'HEAD' : '▸${r.name}'),
      RefKind.branch => (Px.lane(2), r.name),
      RefKind.remote => (Px.dimText, r.name),
      RefKind.tag => (Px.lane(5), '#${r.name}'),
    };
    return Container(
      margin: const EdgeInsets.only(right: 4),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      color: bg,
      child: Text(label, style: Px.text.copyWith(fontSize: Px.sz(14), color: Px.bg), maxLines: 1),
    );
  }

  Widget _row(_GitView v, GraphRow row) {
    final c = row.commit;
    final head = c.refs.any((x) => x.kind == RefKind.head);
    final lane = laneWidth(v.lanes, _gitGraphMax);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final meta = [c.short, c.author, ago(now, c.time)].where((e) => e.isNotEmpty).join(' · ');
    return SizedBox(
      height: _gitRow,
      child: Row(
        children: [
          ClipRect(
            child: CustomPaint(
              size: Size(v.lanes * lane, _gitRow),
              painter: GraphPainter(row, lane, head: head),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: PixelTile(label: c.subject, selected: selected == c.hash, onTap: () => _detail(c)),
                ),
                SizedBox(
                  height: 18,
                  child: ClipRect(
                    child: Row(
                      children: [
                        for (final r in c.refs.take(3)) _chip(r),
                        if (c.refs.length > 3) Text('+${c.refs.length - 3} ', style: Px.text.copyWith(fontSize: Px.sz(14), color: Px.dimText)),
                        if (!v.pushed.contains(c.hash))
                          Text('↑ ', style: Px.text.copyWith(fontSize: Px.sz(14), color: Px.accent)),
                        Flexible(
                          child: Text(
                            meta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Px.text.copyWith(fontSize: Px.sz(14), color: Px.dimText),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _pickRef(List<String> branches) => showPixelMenu(context, 'VER RAMA', [
    ('TODAS', () {
      ref = null;
      limit = _page;
      _reload();
    }),
    for (final b in branches)
      (b, () {
        ref = b;
        limit = _page;
        _reload();
      }),
  ]);

  /// Archivos del working tree (modificados, en stage y sin seguimiento).
  void _statusDialog(GitStatus s) => showPixelDialog<void>(
    context,
    'ESTADO',
    (ctx) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (s.clean) Text('Sin cambios.', style: Px.text.copyWith(color: Px.dimText)),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.5),
          child: SingleChildScrollView(
            child: Text.rich(
              TextSpan(
                children: [
                  for (final f in s.files)
                    TextSpan(
                      text: '${f.untracked ? '?' : f.staged && f.modified ? 'M+' : f.staged ? 'S' : 'M'} ${f.path}\n',
                      style: Px.code.copyWith(color: f.untracked ? Px.dimText : f.staged ? Px.lane(0) : Px.lane(5)),
                    ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        PixelTile(autofocus: true, label: 'CERRAR', onTap: () => Navigator.pop(ctx)),
      ],
    ),
  );

  /// Detalle de un commit: encabezado, mensaje y archivos con +/−; tocar un archivo muestra su diff.
  void _detail(GitCommit c) {
    setState(() => selected = c.hash);
    showPixelDialog<void>(
      context,
      c.short,
      (ctx) => FutureBuilder<String>(
        future: bridge.gitShow(widget.cwd, c.hash),
        builder: (context, snap) {
          if (snap.hasError) return Text('${snap.error}', style: Px.text.copyWith(color: Px.dimText));
          if (!snap.hasData) return Text('cargando…', style: Px.text.copyWith(color: Px.dimText));
          final d = parseCommitDetail(snap.data!);
          final dim = Px.text.copyWith(fontSize: Px.sz(16), color: Px.dimText);
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('${d.author} · ${d.date}', style: dim),
              if (c.refs.isNotEmpty) ...[
                const SizedBox(height: 4),
                Wrap(runSpacing: 4, children: [for (final r in c.refs) _chip(r)]),
              ],
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.45),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(d.message, style: Px.text),
                      const SizedBox(height: 8),
                      Text('${d.files.length} ARCHIVOS', style: Px.text.copyWith(color: Px.accent)),
                      for (final f in d.files)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: PixelTile(
                            label: '${f.add == null ? 'bin' : '+${f.add} −${f.del}'}  ${f.path}',
                            maxLines: 2,
                            onTap: () => _diff(c, f.path),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  PixelTile(autofocus: true, label: 'COPIAR HASH', onTap: () => Clipboard.setData(ClipboardData(text: c.hash))),
                  const SizedBox(width: 8),
                  PixelTile(label: 'CERRAR', onTap: () => Navigator.pop(ctx)),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  /// Diff de un archivo de un commit, con el resaltado de diffs del chat.
  void _diff(GitCommit c, String file) => showPixelDialog<void>(
    context,
    baseName(file),
    (ctx) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FutureBuilder<String>(
          future: bridge.gitDiff(widget.cwd, c.hash, file),
          builder: (context, snap) => ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.55),
            child: SingleChildScrollView(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: snap.hasData
                    ? Text.rich(TextSpan(children: highlight(snap.data!.isEmpty ? '(sin cambios de texto)' : snap.data!, 'diff')))
                    : Text(snap.hasError ? '${snap.error}' : 'cargando…', style: Px.code.copyWith(color: Px.dimText)),
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        PixelTile(autofocus: true, label: 'CERRAR', onTap: () => Navigator.pop(ctx)),
      ],
    ),
  );
}

/// ¿Este bloque de código es un diagrama mermaid? (por la primera palabra, porque mdBlocks no guarda el lenguaje)
bool isMermaid(String code) => RegExp(
  r'^\s*(graph|flowchart|sequenceDiagram|classDiagram|stateDiagram(-v2)?|erDiagram|journey|gantt|pie|mindmap|timeline|gitGraph|xychart-beta|quadrantChart|sankey-beta)\b',
).hasMatch(code);

String _hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

/// Html que dibuja [code] con mermaid (de jsdelivr) en tema oscuro, ajustado al ancho. Con [inline] usa los colores
/// de `Px`, etiquetas SVG puras y le avisa a Flutter por el canal `Mermaid` el tamaño y un PNG del resultado
/// ({w, h, png} o {err}); así el chat puede guardar la imagen y soltar el webview.
String mermaidHtml(String code, {bool inline = false}) {
  final esc = code.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
  if (!inline) {
    return '''<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{margin:0;padding:8px;background:#111;color:#eee}.mermaid{text-align:center}svg{max-width:100%;height:auto}</style></head>
<body><pre class="mermaid">$esc</pre>
<script type="module">import m from 'https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs';
m.initialize({startOnLoad:true,theme:'dark'});</script></body></html>''';
  }
  final bg = _hex(Px.bg), fg = _hex(Px.fg), accent = _hex(Px.accent), dim = _hex(Px.dim);
  return '''<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{margin:0;background:$bg}svg{max-width:100%;height:auto}#src{display:none}</style></head>
<body><pre id="src">$esc</pre><div id="out"></div>
<script type="module">
import m from 'https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs';
const post = o => Mermaid.postMessage(JSON.stringify(o));
m.initialize({startOnLoad:false,theme:'base',htmlLabels:false,flowchart:{htmlLabels:false},
  themeVariables:{background:'$bg',primaryColor:'$dim',primaryTextColor:'$fg',primaryBorderColor:'$accent',
  lineColor:'$accent',secondaryColor:'$dim',tertiaryColor:'$bg',textColor:'$fg',fontSize:'14px'}});
try {
  const {svg} = await m.render('g', document.getElementById('src').textContent);
  document.getElementById('out').innerHTML = svg;
  const d = new DOMParser().parseFromString(svg, 'image/svg+xml').documentElement;
  const vb = (d.getAttribute('viewBox') || '').split(/[ ,]+/).map(Number);
  const w = vb[2] || 600, h = vb[3] || 300;
  d.setAttribute('width', w); d.setAttribute('height', h); d.style.maxWidth = '';
  const img = new Image();
  img.onload = () => {
    try {
      const k = 2, c = document.createElement('canvas'); c.width = w * k; c.height = h * k;
      const x = c.getContext('2d'); x.fillStyle = '$bg'; x.fillRect(0, 0, c.width, c.height);
      x.drawImage(img, 0, 0, c.width, c.height);
      post({w, h, png: c.toDataURL('image/png')});
    } catch (e) { post({w, h}); }
  };
  img.onerror = () => post({w, h});
  img.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(new XMLSerializer().serializeToString(d));
} catch (e) { post({err: String((e && e.message) || e).split('\\n')[0]}); }
</script></body></html>''';
}

class _MermaidShot {
  double? w, h; // tamaño natural del diagrama
  Uint8List? png;
  String? err;
}

/// Lo ya dibujado, por código: al volver a pasar por la pantalla se muestra la imagen sin abrir otro webview.
final _mermaidShots = <String, _MermaidShot>{};
Future<void> _mermaidTurn = Future.value(); // de a un diagrama por vez: cada webview pesa

/// Diagrama mermaid dentro del chat: un webview sin toques (el scroll es de la lista) lo dibuja una vez, devuelve
/// un PNG y de ahí en más se muestra la imagen. Si el PNG falla se deja el webview a la vista.
class MermaidInline extends StatefulWidget {
  const MermaidInline({super.key, required this.code});

  final String code;

  @override
  State<MermaidInline> createState() => _MermaidInlineState();
}

class _MermaidInlineState extends State<MermaidInline> {
  WebViewController? controller;
  late final _MermaidShot shot = _mermaidShots[widget.code] ??= () {
    if (_mermaidShots.length > 40) _mermaidShots.remove(_mermaidShots.keys.first);
    return _MermaidShot();
  }();

  @override
  void initState() {
    super.initState();
    if (shot.png == null && shot.err == null) _start();
  }

  Future<void> _start() async {
    final prev = _mermaidTurn, done = Completer<void>();
    _mermaidTurn = done.future;
    await prev;
    if (!mounted) return done.complete();
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Px.bg)
      ..addJavaScriptChannel(
        'Mermaid',
        onMessageReceived: (m) {
          try {
            final o = jsonDecode(m.message) as Map;
            shot
              ..err = o['err'] as String?
              ..w = (o['w'] as num?)?.toDouble() ?? shot.w
              ..h = (o['h'] as num?)?.toDouble() ?? shot.h;
            final png = o['png'];
            if (png is String && png.contains(',')) shot.png = base64Decode(png.split(',').last);
          } catch (_) {}
          if (!done.isCompleted) done.complete();
          if (mounted) setState(() {});
        },
      )
      ..loadHtmlString(mermaidHtml(widget.code, inline: true));
    setState(() {});
    Future.delayed(const Duration(seconds: 25), () {
      if (!done.isCompleted) done.complete(); // sin red o colgado: no frena al resto
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final dim = Px.text.copyWith(color: Px.dimText);
      if (shot.err != null) return Text('Diagrama inválido: ${shot.err}', style: dim);
      final w = shot.w, h = shot.h;
      if (shot.png != null && w != null) {
        return Align(
          alignment: Alignment.centerLeft,
          child: Image.memory(shot.png!, width: min(c.maxWidth, w), fit: BoxFit.contain, gaplessPlayback: true),
        );
      }
      final height = w != null && h != null ? c.maxWidth * h / w : 160.0;
      return SizedBox(
        height: height,
        child: controller == null
            ? Center(child: Text('dibujando diagrama…', style: dim))
            : ClipRect(child: IgnorePointer(child: WebViewWidget(controller: controller!))),
      );
    },
  );
}

/// Diagrama mermaid en un navegador interno.
class MermaidView extends StatefulWidget {
  const MermaidView({super.key, required this.code});

  final String code;

  @override
  State<MermaidView> createState() => _MermaidViewState();
}

class _MermaidViewState extends State<MermaidView> {
  late final controller = WebViewController()
    ..setJavaScriptMode(JavaScriptMode.unrestricted)
    ..loadHtmlString(mermaidHtml(widget.code));

  @override
  Widget build(BuildContext context) => Container(
    height: MediaQuery.sizeOf(context).height * 0.6,
    clipBehavior: Clip.hardEdge,
    decoration: Px.box(),
    child: WebViewWidget(controller: controller),
  );
}

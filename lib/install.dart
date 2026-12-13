import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';

import 'apps.dart';
import 'claude.dart';
import 'git_install.dart';

/// Carpeta definitiva de Claude sin Termux: la del usuario shell (uid 2000), fuera de los datos de la app,
/// así limpiar la app no la borra. Ver docs/termux-propio.md (S4).
const pixelRoot = '/data/local/tmp/pixel';
const _glibcLibs = {'ld-linux-aarch64.so.1', 'libc.so.6', 'libm.so.6', 'libdl.so.2', 'libpthread.so.0', 'librt.so.1'};
const _debPool = 'https://deb.debian.org/debian/pool/main/g/glibc/';
const _bashUrl = 'https://github.com/robxu9/bash-static/releases/download/5.2.015-1.2.3-2/bash-linux-aarch64';
const _bashSha = '8877ad33344af461ed801066322fd9a7808cd73e4e81087da228e32e8fad54ca';
const _rgUrl =
    'https://github.com/BurntSushi/ripgrep/releases/download/16.0.0/ripgrep-16.0.0-aarch64-unknown-linux-musl.tar.gz';
const _rgSha = '374f1886be881e8e8683d7107278f7af1b6017fda75eb97de71f5783f42b0110';
const _releases = 'https://downloads.claude.ai/claude-code-releases';

/// Comando que corre claude con el loader glibc explícito (no hay /lib64 en Android). Empieza con `env`: sirve con `exec`.
String claudeCmd(String args) =>
    'env HOME=$pixelRoot/home SHELL=$pixelRoot/bin/bash PATH=$pixelRoot/bin:\$PATH NO_PROXY=127.0.0.1,localhost $pixelRoot/lib/ld-linux-aarch64.so.1 --library-path $pixelRoot/lib $pixelRoot/lib/claude $args';

final installer = Installer();

/// Instalador de primer uso: libs glibc (del .deb de Debian) y el binario de claude (~330 MB, con sha256 del
/// manifest oficial) bajados por el server propio. Nada va en el APK.
class Installer extends ChangeNotifier {
  bool running = false;
  String stage = '';
  double? progress; // 0..1 si se sabe
  String? error;
  String? version; // lo instalado, o null

  Future<void> check() async {
    final r = await runShell(claudeCmd('--version'));
    version = r?['code'] == 0 ? '${r?['out']}'.trim() : null;
    notifyListeners();
  }

  void _set(String s, [double? p]) {
    stage = s;
    progress = p;
    notifyListeners();
  }

  Future<String> _get(String url) async {
    final c = HttpClient();
    try {
      final res = await (await c.getUrl(Uri.parse(url))).close();
      if (res.statusCode != 200) throw 'HTTP ${res.statusCode} en $url';
      return await res.transform(utf8.decoder).join();
    } finally {
      c.close();
    }
  }

  Future<Uint8List> _getBytes(String url) async {
    final c = HttpClient();
    try {
      final res = await (await c.getUrl(Uri.parse(url))).close();
      if (res.statusCode != 200) throw 'HTTP ${res.statusCode} en $url';
      final b = BytesBuilder(copy: false);
      await for (final chunk in res) {
        b.add(chunk);
      }
      return b.takeBytes();
    } finally {
      c.close();
    }
  }

  /// Instala lo que falte. [extDir]: carpeta externa de la app (la app la escribe, el shell la lee).
  Future<void> start() async {
    final dir = await native.invokeMethod<String>('extDir');
    if (dir == null) {
      error = 'sin carpeta externa';
      notifyListeners();
      return;
    }
    await run(dir);
  }

  Future<void> run(String extDir) async {
    if (running) return;
    running = true;
    error = null;
    notifyListeners();
    try {
      final st = await shellStatus();
      if (st?['backend'] != 'server') throw 'Primero arrancá el server propio en SYS > SHELL PROPIO.';
      await runShell('mkdir -p $pixelRoot/bin $pixelRoot/lib $pixelRoot/home $pixelRoot/dl');
      await _libs(extDir);
      await _tools();
      await installGit(extDir, _set);
      await _claude();
      await check();
      if (version == null) throw 'claude no arranca después de instalar';
      _set('LISTO: $version');
      bridge.connect().ignore(); // ya se puede usar: engine propio, sin tocar CONECTAR
    } catch (e) {
      error = '$e';
      _set('ERROR');
    } finally {
      running = false;
      notifyListeners();
    }
  }

  Future<void> _libs(String extDir) async {
    final have = await runShell('ls $pixelRoot/lib');
    final names = '${have?['out']}'.split('\n').toSet();
    if (_glibcLibs.every(names.contains)) return;
    _set('Buscando libc6 en Debian…');
    final index = await _get(_debPool);
    final debs = RegExp(r'libc6_([^"]+\+deb\d+u\d+)_arm64\.deb').allMatches(index).map((m) => m[0]!).toSet().toList()
      ..sort((a, b) => _key(a).compareTo(_key(b)));
    if (debs.isEmpty) throw 'no encontré libc6 arm64 en Debian';
    _set('Bajando ${debs.last}…');
    final deb = await _getBytes('$_debPool${debs.last}');
    _set('Extrayendo libs glibc…');
    final files = extractGlibc(deb);
    final missing = _glibcLibs.difference(files.keys.toSet());
    if (missing.isNotEmpty) throw 'faltan en el .deb: ${missing.join(', ')}';
    final dir = Directory('$extDir/glibc')..createSync(recursive: true);
    for (final e in files.entries) {
      File('${dir.path}/${e.key}').writeAsBytesSync(e.value);
    }
    final r = await runShell('cp ${dir.path}/* $pixelRoot/lib/ && chmod 755 $pixelRoot/lib/*.so*');
    if (r?['code'] != 0) throw 'no pude copiar las libs: ${r?['err']}';
    dir.deleteSync(recursive: true);
  }

  /// Ordena nombres de .deb por versión (2.41-12+deb13u5 → partes numéricas).
  static String _key(String n) => RegExp(r'\d+').allMatches(n).map((m) => m[0]!.padLeft(5, '0')).join('.');

  /// bash y ripgrep estáticos (musl) en `$pixelRoot/bin`: la tool Bash de claude exige un shell POSIX real
  /// (medido: sin $SHELL válido responde "No suitable shell found"). Fijados por sha256.
  Future<void> _tools() async {
    final have = await runShell('ls $pixelRoot/bin');
    final names = '${have?['out']}'.split('\n').toSet();
    Future<void> get(String what, String script, String sha, String file) async {
      _set('Bajando $what…');
      final r = await runShell(script);
      if (r?['code'] != 0) throw 'no pude bajar $what: ${r?['err']}';
      final h = await runShell('sha256sum $file');
      if (!'${h?['out']}'.startsWith(sha)) {
        await runShell('rm -f $file');
        throw 'sha256 de $what no coincide';
      }
    }

    if (!names.contains('bash')) {
      await get(
        'bash',
        'cd $pixelRoot/bin && curl -fsSL -o bash $_bashUrl && chmod 755 bash',
        _bashSha,
        '$pixelRoot/bin/bash',
      );
    }
    if (!names.contains('rg')) {
      await get(
        'ripgrep',
        'cd $pixelRoot/dl && curl -fsSL -o rg.tgz $_rgUrl',
        _rgSha,
        '$pixelRoot/dl/rg.tgz',
      );
      final r = await runShell(
        'cd $pixelRoot/dl && tar xzf rg.tgz && cp ripgrep-*/rg ../bin/rg && chmod 755 ../bin/rg; rm -rf rg.tgz ripgrep-*',
      );
      if (r?['code'] != 0) throw 'no pude instalar rg: ${r?['err']}';
    }
  }

  Future<void> _claude() async {
    _set('Consultando versión de claude…');
    final latest = (await _get('$_releases/latest')).trim();
    final manifest = jsonDecode(await _get('$_releases/$latest/manifest.json')) as Map;
    final plat = (manifest['platforms'] as Map)['linux-arm64'] as Map;
    final sha = plat['checksum'] as String, size = plat['size'] as int;
    final cur = await runShell('cat $pixelRoot/lib/claude.version');
    if ('${cur?['out']}'.trim() == latest) return;
    await runShell('rm -f $pixelRoot/dl/claude $pixelRoot/dl/st');
    await runShell(
      'cd $pixelRoot/dl && (setsid nohup sh -c "curl -fsSL -o claude $_releases/$latest/linux-arm64/claude; '
      'echo \\\$? > st" >/dev/null 2>&1 &)',
    );
    while (true) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final r = await runShell('cat $pixelRoot/dl/st 2>/dev/null; echo; stat -c %s $pixelRoot/dl/claude');
      final out = '${r?['out']}'.split('\n');
      final got = int.tryParse(out.last.trim() == '' && out.length > 1 ? out[out.length - 2] : out.last) ?? 0;
      _set('Bajando claude $latest: ${got ~/ 1000000} / ${size ~/ 1000000} MB', got / size);
      final code = out.first.trim();
      if (code.isNotEmpty) {
        if (code != '0') throw 'la descarga de claude falló (curl $code)';
        break;
      }
    }
    _set('Verificando sha256…');
    final h = await runShell('sha256sum $pixelRoot/dl/claude');
    if (!'${h?['out']}'.startsWith(sha)) throw 'sha256 de claude no coincide con el manifest';
    final m = await runShell(
      'chmod 755 $pixelRoot/dl/claude && mv $pixelRoot/dl/claude $pixelRoot/lib/claude && echo $latest > $pixelRoot/lib/claude.version',
    );
    if (m?['code'] != 0) throw 'no pude mover claude: ${m?['err']}';
  }
}

/// Saca de un .deb de libc6 las libs glibc que necesita claude: `{nombre: bytes}`.
/// Un .deb es un archivo `ar`; adentro `data.tar.xz` trae `usr/lib/aarch64-linux-gnu/…`.
Map<String, Uint8List> extractGlibc(Uint8List deb) {
  if (String.fromCharCodes(deb.sublist(0, 8)) != '!<arch>\n') throw 'no es un .deb';
  var p = 8;
  Uint8List? data;
  while (p + 60 <= deb.length) {
    final name = String.fromCharCodes(deb.sublist(p, p + 16)).trim();
    final size = int.parse(String.fromCharCodes(deb.sublist(p + 48, p + 58)).trim());
    p += 60;
    if (name.startsWith('data.tar.xz')) data = Uint8List.sublistView(deb, p, p + size);
    p += size + (size & 1);
  }
  if (data == null) throw 'el .deb no trae data.tar.xz';
  final tar = TarDecoder().decodeBytes(XZDecoder().decodeBytes(data));
  return {
    for (final f in tar)
      if (f.isFile && _glibcLibs.contains(f.name.split('/').last)) f.name.split('/').last: Uint8List.fromList(f.content),
  };
}

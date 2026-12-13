import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'claude.dart';
import 'engine.dart' show sq;

/// git para Claude sin Termux ni proot. No hay un git estático para arm64, así que se baja el git de Debian trixie
/// (la misma distro y glibc que el loader de `$pixelRoot/lib`) con las librerías de las que depende (curl, gnutls,
/// krb5…; la lista sale de las dependencias del índice de paquetes, no está fija) y se corre con el loader explícito
/// desde unos wrappers. Medido en el teléfono: init, commit, rebase, fetch y clone por HTTPS andan; el push llega a
/// GitHub y pide credenciales. Ver docs/termux-propio.md (S12).
const _root = '/data/local/tmp/pixel';
const _debian = 'https://deb.debian.org/debian/';
const _security = 'https://security.debian.org/debian-security/';

/// Un paquete del índice de Debian.
class DebInfo {
  DebInfo(this.name, this.file, this.sha, this.deps, this.base);
  final String name, file, sha, base;
  final List<String> deps;
  String get url => '$base$file';
}

/// Índices a consultar (el último pisa al anterior: updates y seguridad ganan).
const gitIndexes = [
  ('${_debian}dists/trixie/main/binary-arm64/Packages.gz', _debian),
  ('${_debian}dists/trixie-updates/main/binary-arm64/Packages.gz', _debian),
  ('${_security}dists/trixie-security/main/binary-arm64/Packages.gz', _security),
];

/// Paquetes que NO se bajan: son de Perl/documentación/certificados. (De libc6 solo se toma `libresolv.so.2`: el resto
/// ya está en `$_root/lib` y no se pisa nunca; ver [libc6Only].)
const _skip = {
  'perl', 'perl-base', 'git-man', 'liberror-perl', 'ca-certificates', 'debconf', 'dpkg', 'openssl',
};

/// Parsea un `Packages` de Debian y suma los paquetes a [into].
Map<String, DebInfo> parsePackages(String text, String base, [Map<String, DebInfo>? into]) {
  final out = into ?? {};
  for (final stanza in text.split(RegExp(r'\n\s*\n'))) {
    String? name, file, sha, deps;
    for (final l in stanza.split('\n')) {
      if (l.startsWith('Package: ')) name = l.substring(9).trim();
      if (l.startsWith('Filename: ')) file = l.substring(10).trim();
      if (l.startsWith('SHA256: ')) sha = l.substring(8).trim();
      if (l.startsWith('Depends: ')) deps = l.substring(9).trim();
    }
    if (name == null || file == null || sha == null) continue;
    out[name] = DebInfo(name, file, sha, parseDepends(deps ?? ''), base);
  }
  return out;
}

/// `a (>= 1), b | c, d:any` → [a, b, d] (de las alternativas se toma la primera; sin versiones ni arquitectura).
List<String> parseDepends(String s) => [
  for (final part in s.split(','))
    if (part.trim().isNotEmpty) part.split('|').first.replaceAll(RegExp(r'\(.*?\)'), '').split(':').first.trim(),
];

/// `git` y todo lo que necesita (solo librerías), sin lo que ya hay o no hace falta.
List<DebInfo> gitClosure(Map<String, DebInfo> index) {
  final todo = ['git'], seen = <String>{}, out = <DebInfo>[];
  while (todo.isNotEmpty) {
    final n = todo.removeLast();
    if (!seen.add(n) || _skip.contains(n)) continue;
    final d = index[n];
    if (d == null) continue; // virtual o de otra arquitectura
    if (n != 'git' && !n.startsWith('lib') && n != 'zlib1g') continue;
    out.add(d);
    if (n != 'libc6') todo.addAll(d.deps); // de libc6 no se sigue: solo se usa libresolv
  }
  return out;
}

/// Del `.deb` saca lo útil: `{elf: {nombre: bytes}, lib: {nombre: bytes}}`. Un `.deb` es un archivo `ar`; adentro
/// `data.tar.xz`. Las librerías van con el nombre del soname (los symlinks `libx.so.1 → libx.so.1.2.3` se copian).
({Map<String, Uint8List> elf, Map<String, Uint8List> lib}) extractGitDeb(Uint8List deb, {Set<String>? only}) {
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
  final elf = <String, Uint8List>{}, lib = <String, Uint8List>{};
  final files = <String, Uint8List>{}, links = <String, String>{};
  for (final f in TarDecoder().decodeBytes(XZDecoder().decodeBytes(data))) {
    var n = f.name;
    if (n.startsWith('./')) n = n.substring(2);
    final base = n.split('/').last;
    if (n == 'usr/bin/git' || (n.startsWith('usr/lib/git-core/') && const {
      'git-remote-http', 'git-http-fetch', 'git-http-push',
    }.contains(base))) {
      if (f.isFile) elf[base] = Uint8List.fromList(f.content);
    } else if (n.startsWith('usr/lib/aarch64-linux-gnu/') && n.indexOf('/', 26) < 0 && base.contains('.so')) {
      // ojo: el decodificador marca los symlinks también como archivo (vacío): se mira primero si es symlink
      if (f.isSymbolicLink) {
        links[base] = f.symbolicLink?.split('/').last ?? '';
      } else if (f.isFile) {
        files[base] = Uint8List.fromList(f.content);
      }
    }
  }
  // un archivo que solo es destino de un symlink se guarda con el nombre del symlink (el soname)
  final used = <String>{};
  for (final e in links.entries) {
    final target = files[e.value];
    if (target == null || e.key.endsWith('.so')) continue; // el `libx.so` de desarrollo no hace falta
    lib[e.key] = target;
    used.add(e.value);
  }
  for (final e in files.entries) {
    if (!used.contains(e.key)) lib[e.key] = e.value;
  }
  if (only != null) lib.removeWhere((k, _) => !only.contains(k));
  return (elf: elf, lib: lib);
}

/// Del paquete libc6 solo se toma esto (lo demás ya está en `$_root/lib`).
const libc6Only = {'libresolv.so.2'};

/// Un solo script con varios nombres: git llama a sus ayudantes por nombre (git-remote-https, git-upload-pack…) y
/// los busca en GIT_EXEC_PATH; los ELF glibc no se pueden ejecutar directo en Android, así que cada nombre es un
/// symlink a este script, que corre el ELF que corresponde con el loader explícito.
const gitWrapper = '''#!$_root/bin/bash
P=$_root
n=\${0##*/}
case \$n in
  git-remote-http|git-remote-https|git-remote-ftp|git-remote-ftps) real=git-remote-http ;;
  git-http-fetch|git-http-push) real=\$n ;;
  git) real=git ;;
  *) real=git; set -- "\${n#git-}" "\$@" ;;
esac
export GIT_EXEC_PATH=\$P/git/exec GIT_TEMPLATE_DIR=\$P/git/empty GIT_CONFIG_NOSYSTEM=1
export GIT_SSL_CAINFO=\$P/git/ca-bundle.crt
exec \$P/lib/ld-linux-aarch64.so.1 --library-path \$P/lib:\$P/git/lib \$P/git/elf/\$real "\$@"
''';

const _links = [
  'git', 'git-remote-http', 'git-remote-https', 'git-remote-ftp', 'git-remote-ftps', 'git-http-fetch', 'git-http-push',
  'git-upload-pack', 'git-receive-pack', 'git-upload-archive',
];

Future<Uint8List> _bytes(String url) async {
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

Future<bool> gitInstalled() async => (await runShell('$_root/bin/git --version'))?['code'] == 0;

/// Instala git en `$_root/git` y el comando en `$_root/bin/git`. [extDir]: carpeta externa de la app (la app escribe,
/// el shell lee); [say] recibe el avance.
Future<void> installGit(String extDir, void Function(String) say) async {
  if (await gitInstalled()) return;
  say('Buscando git en Debian…');
  final index = <String, DebInfo>{};
  for (final (url, base) in gitIndexes) {
    try {
      parsePackages(utf8.decode(GZipCodec().decode(await _bytes(url))), base, index);
    } catch (_) {} // un índice caído no frena a los demás
  }
  final debs = gitClosure(index);
  if (!debs.any((d) => d.name == 'git')) throw 'no encontré git en el índice de Debian';
  final dir = Directory('$extDir/gitdl')..createSync(recursive: true);
  final elf = <String, Uint8List>{}, lib = <String, Uint8List>{};
  final sums = <String, String>{};
  for (final (i, d) in debs.indexed) {
    say('Bajando git (${i + 1}/${debs.length}): ${d.name}');
    final b = await _bytes(d.url);
    final f = File('${dir.path}/${d.name}.deb')..writeAsBytesSync(b);
    sums[f.path] = d.sha;
    final x = extractGitDeb(b, only: d.name == 'libc6' ? libc6Only : null);
    elf.addAll(x.elf);
    lib.addAll(x.lib);
  }
  say('Verificando sha256…');
  final r = await runShell('sha256sum ${sums.keys.map(sq).join(' ')}');
  final got = {
    for (final l in '${r?['out']}'.split('\n'))
      if (l.trim().isNotEmpty) l.trim().split(RegExp(r'\s+')).last: l.trim().split(RegExp(r'\s+')).first,
  };
  for (final e in sums.entries) {
    if (got[e.key] != e.value) {
      dir.deleteSync(recursive: true);
      throw 'sha256 distinto en ${e.key.split('/').last}';
    }
  }
  if (!elf.containsKey('git') || !elf.containsKey('git-remote-http')) throw 'faltan binarios de git en los .deb';
  say('Instalando git…');
  final stage = Directory('$extDir/gitstage')..createSync(recursive: true);
  for (final sub in ['elf', 'lib']) {
    Directory('${stage.path}/$sub').createSync(recursive: true);
  }
  elf.forEach((n, b) => File('${stage.path}/elf/$n').writeAsBytesSync(b));
  lib.forEach((n, b) => File('${stage.path}/lib/$n').writeAsBytesSync(b));
  File('${stage.path}/_w').writeAsStringSync(gitWrapper);
  final g = '$_root/git';
  final c = await runShell(
    'rm -rf $g.new && mkdir -p $g.new/elf $g.new/lib $g.new/exec $g.new/empty && '
    'cp ${stage.path}/elf/* $g.new/elf/ && cp ${stage.path}/lib/* $g.new/lib/ && cp ${stage.path}/_w $g.new/exec/_w && '
    'chmod 755 $g.new/elf/* $g.new/lib/* $g.new/exec/_w && '
    'cd $g.new/exec && for n in ${_links.join(' ')}; do ln -sf _w \$n; done && '
    'cat /system/etc/security/cacerts/* > $g.new/ca-bundle.crt && '
    'cd $_root && rm -rf $g && mv $g.new $g && ln -sf $g/exec/_w $_root/bin/git',
  );
  dir.deleteSync(recursive: true);
  stage.deleteSync(recursive: true);
  if (c?['code'] != 0) throw 'no pude instalar git: ${c?['err']}';
  if (!await gitInstalled()) throw 'git no arranca después de instalar';
}

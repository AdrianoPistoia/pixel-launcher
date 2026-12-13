import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/git_install.dart';

const _sample = '''
Package: git
Version: 1:2.47.3-0+deb13u1
Depends: libc6 (>= 2.38), libcurl3t64-gnutls (>= 7.56.1), libexpat1 (>= 2.0.1), libpcre2-8-0 (>= 10.34), perl, zlib1g (>= 1:1.2.0), git-man (>> 1:2.47)
Filename: pool/main/g/git/git_2.47.3-0+deb13u1_arm64.deb
SHA256: aaa

Package: libcurl3t64-gnutls
Depends: libbrotli1 (>= 0.6.0), libgnutls30t64 (>= 3.8.1), libldap2 (>= 2.6.2) | libldap-2.5-0, ca-certificates
Filename: pool/main/c/curl/libcurl3t64-gnutls_8_arm64.deb
SHA256: bbb

Package: libbrotli1
Depends: libc6 (>= 2.17)
Filename: pool/main/b/brotli/libbrotli1_1_arm64.deb
SHA256: ccc

Package: libexpat1
Depends: libc6:any (>= 2.17)
Filename: pool/main/e/expat/libexpat1_2_arm64.deb
SHA256: ddd

Package: perl
Depends: libperl5.40
Filename: pool/main/p/perl/perl_5_arm64.deb
SHA256: eee

Package: libperl5.40
Filename: pool/main/p/perl/libperl5.40_5_arm64.deb
SHA256: fff
''';

void main() {
  test('parseDepends: sin versiones ni arquitectura, primera alternativa', () {
    expect(parseDepends('a (>= 1), b | c, d:any (>= 2)'), ['a', 'b', 'd']);
    expect(parseDepends(''), isEmpty);
  });

  test('gitClosure: git y sus librerías, sin perl, libc6, certificados ni lo que no está en el índice', () {
    final index = parsePackages(_sample, 'https://x/');
    final names = gitClosure(index).map((d) => d.name).toSet();
    expect(names, {'git', 'libcurl3t64-gnutls', 'libbrotli1', 'libexpat1'});
    expect(index['git']!.url, 'https://x/pool/main/g/git/git_2.47.3-0+deb13u1_arm64.deb');
  });

  test('un índice posterior pisa al anterior (updates gana)', () {
    final a = parsePackages('Package: libbrotli1\nFilename: viejo.deb\nSHA256: 1\n', 'a/');
    parsePackages('Package: libbrotli1\nFilename: nuevo.deb\nSHA256: 2\n', 'b/', a);
    expect(a['libbrotli1']!.url, 'b/nuevo.deb');
  });

  test('el wrapper corre el ELF con el loader explícito y despacha por nombre', () {
    expect(gitWrapper, contains('P=/data/local/tmp/pixel'));
    expect(gitWrapper, contains(r'$P/lib/ld-linux-aarch64.so.1 --library-path'));
    expect(gitWrapper, contains('git-remote-https'));
    expect(gitWrapper, contains(r'${n#git-}'));
  });

  // Prueba real con red: PIXEL_GIT_PROBE=<carpeta> baja y extrae todo como el instalador y deja elf/ y lib/ ahí.
  final probe = Platform.environment['PIXEL_GIT_PROBE'];
  test('descarga real: índice, dependencias y extracción', () async {
    Future<Uint8List> get(String url) async {
      final r = await Process.run('curl', ['-fsSL', url], stdoutEncoding: null);
      if (r.exitCode != 0) throw 'curl falló en $url';
      return Uint8List.fromList(r.stdout as List<int>);
    }

    final index = <String, DebInfo>{};
    for (final (url, base) in gitIndexes) {
      try {
        parsePackages(utf8.decode(GZipCodec().decode(await get(url))), base, index);
      } catch (_) {}
    }
    final debs = gitClosure(index);
    stdout.writeln('paquetes: ${debs.map((d) => d.name).join(' ')}');
    final elf = <String, Uint8List>{}, lib = <String, Uint8List>{};
    for (final d in debs) {
      final x = extractGitDeb(await get(d.url), only: d.name == 'libc6' ? libc6Only : null);
      elf.addAll(x.elf);
      lib.addAll(x.lib);
    }
    expect(elf.keys, containsAll(['git', 'git-remote-http']));
    expect(lib.keys, contains('libcurl-gnutls.so.4'));
    expect(lib.keys, contains('libresolv.so.2'));
    expect(lib.keys, isNot(contains('libc.so.6'))); // el loader y libc propios no se pisan
    for (final e in {'elf': elf, 'lib': lib}.entries) {
      Directory('$probe/${e.key}').createSync(recursive: true);
      e.value.forEach((n, b) => File('$probe/${e.key}/$n').writeAsBytesSync(b));
    }
    File('$probe/_w').writeAsStringSync(gitWrapper);
  }, skip: probe == null ? 'solo con PIXEL_GIT_PROBE=<carpeta>' : false, timeout: const Timeout(Duration(minutes: 5)));
}

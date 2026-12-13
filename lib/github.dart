import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'claude.dart';
import 'engine.dart' show sq;
import 'install.dart';
import 'ui.dart';
import 'utilities.dart' show openInBrowser;

const _home = '$pixelRoot/home';
const _git = 'HOME=$_home $pixelRoot/bin/git';

/// Pantalla de creación de token (clásico, con el permiso `repo` y la descripción ya completos).
const githubTokenUrl = 'https://github.com/settings/tokens/new?scopes=repo&description=Pixel%20Launcher';

/// Usuario y mail de commits que corresponden a un `GET /user` de GitHub (el mail es el noreply, no el real).
({String login, String name, String email}) githubIdentity(Map user) {
  final login = '${user['login']}';
  final name = (user['name'] as String?)?.trim();
  return (
    login: login,
    name: name == null || name.isEmpty ? login : name,
    email: '${user['id']}+$login@users.noreply.github.com',
  );
}

/// Línea de `~/.git-credentials` para [login] y [token] (el token no lleva caracteres que haya que escapar).
String credentialLine(String login, String token) => 'https://$login:$token@github.com';

/// Usuario conectado (null si no hay credencial guardada).
Future<String?> githubUser() async {
  final r = await runShell('cat $_home/.git-credentials 2>/dev/null');
  final m = RegExp(r'https://([^:\s]+):[^@\s]+@github\.com').firstMatch('${r?['out']}');
  return m?[1];
}

/// Pide el token con el navegador ya abierto en la página que lo crea, lo prueba contra la API, lo guarda y deja
/// git configurado (usuario, mail, almacén de credenciales). Devuelve un mensaje para mostrar.
Future<String> githubConnect(BuildContext context) async {
  await openInBrowser(githubTokenUrl);
  if (!context.mounted) return 'Cancelado.';
  final token = (await askText(
    context,
    'GITHUB: PEGÁ EL TOKEN',
    hint: 'En la página: Generate token, copialo y pegalo acá',
  ))?.trim();
  if (token == null || token.isEmpty) return 'Cancelado.';
  if (!RegExp(r'^[A-Za-z0-9_]+$').hasMatch(token)) return 'Ese texto no parece un token de GitHub.';
  final Map user;
  final c = HttpClient();
  try {
    final req = await c.getUrl(Uri.parse('https://api.github.com/user'));
    req.headers
      ..set('Authorization', 'Bearer $token')
      ..set('User-Agent', 'pixel-launcher');
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode == 401) return 'GitHub no aceptó el token (vencido o mal copiado).';
    if (res.statusCode != 200) return 'GitHub contestó ${res.statusCode}.';
    user = jsonDecode(body) as Map;
  } catch (e) {
    return 'No pude hablar con GitHub: $e';
  } finally {
    c.close();
  }
  final id = githubIdentity(user);
  final line = credentialLine(id.login, token);
  final r = await runShell(
    'mkdir -p $_home && umask 077 && printf %s\\\\n ${sq(line)} > $_home/.git-credentials && chmod 600 $_home/.git-credentials && '
    '$_git config --global credential.helper store && '
    '$_git config --global user.name ${sq(id.name)} && $_git config --global user.email ${sq(id.email)}',
  );
  if (r?['code'] != 0) return 'No pude guardar la credencial: ${r?['err']}';
  return 'GitHub conectado como ${id.login}.';
}

/// Borra la credencial guardada (el token sigue válido en GitHub hasta que lo revoques ahí).
Future<String> githubDisconnect() async {
  final r = await runShell('rm -f $_home/.git-credentials');
  return r?['code'] == 0
      ? 'GitHub desconectado. Revocá el token en github.com/settings/tokens.'
      : 'Falló: ${r?['err']}';
}

import 'dart:convert';

import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/widgets.dart';

import 'claude.dart';
import 'engine.dart' show sq;
import 'install.dart';
import 'ui.dart';

/// `claude auth status` → (logueado, mail). Medido: imprime JSON con `loggedIn` y `email`.
Future<(bool, String?)> claudeStatus() async {
  final r = await runShell(claudeCmd('auth status'));
  try {
    final j = jsonDecode('${r?['out']}') as Map;
    return (j['loggedIn'] == true, j['email'] as String?);
  } catch (_) {
    return (false, null);
  }
}

/// Saca la URL de OAuth del log de `claude auth login` (null si todavía no salió).
String? loginUrl(String log) => RegExp(r'https://claude\.ai/oauth/authorize\S+').firstMatch(log)?[0];

/// Login sin pantalla de shell (diseño y mediciones en docs/termux-propio.md, S3): arranca `claude auth login`
/// con stdin desde un archivo, abre la URL en el navegador, pide el código que muestra y lo pega.
/// Devuelve un mensaje para mostrar.
// [t]/[l]: el corchete evita que pkill -f se mate a sí mismo (el sh -c que lo corre también contiene el patrón)
const _kill = 'pkill -f "[t]ail -f $pixelRoot/home/in.txt"; pkill -f "[l]ib/claude auth login"';

Future<String> claudeLogin(BuildContext context) async {
  const h = '$pixelRoot/home';
  Map? r;
  try {
    // El kill va en su propia llamada: si compartiera línea de comando con el `tail -f`/`claude auth login` que se
    // lanzan, el `pkill -f` coincidiría con su propio sh -c y se mataría (código 143).
    await runShell(_kill);
    r = await runShell(
      'mkdir -p $h || exit 11; cd $h || exit 12; rm -f in.txt login.log; : > in.txt || exit 13; '
      '(setsid nohup sh -c ${sq('tail -f $h/in.txt | ${claudeCmd('auth login')} > $h/login.log 2>&1')} >/dev/null 2>&1 &); exit 0',
    );
  } catch (e) {
    return 'No pude arrancar el login: el shell propio no contesta ($e). Mirá SYS → SHELL PROPIO (¿server vivo tras instalar el APK?).';
  }
  if (r?['code'] != 0) {
    return 'No pude arrancar el login (código ${r?['code']}): ${'${r?['err']}${r?['out']}'.replaceAll('null', '').trim()}';
  }
  String? url;
  for (var i = 0; i < 40 && url == null; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    url = loginUrl('${(await runShell('cat $h/login.log'))?['out']}');
  }
  if (url == null) return 'claude no dio la URL de login (¿está instalado? ¿server propio andando?)';
  await AndroidIntent(action: 'action_view', data: url).launch();
  if (!context.mounted) return 'Login cancelado.';
  final code = await askText(
    context,
    'Pegá el código que muestra el navegador',
    hint: 'código#estado',
  );
  if (code == null || code.trim().isEmpty) {
    await runShell(_kill);
    return 'Login cancelado.';
  }
  await runShell('printf %s\\\\n ${sq(code.trim())} >> $h/in.txt');
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(const Duration(seconds: 1));
    final (ok, mail) = await claudeStatus();
    if (ok) {
      await runShell('$_kill; rm -f $h/in.txt');
      return 'Sesión iniciada${mail == null ? '' : ' como $mail'}.';
    }
  }
  await runShell(_kill);
  return 'El login no se confirmó: ¿el código estaba completo?';
}

Future<String> claudeLogout() async {
  final r = await runShell(claudeCmd('auth logout'));
  return r?['code'] == 0 ? 'Sesión cerrada.' : 'No pude cerrar la sesión: ${r?['err']}';
}

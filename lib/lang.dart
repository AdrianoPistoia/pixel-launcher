import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Idioma en que responde Claude: clave → (nombre para mostrar, nombre en español para el prompt).
/// El modo voz (`<voz>`) y las reglas del repo no dependen de esto.
const replyLangs = <String, (String, String)>{
  'es': ('ESPAÑOL', 'español rioplatense'),
  'en': ('ENGLISH', 'inglés'),
  'pt': ('PORTUGUÊS', 'portugués'),
  'ja': ('日本語 (JAPONÉS)', 'japonés'),
  'fr': ('FRANÇAIS', 'francés'),
  'de': ('DEUTSCH', 'alemán'),
  'it': ('ITALIANO', 'italiano'),
  'ko': ('한국어 (COREANO)', 'coreano'),
  'zh': ('中文 (CHINO)', 'chino simplificado'),
};

/// Idioma elegido; persistido en SharedPreferences (`reply_lang`). Cambia en caliente y la pantalla lo escucha.
final replyLang = ValueNotifier<String>('es');

String normLang(String? k) => replyLangs.containsKey(k) ? k! : 'es';

Future<String> loadReplyLang() async {
  final k = normLang(await SharedPreferencesAsync().getString('reply_lang'));
  replyLang.value = k;
  return k;
}

Future<void> setReplyLang(String k) async {
  replyLang.value = normLang(k);
  await SharedPreferencesAsync().setString('reply_lang', replyLang.value);
}

/// Consigna de sistema de la TERMINAL (`--append-system-prompt`) para el idioma [lang]. En español queda
/// igual que siempre; en otro idioma agrega el pedido de responder en él, con los títulos de los comandos
/// en ese idioma, sin tocar el idioma del repo (código, comentarios y commits siguen el CLAUDE.md).
String stylePrompt(String lang) {
  final name = replyLangs[normLang(lang)]!.$2;
  final es = normLang(lang) == 'es';
  return 'En este chat cada comando se muestra como una caja con un TÍTULO. Al usar Bash (o cualquier tool con campo `description`) '
      'completá siempre `description` con 3 a 6 palabras en ${es ? 'español' : name} que digan el OBJETIVO del comando, no qué hace '
      '(ej. "${es ? 'Instalar dependencias", "Ver qué ocupa espacio' : 'Install dependencies", "Check disk usage'}"). '
      'Ese título es lo que ve el usuario: no empieces los scripts con comentarios que expliquen para qué son.'
      '${es ? '' : '\n\nIdioma de respuesta: respondé siempre en $name, aunque el usuario te escriba en otro idioma, salvo que te pida expresamente cambiarlo. '
                'Esto vale para el texto del chat y los títulos; el código, los comentarios, los commits y la documentación del repo '
                'siguen las reglas del CLAUDE.md del proyecto, no este idioma.'}';
}

/// Idioma para el título automático de la sesión.
String titleLangName(String lang) => replyLangs[normLang(lang)]!.$2;

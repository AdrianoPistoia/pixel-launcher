# Spikes

Investigación y pruebas descartables, **fuera de `lib/` y de `android/`**: nada de acá entra al APK hasta que
se decida implementarlo. Cada spike tiene su carpeta, un `README.md` con lo que se averiguó, el plan y el
estado, y (si hace falta) código de prueba suelto.

| Carpeta | Pregunta | Estado |
|---|---|---|
| [`shizuku/`](shizuku/README.md) | ¿Cómo funciona Shizuku y cómo recrear "comandos como shell" dentro del launcher, sin Shizuku? | 🟡 investigado, spikes por correr |
| [`termux/`](termux/README.md) | ¿Cómo tener Debian + Node + Claude Code dentro del launcher, sin Termux? | 🟡 investigado, spikes por correr |

Reglas: un spike responde **una** pregunta con un criterio de éxito escrito antes; lo que se mide en el
teléfono se anota con modelo y versión de Android; lo que es hipótesis se marca como tal.

Dispositivo de referencia: RedMagic NX779J, Android 16 (SDK 36), Termux 0.118.3 (targetSdk 28), depuración
inalámbrica activada.

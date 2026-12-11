#!/usr/bin/env bash
# Lee por stdin el shared_prefs/s6.xml de la app de prueba y deja "puerto token" en /tmp/s6.cfg.
# Uso (Claude): android_shell "run-as ar.spike.adb cat shared_prefs/s6.xml"  → pegar el XML a este script.
python3 -I -c '
import re,sys
x=sys.stdin.read()
p=re.search(r"name=\"port\" value=\"(\d+)\"",x); t=re.search(r"name=\"token\">([^<]+)<",x)
if not (p and t): sys.exit("no encontré port/token en el XML")
open("/tmp/s6.cfg","w").write(f"{p.group(1)} {t.group(1)}\n"); print("ok: puerto",p.group(1))'

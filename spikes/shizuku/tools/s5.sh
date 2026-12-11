#!/usr/bin/env bash
# Paridad S5 contra el server S6 (necesita /tmp/s6.cfg o S6_PORT/S6_TOKEN; ver RUNBOOK.md).
# Corre: shell {code,out,err}, instalación de APK (dummy) y procesos fantasma. Sale ≠0 si algo falla.
cd "$(dirname "$0")" || exit 1
APK=${S5_APK:-/sdcard/Download/s5-dummy.apk}; PKG=ar.spike.adbdummy; TMP=/data/local/tmp/s5-dummy.apk
fail=0
t() { timeout 120 python3 -I s6.py --time --timeout 100 "$@"; }
check() { # check <nombre> <código esperado> <cmd...>
  local n=$1 want=$2; shift 2; local o; o=$(t "$@" 2>&1); local rc=$?
  if [ "$rc" = "$want" ]; then echo "OK   $n :: $(echo "$o" | tr '\n' ' ' | cut -c1-110)"
  else echo "FALLA $n (code=$rc, esperado $want) :: $(echo "$o" | tr '\n' ' ' | cut -c1-200)"; fail=1; fi
}
echo "== S5a shell"
check "id es uid 2000"            0 'id | grep -q "uid=2000(shell)"'
check "code distinto de 0"        1 ls /no/existe
check "stderr separado de stdout" 0 'ls /no/existe 2>&1 >/dev/null | grep -q "No such file"'
check "settings get"              0 settings get global adb_wifi_enabled
echo "== S5b instalar APK (dummy)"
t pm uninstall $PKG >/dev/null 2>&1
check "directo desde /sdcard (hoy: falla por SELinux, code 255)" 255 pm install -r -d "$APK"
check "A: cp a /data/local/tmp + pm install"  0 "cp $APK $TMP && pm install -r -d $TMP; r=\$?; rm -f $TMP; exit \$r"
check "pm path"                                0 pm path $PKG
check "desinstalar"                            0 pm uninstall $PKG
check "B: cat | pm install -S"                 0 "cat $APK | pm install -r -d -S \$(stat -c %s $APK)"
check "desinstalar"                            0 pm uninstall $PKG
echo "== S5c procesos fantasma (put idempotente: mismos valores que PERMISO SHIZUKU)"
check "put settings"      0 settings put global settings_enable_monitor_phantom_procs false
check "put device_config" 0 device_config put activity_manager max_phantom_processes 2147483647
check "get settings = false"       0 'settings get global settings_enable_monitor_phantom_procs | grep -qx false'
check "get device_config = max"    0 'device_config get activity_manager max_phantom_processes | grep -qx 2147483647'
echo; [ $fail = 0 ] && echo "S5: TODO OK" || echo "S5: HAY FALLAS"; exit $fail

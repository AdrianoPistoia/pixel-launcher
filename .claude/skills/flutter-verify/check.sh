#!/bin/sh
# Syncs the working tree (lib, test, pubspec, analysis options) into the proot build copy and runs analyze + test.
# Usage: sh .claude/skills/flutter-verify/check.sh [analyze|test|all]   (default: all)
set -eu
P=/data/local/tmp/pixel
SRC=$P/root/launcher
WORK_HOST=$P/build/ubuntu/root/work/launcher
MODE=${1:-all}
[ -d "$WORK_HOST" ] || { echo "No build copy at $WORK_HOST: run sandbox/scripts/build-launcher.sh once first" >&2; exit 1; }
(cd "$SRC" && tar -c lib test pubspec.yaml pubspec.lock analysis_options.yaml) | tar -x -C "$WORK_HOST"
CMD="cd /root/work/launcher && export PATH=\$PATH:/root/flutter/bin"
case "$MODE" in
  analyze) CMD="$CMD && flutter analyze" ;;
  test) CMD="$CMD && flutter test" ;;
  *) CMD="$CMD && flutter analyze && flutter test" ;;
esac
exec "$P/build/run.sh" bash -c "$CMD"

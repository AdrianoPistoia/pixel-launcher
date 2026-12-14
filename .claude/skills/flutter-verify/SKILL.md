---
name: flutter-verify
description: Run flutter analyze / flutter test / build the APK for this launcher. Use whenever you need to verify a Dart change; flutter is NOT on the Android PATH, it lives in the Ubuntu proot.
---

Flutter is not installed in the Android shell (`flutter: command not found` is expected). It lives in the Ubuntu proot at `/root/flutter` and is entered through `/data/local/tmp/pixel/build/run.sh`.

- Analyze + tests: `sh .claude/skills/flutter-verify/check.sh` (or `analyze` / `test` as the argument). It copies lib, test and pubspec into the proot build copy first, so uncommitted edits are checked.
- APK build (debug, signed with the sandbox keystore): `sh /sdcard/Documents/sandbox/scripts/build-launcher.sh`. It enforces branch and commit pins and installs nothing on the phone.
- No python3, node or dart on the Android PATH either; use the proot for anything else (`build/run.sh bash -c '...'`).

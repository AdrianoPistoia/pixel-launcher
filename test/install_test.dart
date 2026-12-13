import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pixel_launcher/install.dart';

void main() {
  test('extractGlibc saca las 6 libs de un .deb de libc6', () {
    final f = File('/tmp/debt/libc6_2.41-12+deb13u5_arm64.deb');
    if (!f.existsSync()) return; // el .deb de muestra solo está en la PC de desarrollo
    final libs = extractGlibc(f.readAsBytesSync());
    expect(libs.keys.toSet(), {
      'ld-linux-aarch64.so.1',
      'libc.so.6',
      'libm.so.6',
      'libdl.so.2',
      'libpthread.so.0',
      'librt.so.1',
    });
    expect(libs['libc.so.6']!.length, greaterThan(1000000));
  });
}

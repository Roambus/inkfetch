import 'dart:io';

import 'package:inkfetch/core/translate/hy_mt_engine.dart';

Future<void> main() async {
  final modelDir = Platform.environment['HYMT3_MODEL_DIR'] ??
      r'C:\Users\Just\AppData\Local\Temp\hymt3';
  final engine = HyMtEngine(modelDir: modelDir);
  try {
    final warm = Stopwatch()..start();
    await engine.warmUp();
    warm.stop();
    stdout.writeln('warmup_ms=${warm.elapsedMilliseconds}');
    stdout.writeln('device=${engine.deviceLabel} gpu=${engine.usingGpu}');
    for (final text in [
      'The quick brown fox jumps over the lazy dog.',
      'Hello, world!',
      'GitHub is where over 100 million developers shape the future of software together.',
    ]) {
      final sw = Stopwatch()..start();
      final out = await engine.translate([text], sourceLang: 'en', targetLang: 'zh');
      sw.stop();
      stdout.writeln('in=$text');
      stdout.writeln('out=${out.first}');
      stdout.writeln('ms=${sw.elapsedMilliseconds}');
    }
  } finally {
    await engine.dispose();
  }
}
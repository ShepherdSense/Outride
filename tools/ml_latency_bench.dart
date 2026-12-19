/// Reproduce the latency figures in docs/outride_ml_scope.md.
///
/// Loads the two SHIPPED model JSONs through the real Dart TinyMlp
/// kernel and times 20,000 inferences each (after a 1,000-inference
/// warmup), reporting microseconds per inference. The scope note's
/// 5.19 µs / 2.77 µs figures were measured this way on this Linux VM
/// (Dart JIT); a phone will differ — the script exists so anyone can
/// re-measure on their own machine rather than trusting the note.
///
/// Run from the repo root: `dart tools/ml_latency_bench.dart`
// ignore_for_file: avoid_print // dev-only bench: stdout is the output.
library;

import 'dart:convert';
import 'dart:io';

import 'package:outride/services/tiny_ml.dart';

void _bench(String name, String modelPath, List<double> x) {
  final modelJson = jsonDecode(
    File(modelPath).readAsStringSync(),
  ) as Map<String, dynamic>;
  final mlp = TinyMlp.fromJson(modelJson);
  for (var i = 0; i < 1000; i++) {
    mlp.predictProbs(x);
  }
  const runs = 20000;
  final sw = Stopwatch()..start();
  for (var i = 0; i < runs; i++) {
    mlp.predictProbs(x);
  }
  sw.stop();
  final usPer = sw.elapsedMicroseconds / runs;
  print('$name: ${usPer.toStringAsFixed(2)} us/inference '
      '($runs runs, Dart JIT, ${Platform.operatingSystem})');
}

void main() {
  final droneGolden = jsonDecode(
    File('test/drone_type_golden.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final noiseGolden = jsonDecode(
    File('test/noise_filter_golden.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  _bench(
    'drone_type_clf',
    'assets/models/drone_type_clf.json',
    (droneGolden['x'] as List).map((v) => (v as num).toDouble()).toList(),
  );
  _bench(
    'noise_filter',
    'assets/models/noise_filter.json',
    (noiseGolden['x'] as List).map((v) => (v as num).toDouble()).toList(),
  );
}

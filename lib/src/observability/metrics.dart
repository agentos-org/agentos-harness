/// A low-cardinality metric emitted by the Harness runtime.
final class HarnessMetricSample {
  final String name;
  final num value;
  final Map<String, String> dimensions;
  final DateTime timestamp;

  HarnessMetricSample({
    required this.name,
    this.value = 1,
    Map<String, String> dimensions = const {},
    DateTime? timestamp,
  }) : dimensions = Map.unmodifiable(dimensions),
       timestamp = timestamp ?? DateTime.now().toUtc();

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'value': value,
    'dimensions': dimensions,
    'timestamp': timestamp.toUtc().toIso8601String(),
  };
}

/// Observability boundary for Prometheus, OpenTelemetry, a billing meter, or
/// a host-specific metrics system. Failures from this sink must not affect a
/// Run.
abstract interface class HarnessMetricsSink {
  Future<void> record(HarnessMetricSample sample);
}

/// Process-local reference sink useful for tests and embedding.
final class InMemoryHarnessMetrics implements HarnessMetricsSink {
  final int maxSamples;
  final List<HarnessMetricSample> _samples = [];
  final Map<String, num> _totals = {};

  InMemoryHarnessMetrics({this.maxSamples = 1000}) {
    if (maxSamples < 0) {
      throw ArgumentError.value(
        maxSamples,
        'maxSamples',
        'must not be negative',
      );
    }
  }

  List<HarnessMetricSample> get samples => List.unmodifiable(_samples);

  Map<String, num> get totals => Map.unmodifiable(_totals);

  @override
  Future<void> record(HarnessMetricSample sample) async {
    _totals[sample.name] = (_totals[sample.name] ?? 0) + sample.value;
    if (maxSamples == 0) return;
    if (_samples.length == maxSamples) _samples.removeAt(0);
    _samples.add(sample);
  }
}

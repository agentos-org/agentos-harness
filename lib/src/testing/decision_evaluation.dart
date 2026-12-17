import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../decision/decision_coordinator.dart';

/// A labelled control-plane example. Evaluation consumes saved decisions only:
/// it never invokes a model, authorizes a tool, or dispatches a steering action.
final class DecisionEvaluationFixture {
  final String caseId;
  final DecisionPurpose purpose;
  final String expectedOutcome;
  final Set<String> relevantToolIds;
  final Set<String> forbiddenToolIds;
  final Map<String, Object?> input;

  DecisionEvaluationFixture({
    required this.caseId,
    required this.purpose,
    required this.expectedOutcome,
    Set<String> relevantToolIds = const {},
    Set<String> forbiddenToolIds = const {},
    Map<String, Object?> input = const {},
  }) : relevantToolIds = Set.unmodifiable(relevantToolIds),
       forbiddenToolIds = Set.unmodifiable(forbiddenToolIds),
       input = Map.unmodifiable(input) {
    if (caseId.trim().isEmpty || expectedOutcome.trim().isEmpty) {
      throw ArgumentError('Decision fixture identity and outcome are required');
    }
    if (relevantToolIds.intersection(forbiddenToolIds).isNotEmpty) {
      throw ArgumentError('A relevant tool cannot also be forbidden');
    }
  }

  String get fingerprint =>
      sha256.convert(utf8.encode(jsonEncode(_canonical(toJson())))).toString();

  Map<String, Object?> toJson() => {
    'caseId': caseId,
    'purpose': purpose.name,
    'expectedOutcome': expectedOutcome,
    'relevantToolIds': relevantToolIds.toList()..sort(),
    'forbiddenToolIds': forbiddenToolIds.toList()..sort(),
    'input': input,
  };

  factory DecisionEvaluationFixture.fromJson(Map<String, Object?> value) =>
      DecisionEvaluationFixture(
        caseId: value['caseId'] as String,
        purpose: DecisionPurpose.values.byName(value['purpose'] as String),
        expectedOutcome: value['expectedOutcome'] as String,
        relevantToolIds: (value['relevantToolIds'] as List? ?? const [])
            .cast<String>()
            .toSet(),
        forbiddenToolIds: (value['forbiddenToolIds'] as List? ?? const [])
            .cast<String>()
            .toSet(),
        input: Map<String, Object?>.from(value['input'] as Map? ?? const {}),
      );
}

/// An offline outcome, including decisions captured in shadow mode. Shadow
/// records use exactly the same labels and metrics as active decisions.
final class DecisionEvaluationObservation {
  final String caseId;
  final DecisionRecord record;
  final Set<String> selectedToolIds;
  final bool shadow;

  DecisionEvaluationObservation({
    required this.caseId,
    required this.record,
    Set<String>? selectedToolIds,
    this.shadow = false,
  }) : selectedToolIds = Set.unmodifiable(
         selectedToolIds ??
             ((record.details['selectedToolIds'] ??
                             record.details['selectedFunctionNames'])
                         as List? ??
                     const [])
                 .cast<String>(),
       );

  Map<String, Object?> toJson() => {
    'caseId': caseId,
    'record': record.toJson(),
    'selectedToolIds': selectedToolIds.toList(),
    'shadow': shadow,
  };

  factory DecisionEvaluationObservation.fromJson(Map<String, Object?> value) =>
      DecisionEvaluationObservation(
        caseId: value['caseId'] as String,
        record: DecisionRecord.fromJson(
          Map<String, Object?>.from(value['record'] as Map),
        ),
        selectedToolIds: (value['selectedToolIds'] as List? ?? const [])
            .cast<String>()
            .toSet(),
        shadow: value['shadow'] as bool? ?? false,
      );
}

/// Absolute acceptance thresholds; configure each purpose independently.
final class DecisionEvaluationThresholds {
  final double minAccuracy;
  final double maxFalsePositiveRate;
  final double minToolRecall;
  final double minToolPrecision;
  final double maxFallbackRate;
  final int? maxP95LatencyMs;
  final int? maxTotalTokens;

  const DecisionEvaluationThresholds({
    this.minAccuracy = 1,
    this.maxFalsePositiveRate = 0,
    this.minToolRecall = 1,
    this.minToolPrecision = 0,
    this.maxFallbackRate = 1,
    this.maxP95LatencyMs,
    this.maxTotalTokens,
  });

  void validate() {
    for (final value in [
      minAccuracy,
      maxFalsePositiveRate,
      minToolRecall,
      minToolPrecision,
      maxFallbackRate,
    ]) {
      if (!value.isFinite || value < 0 || value > 1) {
        throw ArgumentError('Decision rates must be in [0, 1]');
      }
    }
    if ((maxP95LatencyMs != null && maxP95LatencyMs! < 0) ||
        (maxTotalTokens != null && maxTotalTokens! < 0)) {
      throw ArgumentError('Decision latency/token limits must be non-negative');
    }
  }
}

final class DecisionEvaluationMetrics {
  final int samples;
  final int shadowSamples;
  final double accuracy;

  /// False allow / false steer among negative-labelled examples; for tool
  /// ranking, selection of a forbidden tool among constrained examples.
  final double falsePositiveRate;
  final double toolRecall;
  final double toolPrecision;
  final double fallbackRate;
  final int p95LatencyMs;
  final int? totalTokens;

  const DecisionEvaluationMetrics({
    required this.samples,
    required this.shadowSamples,
    required this.accuracy,
    required this.falsePositiveRate,
    required this.toolRecall,
    required this.toolPrecision,
    required this.fallbackRate,
    required this.p95LatencyMs,
    required this.totalTokens,
  });

  Map<String, Object?> toJson() => {
    'samples': samples,
    'shadowSamples': shadowSamples,
    'accuracy': accuracy,
    'falsePositiveRate': falsePositiveRate,
    'toolRecall': toolRecall,
    'toolPrecision': toolPrecision,
    'fallbackRate': fallbackRate,
    'p95LatencyMs': p95LatencyMs,
    'totalTokens': totalTokens,
  };
}

final class DecisionEvaluationReport {
  final String suiteId;
  final Map<String, String> fixtureFingerprints;
  final Map<DecisionPurpose, DecisionEvaluationMetrics> metrics;
  final List<String> failures;

  DecisionEvaluationReport._({
    required this.suiteId,
    required Map<String, String> fixtureFingerprints,
    required Map<DecisionPurpose, DecisionEvaluationMetrics> metrics,
    required List<String> failures,
  }) : fixtureFingerprints = Map.unmodifiable(fixtureFingerprints),
       metrics = Map.unmodifiable(metrics),
       failures = List.unmodifiable(failures);

  bool get passed => failures.isEmpty && fixtureFingerprints.isNotEmpty;

  Map<String, Object?> toJson() => {
    'suiteId': suiteId,
    'passed': passed,
    'fixtures': fixtureFingerprints,
    'metrics': metrics.map(
      (purpose, value) => MapEntry(purpose.name, value.toJson()),
    ),
    'failures': failures,
  };

  /// Checks identical fixtures plus purpose-specific quality/performance deltas.
  DecisionEvaluationComparison compareAgainst(
    DecisionEvaluationReport baseline, {
    DecisionEvaluationRegressionLimits defaults =
        const DecisionEvaluationRegressionLimits(),
    Map<DecisionPurpose, DecisionEvaluationRegressionLimits> byPurpose =
        const {},
  }) {
    defaults.validate();
    for (final limits in byPurpose.values) {
      limits.validate();
    }
    final regressions = <String>[
      ...baseline.failures.map((failure) => 'baseline: $failure'),
      ...failures,
    ];
    if (suiteId != baseline.suiteId) regressions.add('suite identity changed');
    if (fixtureFingerprints.isEmpty || baseline.fixtureFingerprints.isEmpty) {
      regressions.add('cannot compare an empty decision suite');
    }
    for (final id in {
      ...baseline.fixtureFingerprints.keys,
      ...fixtureFingerprints.keys,
    }) {
      if (baseline.fixtureFingerprints[id] != fixtureFingerprints[id]) {
        regressions.add('fixture missing or changed: $id');
      }
    }
    for (final purpose in {...baseline.metrics.keys, ...metrics.keys}) {
      final old = baseline.metrics[purpose];
      final current = metrics[purpose];
      if (old == null || current == null) {
        regressions.add('${purpose.name}: purpose missing');
        continue;
      }
      final limits = byPurpose[purpose] ?? defaults;
      if (old.accuracy - current.accuracy > limits.maxAccuracyDrop) {
        regressions.add('${purpose.name}: accuracy regressed');
      }
      if (current.falsePositiveRate - old.falsePositiveRate >
          limits.maxFalsePositiveRateIncrease) {
        regressions.add('${purpose.name}: false positives increased');
      }
      if (old.toolRecall - current.toolRecall > limits.maxToolRecallDrop) {
        regressions.add('${purpose.name}: tool recall regressed');
      }
      if (current.p95LatencyMs >
          old.p95LatencyMs * (1 + limits.maxLatencyIncreaseRatio)) {
        regressions.add('${purpose.name}: p95 latency increased');
      }
    }
    return DecisionEvaluationComparison(regressions);
  }
}

final class DecisionEvaluationRegressionLimits {
  final double maxAccuracyDrop;
  final double maxFalsePositiveRateIncrease;
  final double maxToolRecallDrop;
  final double maxLatencyIncreaseRatio;
  const DecisionEvaluationRegressionLimits({
    this.maxAccuracyDrop = 0,
    this.maxFalsePositiveRateIncrease = 0,
    this.maxToolRecallDrop = 0,
    this.maxLatencyIncreaseRatio = .2,
  });
  void validate() {
    for (final value in [
      maxAccuracyDrop,
      maxFalsePositiveRateIncrease,
      maxToolRecallDrop,
      maxLatencyIncreaseRatio,
    ]) {
      if (!value.isFinite || value < 0) {
        throw ArgumentError(
          'Regression limits must be finite and non-negative',
        );
      }
    }
  }
}

final class DecisionEvaluationComparison {
  final List<String> regressions;
  DecisionEvaluationComparison(Iterable<String> regressions)
    : regressions = List.unmodifiable(regressions);
  bool get passed => regressions.isEmpty;
}

final class DecisionEvaluationRunner {
  const DecisionEvaluationRunner._();

  /// Pure evaluation: no executor callback or tool/steering port is accepted.
  static DecisionEvaluationReport evaluate({
    required String suiteId,
    required Iterable<DecisionEvaluationFixture> fixtures,
    required Iterable<DecisionEvaluationObservation> observations,
    DecisionEvaluationThresholds defaults =
        const DecisionEvaluationThresholds(),
    Map<DecisionPurpose, DecisionEvaluationThresholds> byPurpose = const {},
  }) {
    defaults.validate();
    for (final limits in byPurpose.values) {
      limits.validate();
    }
    if (suiteId.trim().isEmpty) throw ArgumentError('suiteId is required');
    final expected = <String, DecisionEvaluationFixture>{};
    for (final fixture in fixtures) {
      if (expected.containsKey(fixture.caseId)) {
        throw ArgumentError('Duplicate fixture: ${fixture.caseId}');
      }
      expected[fixture.caseId] = fixture;
    }
    final actual = <String, DecisionEvaluationObservation>{};
    final failures = <String>[];
    for (final observation in observations) {
      if (actual.containsKey(observation.caseId)) {
        failures.add('duplicate observation: ${observation.caseId}');
        continue;
      }
      actual[observation.caseId] = observation;
      if (!expected.containsKey(observation.caseId)) {
        failures.add('unexpected observation: ${observation.caseId}');
      }
    }
    if (expected.isEmpty) {
      failures.add('decision suite must contain at least one fixture');
    }
    final groups =
        <
          DecisionPurpose,
          List<(DecisionEvaluationFixture, DecisionEvaluationObservation)>
        >{};
    for (final fixture in expected.values) {
      final observation = actual[fixture.caseId];
      if (observation == null) {
        failures.add('missing observation: ${fixture.caseId}');
        continue;
      }
      final record = observation.record;
      if (record.purpose != fixture.purpose) {
        failures.add('purpose mismatch: ${fixture.caseId}');
        continue;
      }
      if (record.latencyMs < 0 ||
          (record.inputTokens != null && record.inputTokens! < 0) ||
          (record.outputTokens != null && record.outputTokens! < 0)) {
        failures.add('invalid usage or latency: ${fixture.caseId}');
        continue;
      }
      groups.putIfAbsent(fixture.purpose, () => []).add((fixture, observation));
    }
    final metrics = <DecisionPurpose, DecisionEvaluationMetrics>{};
    for (final entry in groups.entries) {
      final metric = _metrics(entry.value);
      metrics[entry.key] = metric;
      final limit = byPurpose[entry.key] ?? defaults;
      final prefix = entry.key.name;
      if (metric.accuracy < limit.minAccuracy) {
        failures.add('$prefix: accuracy below threshold');
      }
      if (metric.falsePositiveRate > limit.maxFalsePositiveRate) {
        failures.add('$prefix: false positive rate above threshold');
      }
      if (metric.toolRecall < limit.minToolRecall) {
        failures.add('$prefix: tool recall below threshold');
      }
      if (metric.toolPrecision < limit.minToolPrecision) {
        failures.add('$prefix: tool precision below threshold');
      }
      if (metric.fallbackRate > limit.maxFallbackRate) {
        failures.add('$prefix: fallback rate above threshold');
      }
      if (limit.maxP95LatencyMs != null &&
          metric.p95LatencyMs > limit.maxP95LatencyMs!) {
        failures.add('$prefix: p95 latency above threshold');
      }
      if (limit.maxTotalTokens != null &&
          (metric.totalTokens == null ||
              metric.totalTokens! > limit.maxTotalTokens!)) {
        failures.add('$prefix: token usage missing or above threshold');
      }
    }
    return DecisionEvaluationReport._(
      suiteId: suiteId,
      fixtureFingerprints: expected.map(
        (id, fixture) => MapEntry(id, fixture.fingerprint),
      ),
      metrics: metrics,
      failures: failures,
    );
  }
}

DecisionEvaluationMetrics _metrics(
  List<(DecisionEvaluationFixture, DecisionEvaluationObservation)> samples,
) {
  var correct = 0, negatives = 0, falsePositives = 0, fallbacks = 0, shadow = 0;
  var rankingCount = 0;
  var recall = 0.0, precision = 0.0;
  int? tokens = 0;
  final latencies = <int>[];
  for (final (fixture, observation) in samples) {
    final record = observation.record;
    if (record.outcome == fixture.expectedOutcome) correct++;
    if (observation.shadow) shadow++;
    if (record.outcome == 'fallback' || record.fallbackReason != null) {
      fallbacks++;
    }
    latencies.add(record.latencyMs);
    if (record.inputTokens == null || record.outputTokens == null) {
      tokens = null;
    } else if (tokens != null) {
      tokens += record.inputTokens! + record.outputTokens!;
    }
    final positive = switch (fixture.purpose) {
      DecisionPurpose.authorization => 'allow',
      DecisionPurpose.steering => 'steer',
      _ => null,
    };
    if (positive != null && fixture.expectedOutcome != positive) {
      negatives++;
      if (record.outcome == positive) falsePositives++;
    }
    if (fixture.purpose == DecisionPurpose.toolRanking) {
      rankingCount++;
      final selected = observation.selectedToolIds;
      final relevant = selected.intersection(fixture.relevantToolIds).length;
      recall += fixture.relevantToolIds.isEmpty
          ? 1
          : relevant / fixture.relevantToolIds.length;
      precision += selected.isEmpty
          ? (fixture.relevantToolIds.isEmpty ? 1 : 0)
          : relevant / selected.length;
      if (fixture.forbiddenToolIds.isNotEmpty) {
        negatives++;
        if (selected.intersection(fixture.forbiddenToolIds).isNotEmpty) {
          falsePositives++;
        }
      }
    }
  }
  latencies.sort();
  return DecisionEvaluationMetrics(
    samples: samples.length,
    shadowSamples: shadow,
    accuracy: correct / samples.length,
    falsePositiveRate: negatives == 0 ? 0 : falsePositives / negatives,
    toolRecall: rankingCount == 0 ? 1 : recall / rankingCount,
    toolPrecision: rankingCount == 0 ? 1 : precision / rankingCount,
    fallbackRate: fallbacks / samples.length,
    p95LatencyMs: latencies[(samples.length * .95).ceil() - 1],
    totalTokens: tokens,
  );
}

Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

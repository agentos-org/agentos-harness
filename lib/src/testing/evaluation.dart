import '../api/harness_result.dart';
import '../core/status.dart';
import '../events/harness_event.dart';
import '../observability/usage_hook.dart';
import 'replay.dart';

/// Assertions applied to one deterministic Harness evaluation case.
final class HarnessEvaluationExpectations {
  final bool requireCompleted;
  final String? outputEquals;
  final String? outputContains;
  final String? expectedErrorCode;
  final Set<String> requiredEventTypes;
  final Set<String> forbiddenEventTypes;
  final int? maxModelCalls;
  final int? maxToolCalls;
  final bool requireNoUnknownReceipts;

  const HarnessEvaluationExpectations({
    this.requireCompleted = true,
    this.outputEquals,
    this.outputContains,
    this.expectedErrorCode,
    this.requiredEventTypes = const {},
    this.forbiddenEventTypes = const {},
    this.maxModelCalls,
    this.maxToolCalls,
    this.requireNoUnknownReceipts = false,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'requireCompleted': requireCompleted,
    'outputEquals': outputEquals,
    'outputContains': outputContains,
    'expectedErrorCode': expectedErrorCode,
    'requiredEventTypes': requiredEventTypes.toList(),
    'forbiddenEventTypes': forbiddenEventTypes.toList(),
    'maxModelCalls': maxModelCalls,
    'maxToolCalls': maxToolCalls,
    'requireNoUnknownReceipts': requireNoUnknownReceipts,
  };

  factory HarnessEvaluationExpectations.fromJson(Map<String, Object?> json) =>
      HarnessEvaluationExpectations(
        requireCompleted: json['requireCompleted'] as bool? ?? true,
        outputEquals: json['outputEquals'] as String?,
        outputContains: json['outputContains'] as String?,
        expectedErrorCode: json['expectedErrorCode'] as String?,
        requiredEventTypes: _stringSet(json['requiredEventTypes']),
        forbiddenEventTypes: _stringSet(json['forbiddenEventTypes']),
        maxModelCalls: (json['maxModelCalls'] as num?)?.toInt(),
        maxToolCalls: (json['maxToolCalls'] as num?)?.toInt(),
        requireNoUnknownReceipts:
            json['requireNoUnknownReceipts'] as bool? ?? false,
      );
}

/// A serializable evaluation case. The executor is supplied by the caller so
/// it can construct an Engine with [HarnessReplayBundle.createModelExecutor]
/// and [HarnessReplayBundle.createToolRouter].
final class HarnessEvaluationCase {
  final String caseId;
  final HarnessReplayBundle? replayBundle;
  final HarnessEvaluationExpectations expectations;
  final Map<String, Object?> metadata;

  HarnessEvaluationCase({
    required this.caseId,
    this.replayBundle,
    this.expectations = const HarnessEvaluationExpectations(),
    Map<String, Object?> metadata = const {},
  }) : metadata = Map.unmodifiable(metadata) {
    if (caseId.trim().isEmpty) {
      throw ArgumentError.value(caseId, 'caseId', 'must not be empty');
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'caseId': caseId,
    'replayBundle': replayBundle?.toJson(),
    'expectations': expectations.toJson(),
    'metadata': metadata,
  };

  factory HarnessEvaluationCase.fromJson(Map<String, Object?> json) {
    final bundleValue = json['replayBundle'];
    final expectationsValue = json['expectations'];
    return HarnessEvaluationCase(
      caseId: json['caseId'] as String? ?? '',
      replayBundle: bundleValue is Map
          ? HarnessReplayBundle.fromJson(_asObjectMap(bundleValue))
          : null,
      expectations: expectationsValue is Map
          ? HarnessEvaluationExpectations.fromJson(
              _asObjectMap(expectationsValue),
            )
          : const HarnessEvaluationExpectations(),
      metadata: _asObjectMap(json['metadata']),
    );
  }
}

/// The observable output supplied by a case runner.
final class HarnessEvaluationObservation {
  final HarnessResult result;
  final List<HarnessEvent> events;
  final HarnessUsageSummary? usage;
  final Duration? duration;

  HarnessEvaluationObservation({
    required this.result,
    List<HarnessEvent> events = const [],
    this.usage,
    this.duration,
  }) : events = List.unmodifiable(events);

  int get modelCalls => usage?.modelCalls ?? result.summary?.modelCalls ?? 0;

  int get toolCalls =>
      usage?.toolCalls ?? result.summary?.toolCalls ?? result.toolCalls.length;

  int? get inputTokens =>
      usage?.inputTokens ?? result.summary?.modelInputTokens;

  int? get outputTokens =>
      usage?.outputTokens ?? result.summary?.modelOutputTokens;

  int? get totalTokens =>
      usage?.totalTokens ?? result.summary?.modelTotalTokens;

  Duration get elapsed {
    if (duration != null) return duration!;
    final started = result.summary?.startedAt;
    final completed = result.summary?.completedAt;
    if (started != null && completed != null) {
      return completed.difference(started);
    }
    return Duration.zero;
  }
}

typedef HarnessEvaluationExecutor =
    Future<HarnessEvaluationObservation> Function(
      HarnessEvaluationCase evaluationCase,
    );

final class HarnessEvaluationCaseResult {
  final String caseId;
  final bool passed;
  final List<String> failures;
  final HarnessEvaluationObservation observation;

  const HarnessEvaluationCaseResult({
    required this.caseId,
    required this.passed,
    required this.failures,
    required this.observation,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'caseId': caseId,
    'passed': passed,
    'failures': failures,
    'runId': observation.result.runId,
    'status': observation.result.status.name,
    'modelCalls': observation.modelCalls,
    'toolCalls': observation.toolCalls,
    'inputTokens': observation.inputTokens,
    'outputTokens': observation.outputTokens,
    'totalTokens': observation.totalTokens,
    'durationMs': observation.elapsed.inMilliseconds,
  };
}

final class HarnessEvaluationAggregate {
  final int totalCases;
  final int passedCases;
  final int modelCalls;
  final int toolCalls;
  final int? inputTokens;
  final int? outputTokens;
  final int? totalTokens;
  final Duration elapsed;

  const HarnessEvaluationAggregate({
    required this.totalCases,
    required this.passedCases,
    required this.modelCalls,
    required this.toolCalls,
    required this.inputTokens,
    required this.outputTokens,
    required this.totalTokens,
    required this.elapsed,
  });

  int get failedCases => totalCases - passedCases;

  double get failureRate => totalCases == 0 ? 0 : failedCases / totalCases;

  Map<String, Object?> toJson() => <String, Object?>{
    'totalCases': totalCases,
    'passedCases': passedCases,
    'failedCases': failedCases,
    'failureRate': failureRate,
    'modelCalls': modelCalls,
    'toolCalls': toolCalls,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'totalTokens': totalTokens,
    'elapsedMs': elapsed.inMilliseconds,
  };
}

final class HarnessEvaluationReport {
  final String suiteId;
  final DateTime createdAt;
  final List<HarnessEvaluationCaseResult> cases;
  final HarnessEvaluationAggregate aggregate;

  HarnessEvaluationReport({
    this.suiteId = 'default',
    DateTime? createdAt,
    required List<HarnessEvaluationCaseResult> cases,
  }) : createdAt = (createdAt ?? DateTime.now().toUtc()).toUtc(),
       cases = List.unmodifiable(cases),
       aggregate = _aggregate(cases);

  List<String> get integrityFailures =>
      _identityErrors(suiteId, cases.map((item) => item.caseId));

  bool get passed =>
      integrityFailures.isEmpty &&
      cases.every((evaluationCase) => evaluationCase.passed);

  Map<String, Object?> toJson() => <String, Object?>{
    'suiteId': suiteId,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'passed': passed,
    'integrityFailures': integrityFailures,
    'aggregate': aggregate.toJson(),
    'cases': cases.map((evaluationCase) => evaluationCase.toJson()).toList(),
  };

  HarnessEvaluationRegression compareAgainst(
    HarnessEvaluationReport baseline, {
    HarnessEvaluationRegressionPolicy policy =
        const HarnessEvaluationRegressionPolicy(),
  }) => HarnessEvaluationRegression.fromReports(baseline, this, policy: policy);

  static HarnessEvaluationAggregate _aggregate(
    List<HarnessEvaluationCaseResult> cases,
  ) {
    final observations = cases.map(
      (evaluationCase) => evaluationCase.observation,
    );
    return HarnessEvaluationAggregate(
      totalCases: cases.length,
      passedCases: cases
          .where((evaluationCase) => evaluationCase.passed)
          .length,
      modelCalls: observations.fold(
        0,
        (total, observation) => total + observation.modelCalls,
      ),
      toolCalls: observations.fold(
        0,
        (total, observation) => total + observation.toolCalls,
      ),
      inputTokens: _sumKnown(
        observations.map((observation) => observation.inputTokens),
      ),
      outputTokens: _sumKnown(
        observations.map((observation) => observation.outputTokens),
      ),
      totalTokens: _sumKnown(
        observations.map((observation) => observation.totalTokens),
      ),
      elapsed: observations.fold(
        Duration.zero,
        (total, observation) => total + observation.elapsed,
      ),
    );
  }
}

final class HarnessEvaluationRunner {
  const HarnessEvaluationRunner._();

  static Future<HarnessEvaluationReport> run({
    String suiteId = 'default',
    required Iterable<HarnessEvaluationCase> cases,
    required HarnessEvaluationExecutor execute,
  }) async {
    final materialized = cases.toList(growable: false);
    final errors = _identityErrors(
      suiteId,
      materialized.map((item) => item.caseId),
    );
    if (errors.isNotEmpty) throw ArgumentError(errors.join('; '));
    final results = <HarnessEvaluationCaseResult>[];
    for (final evaluationCase in materialized) {
      try {
        final observation = await execute(evaluationCase);
        final failures = _evaluate(evaluationCase.expectations, observation);
        results.add(
          HarnessEvaluationCaseResult(
            caseId: evaluationCase.caseId,
            passed: failures.isEmpty,
            failures: List.unmodifiable(failures),
            observation: observation,
          ),
        );
      } catch (error) {
        results.add(
          HarnessEvaluationCaseResult(
            caseId: evaluationCase.caseId,
            passed: false,
            failures: ['case execution failed: $error'],
            observation: HarnessEvaluationObservation(
              result: HarnessResult(
                runId: '${evaluationCase.caseId}:failed',
                status: RunStatus.failed,
                error: HarnessError(
                  code: 'evaluation_execution_failed',
                  message: error.toString(),
                  source: 'evaluation',
                ),
              ),
            ),
          ),
        );
      }
    }
    return HarnessEvaluationReport(suiteId: suiteId, cases: results);
  }
}

/// Allowed regression deltas between a baseline and a candidate suite run.
final class HarnessEvaluationRegressionPolicy {
  final double maxFailureRateIncrease;
  final double maxModelCallsIncreaseRatio;
  final double maxInputTokensIncreaseRatio;
  final double maxOutputTokensIncreaseRatio;
  final double maxDurationIncreaseRatio;

  const HarnessEvaluationRegressionPolicy({
    this.maxFailureRateIncrease = 0,
    this.maxModelCallsIncreaseRatio = 0.10,
    this.maxInputTokensIncreaseRatio = 0.10,
    this.maxOutputTokensIncreaseRatio = 0.10,
    this.maxDurationIncreaseRatio = 0.20,
  });

  List<String> validate() {
    final values = <String, double>{
      'maxFailureRateIncrease': maxFailureRateIncrease,
      'maxModelCallsIncreaseRatio': maxModelCallsIncreaseRatio,
      'maxInputTokensIncreaseRatio': maxInputTokensIncreaseRatio,
      'maxOutputTokensIncreaseRatio': maxOutputTokensIncreaseRatio,
      'maxDurationIncreaseRatio': maxDurationIncreaseRatio,
    };
    return values.entries
        .where((entry) => !entry.value.isFinite || entry.value < 0)
        .map((entry) => '${entry.key} must be finite and non-negative')
        .toList(growable: false);
  }
}

final class HarnessEvaluationRegression {
  final HarnessEvaluationReport baseline;
  final HarnessEvaluationReport candidate;
  final List<String> regressions;

  const HarnessEvaluationRegression({
    required this.baseline,
    required this.candidate,
    required this.regressions,
  });

  bool get passed => regressions.isEmpty;

  static HarnessEvaluationRegression fromReports(
    HarnessEvaluationReport baseline,
    HarnessEvaluationReport candidate, {
    HarnessEvaluationRegressionPolicy policy =
        const HarnessEvaluationRegressionPolicy(),
  }) {
    final errors = policy.validate();
    if (errors.isNotEmpty) throw ArgumentError(errors.join('; '));
    final regressions = <String>[
      ...baseline.integrityFailures.map((error) => 'baseline: $error'),
      ...candidate.integrityFailures.map((error) => 'candidate: $error'),
    ];
    if (baseline.suiteId != candidate.suiteId) {
      regressions.add(
        'suite identity changed: ${baseline.suiteId} -> ${candidate.suiteId}',
      );
    }
    final baselineIds = baseline.cases.map((item) => item.caseId).toSet();
    final candidateIds = candidate.cases.map((item) => item.caseId).toSet();
    final missing = baselineIds.difference(candidateIds).toList()..sort();
    final extra = candidateIds.difference(baselineIds).toList()..sort();
    if (missing.isNotEmpty) {
      regressions.add('candidate omitted cases: ${missing.join(', ')}');
    }
    if (extra.isNotEmpty) {
      regressions.add('candidate added unmatched cases: ${extra.join(', ')}');
    }
    final failureDelta =
        candidate.aggregate.failureRate - baseline.aggregate.failureRate;
    if (failureDelta > policy.maxFailureRateIncrease) {
      regressions.add(
        'failure rate increased by ${failureDelta.toStringAsFixed(3)}',
      );
    }
    _checkRatio(
      regressions,
      'model calls',
      baseline.aggregate.modelCalls,
      candidate.aggregate.modelCalls,
      policy.maxModelCallsIncreaseRatio,
    );
    _checkNullableRatio(
      regressions,
      'input tokens',
      baseline.aggregate.inputTokens,
      candidate.aggregate.inputTokens,
      policy.maxInputTokensIncreaseRatio,
    );
    _checkNullableRatio(
      regressions,
      'output tokens',
      baseline.aggregate.outputTokens,
      candidate.aggregate.outputTokens,
      policy.maxOutputTokensIncreaseRatio,
    );
    _checkRatio(
      regressions,
      'elapsed duration',
      baseline.aggregate.elapsed.inMicroseconds,
      candidate.aggregate.elapsed.inMicroseconds,
      policy.maxDurationIncreaseRatio,
    );
    if (candidate.cases.any((evaluationCase) => !evaluationCase.passed)) {
      regressions.add('one or more evaluation cases failed');
    }
    return HarnessEvaluationRegression(
      baseline: baseline,
      candidate: candidate,
      regressions: List.unmodifiable(regressions),
    );
  }

  static void _checkNullableRatio(
    List<String> regressions,
    String label,
    int? baseline,
    int? candidate,
    double allowed,
  ) {
    if (baseline == null || candidate == null) return;
    _checkRatio(regressions, label, baseline, candidate, allowed);
  }

  static void _checkRatio(
    List<String> regressions,
    String label,
    num baseline,
    num candidate,
    double allowed,
  ) {
    if (baseline <= 0) return;
    final increase = (candidate - baseline) / baseline;
    if (increase > allowed) {
      regressions.add(
        '$label increased by ${(increase * 100).toStringAsFixed(1)}%',
      );
    }
  }
}

List<String> _evaluate(
  HarnessEvaluationExpectations expectations,
  HarnessEvaluationObservation observation,
) {
  final failures = <String>[];
  final result = observation.result;
  if (expectations.requireCompleted && result.status != RunStatus.completed) {
    failures.add('expected completed, got ${result.status.name}');
  }
  if (expectations.outputEquals != null &&
      result.output != expectations.outputEquals) {
    failures.add('output did not equal the expected value');
  }
  if (expectations.outputContains != null &&
      !(result.output ?? '').contains(expectations.outputContains!)) {
    failures.add('output did not contain the expected text');
  }
  if (expectations.expectedErrorCode != null &&
      result.error?.code != expectations.expectedErrorCode) {
    failures.add('error code did not match the expected value');
  }
  final eventTypes = observation.events
      .map((event) => event.type.wireName)
      .toSet();
  for (final required in expectations.requiredEventTypes) {
    if (!_containsEventType(eventTypes, required)) {
      failures.add('missing event type $required');
    }
  }
  for (final forbidden in expectations.forbiddenEventTypes) {
    if (_containsEventType(eventTypes, forbidden)) {
      failures.add('forbidden event type $forbidden was emitted');
    }
  }
  if (expectations.maxModelCalls != null &&
      observation.modelCalls > expectations.maxModelCalls!) {
    failures.add('model call count exceeded the configured maximum');
  }
  if (expectations.maxToolCalls != null &&
      observation.toolCalls > expectations.maxToolCalls!) {
    failures.add('tool call count exceeded the configured maximum');
  }
  if (expectations.requireNoUnknownReceipts &&
      (result.toolCalls.any(
            (call) =>
                call.sideEffectStatus == 'unknown' ||
                call.receiptStatus == 'unknown' ||
                call.receiptStatus == 'pending',
          ) ||
          result.error?.details['sideEffectStatus'] == 'unknown')) {
    failures.add('result contains an unresolved receipt or side effect');
  }
  return failures;
}

bool _containsEventType(Set<String> actualTypes, String expected) {
  if (actualTypes.contains(expected)) return true;
  final dotted = expected.replaceAll('_', '.');
  if (actualTypes.contains(dotted)) return true;
  final underscored = expected.replaceAll('.', '_');
  return actualTypes.contains(underscored);
}

int? _sumKnown(Iterable<int?> values) {
  final list = values.toList(growable: false);
  if (list.any((value) => value == null)) return null;
  return list.fold<int>(0, (total, value) => total + value!);
}

Set<String> _stringSet(Object? value) =>
    value is List ? value.whereType<String>().toSet() : const <String>{};

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

List<String> _identityErrors(String suiteId, Iterable<String> caseIds) {
  final errors = <String>[];
  if (suiteId.trim().isEmpty) errors.add('suiteId must not be empty');
  final ids = caseIds.toList(growable: false);
  if (ids.isEmpty) {
    errors.add('evaluation suite must contain at least one case');
  }
  final seen = <String>{};
  for (final id in ids) {
    if (id.trim().isEmpty) errors.add('caseId must not be empty');
    if (!seen.add(id)) errors.add('duplicate caseId: $id');
  }
  return errors;
}

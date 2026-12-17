import 'dart:async';

import '../agent/model_executor.dart';

/// A provider-neutral usage observation. The Harness reports usage but does
/// not calculate money, price, or provider-specific cost.
sealed class HarnessUsageSample {
  final String? threadId;
  final String? turnId;
  final String? runId;
  final DateTime startedAt;
  final DateTime completedAt;

  const HarnessUsageSample({
    required this.startedAt,
    required this.completedAt,
    this.threadId,
    this.turnId,
    this.runId,
  });

  Duration get duration => completedAt.difference(startedAt);
}

final class ModelUsageSample extends HarnessUsageSample {
  final String model;
  final ModelUsage usage;

  const ModelUsageSample({
    required this.model,
    required this.usage,
    required super.startedAt,
    required super.completedAt,
    super.threadId,
    super.turnId,
    super.runId,
  });
}

final class ToolUsageSample extends HarnessUsageSample {
  final String toolId;
  final String functionName;
  final String status;

  const ToolUsageSample({
    required this.toolId,
    required this.functionName,
    required this.status,
    required super.startedAt,
    required super.completedAt,
    super.threadId,
    super.turnId,
    super.runId,
  });
}

/// Provider-neutral usage totals for one Run (or for samples that do not carry
/// a Run id). Monetary cost is intentionally absent; the host owns pricing and
/// billing policy.
final class HarnessUsageSummary {
  final String? runId;
  final int modelCalls;
  final int? inputTokens;
  final int? outputTokens;
  final int? totalTokens;
  final Duration modelDuration;
  final int toolCalls;
  final int toolCompleted;
  final int toolFailed;
  final int toolCancelled;
  final Duration toolDuration;
  final DateTime? startedAt;
  final DateTime? lastActivityAt;

  const HarnessUsageSummary({
    this.runId,
    this.modelCalls = 0,
    this.inputTokens,
    this.outputTokens,
    this.totalTokens,
    this.modelDuration = Duration.zero,
    this.toolCalls = 0,
    this.toolCompleted = 0,
    this.toolFailed = 0,
    this.toolCancelled = 0,
    this.toolDuration = Duration.zero,
    this.startedAt,
    this.lastActivityAt,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'runId': runId,
    'modelCalls': modelCalls,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'totalTokens': totalTokens,
    'modelDurationMs': modelDuration.inMilliseconds,
    'toolCalls': toolCalls,
    'toolCompleted': toolCompleted,
    'toolFailed': toolFailed,
    'toolCancelled': toolCancelled,
    'toolDurationMs': toolDuration.inMilliseconds,
    'startedAt': startedAt?.toUtc().toIso8601String(),
    'lastActivityAt': lastActivityAt?.toUtc().toIso8601String(),
  };
}

/// In-process aggregation hook for operational dashboards and quota
/// accounting. It is deliberately a metrics primitive, not a billing engine.
final class HarnessUsageAccumulator implements HarnessUsageHook {
  static const _unscopedKey = '\u0000unscoped';

  final Map<String, _MutableUsageSummary> _summaries = {};

  @override
  void onSample(HarnessUsageSample sample) {
    final key = sample.runId ?? _unscopedKey;
    final summary = _summaries.putIfAbsent(
      key,
      () => _MutableUsageSummary(runId: sample.runId),
    );
    summary.record(sample);
  }

  /// Returns a point-in-time copy. An empty summary is returned when no sample
  /// has been observed yet, which makes polling callers simpler.
  HarnessUsageSummary snapshot({String? runId}) {
    final summary = _summaries[runId ?? _unscopedKey];
    return summary?.freeze() ?? HarnessUsageSummary(runId: runId);
  }

  /// Returns all known Run summaries, excluding samples without a Run id.
  List<HarnessUsageSummary> get runSummaries => List.unmodifiable(
    _summaries.values
        .where((summary) => summary.runId != null)
        .map((summary) => summary.freeze()),
  );

  void reset({String? runId}) {
    _summaries.remove(runId ?? _unscopedKey);
  }

  void clear() => _summaries.clear();
}

final class _MutableUsageSummary {
  final String? runId;
  int modelCalls = 0;
  int? inputTokens;
  int? outputTokens;
  int? totalTokens;
  Duration modelDuration = Duration.zero;
  int toolCalls = 0;
  int toolCompleted = 0;
  int toolFailed = 0;
  int toolCancelled = 0;
  Duration toolDuration = Duration.zero;
  DateTime? startedAt;
  DateTime? lastActivityAt;

  _MutableUsageSummary({required this.runId});

  void record(HarnessUsageSample sample) {
    final start = sample.startedAt.toUtc();
    final end = sample.completedAt.toUtc();
    startedAt = startedAt == null || start.isBefore(startedAt!)
        ? start
        : startedAt;
    lastActivityAt = lastActivityAt == null || end.isAfter(lastActivityAt!)
        ? end
        : lastActivityAt;
    final duration = end.difference(start);
    if (sample is ModelUsageSample) {
      modelCalls++;
      modelDuration += duration;
      inputTokens = _addKnown(inputTokens, sample.usage.inputTokens);
      outputTokens = _addKnown(outputTokens, sample.usage.outputTokens);
      totalTokens = _addKnown(totalTokens, sample.usage.totalTokens);
    } else if (sample is ToolUsageSample) {
      toolCalls++;
      toolDuration += duration;
      switch (sample.status.toLowerCase()) {
        case 'completed':
          toolCompleted++;
        case 'failed':
          toolFailed++;
        case 'cancelled':
          toolCancelled++;
      }
    }
  }

  HarnessUsageSummary freeze() => HarnessUsageSummary(
    runId: runId,
    modelCalls: modelCalls,
    inputTokens: inputTokens,
    outputTokens: outputTokens,
    totalTokens: totalTokens,
    modelDuration: modelDuration,
    toolCalls: toolCalls,
    toolCompleted: toolCompleted,
    toolFailed: toolFailed,
    toolCancelled: toolCancelled,
    toolDuration: toolDuration,
    startedAt: startedAt,
    lastActivityAt: lastActivityAt,
  );

  int? _addKnown(int? current, int? value) {
    if (current == null && value == null) return null;
    return (current ?? 0) + (value ?? 0);
  }
}

/// External systems can use this hook for metrics, billing, tracing, or
/// quota accounting. Implementations must not mutate Harness execution state.
abstract interface class HarnessUsageHook {
  FutureOr<void> onSample(HarnessUsageSample sample);
}

final class NoopHarnessUsageHook implements HarnessUsageHook {
  const NoopHarnessUsageHook();

  @override
  void onSample(HarnessUsageSample sample) {}
}

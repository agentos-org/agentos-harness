import 'dart:math' as math;

import '../api/harness_result.dart';
import '../control/execution_control.dart';
import '../control/harness_clock.dart';
import '../core/plan.dart';
import '../core/status.dart';

/// Controls retry classification and delay for one plan step.
///
/// Tool calls whose side-effect state is unknown are never retried by this
/// policy. A caller can set [retryUnmarkedErrors] to false when every retryable
/// failure must be explicitly marked by the adapter.
final class RetryPolicy {
  final Duration initialDelay;
  final Duration maxDelay;
  final double multiplier;
  final double jitterRatio;
  final bool retryUnmarkedErrors;
  final HarnessClock clock;

  const RetryPolicy({
    this.initialDelay = const Duration(milliseconds: 100),
    this.maxDelay = const Duration(seconds: 10),
    this.multiplier = 2,
    this.jitterRatio = 0.2,
    this.retryUnmarkedErrors = true,
    this.clock = const SystemHarnessClock(),
  });

  List<String> validate() {
    final errors = <String>[];
    if (initialDelay < Duration.zero) {
      errors.add('initialDelay must not be negative');
    }
    if (maxDelay < initialDelay) {
      errors.add('maxDelay must be at least initialDelay');
    }
    if (multiplier < 1) errors.add('multiplier must be at least 1');
    if (jitterRatio < 0 || jitterRatio > 1) {
      errors.add('jitterRatio must be in the range [0, 1]');
    }
    return List.unmodifiable(errors);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'initialDelayMs': initialDelay.inMilliseconds,
    'maxDelayMs': maxDelay.inMilliseconds,
    'multiplier': multiplier,
    'jitterRatio': jitterRatio,
    'retryUnmarkedErrors': retryUnmarkedErrors,
    'clock': clock.runtimeType.toString(),
  };

  bool shouldRetry({
    required PlanStepSpec step,
    required int attempt,
    required StepStatus status,
    HarnessError? error,
  }) {
    if (attempt >= step.maxAttempts || status != StepStatus.failed) {
      return false;
    }
    if (error?.details['sideEffectStatus'] == 'unknown') {
      return false;
    }
    return retryUnmarkedErrors || error?.retryable == true;
  }

  /// Returns an exponential delay for the next attempt, with bounded jitter.
  Duration delayFor(int attempt) {
    if (attempt <= 0 || initialDelay == Duration.zero) {
      return Duration.zero;
    }
    final exponent = math.pow(multiplier, attempt - 1).toDouble();
    final uncappedMicros = initialDelay.inMicroseconds * exponent;
    final cappedMicros = math.min(
      uncappedMicros,
      maxDelay.inMicroseconds.toDouble(),
    );
    final jitter = jitterRatio == 0
        ? 1.0
        : 1 - jitterRatio + math.Random().nextDouble() * jitterRatio * 2;
    final micros = (cappedMicros * jitter).round();
    return Duration(microseconds: micros.clamp(0, maxDelay.inMicroseconds));
  }

  /// Waits for a retry delay while still honoring cancellation and pause.
  Future<void> waitBeforeRetry(
    int attempt, {
    ExecutionControl? control,
    HarnessClock? clock,
  }) async {
    final delay = delayFor(attempt);
    if (delay == Duration.zero) {
      control?.throwIfInterrupted();
      return;
    }
    await (clock ?? this.clock).delay(delay);
    control?.throwIfInterrupted();
  }
}

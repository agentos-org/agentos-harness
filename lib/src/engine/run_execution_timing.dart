import '../events/harness_event.dart';

/// Wall time in execution segments, excluding manual pauses and process downtime.
final class RunExecutionTiming {
  int elapsedMs;
  DateTime? activeSince;

  RunExecutionTiming({this.elapsedMs = 0, this.activeSince});

  Duration elapsedAt(DateTime at) {
    final start = activeSince;
    final delta = start == null ? 0 : at.difference(start).inMilliseconds;
    return Duration(milliseconds: elapsedMs + (delta > 0 ? delta : 0));
  }

  void stop(DateTime at) {
    final start = activeSince;
    if (start == null) return;
    final delta = at.difference(start).inMilliseconds;
    if (delta > 0) elapsedMs += delta;
    activeSince = null;
  }

  void observe(
    HarnessEventType type,
    DateTime at,
    Map<String, Object?> payload,
  ) {
    if (type == HarnessEventType.runStarted ||
        type == HarnessEventType.runResumed) {
      activeSince ??= at;
    } else if (type == HarnessEventType.runPaused ||
        type == HarnessEventType.turnPaused ||
        type == HarnessEventType.runCompleted ||
        type == HarnessEventType.runFailed ||
        type == HarnessEventType.runCancelled ||
        (type == HarnessEventType.modelRequestTiming &&
            payload['interrupted'] == 'paused')) {
      stop(at);
    }
  }

  Map<String, Object?> toJson() => {
    'executionDurationMs': elapsedMs,
    'executionActiveSince': activeSince?.toUtc().toIso8601String(),
  };
}

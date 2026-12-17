import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/src/engine/run_execution_timing.dart';
import 'package:test/test.dart';

void main() {
  final start = DateTime.utc(2026, 11, 4, 8, 50);
  test('pause freezes elapsed time and resume adds only the next segment', () {
    final timing = RunExecutionTiming();
    timing.observe(HarnessEventType.runStarted, start, {});
    timing.observe(
      HarnessEventType.turnPaused,
      start.add(const Duration(minutes: 12)),
      {},
    );
    timing.observe(
      HarnessEventType.runPaused,
      start.add(const Duration(hours: 2)),
      {},
    );
    expect(timing.elapsedMs, 720000);
    expect(timing.activeSince, isNull);
    timing.observe(
      HarnessEventType.runResumed,
      start.add(const Duration(hours: 3)),
      {},
    );
    timing.observe(
      HarnessEventType.runCompleted,
      start.add(const Duration(hours: 3, minutes: 1)),
      {},
    );
    expect(timing.elapsedMs, 780000);
  });

  test(
    'legacy pause-time crash stops at interrupted request before recovery',
    () {
      final timing = RunExecutionTiming();
      timing.observe(HarnessEventType.runStarted, start, {});
      timing.observe(
        HarnessEventType.modelRequestTiming,
        start.add(const Duration(minutes: 12, seconds: 35)),
        {'interrupted': 'paused'},
      );
      timing.observe(
        HarnessEventType.runPaused,
        start.add(const Duration(hours: 2)),
        {},
      );
      timing.stop(start.add(const Duration(hours: 4)));
      expect(timing.elapsedMs, 755000);
    },
  );

  test(
    'timing summary round trips and old summaries remain distinguishable',
    () {
      final summary = HarnessRunSummary(
        runId: 'r',
        status: RunStatus.running,
        executionDurationMs: 720000,
        executionActiveSince: start,
      );
      final restored = HarnessRunSummary.fromJson(summary.toJson());
      expect(restored.executionDurationMs, 720000);
      expect(restored.executionActiveSince, start);
      expect(
        HarnessRunSummary.fromJson({'runId': 'old', 'status': 'paused'})
            .executionDurationMs,
        isNull,
      );
    },
  );
}

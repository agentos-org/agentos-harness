import 'dart:async';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:test/test.dart';

void main() {
  final config = DecisionModelConfig(
    modelId: 'decision',
    contextWindowSize: 4096,
  );
  test('only repeated incidents call the decision model and continue cannot exceed the ceiling', () async {
    final model = _Model('continueExecution');
    final policy = SystemOneNoProgressPolicy(
      decisionModel: model,
      config: config,
    );
    final tracker = NoProgressTracker([]);
    final actions = <NoProgressAction>[];
    final records = <DecisionRecord>[];
    await DecisionCoordinator.withContext(
      DecisionContext(onRecord: records.add),
      () async {
        for (var i = 0; i < 6; i++) {
          final observed = await tracker.observe(
            functionName: 'read',
            arguments: {'path': 'missing'},
            result: {'error': 'not found'},
            failed: true,
            policy: policy,
          );
          if (i < 2) expect(model.calls, 0);
          if (observed.decision != null) actions.add(observed.decision!.action);
        }
      },
    );
    expect(model.calls, 1);
    expect(actions, [
      NoProgressAction.continueExecution,
      NoProgressAction.requestUser,
    ]);
    expect(records.single.purpose, DecisionPurpose.progress);
  });
  test(
    'low confidence and invalid answers retain deterministic strategy change',
    () async {
      for (final item in [('continueExecution', 0.4), ('unknown', 1.0)]) {
        final policy = SystemOneNoProgressPolicy(
          decisionModel: _Model(item.$1, confidence: item.$2),
          config: config,
        );
        final result = await policy.decide(
          const NoProgressIncident(
            functionName: 'read',
            repetitions: 3,
            previousInterventions: 0,
            failed: false,
          ),
        );
        expect(result.action, NoProgressAction.changeStrategy);
      }
    },
  );
  test(
    'deadline cancels transport and falls back without waiting indefinitely',
    () async {
      final model = _Model('continueExecution', stall: true);
      final policy = SystemOneNoProgressPolicy(
        decisionModel: model,
        config: config,
        timeout: const Duration(milliseconds: 20),
      );
      final result = await policy.decide(
        const NoProgressIncident(
          functionName: 'read',
          repetitions: 3,
          previousInterventions: 0,
          failed: true,
        ),
      );
      expect(result.action, NoProgressAction.changeStrategy);
      expect(model.cancelled, true);
    },
  );
}

final class _Model implements DecisionModel {
  final String choice;
  final double confidence;
  final bool stall;
  int calls = 0;
  bool cancelled = false;
  _Model(this.choice, {this.confidence = 0.95, this.stall = false});
  @override
  Future<SystemOneResult> systemOne({
    required Object? state,
    required Map<String, SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) async {
    calls++;
    if (stall) {
      await cancellation;
      cancelled = true;
    }
    return SystemOneResult(
      model: model!,
      answers: {
        'progress': SystemOneChoiceAnswer(
          choice: choice,
          confidence: confidence,
          probabilities: const {},
          raw: const {},
        ),
      },
      usage: const SystemOneUsage(inputTokens: 3, outputTokens: 1),
      raw: const {},
    );
  }

  @override
  void close() {}
}

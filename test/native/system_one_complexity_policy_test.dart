import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:system_one/system_one.dart' as system_one;
import 'package:test/test.dart';

void main() {
  test(
    'no selected model uses the normal heuristic path without a request',
    () async {
      final decisionModel = _CountingDecisionModel();
      final policy = SystemOneComplexityPolicy(decisionModel: decisionModel);

      final decision = await policy.classify(_request());

      expect(decision.classifier, ComplexityClassifierSource.heuristic);
      expect(decision.fallbackReason, isNull);
      expect(decisionModel.callCount, 0);
    },
  );

  test(
    'a selected model classifies orchestration tasks with System One',
    () async {
      final decisionModel = _CountingDecisionModel();
      final policy = SystemOneComplexityPolicy(decisionModel: decisionModel);

      final decision = await policy.classify(
        _request(
          decisionModel: DecisionModelConfig(modelId: 'agentos-decision-model'),
        ),
      );

      expect(decision.classifier, ComplexityClassifierSource.systemOne);
      expect(decision.complexity, TaskComplexity.complex);
      expect(decision.fallbackReason, isNull);
      expect(decisionModel.callCount, 1);
      expect(decisionModel.requestedModel, 'agentos-decision-model');
    },
  );
}

ComplexityRequest _request({DecisionModelConfig? decisionModel}) =>
    ComplexityRequest(
      goal: '请研究并分析多个方案，然后设计、实现、迁移和部署完整流程。',
      catalog: ToolCatalogSnapshot(
        tools: const <ToolDefinition>[],
        createdAt: DateTime.utc(2026),
      ),
      limits: const RunLimits(),
      decisionModel: decisionModel,
    );

final class _CountingDecisionModel implements DecisionModel {
  int callCount = 0;
  String? requestedModel;

  @override
  Future<system_one.SystemOneResult> systemOne({
    required Object? state,
    required Map<String, system_one.SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) async {
    callCount++;
    requestedModel = model;
    return system_one.SystemOneResult(
      model: model ?? 'test-model',
      answers: <String, system_one.SystemOneAnswer>{
        'complexity': system_one.SystemOneChoiceAnswer(
          choice: 'complex',
          confidence: 0.94,
          probabilities: const <String, double>{'complex': 0.94},
          raw: const <String, Object?>{},
        ),
      },
      usage: const system_one.SystemOneUsage(inputTokens: 0, outputTokens: 0),
      raw: const <String, Object?>{},
    );
  }

  @override
  void close() {}
}

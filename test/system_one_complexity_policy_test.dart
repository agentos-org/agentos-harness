import 'package:agentos_harness/agentos_harness.dart';
import 'package:system_one/system_one.dart' as system_one;
import 'package:test/test.dart';

void main() {
  final catalog = ToolCatalogSnapshot(
    tools: const [],
    createdAt: DateTime.utc(2026, 1, 1),
  );

  test('uses System One when the per-turn setting is enabled', () async {
    final model = _FakeDecisionModel(
      result: _result('complex', confidence: 0.92),
    );
    final policy = SystemOneComplexityPolicy(decisionModel: model);

    final decision = await policy.classify(
      ComplexityRequest(
        goal: 'implement and audit a multi-stage workflow',
        catalog: catalog,
        decisionModel: DecisionModelConfig(modelId: 'decision-model'),
      ),
    );

    expect(decision.complexity, TaskComplexity.complex);
    expect(decision.rationale, contains('System One'));
    expect(decision.classifier, ComplexityClassifierSource.systemOne);
    expect(decision.fallbackReason, isNull);
    expect(decision.systemOneConfidence, 0.92);
    expect(model.calls, 1);
    expect(model.lastTimeout, const Duration(milliseconds: 600));
    expect(model.lastState, containsPair('availableToolCount', 0));

    final restored = ComplexityDecision.fromJson(decision.toJson());
    expect(restored.classifier, ComplexityClassifierSource.systemOne);
    expect(restored.systemOneConfidence, 0.92);
  });

  test('skips System One for a clearly lightweight request', () async {
    final model = _FakeDecisionModel(
      result: _result('complex', confidence: 0.92),
    );
    final policy = SystemOneComplexityPolicy(decisionModel: model);
    final largeToolCatalog = ToolCatalogSnapshot(
      tools: List<ToolDefinition>.generate(
        16,
        (index) => ToolDefinition(
          toolId: 'tool.$index',
          functionName: 'tool_$index',
          description: 'test tool $index',
        ),
      ),
      createdAt: DateTime.utc(2026, 1, 1),
    );

    final decision = await policy.classify(
      ComplexityRequest(
        goal: 'Hi',
        catalog: largeToolCatalog,
        decisionModel: DecisionModelConfig(modelId: 'decision-model'),
      ),
    );

    expect(decision.complexity, TaskComplexity.simple);
    expect(decision.classifier, ComplexityClassifierSource.heuristic);
    expect(decision.fallbackReason, ComplexityFallbackReason.heuristicFastPath);
    expect(
      ComplexityDecision.fromJson(decision.toJson()).fallbackReason,
      ComplexityFallbackReason.heuristicFastPath,
    );
    expect(model.calls, 0);
  });

  test('skips System One for a short single-operation request', () async {
    final model = _FakeDecisionModel(
      result: _result('standard', confidence: 0.91),
    );
    final policy = SystemOneComplexityPolicy(decisionModel: model);

    final decision = await policy.classify(
      ComplexityRequest(
        goal: 'run tests',
        catalog: catalog,
        decisionModel: DecisionModelConfig(modelId: 'decision-model'),
      ),
    );

    expect(decision.classifier, ComplexityClassifierSource.heuristic);
    expect(decision.complexity, TaskComplexity.simple);
    expect(decision.fallbackReason, ComplexityFallbackReason.heuristicFastPath);
    expect(model.calls, 0);
  });

  test('keeps System One for a short orchestration request', () async {
    final model = _FakeDecisionModel(
      result: _result('standard', confidence: 0.91),
    );
    final policy = SystemOneComplexityPolicy(decisionModel: model);

    final decision = await policy.classify(
      ComplexityRequest(
        goal: 'implement a small change',
        catalog: catalog,
        decisionModel: DecisionModelConfig(modelId: 'decision-model'),
      ),
    );

    expect(decision.classifier, ComplexityClassifierSource.systemOne);
    expect(model.calls, 1);
  });

  test('uses the heuristic path when no decision model is selected', () async {
    final model = _FakeDecisionModel(
      result: _result('complex', confidence: 0.92),
    );
    final policy = SystemOneComplexityPolicy(decisionModel: model);

    final decision = await policy.classify(
      ComplexityRequest(goal: 'say hello', catalog: catalog),
    );

    expect(decision.complexity, TaskComplexity.simple);
    expect(
      decision.rationale,
      'No multi-step or orchestration signals detected',
    );
    expect(decision.classifier, ComplexityClassifierSource.heuristic);
    expect(decision.fallbackReason, isNull);
    expect(decision.systemOneConfidence, isNull);
    expect(model.calls, 0);
  });

  test(
    'falls back to the original classifier on a System One failure',
    () async {
      final model = _FakeDecisionModel(error: StateError('offline'));
      final policy = SystemOneComplexityPolicy(decisionModel: model);

      final decision = await policy.classify(
        ComplexityRequest(
          goal: 'Summarize the report and compare its recommendations',
          catalog: catalog,
          decisionModel: DecisionModelConfig(modelId: 'decision-model'),
        ),
      );

      expect(decision.complexity, TaskComplexity.standard);
      expect(decision.classifier, ComplexityClassifierSource.heuristic);
      expect(decision.fallbackReason, ComplexityFallbackReason.requestFailed);
      expect(model.calls, 1);
    },
  );

  test(
    'records System One confidence when falling back for low confidence',
    () async {
      final model = _FakeDecisionModel(
        result: _result('standard', confidence: 0.3),
      );
      final policy = SystemOneComplexityPolicy(decisionModel: model);

      final decision = await policy.classify(
        ComplexityRequest(
          goal: 'Summarize the report and compare its recommendations',
          catalog: catalog,
          decisionModel: DecisionModelConfig(modelId: 'decision-model'),
        ),
      );

      expect(decision.classifier, ComplexityClassifierSource.heuristic);
      expect(decision.fallbackReason, ComplexityFallbackReason.lowConfidence);
      expect(decision.systemOneConfidence, 0.3);
    },
  );

  test('records timeouts as a distinct fallback reason', () async {
    final model = _FakeDecisionModel(
      error: system_one.SystemOneTimeoutException(
        timeout: const Duration(milliseconds: 900),
        uri: Uri.parse('http://127.0.0.1:18080/v1/systemone'),
      ),
    );
    final policy = SystemOneComplexityPolicy(decisionModel: model);

    final decision = await policy.classify(
      ComplexityRequest(
        goal: 'Research options and compare their trade-offs',
        catalog: catalog,
        decisionModel: DecisionModelConfig(modelId: 'decision-model'),
      ),
    );

    expect(decision.classifier, ComplexityClassifierSource.heuristic);
    expect(decision.fallbackReason, ComplexityFallbackReason.timeout);
  });

  test(
    'sends compact counts instead of raw context or tool descriptions',
    () async {
      final model = _FakeDecisionModel(
        result: _result('simple', confidence: 0.9),
      );
      final policy = SystemOneComplexityPolicy(decisionModel: model);
      final tools = ToolCatalogSnapshot(
        tools: [
          ToolDefinition(
            toolId: 'docs.search',
            functionName: 'search_documents',
            description:
                'A long description that is not needed to classify complexity.',
            sideEffect: true,
          ),
        ],
        createdAt: DateTime.utc(2026, 1, 1),
      );

      await policy.classify(
        ComplexityRequest(
          goal: 'Research options and compare their trade-offs',
          catalog: tools,
          decisionModel: DecisionModelConfig(modelId: 'decision-model'),
        ),
      );

      final state = model.lastState! as Map<String, Object?>;
      expect(state['availableToolCount'], 1);
      expect(state['sideEffectToolCount'], 1);
      expect(state['contextFieldCount'], 0);
      expect(state.containsKey('availableTools'), isFalse);
      expect(state.containsKey('context'), isFalse);
    },
  );
}

system_one.SystemOneResult _result(
  String complexity, {
  required double confidence,
}) {
  return system_one.SystemOneResult.fromJson(<String, Object?>{
    'model': 'laya-multilingual',
    'answers': <String, Object?>{
      'complexity': <String, Object?>{
        'type': 'choice',
        'choice': complexity,
        'confidence': confidence,
        'probabilities': <String, Object?>{complexity: confidence},
      },
    },
    'usage': <String, Object?>{'input_tokens': 1, 'output_tokens': 1},
  });
}

final class _FakeDecisionModel implements DecisionModel {
  final system_one.SystemOneResult? result;
  final Object? error;
  var calls = 0;
  Object? lastState;
  Duration? lastTimeout;

  _FakeDecisionModel({this.result, this.error});

  @override
  Future<system_one.SystemOneResult> systemOne({
    required Object? state,
    required Map<String, system_one.SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) async {
    calls++;
    lastState = state;
    lastTimeout = timeout;
    final error = this.error;
    if (error != null) throw error;
    return result!;
  }

  @override
  void close() {}
}

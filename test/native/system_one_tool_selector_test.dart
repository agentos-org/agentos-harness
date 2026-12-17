import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:system_one/system_one.dart' as system_one;
import 'package:test/test.dart';

void main() {
  final tools = List<ToolDefinition>.generate(
    8,
    (index) => ToolDefinition(
      toolId: 'tool.$index',
      functionName: 'tool_$index',
      description: 'Capability $index',
    ),
  );
  final catalog = ToolCatalogSnapshot(
    tools: tools,
    createdAt: DateTime.utc(2026, 1, 1),
  );

  test('without a selected model, the baseline selector is used', () async {
    final decisionModel = _ScoringDecisionModel();
    final selected = await SystemOneToolSelector(decisionModel: decisionModel)
        .select(
          _request(catalog, [tools[0], tools[1]], selectDecisionModel: false),
        );

    expect(selected.tools, isNotEmpty);
    expect(selected.selectionMetadata, isEmpty);
    expect(decisionModel.calls, 0);
  });

  test('selected model scores a bounded candidate set', () async {
    final decisionModel = _ScoringDecisionModel(
      scores: const {'tool_0': 0.2, 'tool_1': 1.8},
    );
    final selected = await SystemOneToolSelector(decisionModel: decisionModel)
        .select(_request(catalog, [tools[0], tools[1]]));

    expect(selected.tools.map((tool) => tool.toolId), ['tool.1']);
    expect(selected.selectionMetadata['used'], isTrue);
    expect(selected.selectionMetadata['method'], 'relevance_score');
    expect(decisionModel.questionIds, {'tool_0', 'tool_1', 'intent_0', 'intent_1'});
    expect(decisionModel.calls, 1);
  });
}

ToolSelectionRequest _request(
  ToolCatalogSnapshot catalog,
  List<ToolDefinition> candidates, {
  bool selectDecisionModel = true,
}) {
  return ToolSelectionRequest(
    goal: 'search capabilities',
    catalog: catalog,
    candidateTools: candidates,
    policy: ToolPolicy(),
    limits: const RunLimits(maxExposedTools: 1),
    decisionModel: selectDecisionModel
        ? DecisionModelConfig(
            modelId: 'decision-model',
            contextWindowSize: 32768,
          )
        : null,
  );
}

final class _ScoringDecisionModel implements DecisionModel {
  final Map<String, double> scores;
  int calls = 0;
  Set<String> questionIds = const {};

  _ScoringDecisionModel({this.scores = const {}});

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
    questionIds = questions.keys.toSet();
    return system_one.SystemOneResult(
      model: model ?? 'test-model',
      answers: <String, system_one.SystemOneAnswer>{
        for (final questionId in questions.keys)
          questionId: system_one.SystemOneScoreAnswer(
            score: scores[questionId] ?? 0,
            confidence: 1,
            legend: const <String, Object?>{'0': 'unrelated', '2': 'direct'},
            probabilities: const <String, double>{'score': 1},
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

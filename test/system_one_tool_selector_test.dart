import 'dart:async';
import 'dart:convert';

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
      tags: {'capability$index'},
    ),
  );
  final catalog = ToolCatalogSnapshot(
    tools: tools,
    createdAt: DateTime.utc(2026, 1, 1),
  );

  test('context config round trips and invalid windows are rejected', () {
    final config = DecisionModelConfig(
      modelId: 'decision',
      contextWindowSize: 8192,
    );
    expect(
      DecisionModelConfig.fromJson(config.toJson()).contextWindowSize,
      8192,
    );
    expect(
      () => DecisionModelConfig(modelId: 'decision', contextWindowSize: 0),
      throwsArgumentError,
    );
  });

  test('follow-up lexical fallback uses original task and progress', () async {
    final contextCatalog = ToolCatalogSnapshot(
      tools: [
        ToolDefinition(
          toolId: 'a-web',
          functionName: 'web_search',
          description: 'Search web',
        ),
        ToolDefinition(
          toolId: 'z-screen',
          functionName: 'desktop_screenshot',
          description: 'Capture WeChat window',
        ),
      ],
      createdAt: DateTime.utc(2026),
    );
    final result = await const IndexedToolSelector().select(
      ToolSelectionRequest(
        goal: '请再看看',
        context: {'originalTask': 'Capture WeChat desktop screenshot'},
        catalog: contextCatalog,
        policy: ToolPolicy(),
        limits: RunLimits(maxExposedTools: 1),
      ),
    );
    expect(result.tools.single.functionName, 'desktop_screenshot');
  });

  test(
    'multilingual context and questions fit small decision window',
    () async {
      final model = _ScoringDecisionModel({'tool_0': 2, 'tool_1': 2});
      final result = await SystemOneToolSelector(decisionModel: model).select(
        ToolSelectionRequest(
          goal: '请继续查看微信聊天记录' * 1000,
          context: {
            'originalTask': '查看微信 Jan简 最近两条消息' * 1000,
            'recentConversation': [
              {'role': 'user', 'content': '重新调整读图模型' * 1000},
            ],
            'currentProgress': '微信窗口已经打开' * 1000,
          },
          catalog: catalog,
          candidateTools: tools.take(2).toList(),
          policy: ToolPolicy(),
          limits: RunLimits(maxExposedTools: 1),
          decisionModel: DecisionModelConfig(
            modelId: 'decision-model',
            contextWindowSize: 2048,
          ),
        ),
      );
      expect(result.selectionMetadata['used'], true);
      expect(model.requests, isNotEmpty);
      for (final request in model.requests) {
        expect(
          utf8.encode(jsonEncode(request)).length,
          lessThanOrEqualTo(1536),
        );
        final state = request['state'] as Map;
        expect((state['contextAudit'] as Map)['instructionTruncated'], true);
        expect(
          (state['recentConversation'] as List).last,
          containsPair('content', state['goal']),
        );
        expect(
          state.keys,
          containsAll(['goal', 'recentConversation', 'contextAudit']),
        );
      }
    },
  );

  test(
    'framing boundary shrinks batches or falls back without failing',
    () async {
      var ranked = 0;
      var fallback = 0;
      // Sweep the minimum allowance, including the final 32-byte reserve.
      for (var window = 1100; window <= 2200; window += 3) {
        final model = _ScoringDecisionModel({});
        final result = await SystemOneToolSelector(decisionModel: model).select(
          ToolSelectionRequest(
            goal: '继续查看聊天记录' * 100,
            context: {'currentProgress': '窗口已打开' * 100},
            catalog: catalog,
            policy: ToolPolicy(),
            limits: RunLimits(maxExposedTools: 1),
            decisionModel: DecisionModelConfig(
              modelId: 'decision-model',
              contextWindowSize: window,
            ),
          ),
        );
        if (model.requests.isEmpty) {
          fallback++;
          expect(
            result.selectionMetadata['fallbackReason'],
            'context_window_too_small',
          );
        } else {
          ranked++;
        }
        final inputBudget = window - (window ~/ 4 < 512 ? 512 : window ~/ 4);
        for (final request in model.requests) {
          expect(
            utf8.encode(jsonEncode(request)).length,
            lessThanOrEqualTo(inputBudget),
          );
          final state = request['state'] as Map;
          expect(
            (state['contextAudit'] as Map)['budgetBytes'],
            greaterThanOrEqualTo(512),
          );
        }
        expect(result.tools, isNotEmpty);
      }
      expect(ranked, greaterThan(0));
      expect(fallback, greaterThan(0));
    },
  );

  test('unknown or tiny windows never send an oversized request', () async {
    for (final window in <int?>[null, 128]) {
      final model = _ScoringDecisionModel({});
      final result = await SystemOneToolSelector(decisionModel: model).select(
        ToolSelectionRequest(
          goal: 'search capabilities',
          catalog: catalog,
          policy: ToolPolicy(),
          limits: RunLimits(maxExposedTools: 1),
          decisionModel: DecisionModelConfig(
            modelId: 'decision-model',
            contextWindowSize: window,
          ),
        ),
      );
      expect(model.calls, 0);
      expect(result.selectionMetadata['scoredFunctionCount'], 0);
      expect(
        result.selectionMetadata['fallbackReason'],
        window == null ? 'context_window_unknown' : 'context_window_too_small',
      );
    }
  });

  test(
    'one deadline bounds concurrent batches and retains completed scores',
    () async {
      final model = _StallingDecisionModel();
      final stopwatch = Stopwatch()..start();
      final result = await SystemOneToolSelector(
        decisionModel: model,
        candidateLimit: 2,
        timeout: Duration(milliseconds: 40),
      ).select(_request(catalog, candidateTools: tools));
      expect(stopwatch.elapsedMilliseconds, lessThan(180));
      expect(result.selectionMetadata['fallbackReason'], 'timeout');
      expect(result.selectionMetadata['scoredFunctionCount'], 2);
      expect(result.selectionMetadata['used'], true);
      expect(result.tools.single.functionName, 'tool_0');
    },
  );

  test('does not request a decision when no model was selected', () async {
    final model = _ScoringDecisionModel(const {});
    final selector = SystemOneToolSelector(decisionModel: model);

    final selected = await selector.select(
      _request(
        catalog,
        candidateTools: [tools[0], tools[1]],
        selectDecisionModel: false,
      ),
    );

    expect(selected.tools, isNotEmpty);
    expect(selected.selectionMetadata, isEmpty);
    expect(model.calls, 0);
  });

  test('disabled per-turn selection uses the ordinary selector', () async {
    final model = _ScoringDecisionModel(const {});
    final selector = SystemOneToolSelector(decisionModel: model);

    final selected = await selector.select(
      _request(
        catalog,
        candidateTools: [tools[0], tools[1]],
        decisionModel: DecisionModelConfig(
          modelId: 'decision-model',
          contextWindowSize: 32768,
          toolSelectionEnabled: false,
        ),
      ),
    );

    expect(selected.selectionMetadata, isEmpty);
    expect(model.calls, 0);
  });

  test('System One scores candidate tools and ranks useful results', () async {
    final model = _ScoringDecisionModel(const {'tool_0': 0.2, 'tool_1': 1.8});
    final selector = SystemOneToolSelector(decisionModel: model);

    final selected = await selector.select(
      _request(catalog, candidateTools: [tools[0], tools[1]]),
    );

    expect(selected.tools.map((tool) => tool.toolId), ['tool.1']);
    expect(selected.selectionMetadata['selector'], 'system_one');
    expect(selected.selectionMetadata['used'], isTrue);
    expect(selected.selectionMetadata['method'], 'relevance_score');
    expect(selected.selectionMetadata['candidateCount'], 2);
    expect(model.questions.keys, {'tool_0', 'tool_1', 'intent_0', 'intent_1'});
    expect(model.lastState, containsPair('goal', 'search capabilities'));
    expect(selected.selectionMetadata.containsKey('dispatch'), isFalse);
  });

  test(
    'explicit tool intent takes budget before previously pinned tools',
    () async {
      final model = _ScoringDecisionModel(
        {'tool_0': 2, 'tool_1': 0.4},
        intents: {'intent_0': 'mentioned', 'intent_1': 'requested'},
      );
      final result = await SystemOneToolSelector(decisionModel: model).select(
        ToolSelectionRequest(
          goal: 'Use the second tool to check the result',
          catalog: catalog,
          candidateTools: [tools[0], tools[1]],
          policy: ToolPolicy(),
          limits: RunLimits(maxExposedTools: 1),
          pinnedToolIds: {tools[0].toolId},
          decisionModel: DecisionModelConfig(
            modelId: 'test',
            contextWindowSize: 8192,
          ),
        ),
      );
      expect(result.tools.single.functionName, tools[1].functionName);
      expect(result.selectionMetadata['requestedFunctions'], [
        tools[1].functionName,
      ]);
    },
  );

  test('required tools are preserved outside the scoring candidates', () async {
    final model = _ScoringDecisionModel(const {'tool_0': 1.8, 'tool_1': 0.2});
    final selector = SystemOneToolSelector(decisionModel: model);

    final selected = await selector.select(
      _request(
        catalog,
        candidateTools: [tools[0], tools[1]],
        requiredToolIds: {'tool.2'},
        maxExposedTools: 2,
      ),
    );

    expect(
      selected.tools.map((tool) => tool.toolId),
      containsAll(['tool.0', 'tool.2']),
    );
    expect(selected.tools, hasLength(2));
    expect(model.questions.keys, {'tool_0', 'tool_1', 'intent_0', 'intent_1'});
  });

  test('partial ranking keeps required skill functions available', () async {
    final skillTools = [
      for (final name in ['list', 'load', 'read_resource'])
        ToolDefinition(
          toolId: 'harness.skills',
          functionName: 'harness_skills_$name',
          description: 'Manage skills: $name',
        ),
    ];
    final allTools = [...skillTools, ...tools];
    final decisionModel = _ScoringDecisionModel({'tool_0': 2, 'tool_1': 2});
    final selected =
        await SystemOneToolSelector(
          decisionModel: decisionModel,
          candidateLimit: 2,
          maxDecisionCalls: 1,
        ).select(
          ToolSelectionRequest(
            goal: '查看我的微信公众号',
            catalog: ToolCatalogSnapshot(
              tools: allTools,
              createdAt: DateTime.utc(2026),
            ),
            policy: ToolPolicy(),
            limits: RunLimits(maxExposedTools: 12),
            requiredToolIds: {'harness.skills'},
            decisionModel: DecisionModelConfig(
              modelId: 'decision-model',
              contextWindowSize: 32768,
            ),
          ),
        );

    expect(selected.selectionMetadata['used'], true);
    expect(selected.selectionMetadata['fallbackReason'], 'candidate_budget');
    expect(selected.missingRequiredToolIds, isEmpty);
    expect(
      selected.tools.map((tool) => tool.functionName),
      containsAll(skillTools.map((tool) => tool.functionName)),
    );
  });

  test(
    'partial ranking still reports required tools blocked by policy or budget',
    () async {
      final skillTools = [
        for (final name in ['list', 'load', 'read_resource'])
          ToolDefinition(
            toolId: 'harness.skills',
            functionName: 'harness_skills_$name',
            description: 'Manage skills: $name',
          ),
      ];
      for (final denied in [false, true]) {
        final selected =
            await SystemOneToolSelector(
              decisionModel: _ScoringDecisionModel({'tool_0': 2, 'tool_1': 2}),
              candidateLimit: 2,
              maxDecisionCalls: 1,
            ).select(
              ToolSelectionRequest(
                goal: '查看我的微信公众号',
                catalog: ToolCatalogSnapshot(
                  tools: [...skillTools, ...tools],
                  createdAt: DateTime.utc(2026),
                ),
                policy: ToolPolicy(
                  deniedToolIds: denied ? {'harness.skills'} : {},
                ),
                limits: RunLimits(maxExposedTools: denied ? 12 : 2),
                requiredToolIds: {'harness.skills'},
                decisionModel: DecisionModelConfig(
                  modelId: 'decision-model',
                  contextWindowSize: 32768,
                ),
              ),
            );

        expect(
          selected.selectionMetadata['fallbackReason'],
          'candidate_budget',
        );
        expect(selected.missingRequiredToolIds, contains('harness.skills'));
      }
    },
  );

  test(
    'partial ranking does not fail the agent run on duplicate candidates',
    () async {
      final skillTools = [
        for (final name in ['list', 'load', 'read_resource'])
          ToolDefinition(
            toolId: 'harness.skills',
            functionName: 'harness_skills_$name',
            description: 'Manage skills: $name',
          ),
      ];
      final decisionModel = _ScoringDecisionModel({'tool_0': 2, 'tool_1': 2});
      final model = _ReplyModel();
      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          goal: '你可以看到我的微信公众号的信息吗？',
          llmConfig: LLMConfig(model: 'test-model'),
          decisionModel: DecisionModelConfig(
            modelId: 'decision-model',
            contextWindowSize: 2048,
          ),
          limits: RunLimits(maxExposedTools: 12),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([...skillTools, ...tools]),
        toolSelector: SystemOneToolSelector(decisionModel: decisionModel),
        toolRouter: CallbackToolProvider([]),
        events: (_) async {},
      );

      expect(result.error, isNull);
      expect(result.finalMessage?.content, 'done');
      expect(decisionModel.calls, 3);
      expect(
        model.requests.single.tools.map((tool) => tool.functionName),
        containsAll(skillTools.map((tool) => tool.functionName)),
      );
    },
  );

  test(
    'scores every function in batches even when functions share a service',
    () async {
      final shared = List.generate(
        8,
        (index) => ToolDefinition(
          toolId: 'shared',
          functionName: 'function_$index',
          description: 'Capability $index',
        ),
      );
      final model = _ScoringDecisionModel(const {
        'tool_0': 2,
        'tool_1': 2,
        'tool_2': 2,
      });
      final selected =
          await SystemOneToolSelector(
            decisionModel: model,
            candidateLimit: 3,
          ).select(
            ToolSelectionRequest(
              goal: 'search capabilities',
              catalog: ToolCatalogSnapshot(
                tools: shared,
                createdAt: DateTime.utc(2026),
              ),
              policy: ToolPolicy(),
              limits: RunLimits(maxExposedTools: 8),
              decisionModel: DecisionModelConfig(
                modelId: 'decision-model',
                contextWindowSize: 32768,
              ),
            ),
          );
      expect(model.calls, 3);
      expect(selected.selectionMetadata['candidateCount'], 8);
      expect(selected.tools.length, 8);
    },
  );

  test('large catalogs retrieve topK before reranking and preserve required/pinned tools', () async {
    final many = List.generate(
      200,
      (i) => ToolDefinition(
        toolId: 'service-$i',
        functionName: 'fn_$i',
        description: i == 199
            ? 'specialneedle search'
            : 'unrelated capability $i',
      ),
    );
    final model = _ScoringDecisionModel({
      for (var i = 0; i < 4; i++) 'tool_$i': 2,
    });
    final selected =
        await SystemOneToolSelector(
          decisionModel: model,
          maxCandidates: 8,
          candidateLimit: 4,
          maxDecisionCalls: 2,
        ).select(
          ToolSelectionRequest(
            goal: 'specialneedle',
            catalog: ToolCatalogSnapshot(
              tools: many,
              createdAt: DateTime.utc(2026),
            ),
            policy: ToolPolicy(),
            requiredToolIds: {'service-150'},
            pinnedFunctionNames: {'fn_151'},
            limits: RunLimits(maxExposedTools: 4),
            decisionModel: DecisionModelConfig(
              modelId: 'decision',
              contextWindowSize: 32768,
            ),
          ),
        );
    expect(model.calls, lessThanOrEqualTo(2));
    expect(selected.selectionMetadata['candidateCount'], lessThanOrEqualTo(8));
    expect(
      selected.tools.map((tool) => tool.functionName),
      containsAll(['fn_199', 'fn_150', 'fn_151']),
    );
    expect(selected.hasMoreCandidates, true);
    expect(
      jsonEncode(model.requests),
      isNot(contains('unrelated capability 100')),
    );
  });

  test('ranking input and call budgets cover the entire pass', () async {
    final model = _ScoringDecisionModel({
      for (var i = 0; i < 4; i++) 'tool_$i': 2,
    });
    final selected = await SystemOneToolSelector(
      decisionModel: model,
      candidateLimit: 4,
      maxDecisionCalls: 2,
      maxDecisionInputBytes: 3500,
    ).select(_request(catalog, candidateTools: tools));
    expect(model.calls, lessThanOrEqualTo(2));
    expect(
      model.requests.fold<int>(
        0,
        (bytes, request) => bytes + utf8.encode(jsonEncode(request)).length,
      ),
      lessThanOrEqualTo(3500),
    );
    expect(selected.tools, isNotEmpty);
    expect(selected.hasMoreCandidates, true);
  });

  test('small catalogs skip semantic ranking', () async {
    final model = _ScoringDecisionModel(const {'tool_0': 2});
    final selector = SystemOneToolSelector(decisionModel: model);

    final selected = await selector.select(
      _request(
        ToolCatalogSnapshot(
          tools: tools.take(2).toList(),
          createdAt: DateTime.utc(2026, 1, 1),
        ),
        candidateTools: [tools[0]],
      ),
    );

    expect(selected.selectionMetadata['used'], isFalse);
    expect(selected.selectionMetadata['fallbackReason'], 'small_catalog');
    expect(model.calls, 0);
  });

  test('unhelpful scores preserve the baseline selection', () async {
    final model = _ScoringDecisionModel(const {'tool_0': 0.4, 'tool_1': 0.9});
    final selector = SystemOneToolSelector(decisionModel: model);
    final ordinary = await const IndexedToolSelector().select(
      _request(catalog, candidateTools: [tools[0], tools[1]]),
    );

    final selected = await selector.select(
      _request(catalog, candidateTools: [tools[0], tools[1]]),
    );

    expect(
      selected.tools.map((tool) => tool.toolId),
      ordinary.tools.map((tool) => tool.toolId),
    );
    expect(selected.selectionMetadata['used'], isFalse);
    expect(
      selected.selectionMetadata['fallbackReason'],
      'no_relevant_candidates',
    );
  });
}

ToolSelectionRequest _request(
  ToolCatalogSnapshot catalog, {
  required List<ToolDefinition> candidateTools,
  DecisionModelConfig? decisionModel,
  bool selectDecisionModel = true,
  Set<String> requiredToolIds = const {},
  int maxExposedTools = 1,
}) => ToolSelectionRequest(
  goal: 'search capabilities',
  catalog: catalog,
  candidateTools: candidateTools,
  policy: ToolPolicy(),
  limits: RunLimits(maxExposedTools: maxExposedTools),
  requiredToolIds: requiredToolIds,
  decisionModel: selectDecisionModel
      ? decisionModel ??
            DecisionModelConfig(
              modelId: 'decision-model',
              contextWindowSize: 32768,
            )
      : null,
);

class _ReplyModel implements ModelExecutor {
  final requests = <ModelRequest>[];

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return ModelResponse(
      finishReason: ModelFinishReason.stop,
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
    );
  }
}

class _ScoringDecisionModel implements DecisionModel {
  final Map<String, double> scores;
  int calls = 0;
  Map<String, system_one.SystemOneQuestion> questions = const {};
  Object? lastState;
  final requests = <Map<String, Object?>>[];

  final Map<String, String> intents;

  _ScoringDecisionModel(this.scores, {this.intents = const {}});

  @override
  Future<system_one.SystemOneResult> systemOne({
    required Object? state,
    required Map<String, system_one.SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) async {
    requests.add({
      'model': model,
      'state': state,
      'questions': questions.map((key, value) => MapEntry(key, value.toJson())),
    });
    calls++;
    this.questions = questions;
    lastState = state;
    return system_one.SystemOneResult(
      model: model ?? 'test-model',
      answers: <String, system_one.SystemOneAnswer>{
        for (final questionId in questions.keys)
          questionId: questionId.startsWith('intent_')
              ? system_one.SystemOneChoiceAnswer(
                  choice: intents[questionId] ?? 'none',
                  confidence: 1,
                  probabilities: const {},
                  raw: const {},
                )
              : system_one.SystemOneScoreAnswer(
                  score: scores[questionId] ?? 0,
                  confidence: 1,
                  legend: const <String, Object?>{
                    '0': 'unrelated',
                    '2': 'direct',
                  },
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

final class _StallingDecisionModel extends _ScoringDecisionModel {
  int started = 0;
  _StallingDecisionModel() : super({'tool_0': 2, 'tool_1': 1});
  @override
  Future<system_one.SystemOneResult> systemOne({
    required Object? state,
    required Map<String, system_one.SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) async {
    if (started++ > 0) await cancellation;
    return super.systemOne(state: state, questions: questions, model: model);
  }
}

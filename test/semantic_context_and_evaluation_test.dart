import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:test/test.dart';

void main() {
  test('semantic context compacts, summarizes, and persists omitted history', () async {
    final store = InMemoryContextArtifactStore();
    final manager = SemanticContextManager(store: store);
    final result = await manager.build(
      ContextBuildRequest(
        goal: 'Recover the account invoice context',
        llmConfig: LLMConfig(model: 'context-model'),
        messages: [
          AgentMessage(
            role: AgentMessageRole.system,
            content: 'You are helpful.',
          ),
          AgentMessage(
            role: AgentMessageRole.user,
            content: 'Find the invoice.',
          ),
          ...List.generate(
            6,
            (index) => AgentMessage(
              role: AgentMessageRole.assistant,
              content:
                  'Historical account invoice observation $index: '
                  '${'important detail ' * 24}',
            ),
          ),
        ],
        state: const {'threadId': 'context-thread', 'runId': 'context-run'},
        // Include room for the persisted summary's message framing as well
        // as the proactive runway; the full history still requires compaction.
        limits: const RunLimits(maxContextTokens: 512),
      ),
    );

    expect(result.compacted, isTrue);
    expect(result.summaryApplied, isTrue);
    expect(result.omittedMessageCount, greaterThan(0));
    expect(result.originalEstimatedTokens, greaterThan(result.budgetTokens!));
    expect(result.estimatedTokens, lessThanOrEqualTo(result.budgetTokens!));
    expect(result.summaryArtifactIds, hasLength(1));
    expect(
      result.externalizedArtifactIds,
      contains(result.summaryArtifactIds.single),
    );
    expect(
      result.messages.any(
        (message) => message.metadata['contextSummary'] == true,
      ),
      isTrue,
    );
    final summaryArtifact = await store.get(result.summaryArtifactIds.single);
    expect(summaryArtifact?.metadata['kind'], 'context_summary');
    expect(summaryArtifact?.content, contains('Historical account invoice'));
    final historyArtifact = await store.get(
      result.externalizedArtifactIds.singleWhere(
        (id) => id != result.summaryArtifactIds.single,
      ),
    );
    expect(historyArtifact?.metadata['kind'], 'context_messages');
    expect(
      historyArtifact?.metadata['messageCount'],
      result.omittedMessageCount,
    );
  });

  test('semantic context retrieves matching artifacts through the host search boundary', () async {
    final store = InMemoryContextArtifactStore();
    final invoice = await store.put(
      'Invoice INV-42 is paid and belongs to account A-7.',
      metadata: const {'kind': 'account_record'},
    );
    await store.put('Unrelated shipping note for another account.');

    final result = await SemanticContextManager(store: store, retriever: store)
        .build(
          ContextBuildRequest(
            goal: 'Answer the account question',
            llmConfig: LLMConfig(model: 'context-model'),
            state: const {'contextQuery': 'INV-42 paid'},
            limits: const RunLimits(maxContextTokens: 512),
          ),
        );

    expect(result.retrievedArtifactIds, contains(invoice.artifactId));
    expect(
      result.messages.any((message) => message.content.contains('INV-42')),
      isTrue,
    );
  });

  test('observed model performance changes selection and survives a decision snapshot round trip', () async {
    final selector = WeightedModelSelector(
      registry: InMemoryModelRegistry([
        _profile('quality', qualityScore: 0.95),
        _profile('stable', qualityScore: 0.75),
      ]),
      weights: const ModelSelectionWeights(
        quality: 0.4,
        latency: 0,
        cost: 0,
        reliability: 0.6,
      ),
    );
    final performance = <String, ModelPerformanceStats>{
      'quality': const ModelPerformanceStats(
        sampleCount: 10,
        successRate: 0.2,
        p95Latency: Duration(seconds: 3),
      ),
      'stable': const ModelPerformanceStats(
        sampleCount: 10,
        successRate: 0.98,
        p95Latency: Duration(milliseconds: 200),
      ),
    };

    final result = await selector.select(
      ModelSelectionRequest(
        bindingKey: 'worker',
        role: ModelSelectionRole.worker,
        fallbackConfig: LLMConfig(model: 'bootstrap'),
        performanceOverrides: performance,
      ),
    );

    expect(result.profile.id, 'stable');
    expect(
      result.observedPerformance,
      containsPair('quality', performance['quality']),
    );
    expect(
      ModelSelectionResult.fromJson(result.toJson()).toJson(),
      result.toJson(),
    );
  });

  test('adaptive routing policy is serializable', () {
    const policy = ModelRoutingPolicy(
      adaptToObservedPerformance: true,
      minObservedSamples: 8,
      minObservedSuccessRate: 0.7,
      maxObservedLatencyMultiplier: 1.5,
    );

    expect(
      ModelRoutingPolicy.fromJson(policy.toJson()).toJson(),
      policy.toJson(),
    );
  });

  test(
    'Replay evaluation runner reports case and aggregate regressions',
    () async {
      final evaluationCase = HarnessEvaluationCase(
        caseId: 'completed-answer',
        expectations: const HarnessEvaluationExpectations(
          outputContains: 'done',
          requiredEventTypes: {'run.completed'},
          maxModelCalls: 1,
        ),
      );

      final baseline = await HarnessEvaluationRunner.run(
        cases: [evaluationCase],
        execute: (_) async => _observation(
          output: 'done',
          status: RunStatus.completed,
          modelCalls: 1,
          duration: const Duration(seconds: 1),
        ),
      );
      expect(baseline.passed, isTrue);
      expect(baseline.aggregate.failureRate, 0);

      final candidate = await HarnessEvaluationRunner.run(
        cases: [evaluationCase],
        execute: (_) async => _observation(
          output: 'not done',
          status: RunStatus.failed,
          modelCalls: 2,
          duration: const Duration(seconds: 2),
        ),
      );
      final regression = candidate.compareAgainst(baseline);

      expect(candidate.passed, isFalse);
      expect(regression.passed, isFalse);
      expect(
        regression.regressions,
        contains('one or more evaluation cases failed'),
      );
      expect(
        regression.regressions,
        contains(contains('model calls increased')),
      );
    },
  );
}

ModelProfile _profile(String id, {required double qualityScore}) =>
    ModelProfile(
      id: id,
      config: LLMConfig(model: id),
      capabilities: ModelCapabilities(
        supportsReasoning: true,
        supportsToolCall: true,
        supportsStreaming: true,
        contextWindowSize: 8192,
      ),
      qualityScore: qualityScore,
    );

HarnessEvaluationObservation _observation({
  required String output,
  required RunStatus status,
  required int modelCalls,
  required Duration duration,
}) => HarnessEvaluationObservation(
  result: HarnessResult(
    runId: 'evaluation-run',
    status: status,
    output: output,
    summary: HarnessRunSummary(
      runId: 'evaluation-run',
      status: status,
      modelCalls: modelCalls,
      startedAt: DateTime.utc(2026, 1, 1),
      completedAt: DateTime.utc(2026, 1, 1).add(duration),
    ),
  ),
  events: [
    HarnessEvent(
      eventId: 'evaluation-run:completed',
      threadId: 'evaluation-thread',
      runId: 'evaluation-run',
      sequence: 1,
      timestamp: DateTime.utc(2026, 1, 1).add(duration),
      type: HarnessEventType.runCompleted,
      lifecycle: EventLifecycle.completed,
    ),
  ],
  duration: duration,
);

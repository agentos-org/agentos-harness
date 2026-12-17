import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('weighted selector filters hard constraints before scoring', () async {
    final registry = InMemoryModelRegistry([
      _profile('too-small', contextWindowSize: 256, qualityScore: 1),
      _profile('unavailable', available: false, qualityScore: 1),
      _profile(
        'fast',
        qualityScore: 0.6,
        expectedLatency: const Duration(milliseconds: 100),
      ),
      _profile(
        'quality',
        qualityScore: 0.95,
        expectedLatency: const Duration(milliseconds: 800),
      ),
    ]);
    final selector = WeightedModelSelector(
      registry: registry,
      weights: const ModelSelectionWeights(
        quality: 1,
        latency: 0,
        cost: 0,
        reliability: 0,
      ),
    );

    final result = await selector.select(
      ModelSelectionRequest(
        bindingKey: 'worker:step-1',
        role: ModelSelectionRole.worker,
        fallbackConfig: LLMConfig(model: 'bootstrap'),
        estimatedInputTokens: 128,
        requiredOutputTokens: 256,
        requiresToolCall: true,
      ),
    );

    expect(result.profile.id, 'quality');
    expect(result.rejectedModels['too-small'], contains('context window'));
    expect(result.rejectedModels['unavailable'], 'model is unavailable');
    expect(result.consideredModelIds, hasLength(4));
  });

  test('a one-model registry is a compatible pass-through', () async {
    final profile = _profile('only-model');
    final result =
        await WeightedModelSelector(
          registry: InMemoryModelRegistry([profile]),
        ).select(
          ModelSelectionRequest(
            bindingKey: 'entry',
            role: ModelSelectionRole.entry,
            fallbackConfig: LLMConfig(model: 'bootstrap'),
          ),
        );

    expect(result.profile.id, 'only-model');
    expect(result.consideredModelIds, ['only-model']);
    expect(result.rejectedModels, isEmpty);
  });

  test('complexity shifts the default score toward quality', () async {
    final selector = WeightedModelSelector(
      registry: InMemoryModelRegistry([
        _profile(
          'fast',
          qualityScore: 0.6,
          expectedLatency: const Duration(milliseconds: 100),
        ),
        _profile(
          'quality',
          qualityScore: 0.95,
          expectedLatency: const Duration(milliseconds: 800),
        ),
      ]),
    );

    final simple = await selector.select(
      ModelSelectionRequest(
        bindingKey: 'simple-worker',
        role: ModelSelectionRole.worker,
        fallbackConfig: LLMConfig(model: 'bootstrap'),
        complexity: TaskComplexity.simple,
      ),
    );
    final complex = await selector.select(
      ModelSelectionRequest(
        bindingKey: 'complex-worker',
        role: ModelSelectionRole.worker,
        fallbackConfig: LLMConfig(model: 'bootstrap'),
        complexity: TaskComplexity.complex,
      ),
    );

    expect(simple.profile.id, 'fast');
    expect(complex.profile.id, 'quality');
  });

  test(
    'routing policy applies relative cost and security hard constraints',
    () async {
      final policy = const ModelRoutingPolicy(
        maxRelativeCost: 4,
        dataSensitivity: ModelDataSensitivity.confidential,
        requireNoTraining: true,
        requireTrustedProvider: true,
        allowedProviders: {'safe-provider'},
        onUncertainty: ModelRoutingUncertaintyAction.deny,
      );
      final selector = WeightedModelSelector(
        registry: InMemoryModelRegistry([
          _profile(
            'cheap-safe',
            provider: 'safe-provider',
            relativeCost: const RelativeModelCost(
              inputMultiplier: 1,
              outputMultiplier: 2,
              costBasis: 'unit',
            ),
            security: const ModelSecurityProfile(
              maxDataSensitivity: ModelDataSensitivity.confidential,
              allowsExternalProcessing: false,
              noTraining: true,
              trusted: true,
              regions: {'cn'},
            ),
          ),
          _profile(
            'expensive-untrusted',
            provider: 'safe-provider',
            relativeCost: const RelativeModelCost(
              inputMultiplier: 5,
              outputMultiplier: 5,
            ),
          ),
        ]),
      );

      final result = await selector.select(
        ModelSelectionRequest(
          bindingKey: 'secure-worker',
          role: ModelSelectionRole.worker,
          fallbackConfig: LLMConfig(model: 'bootstrap'),
          estimatedInputTokens: 1,
          requiredOutputTokens: 1,
          routingPolicy: policy,
        ),
      );

      expect(result.profile.id, 'cheap-safe');
      expect(result.estimatedRelativeCost, 3);
      expect(result.costBasis, 'unit');
      expect(
        policy.toJson(),
        ModelRoutingPolicy.fromJson(policy.toJson()).toJson(),
      );
    },
  );

  test(
    'relative cost uses the matching length tier and ignores cache metadata',
    () {
      const cost = RelativeModelCost(
        inputMultiplier: 1,
        outputMultiplier: 2,
        cachedInputMultiplier: 0.1,
        tiers: [
          RelativeModelCostTier(
            maxInputTokens: 256000,
            inputMultiplier: 1,
            outputMultiplier: 2,
            cachedInputMultiplier: 0.1,
            label: '0-256K',
          ),
          RelativeModelCostTier(
            inputMultiplier: 2.5,
            outputMultiplier: 5,
            label: '256K+',
          ),
        ],
      );

      expect(cost.estimate(inputTokens: 100, outputTokens: 10), 120);
      expect(cost.estimate(inputTokens: 300000, outputTokens: 10), 750050);
    },
  );

  test('relative cost supports output tiers and time windows', () {
    const cost = RelativeModelCost(
      inputMultiplier: 1,
      outputMultiplier: 2,
      tiers: [
        RelativeModelCostTier(
          maxInputTokens: 32000,
          maxOutputTokens: 200000,
          inputMultiplier: 1,
          outputMultiplier: 2,
        ),
        RelativeModelCostTier(
          maxInputTokens: 32000,
          inputMultiplier: 1.5,
          outputMultiplier: 4,
        ),
        RelativeModelCostTier(inputMultiplier: 2, outputMultiplier: 5),
      ],
      timeWindows: [
        RelativeModelCostTimeWindow(
          startMinute: 60,
          endMinute: 240,
          weekdays: {1, 2, 3, 4, 5},
          inputScale: 2,
          outputScale: 1.5,
          label: 'weekday-peak',
        ),
      ],
    );

    final mondayAtTwoUtc = DateTime.utc(2026, 9, 7, 2);
    final mondayAtFiveUtc = DateTime.utc(2026, 9, 7, 5);
    expect(
      cost.estimate(inputTokens: 16000, outputTokens: 100, at: mondayAtTwoUtc),
      32300,
    );
    expect(
      cost.estimate(inputTokens: 16000, outputTokens: 100, at: mondayAtFiveUtc),
      16200,
    );
    expect(
      cost.estimate(
        inputTokens: 16000,
        outputTokens: 300000,
        at: mondayAtFiveUtc,
      ),
      1224000,
    );
    expect(
      cost.estimate(inputTokens: 40000, outputTokens: 100, at: mondayAtFiveUtc),
      80500,
    );

    expect(RelativeModelCost.fromJson(cost.toJson()).toJson(), cost.toJson());
  });

  test('adaptive rate controller records performance for later routing', () {
    final controller = AdaptiveModelRateController(
      defaultMaxConcurrency: 1,
      defaultRequestsPerMinute: null,
    );
    final request = ModelRequest(
      modelProfileId: 'tracked-model',
      messages: [AgentMessage(role: AgentMessageRole.user, content: 'hello')],
      llmConfig: LLMConfig(model: 'tracked-model'),
    );

    return controller.acquire(request).then((_) {
      controller.record(
        request,
        startedAt: DateTime.now().subtract(const Duration(milliseconds: 100)),
        response: ModelResponse(
          usage: const ModelUsage(
            inputTokens: 2,
            outputTokens: 4,
            totalTokens: 6,
          ),
        ),
      );
      final stats = controller.performanceFor('tracked-model');
      expect(stats?.sampleCount, 1);
      expect(stats?.successRate, 1);
      expect(stats?.p95Latency, isNotNull);
      expect(stats?.outputTokensPerSecond, greaterThan(0));
    });
  });

  test('routing policy survives request, command, and checkpoint codecs', () {
    const policy = ModelRoutingPolicy(
      maxRelativeCost: 2,
      maxFailoverAttempts: 1,
      onUncertainty: ModelRoutingUncertaintyAction.deny,
    );
    final request = HarnessRequest(
      requestId: 'routing-codec-request',
      goal: 'codec round trip',
      llmConfig: LLMConfig(model: 'bootstrap'),
      routingPolicy: policy,
    );
    expect(
      HarnessRequest.fromJson(request.toJson()).routingPolicy?.toJson(),
      policy.toJson(),
    );

    const command = SubmitTurn(
      commandId: 'routing-codec-command',
      threadId: 'routing-codec-thread',
      input: 'codec round trip',
      routingPolicy: policy,
    );
    final decoded = harnessCommandFromJson(harnessCommandToJson(command));
    expect((decoded as SubmitTurn).routingPolicy?.toJson(), policy.toJson());

    final checkpoint = HarnessCheckpoint(
      threadId: 'routing-codec-thread',
      defaultConfig: LLMConfig(model: 'bootstrap'),
      configVersion: 1,
      sequence: 0,
      queuedTurns: [command],
      turns: [
        HarnessTurnCheckpoint(
          turnId: 'routing-codec-turn',
          threadId: 'routing-codec-thread',
          input: 'codec round trip',
          status: TurnStatus.queued,
          config: LLMConfig(model: 'bootstrap'),
          configVersion: 1,
          routingPolicy: policy,
        ),
      ],
    );
    final restored = HarnessCheckpoint.fromJson(checkpoint.toJson());
    expect(
      restored.queuedTurns.single.routingPolicy?.toJson(),
      policy.toJson(),
    );
    expect(restored.turns.single.routingPolicy?.toJson(), policy.toJson());
  });

  test(
    'engine binds entry and worker models and exposes the decisions',
    () async {
      final model = _CapturingModelExecutor();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        modelSelector: WeightedModelSelector(
          registry: InMemoryModelRegistry([
            _profile('entry-model', roles: {ModelSelectionRole.entry}),
            _profile(
              'worker-model',
              roles: {ModelSelectionRole.worker},
              qualityScore: 0.95,
            ),
          ]),
        ),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'model-selection-engine',
          threadId: 'model-selection-thread',
          goal: 'Answer with the selected worker model',
          llmConfig: LLMConfig(model: 'bootstrap-model'),
        ),
      );
      final result = await handle.result;

      expect(result.status, RunStatus.completed);
      expect(result.modelSelections['entry']?.profile.id, 'entry-model');
      expect(result.modelSelections['worker']?.profile.id, 'worker-model');
      final restored = HarnessResult.fromJson(result.toJson());
      expect(restored.modelSelections['entry']?.profile.id, 'entry-model');
      expect(restored.modelSelections['worker']?.profile.id, 'worker-model');
      expect(model.requests, hasLength(1));
      expect(model.requests.single.llmConfig.model, 'worker-model');
      expect(
        (engine.eventBus as InMemoryEventBus)
            .history('model-selection-thread')
            .where((event) => event.type == HarnessEventType.modelSelected),
        hasLength(2),
      );
      await engine.dispose();
    },
  );

  test('engine routes the LLM planner and worker independently', () async {
    final model = _CapturingModelExecutor();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      planner: LLMPlanner(modelExecutor: model),
      modelSelector: WeightedModelSelector(
        registry: InMemoryModelRegistry([
          _profile('entry-model', roles: {ModelSelectionRole.entry}),
          _profile(
            'planner-model',
            roles: {ModelSelectionRole.planner},
            qualityScore: 0.95,
          ),
          _profile(
            'worker-model',
            roles: {ModelSelectionRole.worker},
            qualityScore: 0.9,
          ),
        ]),
      ),
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'planner-model-selection',
        threadId: 'planner-model-selection-thread',
        goal: 'Use the selected planner and worker models',
        llmConfig: LLMConfig(model: 'bootstrap-model'),
      ),
    );
    final result = await handle.result;

    expect(
      result.status,
      RunStatus.completed,
      reason: result.toJson().toString(),
    );
    expect(result.modelSelections['planner']?.profile.id, 'planner-model');
    expect(result.modelSelections['worker']?.profile.id, 'worker-model');
    expect(model.requests.map((request) => request.llmConfig.model), [
      'planner-model',
      'worker-model',
    ]);
    await engine.dispose();
  });

  test('safe provider failure fails over to another selected model', () async {
    final model = _FailoverModelExecutor();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      modelSelector: WeightedModelSelector(
        registry: InMemoryModelRegistry([
          _profile('entry-model', roles: {ModelSelectionRole.entry}),
          _profile(
            'primary-worker',
            roles: {ModelSelectionRole.worker},
            qualityScore: 0.95,
          ),
          _profile(
            'backup-worker',
            roles: {ModelSelectionRole.worker},
            qualityScore: 0.80,
          ),
        ]),
      ),
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'model-failover',
        threadId: 'model-failover-thread',
        goal: 'Use a fallback when the preferred model is unavailable',
        llmConfig: LLMConfig(model: 'bootstrap-model'),
        routingPolicy: const ModelRoutingPolicy(
          onUncertainty: ModelRoutingUncertaintyAction.allow,
          askBeforeDegrading: false,
          maxFailoverAttempts: 1,
        ),
      ),
    );
    final result = await handle.result;

    expect(
      result.status,
      RunStatus.completed,
      reason: result.toJson().toString(),
    );
    expect(result.modelSelections['worker']?.profile.id, 'backup-worker');
    expect(model.requests.map((request) => request.llmConfig.model), [
      'primary-worker',
      'backup-worker',
    ]);
    expect(
      (engine.eventBus as InMemoryEventBus)
          .history('model-failover-thread')
          .any((event) => event.type == HarnessEventType.modelFailover),
      isTrue,
    );
    await engine.dispose();
  });

  test('degraded failover pauses until the run is resumed', () async {
    final model = _FailoverModelExecutor();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      modelSelector: WeightedModelSelector(
        registry: InMemoryModelRegistry([
          _profile('entry-model', roles: {ModelSelectionRole.entry}),
          _profile(
            'primary-worker',
            roles: {ModelSelectionRole.worker},
            qualityScore: 0.95,
          ),
          _profile(
            'backup-worker',
            roles: {ModelSelectionRole.worker},
            qualityScore: 0.80,
          ),
        ]),
      ),
    );
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'model-degraded-failover',
        threadId: 'model-degraded-failover-thread',
        goal: 'Ask before using a weaker fallback model',
        llmConfig: LLMConfig(model: 'bootstrap-model'),
        routingPolicy: const ModelRoutingPolicy(maxFailoverAttempts: 1),
      ),
    );
    await handle.events.firstWhere(
      (event) => event.type == HarnessEventType.runPaused,
    );
    final paused = await engine.readRunResult(handle.runId);
    expect(paused?.status, RunStatus.paused);
    expect(paused?.error?.code, 'model_routing_action_required');
    expect(model.requests.map((request) => request.llmConfig.model), [
      'primary-worker',
    ]);

    await engine.submit(
      ResumeRun(
        commandId: 'resume-degraded-failover',
        threadId: 'model-degraded-failover-thread',
        targetRunId: handle.runId,
      ),
    );
    final result = await handle.result;
    expect(result.status, RunStatus.completed);
    expect(model.requests.map((request) => request.llmConfig.model), [
      'primary-worker',
      'backup-worker',
    ]);
    await engine.dispose();
  });

  test('quota exhaustion pauses for operator recovery', () async {
    final engine = InMemoryHarnessEngine(
      modelExecutor: _QuotaModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      modelSelector: WeightedModelSelector(
        registry: InMemoryModelRegistry([
          _profile('entry-model', roles: {ModelSelectionRole.entry}),
          _profile('quota-worker', roles: {ModelSelectionRole.worker}),
        ]),
      ),
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'model-quota',
        threadId: 'model-quota-thread',
        goal: 'Pause when the provider quota is exhausted',
        llmConfig: LLMConfig(model: 'bootstrap-model'),
      ),
    );
    await handle.events.firstWhere(
      (event) => event.type == HarnessEventType.runPaused,
    );
    final result = await engine.readRunResult(handle.runId);
    expect(result, isNotNull);

    expect(
      result!.status,
      RunStatus.paused,
      reason: result.toJson().toString(),
    );
    expect(result.error?.code, 'model_provider_quotaExhausted');
    await engine.dispose();
  });
}

ModelProfile _profile(
  String id, {
  Set<ModelSelectionRole>? roles,
  bool available = true,
  int contextWindowSize = 8192,
  double qualityScore = 0.8,
  Duration expectedLatency = Duration.zero,
  String? provider,
  RelativeModelCost? relativeCost,
  ModelSecurityProfile security = const ModelSecurityProfile(),
}) => ModelProfile(
  id: id,
  config: LLMConfig(provider: provider, model: id, maxTokens: 4096),
  capabilities: ModelCapabilities(
    supportsReasoning: true,
    supportsToolCall: true,
    supportsStreaming: true,
    contextWindowSize: contextWindowSize,
  ),
  roles: roles ?? ModelSelectionRole.values.toSet(),
  available: available,
  qualityScore: qualityScore,
  expectedLatency: expectedLatency,
  relativeCost: relativeCost,
  security: security,
);

final class _CapturingModelExecutor implements ModelExecutor {
  final List<ModelRequest> requests = [];

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: request.llmConfig.model == 'planner-model'
            ? '{"plan":null}'
            : 'selected',
      ),
      finishReason: ModelFinishReason.stop,
      usage: const ModelUsage(inputTokens: 1, outputTokens: 1, totalTokens: 2),
    );
  }
}

final class _FailoverModelExecutor implements ModelExecutor {
  final List<ModelRequest> requests = [];

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    if (request.llmConfig.model == 'primary-worker') {
      throw ModelProviderFailure(
        kind: ModelProviderFailureKind.modelUnavailable,
        scope: ModelProviderFailureScope.model,
        message: 'primary model is unavailable',
        safeToFailover: true,
      );
    }
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'fallback response',
      ),
      finishReason: ModelFinishReason.stop,
      usage: const ModelUsage(inputTokens: 1, outputTokens: 1, totalTokens: 2),
    );
  }
}

final class _QuotaModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    throw ModelProviderFailure(
      kind: ModelProviderFailureKind.quotaExhausted,
      scope: ModelProviderFailureScope.account,
      message: 'provider quota exhausted',
    );
  }
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async =>
      ToolReturn(id: functionCall.id, result: const {});

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

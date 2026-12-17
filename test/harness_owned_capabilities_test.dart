import 'dart:async';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('RetryPolicy can advance backoff through an injected clock', () async {
    final clock = ManualHarnessClock(DateTime.utc(2026, 1, 1));
    final policy = RetryPolicy(
      initialDelay: const Duration(milliseconds: 25),
      maxDelay: const Duration(seconds: 1),
      jitterRatio: 0,
      clock: clock,
    );

    var completed = false;
    final waiting = policy.waitBeforeRetry(1).then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(clock.pendingDelays, 1);
    expect(completed, isFalse);

    clock.advance(const Duration(milliseconds: 24));
    await Future<void>.value();
    expect(completed, isFalse);
    clock.advance(const Duration(milliseconds: 1));
    await waiting;
    expect(completed, isTrue);
  });

  test('plan retries use the PlanExecutionRequest clock', () async {
    final clock = ManualHarnessClock(DateTime.utc(2026, 1, 1));
    var attempts = 0;
    final execution = const DependencyPlanExecutor().execute(
      PlanExecutionRequest(
        plan: HarnessPlan(
          planId: 'clock-plan',
          version: 1,
          steps: [
            PlanStepSpec(
              stepId: 'retry',
              title: 'Retry',
              kind: PlanStepKind.approval,
              maxAttempts: 2,
            ),
          ],
        ),
        retryPolicy: RetryPolicy(
          initialDelay: Duration(milliseconds: 25),
          maxDelay: Duration(seconds: 1),
          jitterRatio: 0,
        ),
        clock: clock,
        handler: (step, {required attempt}) async {
          attempts++;
          return attempt == 1
              ? PlanStepExecution(
                  status: StepStatus.failed,
                  error: HarnessError(
                    code: 'transient',
                    message: 'try again',
                    retryable: true,
                  ),
                )
              : const PlanStepExecution(status: StepStatus.completed);
        },
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(clock.pendingDelays, 1);
    expect(attempts, 1);
    clock.advance(const Duration(milliseconds: 25));
    final result = await execution;
    expect(result.completed, isTrue);
    expect(attempts, 2);
  });

  test('model usage validation rejects impossible provider accounting', () {
    expect(
      validateModelUsage(
        const ModelUsage(inputTokens: 2, outputTokens: 3, totalTokens: 4),
      ),
      contains('totalTokens must equal inputTokens + outputTokens'),
    );
    expect(
      () => validateModelUsageOrThrow(const ModelUsage(inputTokens: -1)),
      throwsA(isA<ModelUsageValidationException>()),
    );
  });

  test('engine caps provider output before the model call', () async {
    final model = _CapturingModelExecutor();
    final engine = _newEngine(model);
    addTearDown(engine.dispose);

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'output-admission-request',
        threadId: 'output-admission-thread',
        goal: 'answer briefly',
        llmConfig: LLMConfig(model: 'admission-model'),
        limits: const RunLimits(maxTotalOutputTokens: 2),
        plan: _singleAgentPlan('output-admission-plan'),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 2));

    expect(result.status, RunStatus.completed);
    expect(model.calls, 1);
    expect(model.requests.single.limits.maxOutputTokens, 2);
    expect(model.requests.single.llmConfig.maxTokens, 2);
  });

  test('output recovery stops at the cumulative output budget before another provider call', () async {
    final model = _CapturingModelExecutor(
      response: ModelResponse(
        finishReason: ModelFinishReason.length,
        usage: const ModelUsage(
          inputTokens: 1,
          outputTokens: 2,
          totalTokens: 3,
        ),
      ),
    );
    final engine = _newEngine(model);
    addTearDown(engine.dispose);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'truncated-budget',
        threadId: 'budget-thread',
        goal: 'Write a report',
        llmConfig: LLMConfig(model: 'test'),
        limits: const RunLimits(maxTotalOutputTokens: 4),
        plan: _singleAgentPlan('report'),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 3));
    expect(result.error?.code, 'run_token_budget_exceeded');
    expect(result.error?.details['used'], 4);
    expect(model.requests.map((r) => r.llmConfig.maxTokens), [4, 2]);
  });

  test('input admission can fail before the provider is called', () async {
    final model = _CapturingModelExecutor();
    final engine = _newEngine(
      model,
      modelInputTokenEstimator: const _FixedInputEstimator(2),
    );
    addTearDown(engine.dispose);

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'input-admission-request',
        threadId: 'input-admission-thread',
        goal: 'reject before sending',
        llmConfig: LLMConfig(model: 'admission-model'),
        limits: const RunLimits(maxTotalInputTokens: 1),
        plan: _singleAgentPlan('input-admission-plan'),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 2));

    expect(result.status, RunStatus.failed);
    expect(result.error?.code, 'run_token_budget_exceeded');
    expect(result.error?.details['dimension'], 'inputTokens');
    expect(result.error?.details['requested'], 2);
    expect(model.calls, 0);
  });

  test(
    'strict cost mode requires an input estimator before a hard budgeted Run',
    () async {
      final model = _CapturingModelExecutor();
      final engine = _newEngine(
        model,
        reliabilityProfile: HarnessReliabilityProfile.strictCost,
      );
      addTearDown(engine.dispose);

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'strict-cost-request',
          threadId: 'strict-cost-thread',
          goal: 'must be rejected before the provider call',
          llmConfig: LLMConfig(model: 'strict-cost-model'),
          limits: const RunLimits(maxTotalInputTokens: 100),
          plan: _singleAgentPlan('strict-cost-plan'),
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 2));

      expect(result.status, RunStatus.failed);
      expect(result.error?.code, 'reliability_configuration_invalid');
      expect(result.error?.source, 'reliability_profile');
      expect(model.calls, 0);
    },
  );

  test(
    'strict cost mode fails closed when provider usage is incomplete',
    () async {
      final metrics = InMemoryHarnessMetrics();
      final model = _CapturingModelExecutor(
        response: ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content: 'usage omitted',
          ),
          finishReason: ModelFinishReason.stop,
        ),
      );
      final engine = _newEngine(
        model,
        modelInputTokenEstimator: const _FixedInputEstimator(1),
        reliabilityProfile: HarnessReliabilityProfile.strictCost,
        metricsSink: metrics,
      );
      addTearDown(engine.dispose);

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'strict-usage-request',
          threadId: 'strict-usage-thread',
          goal: 'fail closed on missing usage',
          llmConfig: LLMConfig(model: 'strict-usage-model'),
          limits: const RunLimits(maxTotalInputTokens: 100),
          plan: _singleAgentPlan('strict-usage-plan'),
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 2));

      expect(result.status, RunStatus.failed);
      expect(result.error?.code, 'model_usage_incomplete');
      expect(model.calls, 1);
      expect(metrics.totals['harness.budget.rejections'], 1);
    },
  );

  test('engine waits for admission capacity before model execution', () async {
    final controller = InMemoryRunAdmissionController(maxActiveRuns: 1);
    final blocker = await controller.acquire(
      const RunAdmissionRequest(
        threadId: 'admission-blocker-thread',
        runId: 'admission-blocker-run',
        limits: RunLimits(),
      ),
    );
    expect(blocker, isNotNull);

    final model = _CapturingModelExecutor();
    final metrics = InMemoryHarnessMetrics();
    final engine = _newEngine(
      model,
      admissionController: controller,
      metricsSink: metrics,
      admissionWaitPolicy: const AdmissionWaitPolicy(
        waitForCapacity: true,
        retryDelay: Duration(milliseconds: 10),
        maxWait: Duration(seconds: 1),
      ),
    );
    addTearDown(engine.dispose);
    final waitingEvent = engine
        .subscribe('engine-admission-thread')
        .firstWhere(
          (event) => event.type == HarnessEventType.runAdmissionWaiting,
        );
    final acquiredEvent = engine
        .subscribe('engine-admission-thread')
        .firstWhere(
          (event) => event.type == HarnessEventType.runAdmissionAcquired,
        );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'engine-admission-request',
        threadId: 'engine-admission-thread',
        goal: 'wait for capacity',
        llmConfig: LLMConfig(model: 'admission-model'),
        plan: _singleAgentPlan('engine-admission-plan'),
      ),
    );
    await waitingEvent.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 1));
    expect(controller.waitingRequests, 1);
    await controller.release(blocker!);
    await acquiredEvent.timeout(const Duration(seconds: 2));

    final result = await handle.result.timeout(const Duration(seconds: 2));
    expect(result.status, RunStatus.completed);
    expect(model.calls, 1);
    expect(metrics.totals.containsKey('harness.admission.waiting'), isTrue);
    expect(
      metrics.totals.containsKey('harness.admission.wait_duration_ms'),
      isTrue,
    );
  });

  test('unresolved model receipts pause a run for explicit recovery', () async {
    final model = _CapturingModelExecutor();
    final receipts = _AlwaysReconcileModelReceiptStore();
    final engine = _newEngine(model, modelCallReceiptStore: receipts);
    addTearDown(engine.dispose);
    final reconciliationEvent = engine
        .subscribe('receipt-recovery-thread')
        .firstWhere(
          (event) =>
              event.type == HarnessEventType.modelReceiptReconciliationRequired,
        );
    final pausedEvent = engine
        .subscribe('receipt-recovery-thread')
        .firstWhere((event) => event.type == HarnessEventType.runPaused);

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'receipt-recovery-request',
        threadId: 'receipt-recovery-thread',
        goal: 'recover safely',
        llmConfig: LLMConfig(model: 'recovery-model'),
        plan: _singleAgentPlan('receipt-recovery-plan'),
      ),
    );
    await reconciliationEvent.timeout(const Duration(seconds: 2));
    await pausedEvent.timeout(const Duration(seconds: 2));
    final result = await engine.readRunResult(handle.runId);

    expect(result, isNotNull);
    expect(result!.status, RunStatus.paused);
    expect(result.error?.code, 'model_receipt_reconciliation_required');
    expect(model.calls, 0);
    expect(receipts.lastReceipt, isNotNull);
  });

  test('strict resume detects a changed execution contract', () async {
    final catalog = InMemoryToolCatalog(const []);
    final model = _CapturingModelExecutor();
    final engine = _newEngine(
      model,
      toolCatalog: catalog,
      modelCallReceiptStore: _AlwaysReconcileModelReceiptStore(),
      contractDriftPolicy: RunContractDriftPolicy.fail,
    );
    addTearDown(engine.dispose);
    final paused = engine
        .subscribe('contract-drift-thread')
        .firstWhere((event) => event.type == HarnessEventType.runPaused);
    final drift = engine
        .subscribe('contract-drift-thread')
        .firstWhere(
          (event) => event.type == HarnessEventType.runContractDriftDetected,
        );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'contract-drift-request',
        threadId: 'contract-drift-thread',
        goal: 'must not resume against a changed catalog',
        llmConfig: LLMConfig(model: 'contract-drift-model'),
        plan: _singleAgentPlan('contract-drift-plan'),
      ),
    );
    await paused.timeout(const Duration(seconds: 2));
    catalog.replace([
      ToolDefinition(
        toolId: 'new-tool',
        functionName: 'new_function',
        description: 'new catalog entry',
      ),
    ]);

    await engine.submit(
      ResumeRun(
        commandId: 'contract-drift-resume',
        threadId: 'contract-drift-thread',
        targetRunId: handle.runId,
      ),
    );
    final driftEvent = await drift.timeout(const Duration(seconds: 2));
    final result = await engine
        .readRunResult(handle.runId)
        .timeout(const Duration(seconds: 2));

    expect(driftEvent.payload['action'], 'fail');
    expect(result?.status, RunStatus.failed);
    expect(result?.error?.code, 'run_contract_drift');
    expect(model.calls, 0);
  });

  test('invalid provider usage becomes a structured run error', () async {
    final model = _CapturingModelExecutor(
      response: ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'bad accounting',
        ),
        finishReason: ModelFinishReason.stop,
        usage: const ModelUsage(
          inputTokens: 2,
          outputTokens: 3,
          totalTokens: 4,
        ),
      ),
    );
    final engine = _newEngine(model);
    addTearDown(engine.dispose);

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'usage-validation-request',
        threadId: 'usage-validation-thread',
        goal: 'validate usage',
        llmConfig: LLMConfig(model: 'usage-model'),
        plan: _singleAgentPlan('usage-validation-plan'),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 2));

    expect(result.status, RunStatus.failed);
    expect(result.error?.code, 'model_usage_invalid');
    expect(model.calls, 1);
  });

  test(
    'explicit retryable receipt state permits one safe re-execution',
    () async {
      final toolStore = InMemoryToolReceiptStore();
      final router = _CountingToolRouter();
      final toolCoordinator = ToolExecutionCoordinator(
        router,
        store: toolStore,
      );
      const route = ToolRoute(toolId: 'reader', functionName: 'read_record');
      final call = FunctionCall(
        id: 'retryable-tool-call',
        name: 'read_record',
        arguments: const {},
      );
      const context = ToolExecutionContext(
        idempotencyKey: 'retryable:tool:1',
        callId: 'retryable-tool-call',
      );
      await toolStore.claim(
        ToolCallReceipt(
          idempotencyKey: context.idempotencyKey,
          callId: context.callId,
          toolId: route.toolId,
          functionName: route.functionName,
          status: ToolReceiptStatus.pending,
          sideEffectStatus: ToolSideEffectStatus.notApplicable,
          startedAt: DateTime.utc(2026, 1, 1),
        ),
      );
      await toolStore.reconcileReceipt(
        context.idempotencyKey,
        status: ToolReceiptStatus.retryable,
        sideEffectStatus: ToolSideEffectStatus.notApplicable,
        error: HarnessError(
          code: 'transport_unavailable',
          message: 'the read did not start',
          retryable: true,
        ),
      );

      final returned = await toolCoordinator.executeReliable(
        route,
        call,
        context: context,
      );
      expect(returned.result, {'ok': true});
      expect(router.calls, 1);
      expect(
        (await toolStore.loadReceipt(context.idempotencyKey))?.status,
        ToolReceiptStatus.completed,
      );

      final model = _CapturingModelExecutor();
      final modelStore = InMemoryModelCallReceiptStore();
      final request = ModelRequest(
        threadId: 'retryable-model-thread',
        runId: 'retryable-model-run',
        idempotencyKey: 'retryable:model:1',
        messages: [
          AgentMessage(role: AgentMessageRole.user, content: 'retry safely'),
        ],
        llmConfig: LLMConfig(model: 'retryable-model'),
      );
      await modelStore.claimModelCall(
        ModelCallReceipt(
          idempotencyKey: request.idempotencyKey!,
          requestHash: modelRequestFingerprint(request),
          threadId: request.threadId,
          runId: request.runId,
          model: request.llmConfig.model,
          status: ModelReceiptStatus.pending,
          startedAt: DateTime.utc(2026, 1, 1),
        ),
      );
      await modelStore.reconcileModelCall(
        request.idempotencyKey!,
        status: ModelReceiptStatus.retryable,
        error: HarnessError(
          code: 'transport_unavailable',
          message: 'the request was not accepted',
          retryable: true,
        ),
      );
      final response = await ModelExecutionCoordinator(
        model,
        store: modelStore,
      ).complete(request, events: (_) async {});
      expect(response.message?.content, 'ok');
      expect(model.calls, 1);
      expect(
        (await modelStore.loadModelReceipt(request.idempotencyKey!))?.status,
        ModelReceiptStatus.completed,
      );
    },
  );

  test('receipt maintenance filters and purges by explicit cutoff', () async {
    final toolStore = InMemoryToolReceiptStore();
    await toolStore.saveReceipt(
      _toolReceipt(
        key: 'old-tool',
        runId: 'run-a',
        startedAt: DateTime.utc(2025, 1, 1),
      ),
    );
    await toolStore.saveReceipt(
      _toolReceipt(
        key: 'new-tool',
        runId: 'run-a',
        startedAt: DateTime.utc(2026, 1, 1),
      ),
    );
    expect(
      (await toolStore.listReceipts(
        runId: 'run-a',
        statuses: {ToolReceiptStatus.completed},
      )).map((receipt) => receipt.idempotencyKey),
      ['old-tool', 'new-tool'],
    );
    expect(
      await toolStore.purgeReceipts(
        before: DateTime.utc(2026, 1, 1),
        runId: 'run-a',
      ),
      1,
    );
    expect(await toolStore.loadReceipt('old-tool'), isNull);
    expect(await toolStore.loadReceipt('new-tool'), isNotNull);

    final modelStore = InMemoryModelCallReceiptStore();
    await modelStore.saveModelReceipt(
      ModelCallReceipt(
        idempotencyKey: 'old-model',
        requestHash: 'hash',
        runId: 'run-a',
        model: 'model',
        status: ModelReceiptStatus.failed,
        startedAt: DateTime.utc(2025, 1, 1),
      ),
    );
    expect(
      await modelStore.purgeModelReceipts(
        before: DateTime.utc(2026, 1, 1),
        runId: 'run-a',
      ),
      1,
    );
    expect(await modelStore.loadModelReceipt('old-model'), isNull);
  });

  test('event compaction preserves the replay gap contract', () async {
    final persistence = InMemoryHarnessPersistence();
    final bus = PersistentEventBus(persistence);
    addTearDown(bus.dispose);
    for (var sequence = 1; sequence <= 3; sequence++) {
      await bus.publish(
        HarnessEvent(
          eventId: 'compact-event-$sequence',
          threadId: 'compact-thread',
          sequence: sequence,
          timestamp: DateTime.utc(2026, 1, 1),
          type: HarnessEventType.agentChunk,
          lifecycle: EventLifecycle.delta,
          payload: const {},
        ),
      );
    }

    expect(
      await persistence.compactEvents('compact-thread', throughSequence: 1),
      1,
    );
    await expectLater(
      bus.subscribe('compact-thread'),
      emitsError(isA<EventReplayGap>()),
    );
    final replay = await bus
        .subscribe('compact-thread', afterSequence: 1)
        .take(2)
        .toList();
    expect(replay.map((event) => event.sequence), [2, 3]);
  });

  test('JSON event compaction keeps a stale-cursor watermark', () async {
    final directory = await Directory.systemTemp.createTemp(
      'harness-compaction-',
    );
    addTearDown(() => directory.delete(recursive: true));
    const threadId = 'fully-compacted-thread';
    final event = HarnessEvent(
      eventId: 'fully-compacted-event',
      threadId: threadId,
      sequence: 1,
      timestamp: DateTime.utc(2026, 1, 1),
      type: HarnessEventType.agentChunk,
      lifecycle: EventLifecycle.delta,
      payload: const {},
    );
    final first = JsonFileHarnessPersistence(directory.path);
    await first.appendEvent(event);
    expect(await first.compactEvents(threadId, throughSequence: 1), 1);

    final reopened = JsonFileHarnessPersistence(directory.path);
    final window = await reopened.eventWindow(threadId);
    expect(window.hasGapAfter(0), isTrue);
    expect(await reopened.readEvents(threadId), isEmpty);
    expect(await reopened.appendEventIfNext(event), isFalse);
  });

  test('dead-letter replay gets a new command id', () async {
    final queue = InMemoryCommandQueue();
    const command = SubmitTurn(
      commandId: 'dead-letter-command',
      threadId: 'dead-letter-thread',
      input: 'replay me',
    );
    await queue.enqueue(command);
    final claim = await queue.claimNext(
      command.threadId,
      workerId: 'test-worker',
      leaseDuration: const Duration(minutes: 1),
    );
    await queue.deadLetter(claim!, reason: 'operator test');

    final engine = _newEngine(_CapturingModelExecutor(), commandQueue: queue);
    addTearDown(engine.dispose);
    final receipt = await (engine as HarnessDeadLetterReplayer)
        .replayDeadLetter(command.threadId, command.commandId);

    expect(receipt.status, CommandStatus.queued);
    expect(receipt.commandId, isNot(command.commandId));
    expect(queue.deadLetters(command.threadId), isEmpty);
  });
}

InMemoryHarnessEngine _newEngine(
  ModelExecutor model, {
  ToolCatalog? toolCatalog,
  ModelInputTokenEstimator? modelInputTokenEstimator,
  CommandQueue? commandQueue,
  ModelCallReceiptStore? modelCallReceiptStore,
  RunAdmissionController? admissionController,
  AdmissionWaitPolicy admissionWaitPolicy = const AdmissionWaitPolicy(),
  RunContractDriftPolicy contractDriftPolicy =
      RunContractDriftPolicy.compatible,
  HarnessMetricsSink? metricsSink,
  HarnessReliabilityProfile reliabilityProfile =
      HarnessReliabilityProfile.compatible,
}) {
  return InMemoryHarnessEngine(
    modelExecutor: model,
    toolCatalog: toolCatalog ?? InMemoryToolCatalog(const []),
    toolRouter: _CountingToolRouter(),
    commandQueue: commandQueue,
    modelInputTokenEstimator: modelInputTokenEstimator,
    modelCallReceiptStore: modelCallReceiptStore,
    admissionController: admissionController,
    admissionWaitPolicy: admissionWaitPolicy,
    contractDriftPolicy: contractDriftPolicy,
    metricsSink: metricsSink,
    reliabilityProfile: reliabilityProfile,
  );
}

HarnessPlan _singleAgentPlan(String planId) {
  return HarnessPlan(
    planId: planId,
    version: 1,
    steps: [
      PlanStepSpec(
        stepId: 'answer',
        title: 'Answer',
        kind: PlanStepKind.agent,
        input: 'Answer the request',
      ),
    ],
  );
}

ToolCallReceipt _toolReceipt({
  required String key,
  required String runId,
  required DateTime startedAt,
}) {
  return ToolCallReceipt(
    idempotencyKey: key,
    callId: key,
    toolId: 'reader',
    functionName: 'read_record',
    runId: runId,
    status: ToolReceiptStatus.completed,
    sideEffectStatus: ToolSideEffectStatus.notApplicable,
    startedAt: startedAt,
    completedAt: startedAt,
    result: const {'ok': true},
  );
}

final class _FixedInputEstimator implements ModelInputTokenEstimator {
  final int value;

  const _FixedInputEstimator(this.value);

  @override
  int estimateInputTokens(ModelRequest request) => value;
}

final class _CapturingModelExecutor implements ModelExecutor {
  final ModelResponse response;
  final List<ModelRequest> requests = [];

  _CapturingModelExecutor({ModelResponse? response})
    : response =
          response ??
          ModelResponse(
            message: AgentMessage(
              role: AgentMessageRole.assistant,
              content: 'ok',
            ),
            finishReason: ModelFinishReason.stop,
            usage: const ModelUsage(
              inputTokens: 1,
              outputTokens: 1,
              totalTokens: 2,
            ),
          );

  int get calls => requests.length;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return response;
  }
}

final class _CountingToolRouter implements ToolRouter {
  var calls = 0;

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) async {
    calls++;
    return ToolReturn(id: functionCall.id, result: const {'ok': true});
  }
}

final class _AlwaysReconcileModelReceiptStore implements ModelCallReceiptStore {
  ModelCallReceipt? lastReceipt;

  @override
  Future<ModelReceiptClaim> claimModelCall(ModelCallReceipt pending) async {
    final receipt = pending.copyWith(
      status: ModelReceiptStatus.unknown,
      completedAt: DateTime.utc(2026, 1, 1),
      error: HarnessError(
        code: 'provider_uncertain',
        message: 'operator reconciliation required',
      ),
    );
    lastReceipt = receipt;
    return ModelReceiptClaim(
      status: ModelReceiptClaimStatus.reconciliationRequired,
      receipt: receipt,
    );
  }

  @override
  Future<ModelCallReceipt?> loadModelReceipt(String idempotencyKey) async =>
      lastReceipt?.idempotencyKey == idempotencyKey ? lastReceipt : null;

  @override
  Future<void> saveModelReceipt(ModelCallReceipt receipt) async {
    lastReceipt = receipt;
  }
}

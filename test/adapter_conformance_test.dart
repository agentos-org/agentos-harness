import 'dart:async';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'in-memory adapters pass the shared Harness conformance suite',
    () async {
      final prefix = 'memory-${DateTime.now().microsecondsSinceEpoch}';
      final persistence = InMemoryHarnessPersistence();
      final report = await HarnessAdapterConformance.runAll(
        persistence: persistence,
        commandQueue: InMemoryCommandQueue(),
        prefix: prefix,
      );

      expect(report.passed, isTrue, reason: report.summary);
      expect(report.checks.length, greaterThanOrEqualTo(10));
    },
  );

  test(
    'JSON persistence and queue pass the shared Harness conformance suite',
    () async {
      final prefix = 'json-${DateTime.now().microsecondsSinceEpoch}';
      final directory = await Directory.systemTemp.createTemp(
        'harness-adapter-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final persistence = JsonFileHarnessPersistence(
        directory.path,
        strictDecoding: true,
      );
      final queue = await JsonFileCommandQueue.open(
        '${directory.path}/commands.json',
      );
      final report = await HarnessAdapterConformance.runAll(
        persistence: persistence,
        commandQueue: queue,
        prefix: prefix,
      );

      expect(report.passed, isTrue, reason: report.summary);
      expect(report.checks.length, greaterThanOrEqualTo(10));
    },
  );

  test(
    'model receipt fault injection fails closed after provider uncertainty',
    () async {
      final executor = _AfterAcceptModelExecutor();
      final store = InMemoryModelCallReceiptStore();
      final coordinator = ModelExecutionCoordinator(executor, store: store);
      final request = ModelRequest(
        threadId: 'fault-thread',
        runId: 'fault-run',
        idempotencyKey: 'fault:model:1',
        messages: [AgentMessage(role: AgentMessageRole.user, content: 'hello')],
        llmConfig: LLMConfig(model: 'fault-model'),
      );

      await expectLater(
        coordinator.complete(request, events: _ignoreEvent),
        throwsA(isA<ExecutionTimedOut>()),
      );
      expect(executor.calls, 1);
      expect(
        (await store.loadModelReceipt(request.idempotencyKey!))?.status,
        ModelReceiptStatus.unknown,
      );

      await expectLater(
        coordinator.complete(request, events: _ignoreEvent),
        throwsA(isA<ModelReceiptReconciliationRequired>()),
      );
      expect(executor.calls, 1);

      await coordinator.reconcileModelCall(
        request.idempotencyKey!,
        status: ModelReceiptStatus.completed,
        response: _completedResponse('reconciled'),
      );
      final replay = await coordinator.complete(request, events: _ignoreEvent);
      expect(replay.replayed, isTrue);
      expect(replay.message?.content, 'reconciled');
      expect(executor.calls, 1);
    },
  );

  test('JSON model receipts replay after a persistence reopen', () async {
    final directory = await Directory.systemTemp.createTemp('harness-model-');
    addTearDown(() => directory.delete(recursive: true));
    final request = ModelRequest(
      threadId: 'durable-model-thread',
      runId: 'durable-model-run',
      idempotencyKey: 'durable:model:1',
      messages: [AgentMessage(role: AgentMessageRole.user, content: 'hello')],
      llmConfig: LLMConfig(model: 'durable-model'),
    );
    final firstModel = _UsageModelExecutor();
    final firstStore = JsonFileHarnessPersistence(directory.path);
    await ModelExecutionCoordinator(
      firstModel,
      store: firstStore,
    ).complete(request, events: _ignoreEvent);

    final secondModel = _UsageModelExecutor();
    final secondStore = JsonFileHarnessPersistence(directory.path);
    final replay = await ModelExecutionCoordinator(
      secondModel,
      store: secondStore,
    ).complete(request, events: _ignoreEvent);

    expect(firstModel.calls, 1);
    expect(secondModel.calls, 0);
    expect(replay.replayed, isTrue);
    expect(replay.message?.content, 'budget exceeded');
  });

  test(
    'Run-level cumulative model token budget is enforced and checkpointed',
    () async {
      final model = _UsageModelExecutor();
      final persistence = InMemoryHarnessPersistence();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        persistence: persistence,
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'token-budget-request',
          threadId: 'token-budget-thread',
          goal: 'consume the token budget',
          llmConfig: LLMConfig(model: 'token-model'),
          limits: const RunLimits(maxTotalTokens: 1),
        ),
      );
      final result = await handle.result;

      expect(result.status, RunStatus.failed);
      expect(result.error?.code, 'run_token_budget_exceeded');
      expect(model.calls, 1);
      final checkpoint = await persistence.loadCheckpoint(
        'token-budget-thread',
      );
      final run = checkpoint?.runs.singleWhere(
        (candidate) => candidate.runId == handle.runId,
      );
      expect(run?.modelInputTokens, 1);
      expect(run?.modelOutputTokens, 1);
      expect(run?.modelTotalTokens, 2);
      await engine.dispose();
    },
  );

  test('terminal cancellation clears a retained human-input request', () async {
    final persistence = InMemoryHarnessPersistence();
    final engine = InMemoryHarnessEngine(
      modelExecutor: _UsageModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      persistence: persistence,
    );
    final requiredFuture = engine
        .subscribe('cancel-human-thread')
        .firstWhere(
          (event) => event.type == HarnessEventType.humanInputRequired,
        );
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'cancel-human-request',
        threadId: 'cancel-human-thread',
        goal: 'cancel a pending question',
        llmConfig: LLMConfig(model: 'cancel-model'),
        plan: HarnessPlan(
          planId: 'cancel-human-plan',
          version: 1,
          steps: [
            PlanStepSpec(
              stepId: 'ask',
              title: 'Ask',
              kind: PlanStepKind.humanInput,
              input: 'Name?',
            ),
          ],
        ),
      ),
    );
    await requiredFuture.timeout(const Duration(seconds: 2));
    final pausedFuture = engine
        .subscribe('cancel-human-thread')
        .firstWhere((event) => event.type == HarnessEventType.runPaused);
    await engine.submit(
      PauseRun(
        commandId: 'cancel-human-pause',
        threadId: 'cancel-human-thread',
        targetRunId: handle.runId,
      ),
    );
    await pausedFuture.timeout(const Duration(seconds: 2));
    final paused = await persistence.loadCheckpoint('cancel-human-thread');
    final turnId = paused!.turns.single.turnId;

    await engine.submit(
      StopTurn(
        commandId: 'cancel-human-stop',
        threadId: 'cancel-human-thread',
        targetTurnId: turnId,
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 2));
    expect(result.status, RunStatus.cancelled);
    final terminal = await persistence.loadCheckpoint('cancel-human-thread');
    final run = terminal!.runs.single;
    expect(run.pendingHumanInput, isNull);
    expect(run.pendingHumanInputHasValue, isFalse);
    await engine.dispose();
  });

  test(
    'paused approval keeps its original deadline and fails closed',
    () async {
      final engine = InMemoryHarnessEngine(
        modelExecutor: _UsageModelExecutor(),
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'approval-tool',
            functionName: 'write_record',
            description: 'Approval conformance tool',
            sideEffect: true,
          ),
        ]),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        approvalTimeout: const Duration(milliseconds: 40),
      );
      final requiredFuture = engine
          .subscribe('approval-deadline-thread')
          .firstWhere(
            (event) => event.type == HarnessEventType.approvalRequired,
          );
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'approval-deadline-request',
          threadId: 'approval-deadline-thread',
          goal: 'pause an approval',
          llmConfig: LLMConfig(model: 'approval-model'),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
          plan: HarnessPlan(
            planId: 'approval-deadline-plan',
            version: 1,
            steps: [
              PlanStepSpec(
                stepId: 'write',
                title: 'Write',
                kind: PlanStepKind.tool,
                toolId: 'approval-tool',
                functionName: 'write_record',
                arguments: const {},
              ),
            ],
          ),
        ),
      );
      await requiredFuture.timeout(const Duration(seconds: 2));
      final pausedFuture = engine
          .subscribe('approval-deadline-thread')
          .firstWhere((event) => event.type == HarnessEventType.runPaused);
      await engine.submit(
        PauseRun(
          commandId: 'approval-deadline-pause',
          threadId: 'approval-deadline-thread',
          targetRunId: handle.runId,
        ),
      );
      await pausedFuture.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final expiredFuture = engine
          .subscribe('approval-deadline-thread')
          .firstWhere(
            (event) =>
                event.type == HarnessEventType.approvalResolved &&
                event.payload['reason'] == 'approval_expired',
          );
      await engine.submit(
        ResumeRun(
          commandId: 'approval-deadline-resume',
          threadId: 'approval-deadline-thread',
          targetRunId: handle.runId,
        ),
      );
      await expiredFuture.timeout(const Duration(seconds: 2));
      final result = await handle.result.timeout(const Duration(seconds: 2));
      expect(result.status, RunStatus.failed);
      await engine.dispose();
    },
  );
}

Future<void> _ignoreEvent(HarnessEvent event) async {}

ModelResponse _completedResponse(String content) => ModelResponse(
  message: AgentMessage(role: AgentMessageRole.assistant, content: content),
  finishReason: ModelFinishReason.stop,
  usage: const ModelUsage(inputTokens: 1, outputTokens: 1, totalTokens: 2),
);

final class _AfterAcceptModelExecutor implements ModelExecutor {
  var calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    throw const ExecutionTimedOut('model');
  }
}

final class _UsageModelExecutor implements ModelExecutor {
  var calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    return _completedResponse('budget exceeded');
  }
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    return ToolReturn(id: functionCall.id, result: const {});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

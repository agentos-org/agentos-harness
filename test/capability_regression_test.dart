import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('usage accumulator aggregates provider-neutral Run totals', () {
    final accumulator = HarnessUsageAccumulator();
    final first = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final second = first.add(const Duration(milliseconds: 20));
    accumulator.onSample(
      ModelUsageSample(
        runId: 'run-usage',
        model: 'model-a',
        usage: const ModelUsage(
          inputTokens: 3,
          outputTokens: 2,
          totalTokens: 5,
        ),
        startedAt: first,
        completedAt: second,
      ),
    );
    accumulator.onSample(
      ToolUsageSample(
        runId: 'run-usage',
        toolId: 'writer',
        functionName: 'write',
        status: 'failed',
        startedAt: second,
        completedAt: second.add(const Duration(milliseconds: 5)),
      ),
    );

    final summary = accumulator.snapshot(runId: 'run-usage');
    expect(summary.modelCalls, 1);
    expect(summary.inputTokens, 3);
    expect(summary.outputTokens, 2);
    expect(summary.totalTokens, 5);
    expect(summary.toolCalls, 1);
    expect(summary.toolFailed, 1);
    expect(summary.modelDuration, const Duration(milliseconds: 20));
    expect(summary.toolDuration, const Duration(milliseconds: 5));
    expect(summary.toJson()['runId'], 'run-usage');
  });

  test('trace redactor runs after built-in credential redaction', () {
    final payload = tracePayload(
      <String, Object?>{'tenantId': 'tenant-a', 'apiKey': 'provider-secret'},
      options: HarnessTraceOptions(
        redactor: (value) => <String, Object?>{
          'tenant': value['tenantId'],
          'secret': 'hook-secret',
        },
      ),
    );

    expect(payload['tenant'], 'tenant-a');
    expect(payload['secret'], '<redacted>');
    expect(payload.containsKey('apiKey'), isFalse);
  });

  test(
    'plan executor resolves structured data and records retry attempts',
    () async {
      final attempts = <StepAttempt>[];
      final plan = HarnessPlan(
        planId: 'binding-retry-plan',
        version: 1,
        steps: [
          PlanStepSpec(
            stepId: 'lookup',
            title: 'Lookup',
            kind: PlanStepKind.tool,
            maxAttempts: 2,
          ),
          PlanStepSpec(
            stepId: 'consume',
            title: 'Consume',
            kind: PlanStepKind.tool,
            dependsOn: const ['lookup'],
            argumentBindings: const {'value': r'$steps.lookup.data.value'},
          ),
        ],
      );
      final result = await const DependencyPlanExecutor().execute(
        PlanExecutionRequest(
          plan: plan,
          retryPolicy: const RetryPolicy(initialDelay: Duration.zero),
          onStepAttempt: attempts.add,
          resolveStep: const PlanDataBindingResolver().resolve,
          handler: (step, {required attempt}) async {
            if (step.stepId == 'lookup' && attempt == 1) {
              return PlanStepExecution(
                status: StepStatus.failed,
                error: HarnessError(
                  code: 'transient',
                  message: 'retry',
                  retryable: true,
                ),
              );
            }
            if (step.stepId == 'lookup') {
              return const PlanStepExecution(
                status: StepStatus.completed,
                output: '42',
                data: {'value': '42'},
              );
            }
            expect(step.arguments['value'], '42');
            return const PlanStepExecution(
              status: StepStatus.completed,
              output: 'consumed',
            );
          },
        ),
      );

      expect(result.completed, isTrue);
      expect(
        attempts.where((attempt) => attempt.stepId == 'lookup'),
        hasLength(4),
      );
      expect(
        attempts
            .where((attempt) => attempt.stepId == 'lookup')
            .map((attempt) => attempt.status),
        containsAllInOrder([
          StepAttemptStatus.running,
          StepAttemptStatus.failed,
          StepAttemptStatus.running,
          StepAttemptStatus.completed,
        ]),
      );
    },
  );

  test('plan executor continues attempt numbers after recovery', () async {
    final seen = <int>[];
    final result = await const DependencyPlanExecutor().execute(
      PlanExecutionRequest(
        plan: HarnessPlan(
          planId: 'recovery-attempt-plan',
          version: 1,
          steps: [
            PlanStepSpec(
              stepId: 'recover',
              title: 'Recover',
              kind: PlanStepKind.agent,
              maxAttempts: 3,
            ),
          ],
        ),
        initialAttempts: [
          StepAttempt(
            stepId: 'recover',
            attempt: 2,
            status: StepAttemptStatus.failed,
            startedAt: DateTime.utc(2026, 1, 1),
          ),
        ],
        handler: (step, {required attempt}) async {
          seen.add(attempt);
          return const PlanStepExecution(status: StepStatus.completed);
        },
      ),
    );

    expect(result.completed, isTrue);
    expect(seen, [3]);
  });

  test('bounded event history reports a reconnect gap', () async {
    final bus = InMemoryEventBus(maxHistoryEvents: 2);
    for (var sequence = 1; sequence <= 3; sequence++) {
      await bus.publish(
        HarnessEvent(
          eventId: 'event-$sequence',
          threadId: 'gap-thread',
          sequence: sequence,
          timestamp: DateTime.utc(2026, 1, 1),
          type: HarnessEventType.agentChunk,
          lifecycle: EventLifecycle.delta,
          payload: const {},
        ),
      );
    }

    await expectLater(
      bus.subscribe('gap-thread', afterSequence: 0),
      emitsError(isA<EventReplayGap>()),
    );
    final events = await bus
        .subscribe('gap-thread', afterSequence: 1)
        .take(2)
        .toList();
    expect(events.map((event) => event.sequence), [2, 3]);
    await bus.dispose();
  });

  test('strict reliability profile fails closed without required adapters', () {
    expect(
      () => InMemoryHarnessEngine(
        modelExecutor: _ImmediateModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        reliabilityProfile: HarnessReliabilityProfile.strict,
      ),
      throwsArgumentError,
    );
  });

  test('an atomic commit conflict stops before model execution', () async {
    final model = _CountingModelExecutor();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      persistence: _RejectingAtomicPersistence(),
    );

    await expectLater(
      engine.start(
        HarnessRequest(
          requestId: 'commit-conflict-request',
          threadId: 'commit-conflict-thread',
          goal: 'must not execute',
          llmConfig: LLMConfig(model: 'conflict-model'),
        ),
      ),
      throwsA(isA<HarnessPersistenceConflict>()),
    );
    expect(model.calls, 0);
    await engine.dispose();
  });

  test('a fenced run completion still settles its result as failed', () async {
    final model = _CountingModelExecutor();
    final persistence = _RejectRunCompletedPersistence(holdCompletion: true);
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      persistence: persistence,
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'terminal-commit-conflict-request',
        threadId: 'terminal-commit-conflict-thread',
        goal: 'complete this answer',
        llmConfig: LLMConfig(model: 'conflict-model'),
      ),
    );
    await persistence.completionStarted.future.timeout(
      const Duration(seconds: 2),
    );
    var resultReadSettled = false;
    final queriedResult = engine.readRunResult(handle.runId).then((result) {
      resultReadSettled = true;
      return result;
    });
    await Future<void>.delayed(Duration.zero);
    expect(resultReadSettled, isFalse);
    persistence.releaseCompletion.complete();
    final result = await handle.result.timeout(const Duration(seconds: 2));

    expect(model.calls, 1);
    expect(result.status, RunStatus.failed);
    expect(result.error?.code, 'run_commit_rejected');
    expect((await queriedResult)?.status, RunStatus.failed);
    await engine.dispose();
  });

  test(
    'an exception committing completion settles the result and releases the run',
    () async {
      final engine = InMemoryHarnessEngine(
        modelExecutor: _ImmediateModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        persistence: _RejectRunCompletedPersistence(throwOnCompletion: true),
      );
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'terminal-commit-error-request',
          threadId: 'terminal-commit-error-thread',
          goal: 'complete this answer',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );

      final result = await handle.result.timeout(const Duration(seconds: 2));
      expect(result.status, RunStatus.failed);
      expect(result.error?.code, 'run_finalization_failed');
    expect((await engine.readOperationalSnapshot()).activeRunCount, 0);
      await engine.dispose();
    },
  );

  test('human-input plan step can pause, resolve, and resume', () async {
    final engine = InMemoryHarnessEngine(
      modelExecutor: _EchoModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      requireHumanInputBinding: true,
    );
    final plan = HarnessPlan(
      planId: 'human-input-plan',
      version: 1,
      steps: [
        PlanStepSpec(
          stepId: 'ask',
          title: 'Ask for the name',
          kind: PlanStepKind.humanInput,
          input: 'What is your name?',
        ),
        PlanStepSpec(
          stepId: 'answer',
          title: 'Answer',
          kind: PlanStepKind.agent,
          dependsOn: const ['ask'],
          inputBinding: r'$steps.ask.data',
        ),
      ],
    );
    final requiredFuture = engine
        .subscribe('human-thread')
        .firstWhere(
          (event) => event.type == HarnessEventType.humanInputRequired,
        );
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'human-request',
        threadId: 'human-thread',
        goal: 'answer with a name',
        llmConfig: LLMConfig(model: 'human-model'),
        plan: plan,
      ),
    );
    final required = await requiredFuture.timeout(const Duration(seconds: 2));
    final resolveReceipt = await engine.submit(
      ResolveHumanInput(
        commandId: 'human-resolve',
        threadId: 'human-thread',
        targetRunId: handle.runId,
        stepId: 'ask',
        value: 'Ada',
        bindingHash: required.payload['bindingHash'] as String,
      ),
    );
    expect(resolveReceipt.status, CommandStatus.accepted);
    final result = await handle.result.timeout(const Duration(seconds: 2));
    expect(result.status, RunStatus.completed);
    expect(result.output, 'Ada');
    await engine.dispose();
  });

  test(
    'human-input request survives a pause and accepts deferred resolution',
    () async {
      final engine = InMemoryHarnessEngine(
        modelExecutor: _EchoModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        requireHumanInputBinding: true,
      );
      final requiredFuture = engine
          .subscribe('human-pause-thread')
          .firstWhere(
            (event) => event.type == HarnessEventType.humanInputRequired,
          );
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'human-pause-request',
          threadId: 'human-pause-thread',
          goal: 'pause for a name',
          llmConfig: LLMConfig(model: 'human-model'),
          plan: HarnessPlan(
            planId: 'human-pause-plan',
            version: 1,
            steps: [
              PlanStepSpec(
                stepId: 'ask',
                title: 'Ask',
                kind: PlanStepKind.humanInput,
                input: 'Name?',
              ),
              PlanStepSpec(
                stepId: 'answer',
                title: 'Answer',
                kind: PlanStepKind.agent,
                dependsOn: const ['ask'],
                inputBinding: r'$steps.ask.data',
              ),
            ],
          ),
        ),
      );
      final required = await requiredFuture.timeout(const Duration(seconds: 2));
      final pausedFuture = engine
          .subscribe('human-pause-thread')
          .firstWhere((event) => event.type == HarnessEventType.runPaused);
      await engine.submit(
        PauseRun(
          commandId: 'human-pause',
          threadId: 'human-pause-thread',
          targetRunId: handle.runId,
        ),
      );
      await pausedFuture.timeout(const Duration(seconds: 2));

      final resolvedFuture = engine
          .subscribe('human-pause-thread')
          .firstWhere(
            (event) =>
                event.type == HarnessEventType.humanInputResolved &&
                event.payload['deferred'] == true,
          );
      await engine.submit(
        ResolveHumanInput(
          commandId: 'human-pause-resolve',
          threadId: 'human-pause-thread',
          targetRunId: handle.runId,
          stepId: 'ask',
          value: 'Grace',
          bindingHash: required.payload['bindingHash'] as String,
        ),
      );
      await resolvedFuture.timeout(const Duration(seconds: 2));
      await engine.submit(
        ResumeRun(
          commandId: 'human-resume',
          threadId: 'human-pause-thread',
          targetRunId: handle.runId,
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 2));
      expect(result.status, RunStatus.completed);
      expect(result.output, 'Grace');
      await engine.dispose();
    },
  );
}

final class _ImmediateModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
    finishReason: ModelFinishReason.stop,
  );
}

final class _CountingModelExecutor implements ModelExecutor {
  var calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'late'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _EchoModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final user = request.messages.lastWhere(
      (message) => message.role == AgentMessageRole.user,
      orElse: () => AgentMessage(role: AgentMessageRole.user, content: ''),
    );
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: user.content,
      ),
      finishReason: ModelFinishReason.stop,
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

final class _RejectingAtomicPersistence
    implements HarnessPersistence, AtomicHarnessPersistence {
  final InMemoryHarnessPersistence delegate = InMemoryHarnessPersistence();

  @override
  Future<void> saveCheckpoint(HarnessCheckpoint checkpoint) =>
      delegate.saveCheckpoint(checkpoint);

  @override
  Future<HarnessCheckpoint?> loadCheckpoint(String threadId) =>
      delegate.loadCheckpoint(threadId);

  @override
  Future<List<HarnessCheckpoint>> loadCheckpoints() =>
      delegate.loadCheckpoints();

  @override
  Future<void> appendEvent(HarnessEvent event) => delegate.appendEvent(event);

  @override
  Future<List<HarnessEvent>> readEvents(
    String threadId, {
    int afterSequence = 0,
  }) => delegate.readEvents(threadId, afterSequence: afterSequence);

  @override
  Future<bool> commitEventAndCheckpoint(
    HarnessEvent event,
    HarnessCheckpoint checkpoint,
  ) async => false;
}

final class _RejectRunCompletedPersistence
    implements HarnessPersistence, AtomicHarnessPersistence {
  final InMemoryHarnessPersistence delegate = InMemoryHarnessPersistence();
  final bool holdCompletion;
  final bool throwOnCompletion;
  final completionStarted = Completer<void>();
  final releaseCompletion = Completer<void>();

  _RejectRunCompletedPersistence({
    this.holdCompletion = false,
    this.throwOnCompletion = false,
  });

  @override
  Future<void> saveCheckpoint(HarnessCheckpoint checkpoint) =>
      delegate.saveCheckpoint(checkpoint);

  @override
  Future<HarnessCheckpoint?> loadCheckpoint(String threadId) =>
      delegate.loadCheckpoint(threadId);

  @override
  Future<List<HarnessCheckpoint>> loadCheckpoints() =>
      delegate.loadCheckpoints();

  @override
  Future<void> appendEvent(HarnessEvent event) => delegate.appendEvent(event);

  @override
  Future<List<HarnessEvent>> readEvents(
    String threadId, {
    int afterSequence = 0,
  }) => delegate.readEvents(threadId, afterSequence: afterSequence);

  @override
  Future<bool> commitEventAndCheckpoint(
    HarnessEvent event,
    HarnessCheckpoint checkpoint,
  ) async {
    if (event.type == HarnessEventType.runCompleted) {
      completionStarted.complete();
      if (holdCompletion) await releaseCompletion.future;
      if (throwOnCompletion) throw StateError('outcome store unavailable');
      return false;
    }
    return delegate.commitEventAndCheckpoint(event, checkpoint);
  }
}

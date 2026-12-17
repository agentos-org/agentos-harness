import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('injected clock controls command lease expiry', () async {
    final clock = ManualHarnessClock(DateTime.utc(2026, 1, 1));
    final queue = InMemoryCommandQueue(clock: clock);
    await queue.enqueue(
      const SubmitTurn(
        commandId: 'clock-command',
        threadId: 'clock-thread',
        input: 'clock',
      ),
    );

    final first = await queue.claimNext(
      'clock-thread',
      workerId: 'worker-a',
      leaseDuration: const Duration(minutes: 1),
    );
    expect(first, isNotNull);
    clock.advance(const Duration(seconds: 59));
    expect(
      await queue.claimNext(
        'clock-thread',
        workerId: 'worker-b',
        leaseDuration: const Duration(minutes: 1),
      ),
      isNull,
    );
    clock.advance(const Duration(seconds: 1));
    final recovered = await queue.claimNext(
      'clock-thread',
      workerId: 'worker-b',
      leaseDuration: const Duration(minutes: 1),
    );
    expect(recovered?.workerId, 'worker-b');
  });

  test(
    'checkpoint migration chains advance contiguously and fail closed',
    () async {
      final checkpoint = HarnessCheckpoint(
        threadId: 'migration-thread',
        schemaVersion: 0,
        defaultConfig: LLMConfig(model: 'migration-model'),
        configVersion: 1,
        sequence: 0,
      );
      final decoded = HarnessCheckpoint.fromJson(
        checkpoint.toJson(),
        strict: true,
      );
      expect(decoded.schemaVersion, 0);
      final chain = HarnessCheckpointMigrationChain(
        targetVersion: HarnessCheckpoint.currentSchemaVersion,
        migrations: [
          HarnessCheckpointMigration(
            fromVersion: 0,
            toVersion: HarnessCheckpoint.currentSchemaVersion,
            migrate: (value) async => HarnessCheckpoint(
              threadId: value.threadId,
              schemaVersion: HarnessCheckpoint.currentSchemaVersion,
              defaultConfig: value.defaultConfig,
              defaultToolPolicy: value.defaultToolPolicy,
              configVersion: value.configVersion,
              sequence: value.sequence,
              savedAt: value.savedAt,
            ),
          ),
        ],
      );

      final migrated = await chain.migrateCheckpoint(checkpoint);
      expect(migrated.schemaVersion, HarnessCheckpoint.currentSchemaVersion);
      await expectLater(
        HarnessCheckpointMigrationChain(
          targetVersion: HarnessCheckpoint.currentSchemaVersion,
        ).migrateCheckpoint(checkpoint),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test(
    'plan output contracts accept valid data and fail closed on invalid data',
    () async {
      final plan = HarnessPlan(
        planId: 'output-contract-plan',
        version: 1,
        steps: [
          PlanStepSpec(
            stepId: 'lookup',
            title: 'Lookup',
            kind: PlanStepKind.tool,
            outputContract: PlanStepOutputContract(
              schema: {
                'type': 'object',
                'required': ['id'],
                'properties': {
                  'id': {'type': 'string'},
                },
                'additionalProperties': false,
              },
            ),
          ),
        ],
      );
      final executor = const DependencyPlanExecutor();
      final restoredPlan = HarnessPlan.fromJson(plan.toJson(), strict: true);
      expect(restoredPlan.steps.single.outputContract, isNotNull);

      final accepted = await executor.execute(
        PlanExecutionRequest(
          plan: plan,
          handler: (step, {required attempt}) async => const PlanStepExecution(
            status: StepStatus.completed,
            data: {'id': 'record-1'},
          ),
        ),
      );
      expect(accepted.completed, isTrue);

      final rejected = await executor.execute(
        PlanExecutionRequest(
          plan: plan,
          handler: (step, {required attempt}) async => const PlanStepExecution(
            status: StepStatus.completed,
            data: {'unexpected': true},
          ),
        ),
      );
      expect(rejected.completed, isFalse);
      expect(rejected.steps.single.error?.code, 'plan_step_output_invalid');
      expect(
        rejected.steps.single.error?.details['violations'],
        contains(r'$ is missing required property id'),
      );
    },
  );

  test('model retry policy retries only explicitly safe failures', () async {
    final store = InMemoryModelCallReceiptStore();
    final model = _ThrowOnceModelExecutor();
    final coordinator = ModelExecutionCoordinator(
      model,
      store: store,
      retryPolicy: const ModelRetryPolicy(maxAttempts: 2),
    );
    final request = _modelRequest('safe-retry');

    final response = await coordinator.complete(request, events: (_) async {});

    expect(response.message?.content, 'recovered');
    expect(model.calls, 2);
    expect(
      (await store.loadModelReceipt(request.idempotencyKey!))?.status,
      ModelReceiptStatus.completed,
    );
  });

  test('ambiguous model failures remain unknown and are not retried', () async {
    final store = InMemoryModelCallReceiptStore();
    final model = _AlwaysUnknownModelExecutor();
    final coordinator = ModelExecutionCoordinator(
      model,
      store: store,
      retryPolicy: const ModelRetryPolicy(maxAttempts: 3),
    );
    final request = _modelRequest('unknown-retry');

    await expectLater(
      coordinator.complete(request, events: (_) async {}),
      throwsA(isA<StateError>()),
    );
    expect(model.calls, 1);
    expect(
      (await store.loadModelReceipt(request.idempotencyKey!))?.status,
      ModelReceiptStatus.unknown,
    );
  });

  test(
    'replay bundle round-trips and constructs fail-closed adapters',
    () async {
      final request = _modelRequest('bundle');
      final response = ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'from bundle',
        ),
        finishReason: ModelFinishReason.stop,
      );
      final call = FunctionCall(
        id: 'bundle-call',
        name: 'read_record',
        arguments: const {'id': '1'},
      );
      final bundle = HarnessReplayBundle(
        bundleId: 'bundle-1',
        runId: 'bundle-run',
        contractFingerprint: 'contract-1',
        modelReceipts: [
          ModelCallReceipt(
            idempotencyKey: 'bundle-model-key',
            requestHash: modelRequestFingerprint(request),
            model: request.llmConfig.model,
            status: ModelReceiptStatus.completed,
            startedAt: DateTime.utc(2026, 1, 1),
            response: response,
          ),
        ],
        toolReceipts: [
          ToolCallReceipt(
            idempotencyKey: 'bundle-tool-key',
            callId: call.id,
            toolId: 'reader',
            functionName: call.name,
            status: ToolReceiptStatus.completed,
            sideEffectStatus: ToolSideEffectStatus.notApplicable,
            startedAt: DateTime.utc(2026, 1, 1),
            argumentsHash: toolCallArgumentsFingerprint(call),
            result: const {'value': 7},
          ),
        ],
      );
      final restored = HarnessReplayBundle.fromJson(bundle.toJson());

      final replayed = await restored.createModelExecutor().complete(
        request,
        events: (_) async {},
      );
      final toolReturn = await restored.createToolRouter().executeWithContext(
        const ToolRoute(toolId: 'reader', functionName: 'read_record'),
        call,
        context: const ToolExecutionContext(
          idempotencyKey: 'bundle-tool-key',
          callId: 'bundle-call',
        ),
      );
      expect(replayed.message?.content, 'from bundle');
      expect(toolReturn.result, {'value': 7});
      expect(restored.contractFingerprint, 'contract-1');
    },
  );

  test('run summary is returned and persisted with the checkpoint', () async {
    final persistence = InMemoryHarnessPersistence();
    final engine = InMemoryHarnessEngine(
      modelExecutor: _ImmediateModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: _NoopToolRouter(),
      persistence: persistence,
    );
    addTearDown(engine.dispose);

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'summary-request',
        threadId: 'summary-thread',
        goal: 'summarize this run',
        llmConfig: LLMConfig(model: 'summary-model'),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 2));
    final summary = result.summary;

    expect(summary, isNotNull);
    expect(summary!.status, RunStatus.completed);
    expect(summary.modelCalls, 1);
    expect(summary.turnCount, 1);
    expect((await engine.readRunSummary(handle.runId))?.runId, handle.runId);
    final replayBundle = await engine.captureReplayBundle(
      handle.runId,
      bundleId: 'summary-bundle',
    );
    expect(replayBundle?.runId, handle.runId);
    expect(replayBundle?.modelReceipts, isNotEmpty);
    expect(replayBundle?.events, isNotEmpty);

    final checkpoint = await persistence.loadCheckpoint('summary-thread');
    expect(checkpoint?.runs.single.summary?.runId, handle.runId);
    expect(
      HarnessRunSummary.fromJson(
        checkpoint!.runs.single.summary!.toJson(),
      ).status,
      RunStatus.completed,
    );

    final snapshot = await engine.readOperationalSnapshot();
    expect(snapshot.lifecycle, HarnessEngineLifecycleState.running);
    expect(snapshot.activeRunCount, 0);
    expect(snapshot.pendingCommandCount, 0);
    expect(snapshot.threads.single.threadId, 'summary-thread');
    expect(
      HarnessOperationalSnapshot.fromJson(snapshot.toJson()).threadCount,
      1,
    );

    final drained = await engine.drain(timeout: Duration.zero);
    expect(drained.completed, isTrue);
    expect(engine.lifecycleState, HarnessEngineLifecycleState.draining);
    final rejected = await engine.start(
      HarnessRequest(
        requestId: 'after-drain-request',
        threadId: 'summary-thread',
        goal: 'must not start',
        llmConfig: LLMConfig(model: 'summary-model'),
      ),
    );
    expect((await rejected.result).error?.code, 'command_rejected');
  });
}

ModelRequest _modelRequest(String input) => ModelRequest(
  threadId: 'p1-thread',
  turnId: 'p1-turn',
  runId: 'p1-run',
  idempotencyKey: 'p1:$input',
  messages: [AgentMessage(role: AgentMessageRole.user, content: input)],
  llmConfig: LLMConfig(model: 'p1-model'),
);

final class _ThrowOnceModelExecutor implements ModelExecutor {
  var calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    if (calls == 1) {
      throw ModelRetryableException(
        HarnessError(
          code: 'provider_not_accepted',
          message: 'The provider rejected the request before acceptance',
          source: 'test',
          retryable: true,
        ),
      );
    }
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'recovered',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _AlwaysUnknownModelExecutor implements ModelExecutor {
  var calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    throw StateError('ambiguous provider failure');
  }
}

final class _ImmediateModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(
      role: AgentMessageRole.assistant,
      content: 'summary output',
    ),
    finishReason: ModelFinishReason.stop,
    usage: const ModelUsage(inputTokens: 1, outputTokens: 1, totalTokens: 2),
  );
}

final class _NoopToolRouter implements ToolRouter {
  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) {
    throw StateError('No tools are registered');
  }
}

import 'dart:async';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:test/test.dart';

void main() {
  test('checkpoint rejects invalid decision counters instead of granting extra budget', () {
    for (final counter in [-1, 0.5, '32']) {
      expect(
        () => HarnessRunCheckpoint.fromJson({
          'config': {'model': 'worker'},
          'decisionState': {'calls': counter},
        }),
        throwsFormatException,
      );
    }
  });

  Future<
    ({InMemoryHarnessEngine engine, HarnessRunHandle run, _HoldingModel worker})
  >
  start(_DecisionModel model, _Store store) async {
    final worker = _HoldingModel();
    final tools = CallbackToolProvider([]);
    final engine = InMemoryHarnessEngine(
      modelExecutor: worker,
      toolCatalog: tools,
      toolRouter: tools,
      persistence: store,
      automaticSteeringEnabled: true,
      steeringDecider: SystemOneSteeringDecider(decisionModel: model),
    );
    addTearDown(() async {
      worker.finish();
      await engine.dispose();
    });
    final run = await engine.start(
      HarnessRequest(
        requestId: 'r',
        threadId: 't',
        goal: 'inspect files',
        llmConfig: LLMConfig(model: 'worker'),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        decisionModelConfig: DecisionModelConfig(
          modelId: 'decision',
          contextWindowSize: 4096,
        ),
      ),
    );
    await worker.started.future;
    return (engine: engine, run: run, worker: worker);
  }

  test('Engine records server advice and rejects stale or missing automatic steer revisions', () async {
    final store = _Store();
    final state = await start(_DecisionModel(), store);
    final result = await state.engine.decideSteering(
      SteeringDecisionRequest(
        threadId: 't',
        runId: state.run.runId,
        newMessage: 'read only',
      ),
    );
    expect(result.decision, 'steer');
    final record = result.record!;
    expect(
      store.events
          .where((e) => e.type == HarnessEventType.decisionRecorded)
          .single
          .payload['decisionId'],
      record.decisionId,
    );
    expect(store.saved!.runs.single.decisionState['calls'], 1);
    expect(record.threadId, 't');
    expect(record.runId, state.run.runId);
    await state.engine.submit(
      UpdateDefaultToolPolicy(
        commandId: 'review',
        threadId: 't',
        scope: ToolPolicyApplyScope.currentAndFutureTurns,
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.systemOne),
      ),
    );
    for (final details in [
      <String, Object?>{},
      {
        'decisionId': record.decisionId,
        'contextRevision': record.contextRevision,
      },
    ]) {
      final receipt = await state.engine.submit(
        SubmitTurn(
          commandId: 'steer-${details.length}',
          threadId: 't',
          runId: state.run.runId,
          input: 'read only',
          queueMode: TurnQueueMode.steer,
          state: {'automaticSteering': true, 'dispatchDecision': details},
        ),
      );
      expect(receipt.status, CommandStatus.rejected);
    }
  });

  test('late decision after a live permission change is recorded as stale and cannot steer', () async {
    final decisionModel = _DecisionModel(delayed: true);
    final store = _Store();
    final state = await start(decisionModel, store);
    final pending = state.engine.decideSteering(
      SteeringDecisionRequest(
        threadId: 't',
        runId: state.run.runId,
        newMessage: 'read only',
      ),
    );
    await decisionModel.started.future;
    await state.engine.submit(
      UpdateDefaultToolPolicy(
        commandId: 'review',
        threadId: 't',
        scope: ToolPolicyApplyScope.currentAndFutureTurns,
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.systemOne),
      ),
    );
    decisionModel.release.complete();
    final result = await pending;
    expect(result.decision, 'queue');
    expect(result.reason, 'target_changed');
    final record = store.events
        .where((e) => e.type == HarnessEventType.decisionRecorded)
        .single;
    expect(record.payload['outcome'], 'fallback');
    expect(
      record.payload['fallbackReason'],
      anyOf('stale_context', 'cancelled'),
    );
  });

  test(
    'restored runs retain spent decision budget instead of resetting it',
    () async {
      final original = _Store();
      final state = await start(_DecisionModel(), original);
      await state.engine.decideSteering(
        SteeringDecisionRequest(
          threadId: 't',
          runId: state.run.runId,
          newMessage: 'read only',
        ),
      );
      final json = original.saved!.toJson();
      final runJson = (json['runs'] as List).single as Map;
      (runJson['decisionState'] as Map)['calls'] = 32;
      final recoveredStore = _Store()..saved = HarnessCheckpoint.fromJson(json);
      final worker = _HoldingModel();
      final model = _DecisionModel();
      final tools = CallbackToolProvider([]);
      final restored = await InMemoryHarnessEngine.restoreFrom(
        persistence: recoveredStore,
        modelExecutor: worker,
        toolCatalog: tools,
        toolRouter: tools,
        automaticSteeringEnabled: true,
        steeringDecider: SystemOneSteeringDecider(decisionModel: model),
      );
      addTearDown(() async {
        worker.finish();
        await restored.dispose();
      });
      final receipt = await restored.submit(
        ResumeRun(
          commandId: 'resume',
          threadId: 't',
          targetRunId: state.run.runId,
        ),
      );
      expect(
        receipt.status,
        anyOf(CommandStatus.accepted, CommandStatus.queued),
      );
      await worker.started.future.timeout(const Duration(seconds: 2));
      final result = await restored.decideSteering(
        SteeringDecisionRequest(
          threadId: 't',
          runId: state.run.runId,
          newMessage: 'read only',
        ),
      );
      expect(result.decision, 'queue');
      expect(result.reason, 'decision_budget_exhausted');
      expect(model.calls, 0);
      expect(recoveredStore.saved!.runs.single.decisionState['calls'], 32);
    },
  );
}

final class _HoldingModel implements ModelExecutor, CancellableModelExecutor {
  final started = Completer<void>();
  final release = Completer<void>();
  void finish() {
    if (!release.isCompleted) release.complete();
  }

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (!started.isCompleted) started.complete();
    await release.future;
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
    );
  }

  @override
  Future<void> cancel(ModelRequest request) async => finish();
}

final class _DecisionModel implements DecisionModel {
  final bool delayed;
  final started = Completer<void>();
  final release = Completer<void>();
  int calls = 0;
  _DecisionModel({this.delayed = false});
  @override
  Future<SystemOneResult> systemOne({
    required Object? state,
    required Map<String, SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) async {
    calls++;
    if (!started.isCompleted) started.complete();
    if (delayed) await release.future;
    return SystemOneResult(
      model: model!,
      answers: {
        'dispatch': SystemOneChoiceAnswer(
          choice: 'steer',
          confidence: 0.95,
          probabilities: const {},
          raw: const {},
        ),
      },
      usage: const SystemOneUsage(inputTokens: 3, outputTokens: 1),
      raw: const {},
    );
  }

  @override
  void close() {}
}

final class _Store implements HarnessPersistence {
  HarnessCheckpoint? saved;
  final events = <HarnessEvent>[];
  @override
  Future<void> saveCheckpoint(HarnessCheckpoint checkpoint) async {
    saved = checkpoint;
  }

  @override
  Future<HarnessCheckpoint?> loadCheckpoint(String threadId) async => saved;
  @override
  Future<List<HarnessCheckpoint>> loadCheckpoints() async => [
    if (saved != null) saved!,
  ];
  @override
  Future<void> appendEvent(HarnessEvent event) async {
    events.add(event);
  }

  @override
  Future<List<HarnessEvent>> readEvents(
    String threadId, {
    int afterSequence = 0,
  }) async => events.where((e) => e.sequence > afterSequence).toList();
}

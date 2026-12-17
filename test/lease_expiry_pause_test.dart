import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'manual resume retries an unknown model under a durable new identity',
    () async {
      final store = InMemoryHarnessPersistence();
      final receipts = _UnknownOnceStore();
      final engine = InMemoryHarnessEngine(
        persistence: store,
        modelCallReceiptStore: receipts,
        modelExecutor: _SuccessfulModel(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_Runtime()),
      );
      addTearDown(engine.dispose);
      final paused = engine
          .subscribe('retry-thread')
          .firstWhere((e) => e.type == HarnessEventType.runPaused);
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'retry-request',
          threadId: 'retry-thread',
          goal: 'hello',
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      await paused.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(Duration.zero);
      await engine.submit(
        ResumeRun(
          commandId: 'explicit-retry',
          threadId: 'retry-thread',
          targetRunId: handle.runId,
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 3));
      expect(result.status, RunStatus.completed);
      final original = await receipts.loadModelReceipt(receipts.originalKey!);
      expect(original!.status, ModelReceiptStatus.unknown);
      final retried = await receipts.loadModelReceipt(
        '${receipts.originalKey}:resume:explicit-retry',
      );
      expect(retried!.status, ModelReceiptStatus.completed);
      final checkpoint = await store.loadCheckpoint('retry-thread');
      expect(
        checkpoint!.runs.single.modelRecoveryKeys[receipts.originalKey],
        retried.idempotencyKey,
      );
      final restored = HarnessRunCheckpoint.fromJson(
        checkpoint.runs.single.toJson(),
      );
      expect(
        restored.modelRecoveryKeys,
        checkpoint.runs.single.modelRecoveryKeys,
      );
    },
  );

  test('an active new owner prevents recovery by the expired worker', () async {
    final clock = ManualHarnessClock(DateTime.utc(2026));
    final store = InMemoryHarnessPersistence(clock: clock);
    RunLease? replacement;
    final engine = InMemoryHarnessEngine(
      clock: clock,
      persistence: store,
      runLeaseDuration: const Duration(seconds: 30),
      modelExecutor: _SuspendingModel(
        clock,
        onSuspended: (request) async {
          replacement = await store.acquireRunLease(
            request.runId!,
            workerId: 'other',
            leaseDuration: const Duration(minutes: 5),
          );
        },
      ),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_Runtime()),
    );
    addTearDown(engine.dispose);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'takeover',
        threadId: 'other-thread',
        goal: 'hello',
        llmConfig: LLMConfig(model: 'test'),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 3));
    expect(result.status, RunStatus.failed);
    expect(replacement, isNotNull);
    expect(await store.isCurrentRunLease(replacement!), true);
  });

  test(
    'host suspension expires ownership and saves a resumable pause',
    () async {
      final clock = ManualHarnessClock(DateTime.utc(2026));
      final store = InMemoryHarnessPersistence(clock: clock);
      final leases = _BusyLeaseStore(store);
      final engine = InMemoryHarnessEngine(
        clock: clock,
        persistence: store,
        runLeaseStore: leases,
        runLeaseDuration: const Duration(seconds: 30),
        modelExecutor: _SuspendingModel(clock),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_Runtime()),
      );
      addTearDown(engine.dispose);
      final paused = engine
          .subscribe('sleep-thread')
          .firstWhere((event) => event.type == HarnessEventType.runPaused);
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'sleep-request',
          threadId: 'sleep-thread',
          goal: 'hello',
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      final event = await paused.timeout(const Duration(seconds: 3));
      expect(event.payload['resumeRequired'], true);
      expect(event.payload['autoResumePending'], false);
      // Allow the checkpoint save following publication to settle.
      await Future<void>.delayed(Duration.zero);
      final saved = await store.loadCheckpoint('sleep-thread');
      expect(saved!.runs.single.status, RunStatus.paused);
      leases.busy = true;
      final rejected = engine
          .subscribe('sleep-thread')
          .firstWhere(
            (event) => event.type == HarnessEventType.commandRejected,
          );
      await engine.submit(
        ResumeRun(
          commandId: 'busy-resume',
          threadId: 'sleep-thread',
          targetRunId: handle.runId,
        ),
      );
      await rejected.timeout(const Duration(seconds: 3));
      expect(
        (await engine.readRunResult(handle.runId))?.status,
        RunStatus.paused,
      );
      leases.busy = false;
      await engine.submit(
        ResumeRun(
          commandId: 'wake-resume',
          threadId: 'sleep-thread',
          targetRunId: handle.runId,
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 3));
      expect(result.status, RunStatus.completed);
    },
  );
}

class _SuspendingModel implements ModelExecutor {
  final ManualHarnessClock clock;
  bool suspended = false;
  final Future<void> Function(ModelRequest)? onSuspended;
  _SuspendingModel(this.clock, {this.onSuspended});
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (!suspended) {
      suspended = true;
      clock.advance(const Duration(minutes: 2));
      await onSuspended?.call(request);
    }
    await events(
      HarnessEvent(
        eventId: 'wake',
        threadId: request.threadId!,
        runId: request.runId,
        sequence: 0,
        timestamp: clock.now,
        type: HarnessEventType.agentChunk,
        lifecycle: EventLifecycle.delta,
        payload: {'text': 'late output'},
      ),
    );
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

class _BusyLeaseStore implements RunLeaseStore {
  final RunLeaseStore delegate;
  bool busy = false;
  _BusyLeaseStore(this.delegate);
  @override
  Future<RunLease?> acquireRunLease(
    String runId, {
    required String workerId,
    required Duration leaseDuration,
  }) => busy
      ? Future.value(null)
      : delegate.acquireRunLease(
          runId,
          workerId: workerId,
          leaseDuration: leaseDuration,
        );
  @override
  Future<bool> renewRunLease(
    RunLease lease, {
    required Duration leaseDuration,
  }) => delegate.renewRunLease(lease, leaseDuration: leaseDuration);
  @override
  Future<void> releaseRunLease(RunLease lease) =>
      delegate.releaseRunLease(lease);
}

class _Runtime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall call) async =>
      ToolReturn(id: call.id, result: {});
  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall call,
    ToolStreamEventHandler onEvent,
  ) async {}
}

class _UnknownOnceStore implements ModelCallReceiptStore {
  final delegate = InMemoryModelCallReceiptStore();
  @override
  Future<ModelCallReceipt?> loadModelReceipt(String key) =>
      delegate.loadModelReceipt(key);
  @override
  Future<void> saveModelReceipt(ModelCallReceipt receipt) =>
      delegate.saveModelReceipt(receipt);
  String? originalKey;
  @override
  Future<ModelReceiptClaim> claimModelCall(ModelCallReceipt pending) async {
    if (originalKey == null) {
      originalKey = pending.idempotencyKey;
      final unknown = pending.copyWith(status: ModelReceiptStatus.unknown);
      await saveModelReceipt(unknown);
    }
    return delegate.claimModelCall(pending);
  }
}

class _SuccessfulModel implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
    finishReason: ModelFinishReason.stop,
  );
}

import 'dart:async';
import 'dart:io';
import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('a paused run resumes from JSONL after restart', () async {
    final dir = await Directory.systemTemp.createTemp('harness-jsonl-resume-');
    final path = '${dir.path}/state.sqlite';
    final legacy = await JsonlHarnessStorage.open(path);
    final config = LLMConfig(model: 'test');
    await legacy.persistence.saveCheckpoint(
      HarnessCheckpoint(
        threadId: 'recovery',
        defaultConfig: config,
        configVersion: 1,
        sequence: 0,
        turns: [
          HarnessTurnCheckpoint(
            turnId: 'turn-old',
            threadId: 'recovery',
            input: 'recover',
            status: TurnStatus.paused,
            config: config,
            configVersion: 1,
            limits: const RunLimits(continuous: true),
          ),
        ],
        runs: [
          HarnessRunCheckpoint(
            runId: 'run-old',
            turnId: 'turn-old',
            status: RunStatus.paused,
            config: config,
            configVersion: 1,
            autoResumePending: true,
            messages: [
              AgentMessage(role: AgentMessageRole.user, content: 'recover'),
            ],
          ),
        ],
      ),
    );
    legacy.close();
    final storage = await JsonlHarnessStorage.open(path);
    final model = _BlockedModel()..release.complete();
    final engine = await InMemoryHarnessEngine.restoreFrom(
      persistence: storage.persistence,
      commandQueue: storage.commandQueue,
      toolReceiptStore: storage.toolReceiptStore,
      modelCallReceiptStore: storage.modelCallReceiptStore,
      runLeaseStore: storage.runLeaseStore,
      contextArtifactStore: storage.contextArtifactStore,
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog([]),
      toolRouter: RuntimeToolRouter(_NoTools()),
    );
    try {
      final result = await engine
          .waitForRun('run-old')
          .timeout(const Duration(seconds: 5));
      expect(result.status, RunStatus.completed);
      expect(model.calls, 1);
    } finally {
      await engine.dispose();
      storage.close();
    }
    final reopened = await JsonlHarnessStorage.open(path);
    expect(
      (await reopened.persistence.loadCheckpoint(
        'recovery',
      ))!.runs.single.status,
      RunStatus.completed,
    );
    expect(await reopened.persistence.readEvents('recovery'), isNotEmpty);
    reopened.close();
    await dir.delete(recursive: true);
  });

  test(
    'durable restart resumes past consumed command IDs and drains follow-up',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'harness-auto-recovery-',
      );
      final path = '${dir.path}/state.sqlite';
      var store = await JsonlHarnessStorage.open(path);
      final config = LLMConfig(model: 'test');
      await store.commandQueue.enqueue(
        const ResumeRun(
          commandId: 'command-1',
          threadId: 'recovery',
          targetRunId: 'run-old',
        ),
      );
      store.commandQueue.takeNext('recovery');
      await store.persistence.saveCheckpoint(
        HarnessCheckpoint(
          threadId: 'recovery',
          defaultConfig: config,
          configVersion: 1,
          sequence: 0,
          turns: [
            HarnessTurnCheckpoint(
              turnId: 'turn-old',
              threadId: 'recovery',
              input: 'recover',
              status: TurnStatus.paused,
              config: config,
              configVersion: 1,
              limits: const RunLimits(continuous: true),
            ),
          ],
          runs: [
            HarnessRunCheckpoint(
              runId: 'run-old',
              turnId: 'turn-old',
              status: RunStatus.paused,
              config: config,
              configVersion: 1,
              autoResumePending: true,
              messages: [
                AgentMessage(role: AgentMessageRole.user, content: 'recover'),
              ],
            ),
          ],
          queuedTurns: [
            SubmitTurn(
              commandId: 'follow-up',
              threadId: 'recovery',
              input: 'continue',
              turnId: 'turn-next',
              runId: 'run-next',
            ),
          ],
        ),
      );
      store.close();
      store = await JsonlHarnessStorage.open(path);
      final model = _BlockedModel()..release.complete();
      final engine = await InMemoryHarnessEngine.restoreFrom(
        persistence: store.persistence,
        commandQueue: store.commandQueue,
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: RuntimeToolRouter(_NoTools()),
      );
      try {
        expect(
          (await engine
                  .waitForRun('run-old')
                  .timeout(const Duration(seconds: 3)))
              .status,
          RunStatus.completed,
        );
        await engine
            .subscribe('recovery')
            .firstWhere(
              (event) =>
                  event.type == HarnessEventType.runCompleted &&
                  event.runId == 'run-next',
            )
            .timeout(const Duration(seconds: 3));
        expect(
          (await engine.readRunResult('run-next'))!.status,
          RunStatus.completed,
        );
        expect(store.commandQueue.pending('recovery'), isEmpty);
        expect(model.calls, 2);
        final events = await store.persistence.readEvents('recovery');
        expect(
          events.any(
            (event) =>
                event.type == HarnessEventType.commandQueued &&
                event.payload['automatic'] == true,
          ),
          true,
        );
      } finally {
        await engine.dispose();
        store.close();
        await dir.delete(recursive: true);
      }
    },
  );

  for (final capped in [false, true]) {
    test(
      'multi-day checkpoint resumes unless an explicit total cap exists ($capped)',
      () async {
        final dir = await Directory.systemTemp.createTemp('harness-multiday-');
        final store = await JsonlHarnessStorage.open(
          '${dir.path}/state.sqlite',
        );
        final clock = ManualHarnessClock(DateTime.utc(2026, 11, 4));
        final model = _BlockedModel();
        var engine = InMemoryHarnessEngine(
          persistence: store.persistence,
          clock: clock,
          modelExecutor: model,
          toolCatalog: InMemoryToolCatalog([]),
          toolRouter: RuntimeToolRouter(_NoTools()),
        );
        try {
          final handle = await engine.start(
            HarnessRequest(
              requestId: 'multi',
              threadId: 'multi',
              goal: 'Continue days later',
              llmConfig: LLMConfig(model: 'test'),
              limits: capped
                  ? const RunLimits(maxTotalDuration: Duration(hours: 2))
                  : const RunLimits(),
            ),
          );
          await model.started.future;
          final paused = engine
              .subscribe('multi')
              .firstWhere((e) => e.type == HarnessEventType.runPaused);
          await engine.submit(
            PauseRun(
              commandId: 'pause-multi',
              threadId: 'multi',
              targetRunId: handle.runId,
            ),
          );
          await paused.timeout(const Duration(seconds: 3));
          await Future<void>.delayed(Duration.zero);
          await engine.dispose();
          model.release.complete();
          final checkpoint = (await store.persistence.loadCheckpoint(
            'multi',
          ))!.toJson();
          for (final run in checkpoint['runs'] as List) {
            final summary = (run as Map)['summary'] as Map;
            summary['executionDurationMs'] = const Duration(
              days: 3,
            ).inMilliseconds;
            summary['executionActiveSince'] = null;
          }
          await store.persistence.saveCheckpoint(
            HarnessCheckpoint.fromJson(checkpoint),
          );
          clock.advance(const Duration(days: 5));
          engine = await InMemoryHarnessEngine.restoreFrom(
            persistence: store.persistence,
            clock: clock,
            modelExecutor: model,
            toolCatalog: InMemoryToolCatalog([]),
            toolRouter: RuntimeToolRouter(_NoTools()),
          );
          final outcome = engine
              .subscribe('multi')
              .firstWhere(
                (e) =>
                    e.type == HarnessEventType.runCompleted ||
                    e.type == HarnessEventType.runFailed,
              );
          await engine.submit(
            ResumeRun(
              commandId: 'resume-multi',
              threadId: 'multi',
              targetRunId: handle.runId,
            ),
          );
          await outcome.timeout(const Duration(seconds: 3));
          final result = (await engine.readRunResult(handle.runId))!;
          expect(
            result.status,
            capped ? RunStatus.failed : RunStatus.completed,
          );
          expect(result.error?.code, capped ? 'run_total_timeout' : isNull);
          expect(model.calls, capped ? 1 : 2);
        } finally {
          if (!model.release.isCompleted) model.release.complete();
          await engine.dispose();
          store.close();
          await dir.delete(recursive: true);
        }
      },
    );
  }
  test(
    'real execution still exhausts the total budget after a long pause',
    () async {
      final clock = ManualHarnessClock(DateTime.utc(2026, 11, 4));
      final model = _BlockedModel(blockResumed: true);
      final engine = InMemoryHarnessEngine(
        clock: clock,
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: RuntimeToolRouter(_NoTools()),
      );
      try {
        final handle = await engine.start(
          HarnessRequest(
            requestId: 'budget',
            threadId: 'budget',
            goal: 'Wait',
            llmConfig: LLMConfig(model: 'test'),
            limits: const RunLimits(maxTotalDuration: Duration(seconds: 3)),
          ),
        );
        await model.started.future;
        clock.advance(const Duration(seconds: 2));
        final paused = engine
            .subscribe('budget')
            .firstWhere((e) => e.type == HarnessEventType.runPaused);
        await engine.submit(
          PauseRun(
            commandId: 'pause-budget',
            threadId: 'budget',
            targetRunId: handle.runId,
          ),
        );
        await paused.timeout(const Duration(seconds: 3));
        await Future<void>.delayed(Duration.zero);
        clock.advance(const Duration(hours: 3));
        await engine.submit(
          ResumeRun(
            commandId: 'resume-budget',
            threadId: 'budget',
            targetRunId: handle.runId,
          ),
        );
        await model.resumed.future.timeout(const Duration(seconds: 3));
        clock.advance(const Duration(seconds: 2));
        final result = await handle.result.timeout(const Duration(seconds: 3));
        expect(result.status, RunStatus.failed);
        expect(result.error?.code, 'run_total_timeout');
        expect(result.error?.details['executionDurationMs'], 4000);
        expect(result.error?.details['maxTotalDurationMs'], 3000);
      } finally {
        model.release.complete();
        await engine.dispose();
      }
    },
  );
  for (final legacy in [false, true]) {
    test('paused duration survives restart (legacy: $legacy)', () async {
      final dir = await Directory.systemTemp.createTemp(
        'harness-pause-timing-',
      );
      final store = await JsonlHarnessStorage.open('${dir.path}/state.sqlite');
      final clock = ManualHarnessClock(DateTime.utc(2026, 11, 4));
      final model = _BlockedModel();
      var engine = InMemoryHarnessEngine(
        persistence: store.persistence,
        clock: clock,
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: RuntimeToolRouter(_NoTools()),
      );
      try {
        final handle = await engine.start(
          HarnessRequest(
            requestId: 'timing',
            threadId: 'timing',
            goal: 'Wait',
            llmConfig: LLMConfig(model: 'test'),
          ),
        );
        await model.started.future;
        clock.advance(const Duration(seconds: 2));
        final paused = engine
            .subscribe('timing')
            .firstWhere((e) => e.type == HarnessEventType.runPaused);
        await engine.submit(
          PauseRun(
            commandId: 'pause',
            threadId: 'timing',
            targetRunId: handle.runId,
          ),
        );
        await paused.timeout(const Duration(seconds: 3));
        await Future<void>.delayed(Duration.zero);
        await engine.dispose();
        model.release.complete();
        if (legacy) {
          final checkpoint = (await store.persistence.loadCheckpoint(
            'timing',
          ))!.toJson();
          for (final run in checkpoint['runs'] as List) {
            final summary = (run as Map)['summary'] as Map;
            summary.remove('executionDurationMs');
            summary.remove('executionActiveSince');
          }
          await store.persistence.saveCheckpoint(
            HarnessCheckpoint.fromJson(checkpoint),
          );
        }
        clock.advance(const Duration(hours: 2));
        engine = await InMemoryHarnessEngine.restoreFrom(
          persistence: store.persistence,
          clock: clock,
          modelExecutor: model,
          toolCatalog: InMemoryToolCatalog([]),
          toolRouter: RuntimeToolRouter(_NoTools()),
        );
        final summary = (await engine.readRunSummary(handle.runId))!;
        expect(summary.status, RunStatus.paused);
        expect(summary.executionDurationMs, 2000);
        expect(summary.executionActiveSince, isNull);
        clock.advance(const Duration(hours: 1));
        expect(
          (await engine.readRunSummary(handle.runId))!.executionDurationMs,
          2000,
        );
      } finally {
        if (!model.release.isCompleted) model.release.complete();
        await engine.dispose();
        store.close();
        await dir.delete(recursive: true);
      }
    });
  }

  for (final continuous in [false, true]) {
    test(
      'pause and resume exclude long waits (continuous: $continuous)',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'harness-pause-control-',
        );
        final store = await JsonlHarnessStorage.open(
          '${dir.path}/state.sqlite',
        );
        final model = _BlockedModel();
        final clock = ManualHarnessClock(DateTime.utc(2026, 11, 4));
        final engine = InMemoryHarnessEngine(
          clock: clock,
          persistence: store.persistence,
          commandQueue: store.commandQueue,
          runLeaseStore: store.runLeaseStore,
          modelCallReceiptStore: store.modelCallReceiptStore,
          toolReceiptStore: store.toolReceiptStore,
          modelExecutor: model,
          toolCatalog: InMemoryToolCatalog([]),
          toolRouter: RuntimeToolRouter(_NoTools()),
        );
        try {
          final handle = await engine.start(
            HarnessRequest(
              requestId: 'pause',
              threadId: 'pause',
              goal: 'Continue later',
              limits: RunLimits(continuous: continuous),
              llmConfig: LLMConfig(model: 'test'),
            ),
          );
          await model.started.future;
          clock.advance(const Duration(seconds: 2));
          final paused = engine
              .subscribe('pause')
              .firstWhere((e) => e.type == HarnessEventType.runPaused);
          await engine.submit(
            PauseRun(
              commandId: 'pause-control',
              threadId: 'pause',
              targetRunId: handle.runId,
            ),
          );
          await paused.timeout(const Duration(seconds: 3));
          // The event can be published before async journal writes finish.
          await Future<void>(() async {
            while ((await engine.readThread('pause'))!.activeRunId != null) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
          }).timeout(const Duration(seconds: 3));
          expect(
            (await engine.readRunResult(handle.runId))!.status,
            RunStatus.paused,
          );
          final snapshot = (await engine.readThread('pause'))!;
          expect(snapshot.hasPausedRun, true);
          expect(snapshot.activeRunId, isNull);
          final prompts = snapshot.messages.where(
            (message) =>
                message.role == AgentMessageRole.user &&
                message.metadata['harnessRunId'] == handle.runId,
          );
          expect(prompts, hasLength(1));
          expect(prompts.single.content, 'Continue later');
          expect(snapshot.runSummaries.single.executionDurationMs, 2000);
          expect(snapshot.runSummaries.single.executionActiveSince, isNull);
          clock.advance(const Duration(hours: 3));
          expect(
            (await engine.readThread(
              'pause',
            ))!.runSummaries.single.executionDurationMs,
            2000,
          );
          await engine.submit(
            ResumeRun(
              commandId: 'resume-control',
              threadId: 'pause',
              targetRunId: handle.runId,
            ),
          );
          expect(
            (await handle.result.timeout(const Duration(seconds: 3))).status,
            RunStatus.completed,
          );
          expect(model.calls, 2);
          model.release.complete();
          await Future<void>.delayed(Duration.zero);
          final events = await store.persistence.readEvents('pause');
          expect(
            events.any((e) => e.type == HarnessEventType.runCancelled),
            false,
          );
        } finally {
          if (!model.release.isCompleted) model.release.complete();
          await engine.dispose();
          store.close();
          await dir.delete(recursive: true);
        }
      },
    );
  }
}

class _BlockedModel implements ModelExecutor {
  final bool blockResumed;
  _BlockedModel({this.blockResumed = false});
  final started = Completer<void>();
  final resumed = Completer<void>();
  final release = Completer<void>();
  int calls = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (calls++ == 0) {
      started.complete();
      await release.future;
    } else if (blockResumed) {
      resumed.complete();
      await release.future;
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

class _NoTools implements ToolRuntime {
  @override
  Future<ToolReturn> call(String id, FunctionCall call) =>
      throw UnimplementedError();
  @override
  Future<void> streamCall(
    String id,
    FunctionCall call,
    ToolStreamEventHandler handler,
  ) => throw UnimplementedError();
}

import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:test/test.dart';

void main() {
  test(
    'recovery between a failed verdict and pause requires explicit resume',
    () async {
      final persistence = InMemoryHarnessPersistence();
      final audit = _VerificationAuditBarrier(status: 'unknown');
      final tools = CallbackToolProvider([]);
      final original = InMemoryHarnessEngine(
        modelExecutor: _AnswerModel(),
        toolCatalog: tools,
        toolRouter: tools,
        persistence: persistence,
        auditSink: audit,
        completionValidator: _PassingValidator(
          status: VerificationStatus.unknown,
        ),
      );
      final handle = await original.start(
        HarnessRequest(
          requestId: 'request',
          threadId: 'thread',
          goal: 'Report the result',
          llmConfig: LLMConfig(model: 'test'),
          limits: const RunLimits(continuous: true),
        ),
      );
      await audit.entered.future.timeout(const Duration(seconds: 3));
      // This durable checkpoint exists before _finishPaused changes run.status.
      final interrupted = HarnessCheckpoint.fromJson(
        (await persistence.loadCheckpoint('thread'))!.toJson(),
      );
      expect(interrupted.runs.single.status, RunStatus.running);
      audit.release.complete();
      await handle.events.firstWhere(
        (event) => event.type == HarnessEventType.runPaused,
      );
      await original.dispose();

      final recoveredPersistence = InMemoryHarnessPersistence();
      await recoveredPersistence.saveCheckpoint(interrupted);
      final recoveredModel = _AnswerModel();
      final recovered = await InMemoryHarnessEngine.restoreFrom(
        persistence: recoveredPersistence,
        modelExecutor: recoveredModel,
        toolCatalog: tools,
        toolRouter: tools,
        completionValidator: _PassingValidator(),
      );
      addTearDown(recovered.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final paused = (await recovered.readRunResult(handle.runId))!;
      expect(paused.status, RunStatus.paused);
      expect(paused.summary!.autoResumePending, isFalse);
      expect(paused.error?.code, 'verification_unknown');
      expect(recoveredModel.calls, 0);

      await recovered.submit(
        ResumeRun(
          commandId: 'resume',
          threadId: 'thread',
          targetRunId: handle.runId,
        ),
      );
      for (var attempt = 0; attempt < 100; attempt++) {
        if ((await recovered.readRunResult(handle.runId))!.status ==
            RunStatus.completed) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(
        (await recovered.readRunResult(handle.runId))!.status,
        RunStatus.completed,
      );
      expect(recoveredModel.calls, 1);
    },
  );

  test(
    'steering during verification recording invalidates the verdict',
    () async {
      final persistence = InMemoryHarnessPersistence();
      final audit = _VerificationAuditBarrier();
      final model = _AnswerModel();
      final validator = _PassingValidator();
      final tools = CallbackToolProvider([]);
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: tools,
        toolRouter: tools,
        persistence: persistence,
        completionValidator: validator,
        auditSink: audit,
      );
      addTearDown(engine.dispose);
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'request',
          threadId: 'thread',
          goal: 'Report the result',
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      await audit.entered.future.timeout(const Duration(seconds: 3));
      final steering = engine.submit(
        SubmitTurn(
          commandId: 'steer',
          threadId: 'thread',
          input: 'Use the corrected target',
          queueMode: TurnQueueMode.steer,
        ),
      );
      // The control must be applied while the old verdict is still being
      // recorded, before allowing its audit observer to return.
      for (var attempt = 0; attempt < 100; attempt++) {
        final checkpoint = await persistence.loadCheckpoint('thread');
        if (checkpoint!.runs.single.messages.any(
          (message) => message.metadata['steerCommandId'] == 'steer',
        )) {
          break;
        }
        await Future<void>.delayed(Duration.zero);
        if (attempt == 99) fail('Steering was not applied');
      }
      audit.release.complete();
      expect((await steering).status, CommandStatus.accepted);
      final result = await handle.result.timeout(const Duration(seconds: 3));
      expect(result.status, RunStatus.completed);
      expect(
        model.calls,
        2,
        reason: 'Accepted steering must execute before completion',
      );
      expect(
        validator.calls,
        2,
        reason: 'The old verdict cannot verify new work',
      );
    },
  );

  for (final pause in [false, true]) {
    test(
      '${pause ? 'pause' : 'cancel'} during verification recording wins over completion',
      () async {
        final audit = _VerificationAuditBarrier();
        final tools = CallbackToolProvider([]);
        final engine = InMemoryHarnessEngine(
          modelExecutor: _AnswerModel(),
          toolCatalog: tools,
          toolRouter: tools,
          completionValidator: _PassingValidator(),
          auditSink: audit,
        );
        addTearDown(engine.dispose);
        final handle = await engine.start(
          HarnessRequest(
            requestId: 'request',
            threadId: 'thread',
            goal: 'Report the result',
            llmConfig: LLMConfig(model: 'test'),
          ),
        );
        await audit.entered.future.timeout(const Duration(seconds: 3));
        final before = (await engine.readRunResult(handle.runId))!;
        final control = engine.submit(
          pause
              ? PauseRun(
                  commandId: 'pause',
                  threadId: 'thread',
                  targetRunId: handle.runId,
                )
              : StopTurn(
                  commandId: 'stop',
                  threadId: 'thread',
                  targetTurnId: before.summary!.turnId!,
                ),
        );
        // submit applies cancellation/pause synchronously before its first
        // acceptance-event await, which is blocked by the audit barrier.
        audit.release.complete();
        expect((await control).status, CommandStatus.accepted);
        await handle.events
            .firstWhere(
              (event) => const {
                HarnessEventType.runPaused,
                HarnessEventType.runCancelled,
                HarnessEventType.runCompleted,
              }.contains(event.type),
            )
            .timeout(const Duration(seconds: 3));
        expect(
          (await engine.readRunResult(handle.runId))!.status,
          pause ? RunStatus.paused : RunStatus.cancelled,
        );
      },
    );
  }
}

final class _VerificationAuditBarrier implements HarnessAuditSink {
  final entered = Completer<void>();
  final release = Completer<void>();
  final String status;

  _VerificationAuditBarrier({this.status = 'pass'});

  @override
  Future<void> record(HarnessAuditRecord record) async {
    if (record.eventType == HarnessEventType.runVerification &&
        record.metadata['status'] == status &&
        !entered.isCompleted) {
      entered.complete();
      await release.future;
    }
  }
}

final class _AnswerModel implements ModelExecutor {
  int calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: calls == 1 ? 'Original result' : 'Corrected result',
      ),
    );
  }
}

final class _PassingValidator implements HarnessCompletionValidator {
  int calls = 0;
  final VerificationStatus status;

  _PassingValidator({this.status = VerificationStatus.pass});

  @override
  Future<VerificationResult> verify(
    CompletionVerificationRequest request,
  ) async {
    calls++;
    return VerificationResult(
      checks: [
        VerificationCheck(
          id: 'host',
          description: 'Validated the current output',
          status: status,
          evidenceRefs: ['host:result'],
        ),
      ],
    );
  }
}

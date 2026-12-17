import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'pause interrupts model before a slow acceptance observer finishes',
    () async {
      final audit = _SlowAcceptance();
      final model = _WaitingModel();
      final engine = InMemoryHarnessEngine(
        auditSink: audit,
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: RuntimeToolRouter(_NoTools()),
      );
      try {
        final handle = await engine.start(
          HarnessRequest(
            requestId: 'start',
            threadId: 't',
            goal: 'Wait',
            llmConfig: LLMConfig(model: 'test'),
          ),
        );
        final control = await model.started.future;
        final request = engine.submit(
          PauseRun(
            commandId: 'pause',
            threadId: 't',
            targetRunId: handle.runId,
          ),
        );
        await audit.entered.future.timeout(const Duration(seconds: 3));
        expect(
          control.pauseRequested,
          true,
          reason: 'Pause must not wait behind event observers',
        );
        audit.release.complete();
        await request;
        final paused = await engine
            .subscribe('t')
            .firstWhere((event) => event.type == HarnessEventType.runPaused)
            .timeout(const Duration(seconds: 3));
        expect(paused.runId, handle.runId);
        expect(
          (await engine.readRunResult(handle.runId))!.status,
          RunStatus.paused,
        );
      } finally {
        if (!audit.release.isCompleted) audit.release.complete();
        model.release.complete();
        await engine.dispose();
      }
    },
  );
}

class _SlowAcceptance implements HarnessAuditSink {
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> record(HarnessAuditRecord record) async {
    if (record.eventType == HarnessEventType.commandAccepted &&
        record.commandId == 'pause') {
      entered.complete();
      await release.future;
    }
  }
}

class _WaitingModel implements ModelExecutor {
  final started = Completer<ExecutionControl>();
  final release = Completer<void>();
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    started.complete(request.control!);
    await release.future;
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

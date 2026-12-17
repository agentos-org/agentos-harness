import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  for (final review in [true, false]) {
    test('current policy changes before model returns ($review)', () async {
      final model = _Model();
      final router = _Router();
      final bus = InMemoryEventBus();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolRouter: router,
        eventBus: bus,
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 't',
            functionName: 'operation',
            description: 'Operation',
          ),
        ]),
      );
      addTearDown(engine.dispose);
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'r',
          threadId: 't',
          goal: 'work',
          llmConfig: LLMConfig(model: 'test'),
          toolPolicy: ToolPolicy(
            approvalMode: review
                ? ToolApprovalMode.fullAccess
                : ToolApprovalMode.ask,
          ),
        ),
      );
      await model.started.future;
      final approval = review
          ? engine
                .subscribe('t')
                .firstWhere((e) => e.type == HarnessEventType.approvalRequired)
          : null;
      final receipt = await engine.submit(
        UpdateDefaultToolPolicy(
          commandId: 'switch',
          threadId: 't',
          scope: ToolPolicyApplyScope.currentAndFutureTurns,
          toolPolicy: ToolPolicy(
            approvalMode: review
                ? ToolApprovalMode.ask
                : ToolApprovalMode.fullAccess,
          ),
        ),
      );
      expect(receipt.status, CommandStatus.accepted);
      model.release.complete();
      if (review) {
        final event = await approval!.timeout(const Duration(seconds: 2));
        expect(router.calls, 0);
        await engine.submit(
          ResolveApproval(
            commandId: 'allow',
            threadId: 't',
            targetRunId: handle.runId,
            callId: event.callId!,
            approved: true,
          ),
        );
      }
      expect(
        (await handle.result.timeout(const Duration(seconds: 2))).status,
        RunStatus.completed,
      );
      expect(router.calls, 1);
      if (!review)
        expect(
          bus
              .history('t')
              .where((e) => e.type == HarnessEventType.approvalRequired),
          isEmpty,
        );
    });
  }
  test(
    'switching to trust does not resolve an already open approval',
    () async {
      final model = _Model();
      model.release.complete();
      final router = _Router();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolRouter: router,
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 't',
            functionName: 'operation',
            description: '',
          ),
        ]),
      );
      addTearDown(engine.dispose);
      final pending = engine
          .subscribe('t')
          .firstWhere((e) => e.type == HarnessEventType.approvalRequired);
      final run = await engine.start(
        HarnessRequest(
          requestId: 'r',
          threadId: 't',
          goal: 'work',
          llmConfig: LLMConfig(model: 'test'),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
        ),
      );
      final approval = await pending;
      await engine.submit(
        UpdateDefaultToolPolicy(
          commandId: 'trust',
          threadId: 't',
          scope: ToolPolicyApplyScope.currentAndFutureTurns,
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        ),
      );
      expect(router.calls, 0);
      expect(
        (await engine.readRunResult(run.runId))!.summary!.pendingApproval,
        isNotNull,
      );
      await engine.submit(
        ResolveApproval(
          commandId: 'allow',
          threadId: 't',
          targetRunId: run.runId,
          callId: approval.callId!,
          approved: true,
        ),
      );
      await run.result.timeout(const Duration(seconds: 2));
      // An explicit approval permits only this exact pending call.
      expect(router.calls, 1);
    },
  );
  test('paused run adopts review policy on resume', () async {
    final model = _Model();
    final router = _Router();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolRouter: router,
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(toolId: 't', functionName: 'operation', description: ''),
      ]),
    );
    addTearDown(() async {
      if (!model.release.isCompleted) model.release.complete();
      await engine.dispose();
    });
    final run = await engine.start(
      HarnessRequest(
        requestId: 'r',
        threadId: 't',
        goal: 'work',
        llmConfig: LLMConfig(model: 'test'),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
      ),
    );
    await model.started.future;
    final paused = engine
        .subscribe('t')
        .firstWhere((e) => e.type == HarnessEventType.runPaused);
    await engine.submit(
      PauseRun(commandId: 'pause', threadId: 't', targetRunId: run.runId),
    );
    await paused;
    await engine.submit(
      UpdateDefaultToolPolicy(
        commandId: 'review',
        threadId: 't',
        scope: ToolPolicyApplyScope.currentAndFutureTurns,
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
      ),
    );
    final pending = engine
        .subscribe('t')
        .firstWhere((e) => e.type == HarnessEventType.approvalRequired);
    await engine.submit(
      ResumeRun(commandId: 'resume', threadId: 't', targetRunId: run.runId),
    );
    // The second model request must still ask for a tool after cancellation of the first request.
    model.release.complete();
    final event = await pending.timeout(const Duration(seconds: 2));
    expect(router.calls, 0);
    await engine.submit(
      ResolveApproval(
        commandId: 'allow',
        threadId: 't',
        targetRunId: run.runId,
        callId: event.callId!,
        approved: true,
      ),
    );
    expect(
      (await run.result.timeout(const Duration(seconds: 2))).status,
      RunStatus.completed,
    );
  });
  test('dispatch guard is checked after receipt persistence', () async {
    final router = _Router();
    final coordinator = ToolExecutionCoordinator(
      router,
      store: InMemoryToolReceiptStore(),
    );
    await expectLater(
      coordinator.executeWithContext(
        const ToolRoute(toolId: 't', functionName: 'operation'),
        FunctionCall(id: 'call', name: 'operation', arguments: {}),
        context: ToolExecutionContext(
          idempotencyKey: 'key',
          callId: 'call',
          validateAuthorization: () => throw StateError('policy changed'),
        ),
      ),
      throwsStateError,
    );
    expect(router.calls, 0);
  });
}

class _Model implements ModelExecutor {
  final started = Completer<void>();
  final release = Completer<void>();
  var count = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (count++ == 0) {
      started.complete();
      await release.future;
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'call', name: 'operation', arguments: {}),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    if (!request.messages.any(
      (message) => message.role == AgentMessageRole.tool,
    ))
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'resumed-call', name: 'operation', arguments: {}),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

class _Router implements ToolRouter {
  var calls = 0;
  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall call) async {
    calls++;
    return ToolReturn(id: call.id, result: {'ok': true});
  }
}

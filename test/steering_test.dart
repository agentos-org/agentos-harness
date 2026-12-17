import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'steer command redirects the active Run without replacing its context',
    () async {
      final model = _BlockingModelExecutor();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );
      addTearDown(engine.dispose);

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'steer-request',
          threadId: 'steer-thread',
          goal: 'Draft a long report',
          llmConfig: LLMConfig(model: 'test-model'),
          limits: const RunLimits(maxAgentTurns: 1),
        ),
      );
      await model.firstStarted.future;

      final receipt = await engine.submit(
        const SubmitTurn(
          commandId: 'steer-command',
          threadId: 'steer-thread',
          input: 'Stop the report and list three key risks.',
          queueMode: TurnQueueMode.steer,
        ),
      );

      expect(receipt.status, CommandStatus.accepted);
      expect(receipt.runId, handle.runId);
      expect(receipt.turnId, isNotNull);
      await _waitUntil(() => model.requests.length == 2);
      model.releaseStaleResponse();

      final result = await handle.result.timeout(const Duration(seconds: 2));
      expect(result.status, RunStatus.completed);
      expect(result.output, 'Here are three key risks.');
      expect(model.cancellations, 1);
      expect(
        model.requests.last.messages.any(
          (message) =>
              message.role == AgentMessageRole.user &&
              message.content == 'Stop the report and list three key risks.',
        ),
        isTrue,
      );
      expect(
        (engine.eventBus as InMemoryEventBus)
            .history('steer-thread')
            .any((event) => event.type == HarnessEventType.turnSteered),
        isTrue,
      );
    },
  );

  test('steer is rejected when the thread has no active Run', () async {
    final engine = InMemoryHarnessEngine(
      modelExecutor: _BlockingModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    addTearDown(engine.dispose);

    final receipt = await engine.submit(
      SubmitTurn(
        commandId: 'steer-without-run',
        threadId: 'idle-thread',
        input: 'Change direction',
        llmConfigOverride: LLMConfig(model: 'test-model'),
        queueMode: TurnQueueMode.steer,
      ),
    );

    expect(receipt.status, CommandStatus.rejected);
    expect(receipt.reason, contains('active Run'));
  });

  for (final duringPreview in [false, true]) {
    test(
      'steer cancels a pending ${duringPreview ? 'preview' : 'tool approval'} without executing the tool',
      () async {
        final model = _ApprovalModelExecutor();
        final approvals = InMemoryApprovalCoordinator();
        final previewStarted = Completer<void>();
        final preview = Completer<ToolOperationPreview?>();
        final runtime = _CountingRuntime();
        final engine = InMemoryHarnessEngine(
          modelExecutor: model,
          toolCatalog: InMemoryToolCatalog([
            ToolDefinition(
              toolId: 'writer',
              functionName: 'write_file',
              description: 'Write a file',
              sideEffect: true,
              operationPreview: duringPreview
                  ? (_, __) {
                      previewStarted.complete();
                      return preview.future;
                    }
                  : null,
            ),
          ]),
          toolRouter: RuntimeToolRouter(runtime),
          approvalCoordinator: approvals,
        );
        addTearDown(engine.dispose);

        final handle = await engine.start(
          HarnessRequest(
            requestId: 'steer-approval-request',
            threadId: 'steer-approval-thread',
            goal: 'Write a file',
            llmConfig: LLMConfig(model: 'test-model'),
            toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
            limits: const RunLimits(maxAgentTurns: 1),
          ),
        );
        if (duringPreview) {
          await previewStarted.future;
        } else {
          await _waitUntil(
            () => approvals.pending(runId: handle.runId).isNotEmpty,
          );
        }

        final receipt = await engine.submit(
          const SubmitTurn(
            commandId: 'steer-approval-command',
            threadId: 'steer-approval-thread',
            input: 'Do not edit files; explain the proposed change only.',
            queueMode: TurnQueueMode.steer,
          ),
        );
        expect(receipt.status, CommandStatus.accepted);

        final result = await handle.result.timeout(const Duration(seconds: 2));
        expect(result.status, RunStatus.completed);
        expect(result.output, 'I will explain the proposed change.');
        expect(runtime.calls, 0);
        if (duringPreview) {
          preview.complete(
            const ToolOperationPreview(summary: 'Stale preview'),
          );
          await Future<void>.delayed(Duration.zero);
        }
        expect(approvals.pending(runId: handle.runId), isEmpty);
        expect(model.requests, hasLength(2));
        expect(
          model.requests.last.messages.any(
            (message) =>
                message.role == AgentMessageRole.user &&
                message.content ==
                    'Do not edit files; explain the proposed change only.',
          ),
          isTrue,
        );
      },
    );
  }
}

Future<void> _waitUntil(bool Function() predicate) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Condition was not met before timeout');
}

final class _BlockingModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final Completer<void> firstStarted = Completer<void>();
  final Completer<ModelResponse> _firstResponse = Completer<ModelResponse>();
  final List<ModelRequest> requests = [];
  var cancellations = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) {
    requests.add(request);
    if (requests.length == 1) {
      firstStarted.complete();
      return _firstResponse.future;
    }
    return Future<ModelResponse>.value(
      ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'Here are three key risks.',
        ),
        finishReason: ModelFinishReason.stop,
      ),
    );
  }

  void releaseStaleResponse() {
    if (_firstResponse.isCompleted) return;
    _firstResponse.complete(
      ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'This stale response must be discarded.',
        ),
        finishReason: ModelFinishReason.stop,
      ),
    );
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    cancellations++;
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

final class _ApprovalModelExecutor implements ModelExecutor {
  final List<ModelRequest> requests = [];

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    if (requests.length == 1) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'write-call',
            name: 'write_file',
            arguments: const {'path': 'report.md', 'content': 'draft'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'I will explain the proposed change.',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _CountingRuntime implements ToolRuntime {
  var calls = 0;

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    calls++;
    return ToolReturn(id: functionCall.id, result: const {'ok': true});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {
    calls++;
  }
}

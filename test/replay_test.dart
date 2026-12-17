import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('ReplayModelExecutor returns a completed model receipt', () async {
    final request = ModelRequest(
      threadId: 'replay-thread',
      turnId: 'replay-turn',
      runId: 'replay-run',
      stepId: 'replay-step',
      messages: [
        AgentMessage(role: AgentMessageRole.user, content: 'replay this'),
      ],
      llmConfig: LLMConfig(model: 'replay-model'),
    );
    final response = ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'recorded',
      ),
      finishReason: ModelFinishReason.stop,
      usage: const ModelUsage(inputTokens: 2, outputTokens: 1, totalTokens: 3),
    );
    final executor = ReplayModelExecutor([
      ModelCallReceipt(
        idempotencyKey: 'replay-model-key',
        requestHash: modelRequestFingerprint(request),
        model: request.llmConfig.model,
        status: ModelReceiptStatus.completed,
        startedAt: DateTime.utc(2026, 1, 1),
        response: response,
      ),
    ]);

    final returned = await executor.complete(request, events: (_) async {});

    expect(returned.message?.content, 'recorded');
    expect(returned.replayed, isTrue);
    expect(executor.requestHashes, hasLength(1));
  });

  test('ReplayToolRouter validates route and call identity', () async {
    final recordedCall = FunctionCall(
      id: 'replay-call',
      name: 'read_record',
      arguments: const {'id': 'record-1'},
    );
    final router = ReplayToolRouter([
      ToolCallReceipt(
        idempotencyKey: 'replay-tool-key',
        callId: 'replay-call',
        toolId: 'reader',
        functionName: 'read_record',
        status: ToolReceiptStatus.completed,
        sideEffectStatus: ToolSideEffectStatus.notApplicable,
        startedAt: DateTime.utc(2026, 1, 1),
        argumentsHash: toolCallArgumentsFingerprint(recordedCall),
        result: const {'value': 42},
      ),
    ]);

    final returned = await router.executeWithContext(
      const ToolRoute(toolId: 'reader', functionName: 'read_record'),
      recordedCall,
      context: const ToolExecutionContext(
        idempotencyKey: 'replay-tool-key',
        callId: 'replay-call',
      ),
    );

    expect(returned.result, {'value': 42});
    await expectLater(
      router.executeWithContext(
        const ToolRoute(toolId: 'other', functionName: 'read_record'),
        FunctionCall(
          id: 'replay-call',
          name: 'read_record',
          arguments: const {'id': 'different-record'},
        ),
        context: const ToolExecutionContext(
          idempotencyKey: 'replay-tool-key',
          callId: 'replay-call',
        ),
      ),
      throwsA(isA<ReplayContractMismatchException>()),
    );
  });

  test('replay adapters fail closed when a receipt is absent', () async {
    final executor = ReplayModelExecutor.fromResponses(const {});
    final request = ModelRequest(
      messages: [AgentMessage(role: AgentMessageRole.user, content: 'missing')],
      llmConfig: LLMConfig(model: 'missing-model'),
    );

    await expectLater(
      executor.complete(request, events: (_) async {}),
      throwsA(isA<ReplayDataMissingException>()),
    );
  });
}

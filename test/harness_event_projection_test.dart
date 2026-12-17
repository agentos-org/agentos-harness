import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('projects HarnessEvent to a public type/data envelope', () {
    final event = HarnessEvent(
      eventId: 'event-1',
      threadId: 'thread-1',
      turnId: 'turn-1',
      runId: 'run-1',
      sequence: 7,
      timestamp: DateTime.utc(2026, 1, 1),
      type: HarnessEventType.planStarted,
      lifecycle: EventLifecycle.started,
      payload: {'planId': 'plan-1'},
    );

    final projected = const HarnessEventProjector().project(event)!;
    final json = projected.toJson();

    expect(json['type'], 'plan.started');
    expect(json['lifecycle'], 'started');
    expect(json['data'], {'planId': 'plan-1'});
    expect(json.containsKey('payload'), isFalse);
    expect(json['runId'], 'run-1');
    expect(json['sequence'], 7);
  });

  test(
    'run handle exposes a replay-safe projected notification stream',
    () async {
      final engine = InMemoryHarnessEngine(
        modelExecutor: _ImmediateModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'projection-request',
          threadId: 'projection-thread',
          goal: 'hello',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      final completed = handle.harnessEvents.firstWhere(
        (event) => event.type == 'run.completed',
      );

      await handle.result;
      final event = await completed.timeout(const Duration(seconds: 2));

      expect(event.data['output'], 'hello');
      expect(event.runId, handle.runId);
      expect(event.sequence, greaterThan(0));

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
    message: AgentMessage(role: AgentMessageRole.assistant, content: 'hello'),
    finishReason: ModelFinishReason.stop,
  );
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

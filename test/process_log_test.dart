import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'formats lifecycle events and suppresses model token deltas by default',
    () {
      final formatter = const HarnessProcessLogFormatter();
      final started = formatter.format(
        HarnessEvent(
          eventId: 'event-1',
          threadId: 'thread-1',
          turnId: 'turn-1',
          runId: 'run-1',
          sequence: 1,
          timestamp: DateTime.utc(2026, 1, 1, 12, 30, 1, 4000),
          type: HarnessEventType.runStarted,
          lifecycle: EventLifecycle.started,
          payload: <String, Object?>{
            'llmConfig': <String, Object?>{'model': 'qwen3.5-4b'},
          },
        ),
      );
      final delta = formatter.format(
        HarnessEvent(
          eventId: 'event-2',
          threadId: 'thread-1',
          runId: 'run-1',
          sequence: 2,
          timestamp: DateTime.utc(2026, 1, 1),
          type: HarnessEventType.agentChunk,
          lifecycle: EventLifecycle.delta,
          payload: {'text': 'partial answer'},
        ),
      );

      expect(started, isNotNull);
      expect(started!.message, 'Run started: model=qwen3.5-4b');
      expect(
        started.line,
        contains(
          'INFO [harness-process] seq=1 scope=run-1/turn-1 '
          'type=run.started Run started: model=qwen3.5-4b',
        ),
      );
      expect(delta, isNull);

      final verbose =
          const HarnessProcessLogFormatter(
            includeAgentDeltas: true,
            includeData: true,
          ).format(
            HarnessEvent(
              eventId: 'event-3',
              threadId: 'thread-1',
              runId: 'run-1',
              sequence: 3,
              timestamp: DateTime.utc(2026, 1, 1),
              type: HarnessEventType.agentChunk,
              lifecycle: EventLifecycle.delta,
              payload: {'text': 'partial answer'},
            ),
          );
      expect(verbose, isNotNull);
      expect(verbose!.level, HarnessProcessLogLevel.debug);
      expect(verbose.message, 'Model delta: partial answer');
      expect(verbose.data, {'text': 'partial answer'});
    },
  );

  test(
    'projects remote Harness events into the same process log shape',
    () async {
      final logs = await Stream<HarnessEventDto>.fromIterable([
        HarnessEventDto(
          eventId: 'event-1',
          threadId: 'thread-1',
          runId: 'run-1',
          sequence: 1,
          timestamp: DateTime.utc(2026, 1, 1),
          type: 'run.completed',
          lifecycle: 'completed',
          data: {'output': '链路正常'},
        ),
      ]).asHarnessProcessLogs().toList();

      expect(logs, hasLength(1));
      expect(logs.single.isTerminal, isTrue);
      expect(logs.single.message, 'Run completed: 链路正常');
    },
  );

  test(
    'engine process log sink observes a run from command to completion',
    () async {
      final entries = <HarnessProcessLogEntry>[];
      final engine = InMemoryHarnessEngine(
        modelExecutor: _ImmediateModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        processLogSink: entries.add,
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'process-log-request',
          threadId: 'process-log-thread',
          goal: 'hello',
          llmConfig: LLMConfig(model: 'process-log-model'),
        ),
      );
      final result = await handle.result;

      expect(result.status, RunStatus.completed);
      expect(entries, isNotEmpty);
      expect(entries.first.type, 'command.queued');
      expect(entries.first.runId, handle.runId);
      expect(entries.first.turnId, isNotNull);
      expect(
        entries.map((entry) => entry.type),
        containsAllInOrder([
          'command.queued',
          'command.accepted',
          'turn.started',
          'run.started',
          'context.selected',
          'agent.message',
          'agent.done',
          'run.completed',
        ]),
      );
      expect(entries.last.isTerminal, isTrue);

      await engine.dispose();
    },
  );
}

final class _ImmediateModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'hello'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    return ToolReturn(id: functionCall.id, result: const {});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

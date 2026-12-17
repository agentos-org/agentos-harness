import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness_web_host/harness_backend.dart';
import 'package:agentos_harness_web_host/harness_process_log.dart';
import 'package:agentos_harness_web_host/harness_runtime.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:test/test.dart';

HarnessEvent _event(
  HarnessEventType type,
  EventLifecycle lifecycle,
  Map<String, Object?> payload, {
  int sequence = 1,
}) {
  return HarnessEvent(
    eventId: 'event-$sequence',
    threadId: 'thread-1',
    turnId: 'turn-1',
    runId: 'run-1',
    sequence: sequence,
    timestamp: DateTime.utc(2026, 12, 8, 3, 4, 5),
    type: type,
    lifecycle: lifecycle,
    payload: payload,
  );
}

HarnessProcessLogEntry _entry(HarnessEvent event) =>
    const HarnessProcessLogFormatter().format(event)!;

void main() {
  group('redactProcessLogEntry', () {
    test('drops user and model text but keeps the lifecycle line', () {
      final started = redactProcessLogEntry(
        _entry(
          _event(HarnessEventType.turnStarted, EventLifecycle.started, {
            'input': 'my private question',
          }),
        ),
      );
      final completed = redactProcessLogEntry(
        _entry(
          _event(HarnessEventType.runCompleted, EventLifecycle.completed, {
            'output': 'a confidential answer',
          }),
        ),
      );

      expect(started.message, 'Turn started');
      expect(started.line, contains('type=turn.started Turn started'));
      expect(started.line, isNot(contains('private')));
      expect(completed.message, 'Run completed');
      expect(completed.line, isNot(contains('confidential')));
      // Correlation fields survive the redaction.
      expect(completed.runId, 'run-1');
      expect(completed.sequence, 1);
      expect(completed.timestamp, DateTime.utc(2026, 12, 8, 3, 4, 5));
    });

    test('keeps failure reasons, which are needed for diagnosis', () {
      final failed = redactProcessLogEntry(
        _entry(
          _event(HarnessEventType.runFailed, EventLifecycle.failed, {
            'reason':
                'DeepSeekModelException: DeepSeek ACP does not advertise '
                'model route agentos/092d2089d4a0',
          }),
        ),
      );

      expect(failed.level, HarnessProcessLogLevel.error);
      expect(
        failed.message,
        'Run failed: DeepSeekModelException: DeepSeek ACP does not advertise '
        'model route agentos/092d2089d4a0',
      );
    });

    test('leaves events without content untouched', () {
      final started = _entry(
        _event(HarnessEventType.runStarted, EventLifecycle.started, {
          'llmConfig': <String, Object?>{'model': 'qwen3.5-4b'},
        }),
      );

      expect(identical(redactProcessLogEntry(started), started), isTrue);
    });
  });

  group('createHarnessProcessLogSink', () {
    test('writes normal events to stdout and errors to stderr', () {
      final out = <String>[];
      final err = <String>[];
      final sink = createHarnessProcessLogSink(
        writeOut: out.add,
        writeError: err.add,
      );

      sink(
        _entry(
          _event(HarnessEventType.runStarted, EventLifecycle.started, {
            'llmConfig': <String, Object?>{'model': 'qwen3.5-4b'},
          }, sequence: 1),
        ),
      );
      sink(
        _entry(
          _event(HarnessEventType.turnStarted, EventLifecycle.started, {
            'input': 'secret prompt',
          }, sequence: 2),
        ),
      );
      sink(
        _entry(
          _event(HarnessEventType.runFailed, EventLifecycle.failed, {
            'reason': 'model unavailable',
          }, sequence: 3),
        ),
      );

      expect(out, hasLength(2));
      expect(out[0], contains('INFO [harness-process] seq=1'));
      expect(out[0], contains('Run started: model=qwen3.5-4b'));
      expect(out[1], contains('type=turn.started Turn started'));
      expect(out.join('\n'), isNot(contains('secret prompt')));
      expect(err, hasLength(1));
      expect(err.single, contains('ERROR [harness-process] seq=3'));
      expect(err.single, contains('Run failed: model unavailable'));
      for (final line in [...out, ...err]) {
        expect(line, isNot(contains('\n')));
      }
    });

    test('a real run through HarnessRuntimeManager reaches the sink', () async {
      final dir = await Directory.systemTemp.createTemp('harness-process-log-');
      final store = await JsonlHarnessStorage.open('${dir.path}/state.sqlite');
      final tools = CallbackToolProvider([]);
      final out = <String>[];
      final err = <String>[];
      final runtime = HarnessRuntimeManager(
        storage: store,
        toolCatalog: tools,
        toolRouter: tools,
        workerId: 'test',
        backendFactory: (id) async =>
            HarnessBackend(id: id, modelExecutor: _EchoModel()),
        processLogSink: createHarnessProcessLogSink(
          writeOut: out.add,
          writeError: err.add,
        ),
      );
      try {
        await runtime.start('agentos');
        final handle = await runtime.engine.start(
          HarnessRequest(
            requestId: 'log-request',
            threadId: 'log-thread',
            goal: 'my private goal text',
            llmConfig: LLMConfig(model: 'test'),
          ),
        );
        final result = await handle.result.timeout(const Duration(seconds: 5));
        expect(result.status, RunStatus.completed);

        final text = out.join('\n');
        expect(text, contains('type=run.started'));
        expect(text, contains('type=run.completed Run completed'));
        expect(text, isNot(contains('my private goal text')));
        expect(text, isNot(contains('the model answer')));
        expect(err, isEmpty);
      } finally {
        await runtime.close();
        store.close();
        await dir.delete(recursive: true);
      }
    });

    test('does not log high-frequency tool progress', () {
      final out = <String>[];
      final err = <String>[];
      final sink = createHarnessProcessLogSink(
        writeOut: out.add,
        writeError: err.add,
      );

      sink(
        _entry(
          _event(HarnessEventType.toolData, EventLifecycle.delta, {
            'toolId': 'shell',
            'functionName': 'run',
            'data': 'line of command output',
          }),
        ),
      );

      expect(out, isEmpty);
      expect(err, isEmpty);
    });
  });
}

final class _EchoModel implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'the model answer',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

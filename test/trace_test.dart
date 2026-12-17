import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('trace redacts image bytes even when the payload is short', () {
    final result = tracePayload({
      'image': {'kind': 'base64', 'value': 'synthetic-pixels'},
      'data_base64': 'synthetic-pixels',
      'dataBase64': 'synthetic-pixels',
      'image_url': 'data:image/png;base64,synthetic-pixels',
    });
    expect(result.toString(), isNot(contains('synthetic-pixels')));
  });

  test('trace text formatter emits conventional log records', () {
    final entry = HarnessTraceEntry(
      timestamp: DateTime.utc(2026, 1, 2, 3, 4, 5, 678),
      direction: HarnessTraceDirection.send,
      channel: HarnessTraceChannel.model,
      operation: 'request',
      runId: 'run-1',
      turnId: 'turn-1',
      payload: const <String, Object?>{'model': 'trace-model'},
    );

    expect(
      const HarnessTraceTextFormatter(loggerName: 'test').format(entry),
      '2026-01-02T03:04:05.678Z DEBUG [test] OUT model.request '
      'scope=run-1/turn-1 payload={"model":"trace-model"}',
    );
    expect(
      const HarnessTraceTextFormatter(
        loggerName: 'test',
        multilinePayload: true,
      ).format(entry),
      contains('payload:\n{\n  "model": "trace-model"\n}'),
    );
  });

  test(
    'trace file sink appends complete records in submission order',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'agentos-harness-trace-',
      );
      final file = File('${directory.path}/nested/harness.log');
      final sink = HarnessTraceFileSink(
        file,
        formatter: const HarnessTraceTextFormatter(loggerName: 'test'),
      );

      try {
        await Future.wait([
          sink(
            HarnessTraceEntry(
              timestamp: DateTime.utc(2026, 1, 2, 3, 4, 5, 678),
              direction: HarnessTraceDirection.send,
              channel: HarnessTraceChannel.http,
              operation: 'request',
              payload: const <String, Object?>{'method': 'POST'},
            ),
          ),
          sink(
            HarnessTraceEntry(
              timestamp: DateTime.utc(2026, 1, 2, 3, 4, 5, 679),
              direction: HarnessTraceDirection.receive,
              channel: HarnessTraceChannel.http,
              operation: 'response',
              payload: const <String, Object?>{'statusCode': 202},
            ),
          ),
        ]);
        await sink.close();

        final lines = (await file.readAsLines())
            .where((line) => line.isNotEmpty)
            .toList();
        expect(lines, hasLength(2));
        expect(lines[0], contains('OUT http.request'));
        expect(lines[1], contains('IN http.response'));
      } finally {
        await sink.close();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'engine trace records Harness and Model request/response payloads',
    () async {
      final traces = <HarnessTraceEntry>[];
      final engine = InMemoryHarnessEngine(
        modelExecutor: _ImmediateModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        traceSink: traces.add,
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'trace-request',
          threadId: 'trace-thread',
          goal: 'show the exchanged messages',
          llmConfig: LLMConfig(
            model: 'trace-model',
            apiKey: 'secret-key',
            providerOptions: const {'access_token': 'secret-token'},
          ),
        ),
      );
      await handle.result;

      final operations = traces.map(
        (entry) => '${entry.channel.name}.${entry.operation}',
      );
      expect(
        operations,
        containsAllInOrder([
          'harness.request',
          'harness.command',
          'harness.command_receipt',
          'model.request',
          'model.response',
        ]),
      );

      final modelRequest = traces.firstWhere(
        (entry) =>
            entry.channel == HarnessTraceChannel.model &&
            entry.operation == 'request',
      );
      expect(modelRequest.direction, HarnessTraceDirection.send);
      expect(modelRequest.payload['model'], 'trace-model');
      expect(modelRequest.payload['messages'], isA<List>());
      expect(modelRequest.line, contains('trace-model'));
      expect(modelRequest.line, isNot(contains('secret-key')));
      expect(modelRequest.line, isNot(contains('secret-token')));

      final response = traces.firstWhere(
        (entry) =>
            entry.channel == HarnessTraceChannel.model &&
            entry.operation == 'response',
      );
      expect(response.payload['message'], isA<Map>());
      expect((response.payload['message'] as Map)['content'], 'trace response');

      await engine.dispose();
    },
  );

  test(
    'tracePayload redacts nested credential-like fields and bounds text',
    () {
      final payload = tracePayload(<String, Object?>{
        'apiKey': 'secret-key',
        'nested': <String, Object?>{'password': 'secret-password'},
        'text': 'abcdefghijklmnopqrstuvwxyz',
      }, options: const HarnessTraceOptions(maxTextLength: 8));

      expect(payload['apiKey'], '<redacted>');
      expect((payload['nested'] as Map)['password'], '<redacted>');
      expect(payload['text'], 'abcdefg…');
    },
  );

  test('engine trace records an OpenTool call and return', () async {
    final traces = <HarnessTraceEntry>[];
    final engine = InMemoryHarnessEngine(
      modelExecutor: _ToolThenAnswerExecutor(),
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'lookup-tool',
          functionName: 'lookup',
          description: 'Look up a value',
          riskLevel: ToolRiskLevel.safe,
        ),
      ]),
      toolRouter: RuntimeToolRouter(_ReturningRuntime()),
      traceSink: traces.add,
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'tool-trace-request',
        threadId: 'tool-trace-thread',
        goal: 'use lookup',
        llmConfig: LLMConfig(model: 'tool-trace-model'),
      ),
    );
    await handle.result;

    expect(
      traces.map((entry) => '${entry.channel.name}.${entry.operation}'),
      containsAllInOrder([
        'model.request',
        'model.response',
        'tool.call',
        'tool.return',
        'model.request',
        'model.response',
      ]),
    );
    final toolCall = traces.firstWhere(
      (entry) =>
          entry.channel == HarnessTraceChannel.tool &&
          entry.operation == 'call',
    );
    expect(toolCall.payload['toolId'], 'lookup-tool');
    expect((toolCall.payload['functionCall'] as Map)['name'], 'lookup');
    final toolReturn = traces.firstWhere(
      (entry) =>
          entry.channel == HarnessTraceChannel.tool &&
          entry.operation == 'return',
    );
    expect(toolReturn.payload['result'], {'value': 'looked-up'});

    await engine.dispose();
  });
}

final class _ImmediateModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'trace response',
      ),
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

final class _ToolThenAnswerExecutor implements ModelExecutor {
  var calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    if (calls == 1) {
      return ModelResponse(
        message: AgentMessage(role: AgentMessageRole.assistant, content: ''),
        functionCalls: [
          FunctionCall(
            id: 'trace-call-1',
            name: 'lookup',
            arguments: {'key': 'value'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'tool result received',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _ReturningRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    return ToolReturn(
      id: functionCall.id,
      result: const {'value': 'looked-up'},
    );
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

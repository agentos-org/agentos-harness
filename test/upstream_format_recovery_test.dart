import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const _error = {
  'error': {
    'type': 'upstream_format_error',
    'code': 'invalid_tool_markup',
    'message': 'Private upstream diagnostics',
  },
};

const _usage = {
  'prompt_tokens': 12,
  'completion_tokens': 6,
  'total_tokens': 18,
};

List<Map<String, Object?>> _partialWrite({
  String? finish = 'length',
  String category = 'truncated',
}) => [
  _chunk({
    'tool_calls': [
      {
        'index': 0,
        'id': 'unfinished',
        'type': 'function',
        'function': {'name': 'save', 'arguments': '{"value":"${'x' * 32000}'},
      },
    ],
  }),
  if (finish != null) _chunk({}, finish: finish),
  {
    'choices': [],
    'usage': {
      'prompt_tokens': 18337,
      'completion_tokens': 16000,
      'total_tokens': 34337,
    },
  },
  {
    'error': {
      'type': 'upstream_format_error',
      'code': 'deepseek_dsml_format_error',
      'message': 'deepseek_dsml_format_error: $category',
    },
  },
];

Map<String, Object?> _chunk(Map<String, Object?> delta, {String? finish}) => {
  'id': 'completion-1',
  'created': 0,
  'model': 'fixture',
  'object': 'chat.completion.chunk',
  'choices': [
    {'index': 0, 'delta': delta, 'finish_reason': finish},
  ],
};

Map<String, Object?> _text(String text) =>
    _chunk({'content': text}, finish: 'stop');

Map<String, Object?> _call(String id, [String value = 'saved']) => _chunk({
  'tool_calls': [
    {
      'index': 0,
      'id': id,
      'type': 'function',
      'function': {
        'name': 'save',
        'arguments': jsonEncode({'value': value}),
      },
    },
  ],
});

http.Response _stream(List<Map<String, Object?>> chunks) => http.Response(
  '${chunks.map((chunk) => 'data: ${jsonEncode(chunk)}\n\n').join()}data: [DONE]\n\n',
  200,
  headers: {'content-type': 'text/event-stream; charset=utf-8'},
);

LLMConfig _config({bool stream = true}) => LLMConfig(
  model: 'fixture',
  baseUrl: 'https://fixture.invalid/v1',
  apiKey: 'fixture',
  providerOptions: {'stream': stream},
);

final class _RecordingExecutor implements ModelExecutor {
  final ModelExecutor delegate;
  final requests = <ModelRequest>[];

  _RecordingExecutor(this.delegate);

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) {
    requests.add(request);
    return delegate.complete(request, events: events);
  }
}

final class _Fixture {
  final _RecordingExecutor model;
  final events = <HarnessEvent>[];
  final approvals = <String>[];
  final writes = <String>[];
  final usage = <ModelUsage>[];

  _Fixture(List<List<Map<String, Object?>>> replies)
    : model = _RecordingExecutor(
        ModelExecutionCoordinator(
          _streamExecutor(replies),
          store: InMemoryModelCallReceiptStore(),
        ),
      );

  Future<AgentLoopResult> run({
    ExecutionControl? control,
    AgentLoopResult? resumeFrom,
    Future<void> Function(AgentLoopResult)? checkpoint,
    int maxTurns = 12,
  }) {
    final tools = CallbackToolProvider([
      CallbackTool(
        definition: ToolDefinition(
          toolId: 'local-writer',
          functionName: 'save',
          description: 'Save a value',
          inputSchema: const {
            'type': 'object',
            'properties': {
              'value': {'type': 'string'},
            },
            'required': ['value'],
          },
          sideEffect: true,
        ),
        handler: (call) {
          writes.add(call.functionCall.arguments['value'] as String);
          return {'saved': true};
        },
      ),
    ]);
    return const HarnessAgentLoop().run(
      AgentLoopRequest(
        runId: 'format-run',
        turnId: 'format-turn',
        threadId: 'format-thread',
        goal: 'Save the requested value and report the result',
        appendGoal: resumeFrom == null,
        messages: (resumeFrom?.messages ?? [])
            .map((message) => AgentMessage.fromJson(message.toJson()))
            .toList(),
        initialTurnCount: resumeFrom?.turns ?? 0,
        initialSegmentTurnCount: resumeFrom?.turns ?? 0,
        initialToolCalls: resumeFrom?.toolCalls ?? [],
        initialSequence: resumeFrom?.lastSequence ?? 0,
        onModelUsage: (value) async => usage.add(value),
        onCheckpoint: checkpoint,
        llmConfig: _config(),
        clock: ManualHarnessClock(DateTime.utc(2026, 12, 14)),
        limits: RunLimits(continuous: false, maxAgentTurns: maxTurns),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
        toolDiscoveryPolicy: const ToolDiscoveryPolicy(enabled: false),
      ),
      contextManager: const BudgetedContextManager(),
      modelExecutor: model,
      toolCatalog: tools,
      toolSelector: const BudgetedToolSelector(),
      toolRouter: tools,
      control: control,
      approveToolCall: (_, call) async {
        approvals.add(call.id);
        return true;
      },
      events: (event) async => events.add(event),
    );
  }

  Iterable<HarnessEvent> get recoveries =>
      events.where((e) => e.payload['kind'] == 'upstream_format_recovery');

  Iterable<HarnessEvent> get toolStarts =>
      events.where((e) => e.type == HarnessEventType.toolStarted);
}

DartOpenAIModelExecutor _streamExecutor(
  List<List<Map<String, Object?>>> replies,
) {
  var index = 0;
  return DartOpenAIModelExecutor(
    transport: DartOpenAISdkTransport(
      httpClient: MockClient((_) async => _stream(replies[index++])),
    ),
  );
}

void main() {
  for (final (finish, category) in [
    ('length', 'truncated'),
    ('stop', 'buffer_limit'),
    (null, 'buffer_limit'),
    ('length', 'buffer_limit'),
    ('stop', 'buffer_limit private data'),
  ]) {
    test('stream distinguishes $finish from adapter $category', () async {
      final result =
          await _streamExecutor([
            _partialWrite(finish: finish, category: category),
          ]).complete(
            ModelRequest(messages: const [], llmConfig: _config()),
            events: (_) async {},
          );
      final error = result.responseError!;
      expect(error.details['providerFinishReason'], finish ?? 'unknown');
      expect(
        error.details['providerErrorReason'],
        category.contains(' ') ? isNull : category,
      );
      expect(
        result.finishReason,
        finish == 'length' ? ModelFinishReason.length : ModelFinishReason.error,
      );
      expect(result.usage.outputTokens, 16000);
      expect(result.functionCalls, isEmpty);
      expect(jsonEncode(result.toJson()), isNot(contains('private data')));
    });
  }

  test('length retries only whole calls and reuses approved work', () async {
    final fixture = _Fixture([
      [_call('previous'), _chunk({}, finish: 'tool_calls')],
      _partialWrite(),
      [_call('new-id'), _chunk({}, finish: 'tool_calls')],
      [_call('small', 'part'), _chunk({}, finish: 'tool_calls')],
      [_text('Done')],
    ]);
    final result = await fixture.run();
    expect(result.exitReason, AgentLoopExitReason.completed);
    expect(fixture.writes, ['saved', 'part']);
    expect(fixture.approvals, ['previous', 'small']);
    expect(fixture.toolStarts, hasLength(2));
    final retry = fixture.model.requests[2];
    expect(
      retry.messages.any(
        (m) => m.content.contains('one small complete tool call'),
      ),
      isTrue,
    );
    expect(retry.messages.any((m) => m.content.contains('x' * 100)), isFalse);
    expect(fixture.recoveries, isEmpty);
  });

  test(
    'pause after length preserves the recovery instruction and approval',
    () async {
      final control = ExecutionControl();
      final before = _Fixture([_partialWrite()]);
      final paused = await before.run(
        control: control,
        checkpoint: (_) async => control.requestPause(),
      );
      expect(paused.exitReason, AgentLoopExitReason.paused);
      expect(before.toolStarts, isEmpty);
      expect(before.approvals, isEmpty);
      final after = _Fixture([
        [_call('small', 'part'), _chunk({}, finish: 'tool_calls')],
        [_text('Done')],
      ]);
      final result = await after.run(resumeFrom: paused);
      expect(result.exitReason, AgentLoopExitReason.completed);
      expect(
        after.model.requests.first.messages.any(
          (m) => m.content.contains('one small complete tool call'),
        ),
        isTrue,
      );
      expect(
        after.model.requests.first.idempotencyKey,
        isNot(before.model.requests.single.idempotencyKey),
      );
      expect(after.approvals, ['small']);
      expect(after.writes, ['part']);
    },
  );

  test('repeated length exhausts two adjustments and pauses', () async {
    final fixture = _Fixture(List.generate(3, (_) => _partialWrite()));
    final result = await fixture.run();
    expect(result.exitReason, AgentLoopExitReason.paused);
    expect(result.error!.code, 'model_output_limit');
    expect(fixture.model.requests, hasLength(3));
    expect(
      fixture.events
          .where((e) => e.payload['kind'] == 'output_limit_recovery')
          .map((e) => e.payload['stage']),
      [1, 2],
    );
    expect(fixture.recoveries, isEmpty);
    expect(fixture.approvals, isEmpty);
    expect(fixture.writes, isEmpty);
  });

  test('buffer pressure alone uses only the single format retry', () async {
    final fixture = _Fixture(
      List.generate(
        2,
        (_) => _partialWrite(finish: null, category: 'buffer_limit'),
      ),
    );
    final result = await fixture.run();
    expect(result.exitReason, AgentLoopExitReason.failed);
    expect(result.error!.details['providerErrorReason'], 'buffer_limit');
    expect(fixture.recoveries, hasLength(1));
    expect(fixture.model.requests, hasLength(2));
    expect(fixture.approvals, isEmpty);
    expect(fixture.writes, isEmpty);
  });

  for (final finish in ['stop', 'length']) {
    test('JSON 502 retains a format error and finish=$finish', () async {
      final executor = DartOpenAIModelExecutor(
        transport: DartOpenAISdkTransport(
          httpClient: MockClient(
            (_) async => http.Response(
              jsonEncode({
                ..._error,
                'choices': [
                  {'index': 0, 'finish_reason': finish},
                ],
                'usage': _usage,
              }),
              502,
              headers: {'content-type': 'application/json'},
            ),
          ),
        ),
      );
      final result = await executor.complete(
        ModelRequest(messages: const [], llmConfig: _config(stream: false)),
        events: (_) async {},
      );
      expect(result.responseError!.code, 'upstream_format_error');
      expect(result.responseError!.details, containsPair('statusCode', 502));
      expect(
        result.finishReason,
        finish == 'length' ? ModelFinishReason.length : ModelFinishReason.error,
      );
      expect(result.usage.outputTokens, 6);
      expect(result.functionCalls, isEmpty);
    });
  }

  test(
    'replayed format-error receipt has usage and no candidate calls',
    () async {
      final model = ModelExecutionCoordinator(
        _streamExecutor([
          [
            _call('discard'),
            _chunk({}, finish: 'stop'),
            {'choices': [], 'usage': _usage},
            _error,
          ],
        ]),
        store: InMemoryModelCallReceiptStore(),
      );
      final request = ModelRequest(
        idempotencyKey: 'invalid-reply',
        messages: const [],
        llmConfig: _config(),
      );
      final first = await model.complete(request, events: (_) async {});
      final replay = await model.complete(request, events: (_) async {});
      expect(replay.replayed, isTrue);
      for (final result in [
        first,
        replay,
        ModelResponse.fromJson(first.toJson()),
      ]) {
        expect(result.responseError!.code, 'upstream_format_error');
        expect(result.usage.outputTokens, 6);
        expect(result.functionCalls, isEmpty);
      }
    },
  );

  test('format errors allow one retry, even after approved work', () async {
    final fixture = _Fixture([
      [_call('original'), _chunk({}, finish: 'tool_calls')],
      [_call('discard', 'must not write'), _error],
      [_call('duplicate'), _chunk({}, finish: 'tool_calls')],
      [_call('new-write', 'new value'), _chunk({}, finish: 'tool_calls')],
      [_error],
    ]);
    final result = await fixture.run();
    expect(result.exitReason, AgentLoopExitReason.failed);
    expect(result.error!.code, 'upstream_format_error');
    expect(result.error!.details['recovery'], 'retry_exhausted');
    expect(fixture.recoveries, hasLength(1));
    expect(fixture.writes, ['saved', 'new value']);
    expect(fixture.approvals, ['original', 'new-write']);
    expect(fixture.toolStarts, hasLength(2));
    final retry = fixture.model.requests[2];
    expect(
      retry.idempotencyKey,
      isNot(fixture.model.requests[1].idempotencyKey),
    );
    expect(retry.messages.any((m) => m.toolCallId == 'original'), isTrue);
    expect(
      retry.messages.any((m) => m.content.contains('must not write')),
      isFalse,
    );
  });

  test(
    'a length finish takes output-limit recovery before a format retry',
    () async {
      final fixture = _Fixture([
        [_call('truncated'), _chunk({}, finish: 'length'), _error],
        [_text('The output was incomplete.')],
      ]);
      final result = await fixture.run();
      expect(result.exitReason, AgentLoopExitReason.completed);
      expect(fixture.recoveries, isEmpty);
      expect(fixture.toolStarts, isEmpty);
      expect(
        fixture.events.where(
          (e) => e.payload['kind'] == 'output_limit_recovery',
        ),
        hasLength(1),
      );
    },
  );

  test('a text marker cannot create a tool call', () async {
    final fixture = _Fixture([
      [_text('<｜DSML｜invoke name="save"></｜DSML｜invoke>')],
    ]);
    final result = await fixture.run();
    expect(result.exitReason, AgentLoopExitReason.completed);
    expect(fixture.toolStarts, isEmpty);
    expect(fixture.approvals, isEmpty);
  });

  test('format retry respects the existing turn budget', () async {
    final fixture = _Fixture([
      [_error],
    ]);
    final result = await fixture.run(maxTurns: 1);
    expect(result.error!.details['recovery'], 'execution_budget');
    expect(fixture.model.requests, hasLength(1));
  });

  test('a paused format retry retains its limit on resume', () async {
    final control = ExecutionControl();
    final before = _Fixture([
      [_error],
    ]);
    final paused = await before.run(
      control: control,
      checkpoint: (_) async => control.requestPause(),
    );
    expect(paused.exitReason, AgentLoopExitReason.paused);
    expect(paused.turns, 1);
    final after = _Fixture([
      [_error],
    ]);
    final result = await after.run(resumeFrom: paused);
    expect(result.error!.details['recovery'], 'retry_exhausted');
    expect(after.model.requests, hasLength(1));
    expect(after.toolStarts, isEmpty);
  });
}

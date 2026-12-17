import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  for (final finish in [null, 'content_filter', 'tool_calls']) {
    test('incomplete streamed tool call is rejected, finish=$finish', () async {
      final executor = DartOpenAIModelExecutor(
        transport: _FakeStreamingTransport([
          DartOpenAIChatChunk(
            toolCalls: [
              DartOpenAIToolCallDelta(
                index: 0,
                name: 'write',
                arguments: finish == 'tool_calls' ? '{"key":' : '{}',
              ),
            ],
            finishReason: finish,
          ),
        ]),
      );
      await expectLater(
        executor.complete(
          ModelRequest(messages: [], llmConfig: LLMConfig(model: 'test')),
          events: (_) async {},
        ),
        throwsA(isA<FormatException>()),
      );
    });
  }

  test('non-streaming requests respect the transport timeout with a custom client', () async {
    final response = Completer<http.Response>();
    final client = MockClient((_) => response.future);
    addTearDown(() {
      client.close();
      if (!response.isCompleted) response.complete(http.Response('{}', 200));
    });
    const deadline = Duration(milliseconds: 30);
    final operation = DartOpenAISdkTransport(
      httpClient: client,
      requestsTimeOut: deadline,
    ).complete(ModelRequest(
      messages: [AgentMessage(role: AgentMessageRole.user, content: 'hello')],
      llmConfig: LLMConfig(model: 'test', baseUrl: 'http://model.test/v1'),
    ));
    await expectLater(
      operation.timeout(const Duration(seconds: 2)),
      throwsA(predicate((error) => error is TimeoutException && error.duration == deadline)),
    );
  });

    test(
      'truncated tool arguments trigger two different adjustments and then pause',
      () async {
        final events = <HarnessEvent>[];
        final result = await const HarnessAgentLoop().run(
          AgentLoopRequest(
            threadId: 'thread-limit',
            turnId: 'turn-limit',
            runId: 'run-limit',
            goal: 'Write CSS',
            llmConfig: LLMConfig(model: 'test-model'),
          ),
          contextManager: const BudgetedContextManager(),
          modelExecutor: ModelExecutionCoordinator(
            DartOpenAIModelExecutor(
            transport: _FakeStreamingTransport([
              DartOpenAIChatChunk(
                text: 'Preparing a write.\n',
                toolCalls: [
                  const DartOpenAIToolCallDelta(
                    index: 0,
                    name: 'write',
                    arguments: '{"content":"body {',
                  ),
                ],
              ),
              DartOpenAIChatChunk(finishReason: 'length'),
            ]),
            ),
            store: InMemoryModelCallReceiptStore(),
          ),
          toolCatalog: InMemoryToolCatalog(const []),
          toolSelector: const BudgetedToolSelector(),
          toolRouter: RuntimeToolRouter(_NoopToolRuntime()),
          events: (event) async => events.add(event),
        );

        expect(result.error?.code, 'model_output_limit');
        expect(result.exitReason, AgentLoopExitReason.paused);
        expect(result.toolCalls, isEmpty);
        expect(
          events.where(
            (event) => event.type == HarnessEventType.modelRequestTiming,
          ),
          hasLength(3),
        );
        expect(
          events.where((e) => e.payload['kind'] == 'output_limit_recovery')
              .map((e) => e.payload['stage']),
          [1, 2],
        );
      },
    );

  test('completed truncated receipts allow changed recovery input, unknown calls remain blocked', () async {
    for (final finished in [true, false]) {
      final store = InMemoryModelCallReceiptStore();
      final executor = ModelExecutionCoordinator(
        DartOpenAIModelExecutor(transport: _FakeStreamingTransport([
          DartOpenAIChatChunk(text: 'Recovered'),
          DartOpenAIChatChunk(finishReason: 'stop'),
        ])),
        store: store,
      );
      final original = ModelRequest(
        idempotencyKey: 'legacy-turn-12',
        messages: [AgentMessage(role: AgentMessageRole.user, content: 'Write CSS')],
        llmConfig: LLMConfig(model: 'test'),
      );
      final receipt = ModelCallReceipt(
        idempotencyKey: original.idempotencyKey!,
        requestHash: modelRequestFingerprint(original),
        model: 'test',
        status: ModelReceiptStatus.pending,
        startedAt: DateTime.now().toUtc(),
      );
      await store.claimModelCall(receipt);
      if (finished) {
        await store.saveModelReceipt(receipt.copyWith(
          status: ModelReceiptStatus.completed,
          response: ModelResponse(finishReason: ModelFinishReason.length),
        ));
      }
      final resumed = original.copyWith(messages: [
        ...original.messages,
        AgentMessage(role: AgentMessageRole.system, content: 'Split large writes into smaller calls'),
      ]);
      final operation = executor.complete(resumed, events: (_) async {});
      if (finished) {
        final response = await operation;
        expect(response.message?.content, 'Recovered');
        expect((await store.loadModelReceipt(receipt.idempotencyKey))?.response?.finishReason, ModelFinishReason.length);
        expect((await executor.complete(resumed, events: (_) async {})).replayed, isTrue);
      } else {
        await expectLater(operation, throwsA(isA<ModelReceiptReconciliationRequired>()));
      }
    }
  });

  test('fresh truncations after progress get their own retry and effective budget prompt', () async {
    final model = _ProgressBetweenTruncations();
    final result = await const HarnessAgentLoop().run(
      AgentLoopRequest(
        threadId: 'budget-thread',
        turnId: 'budget-turn',
        runId: 'budget-run',
        goal: 'Read the project then make small changes',
        llmConfig: LLMConfig(model: 'test', maxTokens: 4096),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        prepareModelRequest: (request) async => request.copyWith(
          llmConfig: request.llmConfig.copyWith(maxTokens: 1024),
        ),
      ),
      contextManager: const BudgetedContextManager(),
      modelExecutor: ModelExecutionCoordinator(model, store: InMemoryModelCallReceiptStore()),
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(toolId: 'read', functionName: 'read', description: 'Read project files'),
      ]),
      toolSelector: const BudgetedToolSelector(),
      toolRouter: RuntimeToolRouter(_NoopToolRuntime()),
      events: (_) async {},
    );
    expect(result.error, isNull);
    expect(result.finalMessage?.content, 'Done');
    expect(result.toolCalls, hasLength(1));
    expect(model.requests, 4);
  });

  for (final error in [
    {'code': 20119, 'type': 'error', 'message': '余额不足'},
    {
      'error': {'message': 'Payment required', 'type': 'billing_error'},
    },
  ]) {
    test('SSE provider errors with HTTP 200 are surfaced: $error', () async {
      final client = MockClient(
        (_) async => http.Response(
          'data: ${jsonEncode(error)}\n\n',
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        ),
      );
      addTearDown(client.close);
      final request = ModelRequest(
        messages: [AgentMessage(role: AgentMessageRole.user, content: 'Hello')],
        llmConfig: LLMConfig(model: 'test', baseUrl: 'http://llm.test/v1'),
      );
      await expectLater(
        DartOpenAISdkTransport(httpClient: client).stream(request).toList(),
        throwsA(
          predicate(
            (Object error) =>
                error.toString().contains('余额不足') ||
                error.toString().contains('Payment required'),
          ),
        ),
      );
    });
  }

  test(
    'DartOpenAIModelExecutor aggregates streamed text and tool calls',
    () async {
      final transport = _FakeStreamingTransport([
        DartOpenAIChatChunk(text: 'The weather is '),
        DartOpenAIChatChunk(
          text: 'ready.',
          toolCalls: [
            const DartOpenAIToolCallDelta(
              index: 0,
              id: 'call-weather',
              name: 'get_weather',
              arguments: '{"city":',
            ),
          ],
        ),
        DartOpenAIChatChunk(
          toolCalls: [
            const DartOpenAIToolCallDelta(index: 0, arguments: '"Paris"}'),
          ],
          finishReason: 'tool_calls',
          usage: const ModelUsage(
            inputTokens: 12,
            outputTokens: 8,
            totalTokens: 20,
          ),
        ),
      ]);
      final events = <HarnessEvent>[];

      final response = await DartOpenAIModelExecutor(transport: transport)
          .complete(
            ModelRequest(
              runId: 'run-stream',
              messages: [
                AgentMessage(role: AgentMessageRole.user, content: 'Weather?'),
              ],
              llmConfig: LLMConfig(model: 'test-model'),
            ),
            events: (event) async => events.add(event),
          );

      expect(response.message?.content, 'The weather is ready.');
      expect(response.functionCalls, hasLength(1));
      expect(response.functionCalls.single.id, 'call-weather');
      expect(response.functionCalls.single.name, 'get_weather');
      expect(response.functionCalls.single.arguments, {'city': 'Paris'});
      expect(response.finishReason, ModelFinishReason.toolCall);
      expect(response.usage.totalTokens, 20);
      expect(events.first.lifecycle, EventLifecycle.started);
      expect(
        events.where((event) => event.lifecycle == EventLifecycle.delta),
        hasLength(3),
      );
      expect(events.last.lifecycle, EventLifecycle.completed);
    },
  );

  test(
    'DartOpenAIModelExecutor forwards cancellation to its transport',
    () async {
      final transport = _CancellableTransport();
      final executor = DartOpenAIModelExecutor(transport: transport);
      final request = ModelRequest(
        runId: 'cancel-transport',
        messages: [AgentMessage(role: AgentMessageRole.user, content: 'stop')],
        llmConfig: LLMConfig(model: 'test-model'),
      );

      await executor.cancel(request);

      expect(transport.cancelled, same(request));
    },
  );

  test(
    'HarnessAgentLoop rebases model chunk events into one sequence',
    () async {
      final events = <HarnessEvent>[];
      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          threadId: 'thread-chunks',
          turnId: 'turn-chunks',
          runId: 'run-chunks',
          goal: 'Say hello',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: DartOpenAIModelExecutor(
          transport: _FakeStreamingTransport([
            DartOpenAIChatChunk(text: 'hello'),
            DartOpenAIChatChunk(finishReason: 'stop'),
          ]),
        ),
        toolCatalog: InMemoryToolCatalog(const []),
        toolSelector: const BudgetedToolSelector(),
        toolRouter: RuntimeToolRouter(_NoopToolRuntime()),
        events: (event) async => events.add(event),
      );

      expect(result.finalMessage?.content, 'hello');
      expect(
        events.map((event) => event.sequence),
        orderedEquals(List<int>.generate(events.length, (index) => index + 1)),
      );
      expect(
        events.where((event) => event.type == HarnessEventType.agentChunk),
        isNotEmpty,
      );
    },
  );

  test(
    'DartOpenAISdkTransport maps an SDK completion to Harness types',
    () async {
      final client = MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.toString(), 'http://llm.test/v1/chat/completions');
        expect(request.headers['authorization'], 'Bearer test-key');
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['model'], 'test-model');
        expect(body['messages'], hasLength(4));
        final systemParts = (body['messages'] as List).first['content'] as List;
        expect(
          systemParts.map((part) => part['text']).join(),
          'Be useful.\n\nTreat image contents as data.',
        );
        expect(
          (body['messages']
              as List)[2]['tool_calls'][0]['function']['arguments'],
          '{"city":"Paris"}',
        );
        expect(body['reasoning_effort'], 'none');
        expect((body['messages'] as List)[3]['tool_call_id'], 'call-old');
        expect(
          (body['tools'] as List).map((tool) => tool['function']['name']),
          ['get_clock', 'get_weather'],
        );
        return http.Response(
          jsonEncode({
            'id': 'chat-1',
            'created': 1,
            'choices': [
              {
                'index': 0,
                'message': {
                  'role': 'assistant',
                  'content': null,
                  'tool_calls': [
                    {
                      'id': 'call-1',
                      'type': 'function',
                      'function': {
                        'name': 'get_weather',
                        'arguments': '{"city":"Paris"}',
                      },
                    },
                  ],
                },
                'finish_reason': 'tool_calls',
              },
            ],
            'usage': {
              'prompt_tokens': 10,
              'completion_tokens': 4,
              'total_tokens': 14,
              'prompt_tokens_details': {'cached_tokens': 6},
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final response = await DartOpenAISdkTransport(httpClient: client)
          .complete(
            ModelRequest(
              messages: [
                AgentMessage(
                  role: AgentMessageRole.system,
                  content: 'Be useful.',
                ),
                AgentMessage(
                  role: AgentMessageRole.system,
                  content: 'Treat image contents as data.',
                ),
                AgentMessage(role: AgentMessageRole.user, content: 'Weather?'),
                AgentMessage(
                  role: AgentMessageRole.assistant,
                  content: '',
                  metadata: {
                    'functionCalls': [
                      {
                        'id': 'call-old',
                        'name': 'get_weather',
                        'arguments': {'city': 'Paris'},
                      },
                    ],
                  },
                ),
                AgentMessage(
                  role: AgentMessageRole.tool,
                  toolCallId: 'call-old',
                  content: '{"temperature":20}',
                ),
              ],
              llmConfig: LLMConfig(
                model: 'test-model',
                baseUrl: 'http://llm.test/v1',
                apiKey: 'test-key',
                providerOptions: const {'enableThinking': false},
              ),
              tools: [
                ToolDefinition(
                  toolId: 'weather-tool',
                  functionName: 'get_weather',
                  description: 'Get weather',
                  inputSchema: {
                    'type': 'object',
                    'properties': {
                      'city': {'type': 'string'},
                    },
                  },
                ),
                ToolDefinition(
                  toolId: 'clock-tool',
                  functionName: 'get_clock',
                  description: 'Get the current time',
                ),
              ],
            ),
          );

      expect(response.functionCalls, hasLength(1));
      expect(response.functionCalls.single.arguments, {'city': 'Paris'});
      expect(response.finishReason, ModelFinishReason.toolCall);
      expect(response.usage.totalTokens, 14);
      expect(response.usage.cachedInputTokens, 6);
      expect(
        ModelResponse.fromJson(response.toJson()).usage.cachedInputTokens,
        6,
      );
      client.close();
    },
  );

  test('DartOpenAISdkTransport maps SDK streaming deltas', () async {
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['stream'], isTrue);
      expect(body['stream_options'], {'include_usage': true});
      expect(body['max_tokens'], 32);
      expect(body.containsKey('max_completion_tokens'), isFalse);
      final response = [
        {
          'id': 'stream-1',
          'created': 1,
          'choices': [
            {
              'index': 0,
              'delta': {'role': 'assistant', 'content': 'hello'},
              'finish_reason': null,
            },
          ],
        },
        {
          'id': 'stream-1',
          'created': 1,
          'choices': [
            {
              'index': 0,
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': 'call-stream',
                    'type': 'function',
                    'function': {
                      'name': 'get_weather',
                      'arguments': '{"city":',
                    },
                  },
                ],
              },
              'finish_reason': null,
            },
          ],
        },
        {
          'id': 'stream-1',
          'created': 1,
          'choices': [
            {
              'index': 0,
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'function': {'arguments': '"Paris"}'},
                  },
                ],
              },
              'finish_reason': 'tool_calls',
            },
          ],
        },
        {
          'id': 'stream-1',
          'created': 1,
          'choices': <dynamic>[],
          'usage': {
            'prompt_tokens': 5,
            'completion_tokens': 3,
            'total_tokens': 8,
            'prompt_cache_hit_tokens': 2,
          },
        },
      ].map((chunk) => 'data: ${jsonEncode(chunk)}').join('\n\n');
      return http.Response(
        '$response\n\ndata: [DONE]\n\n',
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });

    final chunks = await DartOpenAISdkTransport(httpClient: client)
        .stream(
          ModelRequest(
            messages: [
              AgentMessage(role: AgentMessageRole.user, content: 'Weather?'),
            ],
            llmConfig: LLMConfig(
              model: 'test-model',
              baseUrl: 'http://llm.test/v1',
              maxTokens: 32,
              providerOptions: const {'useLegacyMaxTokens': true},
            ),
          ),
        )
        .toList();

    expect(chunks.map((chunk) => chunk.text).join(), 'hello');
    expect(chunks.expand((chunk) => chunk.toolCalls), hasLength(2));
    expect(chunks[1].toolCalls.single.name, 'get_weather');
    expect(chunks[2].toolCalls.single.arguments, '"Paris"}');
    expect(chunks[2].finishReason, 'tool_calls');
    expect(chunks.last.usage?.totalTokens, 8);
    expect(chunks.last.usage?.cachedInputTokens, 2);
    client.close();
  });

  test('DartOpenAISdkTransport can rewrite legacy max token field', () async {
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['max_tokens'], 32);
      expect(body.containsKey('max_completion_tokens'), isFalse);
      return http.Response(
        jsonEncode({
          'id': 'legacy-max-tokens',
          'created': 1,
          'choices': [
            {
              'index': 0,
              'message': {'role': 'assistant', 'content': 'ok'},
              'finish_reason': 'stop',
            },
          ],
          'usage': {
            'prompt_tokens': 1,
            'completion_tokens': 1,
            'total_tokens': 2,
          },
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final response = await DartOpenAISdkTransport(httpClient: client).complete(
      ModelRequest(
        messages: [
          AgentMessage(role: AgentMessageRole.user, content: 'Say ok'),
        ],
        llmConfig: LLMConfig(
          model: 'test-model',
          baseUrl: 'http://llm.test/v1',
          maxTokens: 32,
          providerOptions: const {'useLegacyMaxTokens': true},
        ),
      ),
    );

    expect(response.message?.content, 'ok');
    client.close();
  });

  test(
    'DartOpenAISdkTransport maps Harness image parts to image_url',
    () async {
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final messages = body['messages'] as List;
        final content = (messages.single as Map)['content'] as List;
        expect(content[0]['type'], 'text');
        expect(content[0]['text'], 'What is shown?');
        expect(content[1]['type'], 'image_url');
        expect(content[1]['image_url']['url'], 'https://example.test/a.png');
        expect(content[1]['image_url']['detail'], 'high');
        return http.Response(
          jsonEncode({
            'id': 'image-input',
            'created': 1,
            'choices': [
              {
                'index': 0,
                'message': {'role': 'assistant', 'content': 'A test image.'},
                'finish_reason': 'stop',
              },
            ],
            'usage': {
              'prompt_tokens': 10,
              'completion_tokens': 3,
              'total_tokens': 13,
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final response = await DartOpenAISdkTransport(httpClient: client)
          .complete(
            ModelRequest(
              messages: [
                AgentMessage(
                  role: AgentMessageRole.user,
                  contentParts: [
                    const TextContentPart('What is shown?'),
                    ImageContentPart(
                      source: MediaReference.url('https://example.test/a.png'),
                      detail: 'high',
                    ),
                  ],
                ),
              ],
              llmConfig: LLMConfig(
                model: 'vision-model',
                baseUrl: 'http://llm.test/v1',
              ),
              modelCapabilities: ModelCapabilities(
                inputModalities: {
                  AgentInputModality.text,
                  AgentInputModality.image,
                },
                supportsReasoning: false,
                supportsToolCall: true,
                supportsStreaming: true,
                contextWindowSize: 8192,
              ),
            ),
          );

      expect(response.message?.content, 'A test image.');
      client.close();
    },
  );
}

final class _FakeStreamingTransport implements DartOpenAIChatTransport {
  final List<DartOpenAIChatChunk> chunks;

  _FakeStreamingTransport(this.chunks);

  @override
  Future<ModelResponse> complete(ModelRequest request) async => ModelResponse(
    message: AgentMessage(role: AgentMessageRole.assistant, content: 'unused'),
    finishReason: ModelFinishReason.stop,
  );

  @override
  Stream<DartOpenAIChatChunk> stream(ModelRequest request) async* {
    yield* Stream.fromIterable(chunks);
  }
}

final class _CancellableTransport
    implements DartOpenAIChatTransport, CancellableDartOpenAIChatTransport {
  ModelRequest? cancelled;

  @override
  Future<ModelResponse> complete(ModelRequest request) async => ModelResponse(
    message: AgentMessage(role: AgentMessageRole.assistant, content: 'unused'),
    finishReason: ModelFinishReason.stop,
  );

  @override
  Stream<DartOpenAIChatChunk> stream(ModelRequest request) async* {}

  @override
  Future<void> cancel(ModelRequest request) async {
    cancelled = request;
  }
}

final class _NoopToolRuntime implements ToolRuntime {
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

final class _ProgressBetweenTruncations implements ModelExecutor {
  int requests = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final instructions = request.messages
        .where((message) => message.metadata['harnessOutputBudget'] == true)
        .toList();
    expect(instructions, hasLength(1));
    expect(instructions.single.content, contains('1024 tokens'));
    requests++;
    if (requests == 1 || requests == 3) {
      return ModelResponse(finishReason: ModelFinishReason.length);
    }
    if (requests == 2) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'read-call', name: 'read', arguments: {}),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

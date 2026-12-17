import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

ModelResponse limit({String text = '', List<FunctionCall> calls = const []}) =>
    ModelResponse(
      finishReason: ModelFinishReason.length,
      functionCalls: calls,
      message: AgentMessage(role: AgentMessageRole.assistant, content: text),
    );

ModelResponse answer(String text) => ModelResponse(
  finishReason: ModelFinishReason.stop,
  message: AgentMessage(role: AgentMessageRole.assistant, content: text),
);

FunctionCall write(String id, Map<String, dynamic> arguments) =>
    FunctionCall(id: id, name: 'save', arguments: arguments);

ModelResponse call(List<FunctionCall> calls) => ModelResponse(
  finishReason: ModelFinishReason.toolCall,
  functionCalls: calls,
);

final class Script implements ModelExecutor {
  final ModelResponse Function(ModelRequest, int) step;
  final requests = <ModelRequest>[];
  Script(this.step);
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return step(request, requests.length - 1);
  }
}

final class RecordingRouter implements ToolRouter {
  final bool failAfterDispatch;
  RecordingRouter({this.failAfterDispatch = false});
  final calls = <FunctionCall>[];
  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall call) async {
    calls.add(call);
    if (failAfterDispatch) throw StateError('Connection lost after dispatch');
    return ToolReturn(
      id: call.id,
      result: {'saved': call.arguments['part'], 'job': 'job-${calls.length}'},
    );
  }
}

Future<AgentLoopResult> run(
  ModelExecutor model,
  ToolRouter router, {
  AgentLoopResult? from,
  LLMConfig? config,
  int? outputBudget,
  List<ToolDefinition> otherTools = const [],
  String runId = 'report',
  List<HarnessEvent>? events,
  Future<void> Function(AgentLoopResult)? checkpoint,
}) => const HarnessAgentLoop().run(
  AgentLoopRequest(
    runId: runId,
    turnId: 'turn',
    threadId: 'thread',
    clock: ManualHarnessClock(DateTime.utc(2026, 12, 8)),
    goal: 'Write a report',
    toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
    llmConfig: config ?? LLMConfig(model: 'test'),
    modelCapabilities: config == null
        ? null
        : ModelCapabilities(
            supportsReasoning: true,
            supportsToolCall: true,
            supportsStreaming: true,
            contextWindowSize: config.contextWindowSize ?? 256000,
          ),

    toolDiscoveryPolicy: const ToolDiscoveryPolicy(enabled: false),
    limits: RunLimits(
      continuous: false,
      maxAgentTurns: 12,
      maxOutputTokens: outputBudget ?? 4096,
    ),
    initialTurnCount: from?.turns ?? 0,
    initialSegmentTurnCount: from?.turns ?? 0,
    initialToolCalls: from?.toolCalls ?? [],
    initialSequence: from?.lastSequence ?? 0,
    appendGoal: from == null,
    messages:
        from?.messages.map((m) => AgentMessage.fromJson(m.toJson())).toList() ??
        [],
    onCheckpoint: checkpoint,
  ),
  modelExecutor: model,
  toolRouter: router,
  toolCatalog: InMemoryToolCatalog([
    ...otherTools,
    ToolDefinition(
      toolId: 'save',
      functionName: 'save',
      description: 'Save one report section',
      sideEffect: true,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'part': {'type': 'integer'},
          'name': {'type': 'string'},
        },
      },
    ),
  ]),
  contextManager: const BudgetedContextManager(),
  toolSelector: const BudgetedToolSelector(),
  events: (e) async => events?.add(e),
);

void main() {
  for (final stream in [true, false]) {
    test(
      'reasoning and interrupted arguments recover over chat HTTP, stream=$stream',
      () async {
        final bodies = <Map<String, dynamic>>[];
        final client = MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          bodies.add(body);
          final i = bodies.length;
          final incomplete = i == 1;
          final stop = i == 3;
          final msg = {
            'role': 'assistant',
            'content': stop
                ? 'Saved.'
                : incomplete
                ? 'Preparing to save.'
                : '',
            if (incomplete) 'reasoning_content': 'Planning a long write.',
            if (!stop)
              'tool_calls': [
                {
                  if (stream) 'index': 0,
                  'type': 'function',
                  'id': 'call-$i',
                  'function': {
                    'name': 'save',
                    'arguments': incomplete ? '{"part":' : '{"part":1}',
                  },
                },
              ],
          };
          final data = {
            'id': 'reply-$i',
            'created': 1,
            'model': 'test',
            'object': stream ? 'chat.completion.chunk' : 'chat.completion',
            'choices': [
              {
                'index': 0,
                (stream ? 'delta' : 'message'): msg,
                'finish_reason': incomplete
                    ? 'length'
                    : stop
                    ? 'stop'
                    : 'tool_calls',
              },
            ],
            'usage': {
              'prompt_tokens': 100,
              'completion_tokens': incomplete ? 16000 : 10,
              'total_tokens': incomplete ? 16100 : 110,
            },
          };
          return http.Response(
            stream
                ? 'data: ${jsonEncode(data)}\n\ndata: [DONE]\n\n'
                : jsonEncode(data),
            200,
            headers: {
              'content-type': stream ? 'text/event-stream' : 'application/json',
            },
          );
        });
        addTearDown(client.close);
        final router = RecordingRouter();
        final result = await run(
          DartOpenAIModelExecutor(
            transport: DartOpenAISdkTransport(httpClient: client),
          ),
          router,
          config: LLMConfig(
            model: 'test',
            provider: 'agentos',
            baseUrl: 'http://model.test/v1',
            maxTokens: 16000,
            supportsReasoning: true,
            providerOptions: {
              'modelKitCapabilities': {'maxOutputTokens': 16000},
              'stream': stream,
              'modelKitEndpointProtocol': '/v1/chat/completions',
              'enableThinking': true,
              'enableReasoning': true,
            },
          ),
          outputBudget: 16000,
          otherTools: [
            ToolDefinition(
              toolId: 'read',
              functionName: 'read',
              description: 'Read a report',
            ),
          ],
        );
        expect(result.error?.toJson(), isNull);
        expect(bodies, hasLength(3));
        expect(bodies.map((b) => b['enable_thinking']), [true, false, true]);
        expect(bodies[1]['reasoning_effort'], 'none');
        expect((bodies[1]['tools'] as List).map((t) => t['function']['name']), [
          'save',
        ]);
        expect(bodies.last['tools'], bodies.first['tools']);
        expect(
          bodies.map(
            (body) => body['max_tokens'] ?? body['max_completion_tokens'],
          ),
          everyElement(16000),
        );
        expect(router.calls.map((c) => c.id), ['call-2']);
        expect(result.finalMessage?.content, 'Saved.');
      },
    );
  }

  test(
    'a catalog ceiling equal to the window leaves room for the actual input',
    () async {
      final model = Script((request, i) {
        expect(request.llmConfig.maxTokens, inExclusiveRange(8192, 16384));
        expect(request.limits.maxOutputTokens, request.llmConfig.maxTokens);
        return answer('Done');
      });
      final result = await run(
        model,
        RecordingRouter(),
        outputBudget: 16384,
        config: LLMConfig(
          provider: 'agentos',
          model: 'test',
          contextWindowSize: 16384,
          maxTokens: 16384,
          providerOptions: {
            'modelKitCapabilities': {'maxOutputTokens': 16384},
          },
        ),
      );
      expect(result.error, isNull);
      expect(model.requests, hasLength(1));
    },
  );

  test('resuming a previously stalled checkpoint starts with the adjusted ModelKit request', () async {
    final old = AgentLoopResult(
      turns: 3,
      messages: [
        AgentMessage(role: AgentMessageRole.user, content: 'Write a report'),
        AgentMessage(
          role: AgentMessageRole.system,
          content: 'Split into small steps',
          metadata: {
            'harnessOutputLimitRecovery': true,
            'scope': 'report:agent',
            'stage': 2,
            'stalled': true,
          },
        ),
      ],
    );
    final config = LLMConfig(
      provider: 'agentos',
      model: 'test',
      maxTokens: 4096,
      providerOptions: {
        'modelKitEndpointProtocol': '/v1/chat/completions',
        'enableThinking': true,
      },
    );
    final router = RecordingRouter();
    final model = Script((request, i) {
      if (i == 0) {
        expect(request.llmConfig.providerOptions?['enableThinking'], false);
        return call([
          write('recovered', {'part': 1}),
        ]);
      }
      expect(request.llmConfig.providerOptions?['enableThinking'], true);
      return answer('Saved.');
    });
    final result = await run(model, router, config: config, from: old);
    expect(result.error, isNull);
    expect(router.calls.map((c) => c.id), ['recovered']);
    expect(config.providerOptions?['enableThinking'], true);
  });

  test('recovery reuses the confirmed job across new IDs, reordered arguments and a restored checkpoint', () async {
    final router = RecordingRouter();
    final events = <HarnessEvent>[];
    final receipts = InMemoryModelCallReceiptStore();
    final fencedRouter = ToolExecutionCoordinator(
      router,
      store: InMemoryToolReceiptStore(),
    );
    AgentLoopResult? truncated;
    final model = Script((request, i) {
      switch (i) {
        case 0:
          return call([
            write('original', {'part': 1, 'name': 'report'}),
          ]);
        case 1:
          return limit(
            calls: [
              write('unfinished', {'part': 3}),
            ],
          );
        case 2:
          return call([
            write('new-id', {'name': 'report', 'part': 1}),
            write('second', {'part': 2}),
            write('defer', {'part': 3}),
          ]);
        case 3:
          final results = request.messages.where(
            (m) => m.role == AgentMessageRole.tool,
          );
          expect(
            results.firstWhere((m) => m.toolCallId == 'new-id').content,
            contains('job-1'),
          );
          expect(
            results.firstWhere((m) => m.toolCallId == 'defer').content,
            contains('tool_deferred'),
          );
          return call([
            write('next', {'part': 3}),
          ]);
        case 4:
          return answer('All sections are saved.');
        default:
          throw StateError('unexpected model dispatch');
      }
    });
    final executor = ModelExecutionCoordinator(model, store: receipts);
    final result = await run(
      executor,
      fencedRouter,
      events: events,
      checkpoint: (p) async {
        if (truncated == null &&
            p.messages.any((m) => m.metadata['stage'] == 1)) {
          truncated = p;
        }
      },
    );
    expect(result.error, isNull);
    expect(router.calls.map((c) => c.id), ['original', 'second', 'next']);
    expect(result.toolCalls.map((r) => r.callId), [
      'original',
      'second',
      'next',
    ]);
    expect(events.where((e) => e.type == HarnessEventType.agentError), isEmpty);
    expect(
      events.where(
        (e) => e.payload['replayed'] == true && e.callId == 'new-id',
      ),
      hasLength(1),
    );
    expect(
      result.messages.any(
        (m) => m.metadata['harnessOutputLimitRecovery'] == true,
      ),
      isFalse,
    );
    expect(truncated, isNotNull);
    // Restore the older checkpoint with the newer completed model and tool receipts.
    final replay = await run(executor, fencedRouter, from: truncated);
    expect(replay.error?.toJson(), isNull);
    expect(replay.finalMessage?.content, result.finalMessage?.content);
    expect(model.requests, hasLength(5));
    expect(router.calls.map((c) => c.id), ['original', 'second', 'next']);
    // Restore the durable state just before the recovery request. Use another
    // model and router to count anything that actually crosses a boundary.
    final resumedRouter = RecordingRouter();
    final resumed = await run(
      Script((request, i) {
        if (i == 0) {
          expect(request.idempotencyKey, model.requests[2].idempotencyKey);
          return call([
            write('resumed-id', {'part': 1, 'name': 'report'}),
          ]);
        }
        expect(
          request.messages
              .firstWhere((m) => m.toolCallId == 'resumed-id')
              .content,
          contains('job-1'),
        );
        return answer('Already saved.');
      }),
      resumedRouter,
      from: truncated,
    );
    expect(resumed.error, isNull);
    expect(resumedRouter.calls, isEmpty);
  });

  test('reasoning-only truncations get distinct strategies and receipt keys, then pause once', () async {
    final events = <HarnessEvent>[];
    final router = RecordingRouter();
    final model = Script(
      (_, _) => ModelResponse(
        finishReason: ModelFinishReason.length,
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          metadata: const {'reasoningContent': 'still thinking'},
        ),
      ),
    );
    final result = await run(
      ModelExecutionCoordinator(model, store: InMemoryModelCallReceiptStore()),
      router,
      events: events,
    );
    expect(result.exitReason, AgentLoopExitReason.paused);
    expect(result.error?.details['reason'], 'output_recovery_stalled');
    expect(model.requests.map((r) => r.idempotencyKey).toSet(), hasLength(3));
    expect(
      model.requests[1].messages.any(
        (m) => m.content.contains('one small complete tool call'),
      ),
      isTrue,
    );
    expect(
      model.requests[2].messages.any(
        (m) => m.content.contains('one item or one small range'),
      ),
      isTrue,
    );
    expect(
      events.where((e) => e.type == HarnessEventType.agentError),
      hasLength(1),
    );
    expect(router.calls, isEmpty);
  });

  test('a long text answer resumes from complete lines, discarding unfinished text', () async {
    final model = Script((request, i) {
      if (i == 0) return limit(text: '第一节。\n没写完');
      if (i == 1) {
        expect(request.messages.any((m) => m.content.contains('没写完')), isFalse);
        return limit(text: '第二节。\n未完');
      }
      return answer('第三节。');
    });
    final result = await run(model, RecordingRouter());
    expect(result.error, isNull);
    expect(result.finalMessage?.content, '第一节。\n第二节。\n第三节。');
    expect(model.requests, hasLength(3));
  });

  test('distinct confirmed writes retain their identity when a provider recycles a call ID', () async {
    final router = RecordingRouter();
    final model = Script((_, i) {
      if (i == 0 || i == 1) {
        return call([
          write('call-0', {'part': i + 1}),
        ]);
      }
      if (i == 2) return limit();
      if (i == 3) {
        return call([
          write('call-0', {'part': 1}),
        ]);
      }
      return answer('Done.');
    });
    final result = await run(model, router);
    expect(result.error, isNull);
    expect(router.calls.map((c) => c.arguments['part']), [1, 2]);
    expect(
      result.messages.lastWhere((m) => m.toolCallId == 'call-0').content,
      contains('job-1'),
    );
  });

  test(
    'ResumeRun reuses the original receipt after a no-progress pause',
    () async {
      final router = RecordingRouter();
      final model = Script((request, i) {
        if (i == 0) {
          return call([
            write('issued', {'part': 1}),
          ]);
        }
        if (i < 4) return limit();
        if (i == 4) {
          return call([
            write('resumed', {'part': 1}),
          ]);
        }
        expect(
          request.messages.firstWhere((m) => m.toolCallId == 'resumed').content,
          contains('job-1'),
        );
        return answer('Saved as job-1.');
      });
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolRouter: router,
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'save',
            functionName: 'save',
            description: 'Save a report section',
            sideEffect: true,
          ),
        ]),
      );
      addTearDown(engine.dispose);
      const thread = 'resume-output';
      final paused = engine
          .subscribe(thread)
          .firstWhere((e) => e.type == HarnessEventType.runPaused);
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'save-report',
          threadId: thread,
          goal: 'Save one report section',
          llmConfig: LLMConfig(
            model: 'test',
            provider: 'agentos',
            contextWindowSize: 256000,
            providerOptions: {
              'modelKitCapabilities': {'contextWindowSize': 256000},
            },
          ),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
          plan: HarnessPlan(
            planId: 'report-plan',
            version: 1,
            steps: [
              PlanStepSpec(
                stepId: 'report-step',
                title: 'Save report',
                kind: PlanStepKind.agent,
              ),
            ],
          ),
        ),
      );
      await paused.timeout(const Duration(seconds: 3));
      expect(
        (await engine.readRunResult(handle.runId))?.error?.code,
        'model_output_limit',
      );
      await engine.submit(
        ResumeRun(
          commandId: 'resume',
          modelKitOutputBudget: (model: 'test', maxTokens: 16000),
          threadId: thread,
          targetRunId: handle.runId,
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 3));
      expect(result.status, RunStatus.completed);
      expect(router.calls.map((c) => c.id), ['issued']);
      expect(model.requests.map((r) => r.llmConfig.maxTokens), [
        4096,
        4096,
        4096,
        4096,
        16000,
        16000,
      ]);
      expect(model.requests.last.limits.maxOutputTokens, 16000);
    },
  );

  test('a write with an unconfirmed outcome is never dispatched again during recovery', () async {
    final router = RecordingRouter(failAfterDispatch: true);
    final model = Script((request, i) {
      if (i == 0) {
        return call([
          write('lost-reply', {'part': 1}),
        ]);
      }
      if (i == 1) return limit();
      if (i == 2) {
        return call([
          write('different-id', {'part': 1}),
        ]);
      }
      expect(
        request.messages
            .firstWhere((m) => m.toolCallId == 'different-id')
            .content,
        contains('unconfirmed'),
      );
      return answer('The write could not be verified.');
    });
    final result = await run(model, router);
    expect(result.error, isNull);
    expect(router.calls, hasLength(1));
    expect(result.toolCalls.single.sideEffectStatus, 'unknown');
  });

  test(
    'completed native side effects are withheld from recovery model requests',
    () async {
      final model = Script((request, i) {
        if (i == 0) {
          return ModelResponse(
            finishReason: ModelFinishReason.length,
            toolCalls: [
              ToolCallRecord(
                callId: 'native',
                toolId: 'save',
                functionName: 'save',
                startedAt: DateTime.utc(2026),
                status: 'completed',
                receiptStatus: 'completed',
                sideEffectStatus: 'completed',
              ),
            ],
          );
        }
        expect(request.tools.where((t) => t.toolId == 'save'), isEmpty);
        expect(request.toolPolicy.canExpose('save'), isFalse);
        return answer('The section was saved.');
      });
      final result = await run(model, RecordingRouter());
      expect(result.error, isNull);
      expect(result.toolCalls, hasLength(1));
    },
  );
}

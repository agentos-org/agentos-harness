import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  group('stream deadlines', () {
    late ManualHarnessClock clock;
    late ExecutionControl control;
    late _SteerableModelExecutor model;
    late _FakeToolRuntime runtime;
    late InMemoryModelCallReceiptStore receipts;
    late List<HarnessEvent> events;
    late Future<AgentLoopResult> pending;

    Future<void> start({
      RunLimits limits = const RunLimits(),
      bool stream = true,
      bool trusted = false,
      Duration? remaining,
    }) async {
      clock = ManualHarnessClock();
      control = ExecutionControl();
      model = _SteerableModelExecutor();
      runtime = _FakeToolRuntime();
      receipts = InMemoryModelCallReceiptStore();
      events = [];
      pending = const HarnessAgentLoop().run(
        AgentLoopRequest(
          threadId: 't',
          turnId: 'turn',
          runId: 'r',
          goal: 'Search documents',
          llmConfig: LLMConfig(
            model: 'test',
            providerOptions: {'stream': stream},
          ),
          clock: clock,
          limits: limits,
          deadline: remaining == null ? null : clock.now.add(remaining),
          toolPolicy: ToolPolicy(
            approvalMode: trusted
                ? ToolApprovalMode.fullAccess
                : ToolApprovalMode.ask,
          ),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: ModelExecutionCoordinator(model, store: receipts),
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'search-tool',
            functionName: 'search',
            description: 'Search documents',
            sideEffect: true,
          ),
        ]),
        toolSelector: const BudgetedToolSelector(),
        toolRouter: RuntimeToolRouter(runtime),
        control: control,
        events: (event) async => events.add(event),
        approveToolCall: (_, _) async => true,
      );
      await model.firstStarted.future;
    }

    Future<void> emit(Map<String, Object?> payload) => model.firstEvents!(
      HarnessEvent(
        eventId: 'e',
        threadId: 't',
        runId: 'r',
        sequence: 1,
        timestamp: clock.now,
        type: HarnessEventType.agentChunk,
        lifecycle: EventLifecycle.delta,
        payload: payload,
      ),
    );
    void finish() => model._firstResponse.complete(
      ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'one',
            name: 'search',
            arguments: {'query': 'example'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      ),
    );
    Future<void> timeout(String reason) async {
      final result = await pending.timeout(const Duration(seconds: 3));
      expect(result.error?.code, 'model_timeout');
      expect(result.error?.details['timeoutReason'], reason);
      final timing = events.singleWhere(
        (e) => e.type == HarnessEventType.modelRequestTiming,
      );
      expect(timing.payload['timeoutReason'], reason);
      expect(model.cancellations, 1);
      expect(control.cancelRequested, isFalse);
      expect(model.requests.single.control!.cancelRequested, isTrue);
      expect(runtime.calls, isEmpty);
    }

    const arguments = {
      'toolCallDeltas': [
        {'index': 0, 'arguments': '{"query":'},
      ],
    };
    const heartbeat = {
      'text': ' ',
      'reasoning': '',
      'usage': {},
      'toolCallDeltas': [
        {'index': 0, 'arguments': '', 'name': 'search'},
      ],
    };
    for (final trusted in [false, true]) {
      test(
        'progress past five minutes executes one tool, trusted=$trusted',
        () async {
          await start(trusted: trusted);
          for (final payload in [
            {'reasoning': 'a'},
            {'reasoning': 'b'},
            {'text': 'c'},
            arguments,
          ]) {
            clock.advance(const Duration(seconds: 75));
            await emit(payload);
          }
          clock.advance(const Duration(seconds: 60));
          expect(runtime.calls, isEmpty);
          finish();
          final result = await pending;
          expect(result.exitReason, AgentLoopExitReason.completed);
          expect(runtime.calls, hasLength(1));
          expect(model.requests, hasLength(2));
          final timing = events.firstWhere(
            (e) => e.type == HarnessEventType.modelRequestTiming,
          );
          expect(timing.payload['streamChunkCount'], 4);
          expect(model.cancellations, 0);
        },
      );
    }
    for (final heartbeats in [false, true]) {
      test('first progress required, heartbeats=$heartbeats', () async {
        await start();
        clock.advance(const Duration(seconds: 119));
        if (heartbeats) await emit(heartbeat);
        clock.advance(const Duration(seconds: 1));
        await timeout('first_progress');
      });
    }
    test(
      'idle timeout fences late events, tools and durable receipts',
      () async {
        await start();
        await emit(arguments);
        clock.advance(const Duration(seconds: 89));
        await emit(heartbeat);
        clock.advance(const Duration(seconds: 1));
        await timeout('stream_idle');
        expect(
          (await pending).error?.details['lastProgressKind'],
          'tool_arguments',
        );
        final count = events.length;
        await emit({'text': 'late'});
        finish();
        await Future<void>.delayed(Duration.zero);
        expect(events, hasLength(count));
        expect(runtime.calls, isEmpty);
        final key = model.requests.single.idempotencyKey!;
        expect(
          (await receipts.loadModelReceipt(key))?.status,
          ModelReceiptStatus.unknown,
        );
      },
    );
    for (final seconds in [300, 480, 900]) {
      test('steady progress stops at hard cap of $seconds seconds', () async {
        final limits = RunLimits.fromJson({
          if (seconds != 900) 'modelTimeoutMs': seconds * 1000,
        });
        await start(
          limits: RunLimits.fromJson(limits.copyWith().toJson()),
          trusted: seconds == 480,
        );
        for (var t = 60; t < seconds; t += 60) {
          clock.advance(const Duration(seconds: 60));
          await emit(arguments);
        }
        clock.advance(const Duration(seconds: 60));
        await emit({'text': 'too late'});
        await timeout('model_deadline');
        expect((await pending).error?.details['deadlineMs'], seconds * 1000);
      });
    }
    test('non-streaming default stays at five minutes', () async {
      await start(stream: false);
      clock.advance(const Duration(minutes: 5));
      await timeout('model_deadline');
      expect((await pending).error?.details['deadlineMs'], 300000);
    });
    test('the remaining run budget wins', () async {
      await start(remaining: const Duration(seconds: 75));
      await emit(arguments);
      clock.advance(const Duration(seconds: 75));
      await timeout('run_budget');
    });
    for (final reason in ['model_deadline', 'run_budget', 'stream_idle']) {
      test('staged arguments respect $reason and fence late tools', () async {
        await start(
          limits: RunLimits(
            modelStreamMaxDuration: Duration(
              seconds: reason == 'model_deadline' ? 150 : 600,
            ),
          ),
          remaining: reason == 'run_budget'
              ? const Duration(seconds: 150)
              : null,
        );
        final signal = model.requests.single.onStagedProgress!;
        clock.advance(const Duration(seconds: 60));
        signal(100, 60000, 60000);
        clock.advance(const Duration(seconds: 60));
        signal(200, 120000, 120000);
        clock.advance(Duration(seconds: reason == 'stream_idle' ? 90 : 30));
        signal(300, 210000, 210000);
        await timeout(reason);
        final timing = events
            .singleWhere((e) => e.type == HarnessEventType.modelRequestTiming)
            .payload;
        expect(timing['lastProgressKind'], 'staged_tool_arguments');
        expect(timing['lastProgressMs'], 120000);
        expect(timing['streamChunkCount'], 0);
        expect(timing['timeToFirstVisibleOutputMs'], isNull);
        expect(
          (timing['providerAttempts'] as List).single['stagedSignalCount'],
          2,
        );
        finish();
        await Future<void>.delayed(Duration.zero);
        expect(runtime.calls, isEmpty);
      });
    }
    test('cancel during staging prevents later tool execution', () async {
      await start();
      final signal = model.requests.single.onStagedProgress!;
      signal(10, 1, 2);
      control.requestCancel();
      signal(20, 3, 4);
      expect((await pending).exitReason, AgentLoopExitReason.cancelled);
      finish();
      await Future<void>.delayed(Duration.zero);
      expect(runtime.calls, isEmpty);
      expect(model.cancellations, 1);
    });
    test(
      'repeated content with rotating tool ids cannot renew idle forever',
      () async {
        await start();
        for (var i = 0; i < 40; i++) {
          clock.advance(const Duration(seconds: 5));
          await emit({
            'toolCallDeltas': [
              {'arguments': 'x', 'id': 'call-$i', 'index': 0},
            ],
          });
        }
        await timeout('stream_idle');
        expect((await pending).error!.details['lastProgressMs'], 80000);
      },
    );
    for (final pause in [false, true]) {
      test('interrupt an active stream, pause=$pause', () async {
        await start();
        await emit(arguments);
        if (pause) {
          control.requestPause();
        } else {
          control.requestCancel();
        }
        expect(
          (await pending).exitReason,
          pause ? AgentLoopExitReason.paused : AgentLoopExitReason.cancelled,
        );
        clock.advance(const Duration(hours: 1));
        finish();
        await Future<void>.delayed(Duration.zero);
        expect(runtime.calls, isEmpty);
        expect(model.cancellations, 1);
      });
    }
    test(
      'custom stream limits survive copy, serialization and validation',
      () async {
        final limits = RunLimits.fromJson({
          'modelFirstProgressTimeoutMs': 500,
          'modelIdleTimeoutMs': 100,
          'modelStreamMaxDurationMs': 3000,
        });
        final restored = RunLimits.fromJson(limits.copyWith().toJson());
        expect(restored.explicitModelTimeout, isNull);
        expect(restored.modelFirstProgressTimeout.inMilliseconds, 500);
        expect(restored.modelStreamMaxDuration.inMilliseconds, 3000);
        expect(
          restored.copyWith(modelIdleTimeout: Duration.zero).validate(),
          isNotEmpty,
        );
        await start(limits: restored);
        await emit(arguments);
        clock.advance(const Duration(milliseconds: 100));
        await timeout('stream_idle');
      },
    );
  });
  test(
    'native tool receipts without an answer pause without rerunning tools',
    () async {
      final model = _NativeToolOnlyExecutor();
      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          goal: 'Run the tool and report back',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([]),
        toolSelector: const BudgetedToolSelector(),
        toolRouter: RuntimeToolRouter(_FakeToolRuntime()),
        events: (_) async {},
      );
      expect(result.exitReason, AgentLoopExitReason.paused);
      expect(result.error?.code, 'model_empty_response');
      expect(result.toolCalls.single.callId, 'provider-tool-call');
      expect(model.calls, 1);
    },
  );

  test(
    'a model receipt conflict does not advance the recovery cursor',
    () async {
      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          goal: 'continue',
          initialTurnCount: 7,
          llmConfig: LLMConfig(model: 'test-model'),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: _ReceiptBlockedExecutor(),
        toolCatalog: InMemoryToolCatalog([]),
        toolSelector: const BudgetedToolSelector(),
        toolRouter: RuntimeToolRouter(_FakeToolRuntime()),
        events: (_) async {},
      );
      expect(result.exitReason, AgentLoopExitReason.paused);
      expect(result.turns, 7);
      expect(result.error?.code, 'model_receipt_reconciliation_required');
    },
  );

  for (final pause in [true, false]) {
    test(
      '${pause ? 'pause' : 'stop'} interrupts a stalled model without waiting for network',
      () async {
        final model = _SteerableModelExecutor();
        final control = ExecutionControl();
        final events = <HarnessEvent>[];
        final pending = const HarnessAgentLoop().run(
          AgentLoopRequest(
            threadId: 'stalled-thread',
            turnId: 'stalled-turn',
            runId: 'stalled-run',
            goal: 'stalled request',
            llmConfig: LLMConfig(model: 'test-model'),
          ),
          contextManager: const BudgetedContextManager(),
          modelExecutor: model,
          toolCatalog: InMemoryToolCatalog(const []),
          toolSelector: const BudgetedToolSelector(),
          toolRouter: RuntimeToolRouter(_FakeToolRuntime()),
          control: control,
          events: (event) async => events.add(event),
        );
        await model.firstStarted.future;
        if (pause) {
          control.requestPause();
        } else {
          control.requestCancel();
        }
        final result = await pending.timeout(const Duration(seconds: 3));
        expect(
          result.exitReason,
          pause ? AgentLoopExitReason.paused : AgentLoopExitReason.cancelled,
        );
        expect(model.cancellations, 1);
        final eventCount = events.length;
        control.clearPause();
        await model.firstEvents!(
          HarnessEvent(
            eventId: 'late-chunk',
            threadId: 'stalled-thread',
            runId: 'stalled-run',
            sequence: 1,
            timestamp: DateTime.now(),
            type: HarnessEventType.agentChunk,
            lifecycle: EventLifecycle.info,
            payload: const {'text': 'late chunk'},
          ),
        );
        expect(events, hasLength(eventCount));
        expect(
          events
              .where(
                (event) => event.type == HarnessEventType.modelRequestTiming,
              )
              .last
              .payload['interrupted'],
          pause ? 'paused' : 'cancelled',
        );
        model._firstResponse.complete(
          ModelResponse(
            message: AgentMessage(
              role: AgentMessageRole.assistant,
              content: 'late answer',
            ),
            finishReason: ModelFinishReason.stop,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(model.requests, hasLength(1));
      },
    );
  }

  test(
    'BudgetedToolSelector applies relevance, policy, and hard limits',
    () async {
      final catalog = InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'search-tool',
          functionName: 'search_documents',
          description: 'Search documents by query',
          tags: {'search', 'documents'},
          inputSchema: {
            'type': 'object',
            'properties': {
              'query': {'type': 'string'},
            },
          },
        ),
        ToolDefinition(
          toolId: 'calendar-tool',
          functionName: 'create_event',
          description: 'Create a calendar event',
          tags: {'calendar'},
        ),
        ToolDefinition(
          toolId: 'secret-tool',
          functionName: 'search_secrets',
          description: 'Search secret values',
          tags: {'search'},
        ),
        ToolDefinition(
          toolId: 'other-tool',
          functionName: 'list_files',
          description: 'List files in a directory',
        ),
      ]);

      final selection = await const BudgetedToolSelector().select(
        ToolSelectionRequest(
          goal: 'search documents',
          catalog: await catalog.snapshot(),
          policy: ToolPolicy(deniedToolIds: {'secret-tool'}),
          limits: const RunLimits(maxExposedTools: 1),
        ),
      );

      expect(selection.tools, hasLength(1));
      expect(selection.tools.single.toolId, 'search-tool');
      expect(selection.hasMoreCandidates, isTrue);
    },
  );

  test(
    'BudgetedContextManager compacts and externalizes old messages',
    () async {
      final externalized = <List<AgentMessage>>[];
      final manager = BudgetedContextManager(
        externalizer: (messages) async {
          externalized.add(messages);
          return 'artifact-context-1';
        },
      );
      final config = LLMConfig(model: 'test-model');
      final messages = [
        AgentMessage(role: AgentMessageRole.system, content: 'System policy'),
        AgentMessage(role: AgentMessageRole.user, content: 'Original goal'),
        AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'A very old answer ' * 40,
        ),
        AgentMessage(
          role: AgentMessageRole.tool,
          content: 'A very large tool response ' * 40,
        ),
        AgentMessage(role: AgentMessageRole.assistant, content: 'Latest state'),
      ];

      final snapshot = await manager.build(
        ContextBuildRequest(
          goal: 'Original goal',
          llmConfig: config,
          messages: messages,
          // Leave room for the anchors and compaction marker after reserving
          // runway for the next turn. The two old messages still exceed it.
          limits: const RunLimits(maxContextTokens: 96),
        ),
      );

      expect(snapshot.compacted, isTrue);
      expect(snapshot.omittedMessageCount, 2);
      expect(snapshot.externalizedArtifactIds, ['artifact-context-1']);
      expect(externalized.single, messages.sublist(2, 4));
      expect(
        snapshot.estimatedTokens,
        lessThanOrEqualTo(snapshot.budgetTokens!),
      );
      expect(snapshot.budgetTokens, lessThan(96));
      expect(snapshot.messages.first.role, AgentMessageRole.system);
      expect(snapshot.messages, containsAll([messages[1], messages.last]));
    },
  );

  test(
    'HarnessAgentLoop executes a tool call and continues to final output',
    () async {
      final model = _SequencedModelExecutor();
      final runtime = _FakeToolRuntime();
      final checkpoints = <AgentLoopResult>[];
      model.beforeSecond = () {
        expect(checkpoints, hasLength(1));
        expect(checkpoints.single.turns, 1);
        expect(checkpoints.single.messages.last.role, AgentMessageRole.tool);
        expect(checkpoints.single.toolCalls.single.status, 'completed');
      };
      final events = <HarnessEvent>[];
      final catalog = InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'search-tool',
          functionName: 'search',
          description: 'Search documents',
          tags: {'search'},
        ),
      ]);

      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          threadId: 'thread-1',
          turnId: 'turn-1',
          runId: 'run-1',
          goal: 'Search documents',
          llmConfig: LLMConfig(model: 'test-model'),
          limits: const RunLimits(maxAgentTurns: 3),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
          onCheckpoint: (snapshot) async => checkpoints.add(snapshot),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: model,
        toolCatalog: catalog,
        toolSelector: const BudgetedToolSelector(),
        toolRouter: RuntimeToolRouter(runtime),
        events: (event) async => events.add(event),
      );

      expect(result.error, isNull);
      expect(result.turns, 2);
      expect(result.finalMessage?.content, 'Search completed');
      expect(result.toolCalls, hasLength(1));
      expect(result.toolCalls.single.status, 'completed');
      expect(runtime.calls.single.name, 'search');
      expect(
        model.requests[1].messages.any(
          (message) => message.role == AgentMessageRole.tool,
        ),
        isTrue,
      );
      expect(
        events.map((event) => event.type),
        containsAllInOrder([
          HarnessEventType.toolStarted,
          HarnessEventType.toolCompleted,
          HarnessEventType.agentDone,
        ]),
      );
      expect(
        events.map((event) => event.sequence),
        orderedEquals(List<int>.generate(events.length, (index) => index + 1)),
      );
    },
  );

  test(
    'HarnessAgentLoop reports model request and first-output timings',
    () async {
      final events = <HarnessEvent>[];
      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          threadId: 'thread-timing',
          turnId: 'turn-timing',
          runId: 'run-timing',
          goal: 'Say hello',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: _StreamingModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolSelector: const BudgetedToolSelector(),
        toolRouter: RuntimeToolRouter(_FakeToolRuntime()),
        events: (event) async => events.add(event),
      );

      expect(result.error, isNull);
      final timingEvent = events.singleWhere(
        (event) => event.type == HarnessEventType.modelRequestTiming,
      );
      expect(timingEvent.lifecycle, EventLifecycle.completed);
      expect(timingEvent.payload['model'], 'test-model');
      expect(timingEvent.payload['durationMs'], greaterThanOrEqualTo(15));
      expect(timingEvent.payload['timeToFirstChunkMs'], isNotNull);
      expect(timingEvent.payload['timeToFirstVisibleOutputMs'], isNotNull);
      expect(
        timingEvent.payload['generationDurationMs'],
        greaterThanOrEqualTo(0),
      );
      expect(timingEvent.payload['streamChunkCount'], 1);
      expect(timingEvent.payload['outputTokens'], 2);
      expect(timingEvent.payload['cachedInputTokens'], 1);
      expect(
        events.any(
          (event) =>
              event.type == HarnessEventType.contextSelected &&
              event.payload['selectionDurationMs'] is int,
        ),
        isTrue,
      );
    },
  );

  test(
    'steer interrupts a model request and reuses its turn with context',
    () async {
      final model = _SteerableModelExecutor();
      final control = ExecutionControl();
      final events = <HarnessEvent>[];
      final pending = const HarnessAgentLoop().run(
        AgentLoopRequest(
          threadId: 'thread-steer',
          turnId: 'turn-steer',
          runId: 'run-steer',
          goal: 'Write a long report',
          llmConfig: LLMConfig(model: 'test-model'),
          limits: const RunLimits(maxAgentTurns: 1),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolSelector: const BudgetedToolSelector(),
        toolRouter: RuntimeToolRouter(_FakeToolRuntime()),
        control: control,
        events: (event) async => events.add(event),
      );

      await model.firstStarted.future;
      control.requestSteer(
        AgentMessage(
          role: AgentMessageRole.user,
          content: 'Stop the report and list three key risks.',
          metadata: const {'harnessSteer': true, 'steerCommandId': 'steer-1'},
        ),
      );

      final result = await pending;

      expect(
        result.exitReason,
        AgentLoopExitReason.completed,
        reason: result.error?.toJson().toString(),
      );
      expect(result.turns, 1);
      expect(result.finalMessage?.content, 'Here are three key risks.');
      expect(model.cancellations, 1);
      expect(model.requests, hasLength(2));
      expect(
        model.requests.last.idempotencyKey,
        isNot(model.requests.first.idempotencyKey),
      );
      expect(
        model.requests.last.messages.any(
          (message) =>
              message.role == AgentMessageRole.user &&
              message.content == 'Stop the report and list three key risks.',
        ),
        isTrue,
      );
      expect(
        events.any((event) => event.type == HarnessEventType.turnSteered),
        isTrue,
      );
    },
  );

  test('steer interrupts tool approval and skips the pending call', () async {
    final model = _SequencedModelExecutor();
    final runtime = _FakeToolRuntime();
    final control = ExecutionControl();
    final approvalStarted = Completer<void>();
    final pendingApproval = Completer<bool>();
    final events = <HarnessEvent>[];
    final pending = const HarnessAgentLoop().run(
      AgentLoopRequest(
        threadId: 'thread-steer-approval',
        turnId: 'turn-steer-approval',
        runId: 'run-steer-approval',
        goal: 'Search documents',
        llmConfig: LLMConfig(model: 'test-model'),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
        limits: const RunLimits(maxAgentTurns: 1),
      ),
      contextManager: const BudgetedContextManager(),
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'search-tool',
          functionName: 'search',
          description: 'Search documents',
        ),
      ]),
      toolSelector: const BudgetedToolSelector(),
      toolRouter: RuntimeToolRouter(runtime),
      control: control,
      approveToolCall: (_, _) {
        approvalStarted.complete();
        return pendingApproval.future;
      },
      events: (event) async => events.add(event),
    );

    await approvalStarted.future;
    control.requestSteer(
      AgentMessage(
        role: AgentMessageRole.user,
        content: 'Skip searching and summarize the current context.',
        metadata: const {
          'harnessSteer': true,
          'steerCommandId': 'steer-approval-1',
        },
      ),
    );

    final result = await pending;
    pendingApproval.complete(false);

    expect(result.exitReason, AgentLoopExitReason.completed);
    expect(result.turns, 1);
    expect(result.toolCalls.single.status, 'steered');
    expect(runtime.calls, isEmpty);
    expect(model.requests, hasLength(2));
    expect(
      model.requests.last.messages.any(
        (message) =>
            message.role == AgentMessageRole.user &&
            message.content ==
                'Skip searching and summarize the current context.',
      ),
      isTrue,
    );
    expect(
      events.any((event) => event.type == HarnessEventType.turnSteered),
      isTrue,
    );
  });

  test('a completed model deadline cannot cancel later Run work', () async {
    final clock = ManualHarnessClock();
    final control = ExecutionControl();
    final result = await const HarnessAgentLoop().run(
      AgentLoopRequest(
        threadId: 'thread-model-deadline',
        turnId: 'turn-model-deadline',
        runId: 'run-model-deadline',
        goal: 'Say hello',
        llmConfig: LLMConfig(model: 'test-model'),
        clock: clock,
        limits: const RunLimits(modelTimeout: Duration(seconds: 5)),
      ),
      contextManager: const BudgetedContextManager(),
      modelExecutor: _SteerableModelExecutor(respondImmediately: true),
      toolCatalog: InMemoryToolCatalog(const []),
      toolSelector: const BudgetedToolSelector(),
      toolRouter: RuntimeToolRouter(_FakeToolRuntime()),
      control: control,
      events: (_) async {},
    );

    expect(result.exitReason, AgentLoopExitReason.completed);
    clock.advance(const Duration(seconds: 5));
    await Future<void>.delayed(Duration.zero);
    expect(control.cancelRequested, isFalse);
  });
}

final class _SteerableModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final Completer<void> firstStarted = Completer<void>();
  final Completer<ModelResponse> _firstResponse = Completer<ModelResponse>();
  final List<ModelRequest> requests = [];
  AgentEventSink? firstEvents;
  final bool respondImmediately;
  var cancellations = 0;

  _SteerableModelExecutor({this.respondImmediately = false});

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) {
    requests.add(request);
    if (requests.length == 1 && !respondImmediately) {
      firstEvents = events;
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

  @override
  Future<void> cancel(ModelRequest request) async {
    cancellations++;
  }
}

final class _SequencedModelExecutor implements ModelExecutor {
  void Function()? beforeSecond;
  final requests = <ModelRequest>[];
  var _callCount = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    _callCount++;
    if (_callCount == 1) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'call-1',
            name: 'search',
            arguments: {'query': 'documents'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    beforeSecond?.call();
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'Search completed',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _StreamingModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await events(
      HarnessEvent(
        eventId: 'model-stream-1',
        threadId: request.threadId ?? 'thread-timing',
        turnId: request.turnId,
        runId: request.runId,
        sequence: 0,
        timestamp: DateTime.now().toUtc(),
        type: HarnessEventType.agentChunk,
        lifecycle: EventLifecycle.delta,
        payload: const <String, Object?>{'kind': 'message', 'text': 'Hello'},
      ),
    );
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Hello'),
      finishReason: ModelFinishReason.stop,
      usage: const ModelUsage(
        inputTokens: 3,
        outputTokens: 2,
        totalTokens: 5,
        cachedInputTokens: 1,
      ),
    );
  }
}

final class _FakeToolRuntime implements ToolRuntime {
  final calls = <FunctionCall>[];

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    calls.add(functionCall);
    return ToolReturn(
      id: functionCall.id,
      result: {'toolId': toolId, 'matches': 2},
    );
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {
    throw UnimplementedError();
  }
}

final class _ReceiptBlockedExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    throw ModelReceiptReconciliationRequired(
      ModelCallReceipt(
        idempotencyKey: request.idempotencyKey!,
        requestHash: 'different-request',
        model: 'test-model',
        status: ModelReceiptStatus.completed,
        startedAt: DateTime.utc(2026),
      ),
    );
  }
}

final class _NativeToolOnlyExecutor implements ModelExecutor {
  int calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    return ModelResponse(
      finishReason: ModelFinishReason.stop,
      toolCalls: [
        ToolCallRecord(
          callId: 'provider-tool-call',
          toolId: 'test-tool',
          functionName: 'search',
          status: 'completed',
          startedAt: DateTime.utc(2026),
        ),
      ],
    );
  }
}

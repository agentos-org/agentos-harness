import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('local delta forwarding time excludes provider waits and counts blank deltas', () async {
    final f = _Run();
    final model = _PausedModel();
    final result = f.start(model, onDelta: () => f.advance(2));
    await model.started.future;
    f.advance(5);
    await model.chunk({'text': ' '});
    f.advance(3);
    await model.chunk({'text': 'ok'});
    model.finish.complete(_answer());
    expect((await result).exitReason, AgentLoopExitReason.completed);
    final timing = f.timings.single;
    expect(timing['deltaForwardCount'], 2);
    expect(timing['streamChunkCount'], 1);
    expect(timing['deltaForwardMs'], 4000);
    expect(timing['durationMs'], 12000);
  });

  test('reasoning can start at 299s and continue past 300s', () async {
    final f = _Run();
    final model = _PausedModel();
    final pending = f.start(
      model,
      options: {'enableThinking': true, 'enableReasoning': true},
    );
    await model.started.future;
    f.advance(299);
    await model.chunk({'reasoning': 'synthetic'});
    f.advance(2);
    model.finish.complete(_answer());
    expect((await pending).exitReason, AgentLoopExitReason.completed);
    expect(f.timings.single['modelFirstProgressTimeoutMs'], 300000);
    expect(f.timings.single['timeToFirstChunkMs'], 299000);
  });

  for (final (name, options, override, seconds) in [
    ('reasoning', {'enableReasoning': true}, null, 300),
    ('effort', {'reasoning_effort': 'high'}, null, 300),
    ('off', {'enableThinking': false}, null, 120),
    (
      'no effort',
      {'enableThinking': true, 'reasoningEffort': 'none'},
      null,
      120,
    ),
    ('explicit ordinary default', {'enable_thinking': true}, 120, 120),
    ('explicit longer', {'enable_reasoning': true}, 360, 360),
  ]) {
    test(
      'first progress deadline for $name survives heartbeat and checkpoint',
      () async {
        final f = _Run();
        final model = _PausedModel();
        final saved = RunLimits.fromJson({
          if (override != null) 'modelFirstProgressTimeoutMs': override * 1000,
        }).copyWith(maxOutputTokens: 1024).toJson();
        expect(
          saved.containsKey('modelFirstProgressTimeoutMs'),
          override != null,
        );
        final pending = f.start(
          model,
          options: options,
          limits: RunLimits.fromJson(saved),
        );
        await model.started.future;
        f.advance(seconds - 1);
        await model.chunk({'text': ' ', 'usage': {}});
        expect(f.timings, isEmpty);
        f.advance(1);
        expect(
          (await pending).error?.details['timeoutReason'],
          'first_progress',
        );
        expect(f.timings.single['timeoutMs'], seconds * 1000);
        expect(f.timings.single['modelFirstProgressTimeoutMs'], seconds * 1000);
        model.finish.complete(_edit('expired'));
        await Future<void>.delayed(Duration.zero);
        expect(f.writes, isEmpty);
        expect(model.calls, 1);
      },
    );
  }

  test(
    'the first useful chunk may arrive at 125s with a per-turn override',
    () async {
      final f = _Run();
      final model = _PausedModel();
      final result = f.start(
        model,
        limits: RunLimits.fromJson({'modelFirstProgressTimeoutMs': 180000}),
      );
      await model.started.future;
      f.advance(119);
      await model.chunk({'text': ' ', 'usage': {}});
      f.advance(6);
      await model.chunk({'reasoning': 'synthetic'});
      f.advance(88);
      model.finish.complete(_answer());
      expect((await result).exitReason, AgentLoopExitReason.completed);
      final timing = f.timings.single;
      expect(timing['timeToFirstChunkMs'], 125000);
      expect(timing['streamChunkCount'], 1);
      expect(timing['modelFirstProgressTimeoutMs'], 180000);
      expect(jsonEncode(timing), isNot(contains('synthetic')));
    },
  );

  test(
    'timeout after an edit fences the late tool and never repeats the edit',
    () async {
      final f = _Run();
      final model = _PausedModel(editFirst: true);
      final pending = f.start(model);
      await model.started.future;
      expect(f.writes, ['accepted']);
      f.advance(119);
      await model.chunk({
        'text': ' ',
        'toolCallDeltas': [
          {'name': 'edit', 'arguments': ''},
        ],
      });
      f.advance(1);
      final result = await pending;
      expect(result.error?.details['timeoutReason'], 'first_progress');
      final timing = f.timings.last;
      expect(timing['timeoutMs'], 120000);
      expect(timing['cancelRequestedMs'], 120000);
      expect(timing['timeToFirstChunkMs'], isNull);
      model.finish.complete(_edit('expired'));
      await Future<void>.delayed(Duration.zero);
      expect(f.writes, ['accepted']);
      expect(model.calls, 2);
    },
  );

  test(
    'a steer reuses the turn, not its deadline or the abandoned stream',
    () async {
      final f = _Run();
      final old = _PausedModel();
      final fresh = _PausedModel();
      old.next = fresh;
      final result = f.start(old);
      await old.started.future;
      f.advance(27);
      f.steer();
      await fresh.started.future;
      expect(old.request.control!.cancelRequested, isTrue);
      f.advance(93);
      await old.chunk({'text': 'late'});
      old.finish.complete(_edit('abandoned'));
      await Future<void>.delayed(Duration.zero);
      expect(fresh.request.control!.cancelRequested, isFalse);
      expect(f.writes, isEmpty);
      f.advance(27);
      expect((await result).error?.details['timeoutReason'], 'first_progress');
      final attempts = f.timings;
      expect(attempts, hasLength(2));
      expect(attempts.first['requestIndex'], attempts.last['requestIndex']);
      expect(attempts.first['attemptId'], isNot(attempts.last['attemptId']));
      expect(attempts.first['cancelRequestedMs'], 27000);
      expect(attempts.first['steered'], true);
      expect(attempts.last['timeoutMs'], 120000);
      expect(attempts.last['streamChunkCount'], 0);
      expect(f.events.where((e) => e.payload['text'] == 'late'), isEmpty);
      fresh.finish.complete(_edit('late'));
      await Future<void>.delayed(Duration.zero);
      expect(f.writes, isEmpty);
    },
  );

  for (final pause in [true, false]) {
    test('interruption before headers, pause=$pause', () async {
      final f = _Run();
      final model = _PausedModel();
      final pending = f.start(model);
      await model.started.future;
      f.advance(3);
      if (pause) {
        f.control.requestPause();
      } else {
        f.control.requestCancel();
      }
      expect(
        (await pending).exitReason,
        pause ? AgentLoopExitReason.paused : AgentLoopExitReason.cancelled,
      );
      expect(f.timings.single['cancelRequestedMs'], 3000);
      f.advance(150);
      model.finish.complete(_edit('late'));
      await Future<void>.delayed(Duration.zero);
      expect(f.writes, isEmpty);
      expect(f.timings, hasLength(1));
    });
  }

  test(
    'the provider slot is released if cancellation wins admission',
    () async {
      final f = _Run();
      final rate = _Admission();
      final model = _PausedModel();
      final pending = f.start(model, rate: rate);
      await rate.entered.future;
      f.advance(120);
      final result = await pending;
      expect(result.error?.details['timeoutReason'], 'first_progress');
      final attempt = (f.timings.single['providerAttempts'] as List).single;
      expect(attempt['queueMs'], 120000);
      expect(attempt['dispatchMs'], isNull);
      rate.release.complete();
      await Future<void>.delayed(Duration.zero);
      expect(rate.released, 1);
      expect(model.calls, 0);
    },
  );

  for (final strategy in ['reasoning', 'explicit']) {
    for (final reason in ['model_deadline', 'run_budget', 'stream_idle']) {
      test('$strategy first progress timeout does not relax $reason', () async {
        final f = _Run();
        final model = _PausedModel();
        final pending = f.start(
          model,
          options: {'enable_thinking': strategy == 'reasoning'},
          limits: RunLimits(
            modelFirstProgressTimeout: strategy == 'explicit'
                ? const Duration(seconds: 180)
                : null,
            maxDuration: Duration(seconds: reason == 'run_budget' ? 60 : 600),
            modelTimeout: reason == 'model_deadline'
                ? const Duration(seconds: 60)
                : null,
          ),
        );
        await model.started.future;
        if (reason == 'stream_idle') {
          f.advance(125);
          await model.chunk({'text': 'ok'});
          f.advance(89);
          await model.chunk({'text': ' '});
          f.advance(1);
        } else {
          f.advance(60);
        }
        final result = await pending;
        expect(result.error?.details['timeoutReason'], reason);
        expect(
          f.timings.single['timeoutMs'],
          reason == 'stream_idle' ? 215000 : 60000,
        );
        model.finish.complete(_edit('late'));
        await Future<void>.delayed(Duration.zero);
        expect(f.writes, isEmpty);
      });
    }
  }

  test('timing events omit provider error text', () async {
    final f = _Run();
    final model = _PausedModel();
    final pending = f.start(model);
    await model.started.future;
    model.finish.completeError(StateError('synthetic-private-detail'));
    await pending;
    expect(
      jsonEncode(f.timings.single),
      isNot(contains('synthetic-private-detail')),
    );
    expect(f.timings.single['errorType'], isNotNull);
  });

  for (final beforeHeaders in [true, false]) {
    test(
      'owned HTTP connection closes on steer, beforeHeaders=$beforeHeaders',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final first = Completer<void>();
        final disconnected = Completer<void>();
        final sockets = <Socket>[];
        addTearDown(() async {
          for (final s in sockets) {
            s.destroy();
          }
          await server.close(force: true);
        });
        server.listen((req) async {
          await req.drain<void>();
          final socket = await req.response.detachSocket(writeHeaders: false);
          sockets.add(socket);
          if (sockets.length == 1) {
            socket.listen((_) {}, onDone: () => disconnected.complete());
            if (!beforeHeaders) {
              socket.write(
                'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n: heartbeat\n\n'
                'data: {"id":"a","object":"chat.completion.chunk","created":1,"model":"test","choices":[],"usage":{"prompt_tokens":1,"completion_tokens":0,"total_tokens":1}}\n\n',
              );
              await socket.flush();
            }
            first.complete();
          } else {
            socket.write(
              'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n'
              'data: {"id":"a","object":"chat.completion.chunk","created":1,"model":"test","choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\n'
              'data: [DONE]\n\n',
            );
            await socket.close();
          }
        });
        final f = _Run();
        final rate = AdaptiveModelRateController(defaultMaxConcurrency: 1);
        final result = f.start(
          beforeHeaders ? DartOpenAIModelExecutor() : _CopyingExecutor(),
          rate: rate,
          port: server.port,
        );
        await first.future.timeout(const Duration(seconds: 3));
        if (!beforeHeaders) {
          // Synchronize with the client receiving a keepalive, not a sleep.
          await f.byteSeen.future.timeout(const Duration(seconds: 3));
        }
        f.advance(10);
        f.steer();
        await disconnected.future.timeout(const Duration(seconds: 3));
        final done = await result.timeout(const Duration(seconds: 3));
        expect(done.exitReason, AgentLoopExitReason.completed);
        expect(sockets, hasLength(2));
        final cancelled = (f.timings.first['providerAttempts'] as List).single;
        expect(cancelled['clientClosedMs'], 10000);
        expect(cancelled['firstProgressMs'], isNull);
        expect(cancelled['firstByteMs'], beforeHeaders ? isNull : isNotNull);
        final success = (f.timings.last['providerAttempts'] as List).single;
        for (final key in [
          'queueMs',
          'sendMs',
          'responseHeadersMs',
          'firstByteMs',
          'firstProgressMs',
        ]) {
          expect(success[key], isNotNull, reason: key);
        }
        expect(success['httpStatus'], 200);
        final starts = f.events.where(
          (e) =>
              e.type == HarnessEventType.agentChunk &&
              e.lifecycle == EventLifecycle.started,
        );
        expect(
          starts.map((e) => e.payload['attemptId']),
          f.timings.map((t) => t['attemptId']),
        );
        final log = const HarnessProcessLogFormatter().format(
          f.events.lastWhere(
            (e) => e.type == HarnessEventType.modelRequestTiming,
          ),
        )!;
        expect(log.message, contains('firstByteMs='));
        expect(log.message, contains('firstProgressMs='));
      },
    );
  }
}

ModelResponse _answer() => ModelResponse(
  message: AgentMessage(role: AgentMessageRole.assistant, content: 'ok'),
  finishReason: ModelFinishReason.stop,
);
ModelResponse _edit(String id) => ModelResponse(
  functionCalls: [FunctionCall(id: id, name: 'edit', arguments: {})],
  finishReason: ModelFinishReason.toolCall,
);

class _Run {
  final clock = ManualHarnessClock(DateTime.utc(2026));
  final control = ExecutionControl();
  final writes = <String>[];
  final events = <HarnessEvent>[];
  final byteSeen = Completer<void>();
  List<Map<String, Object?>> get timings => [
    for (final e in events)
      if (e.type == HarnessEventType.modelRequestTiming) e.payload,
  ];
  void advance(int seconds) => clock.advance(Duration(seconds: seconds));
  void steer() => control.requestSteer(
    AgentMessage(role: AgentMessageRole.user, content: 'redirect'),
  );
  Future<AgentLoopResult> start(
    ModelExecutor model, {
    RunLimits limits = const RunLimits(),
    Map<String, Object?> options = const {},
    void Function()? onDelta,
    ModelRateController? rate,
    int? port,
  }) {
    final tools = CallbackToolProvider([
      CallbackTool(
        definition: ToolDefinition(
          toolId: 'editor',
          functionName: 'edit',
          description: 'Test',
          sideEffect: true,
        ),
        handler: (call) {
          writes.add(call.functionCall.id);
          return {'ok': true};
        },
      ),
    ]);
    return const HarnessAgentLoop().run(
      AgentLoopRequest(
        threadId: 't',
        turnId: 'turn',
        runId: 'run',
        goal: 'test',
        modelCapabilities: ModelCapabilities(
          supportsReasoning: true,
          supportsToolCall: true,
          supportsStreaming: true,
          contextWindowSize: 32768,
        ),
        llmConfig: LLMConfig(
          model: 'test',
          supportsReasoning: true,
          providerOptions: {'stream': true, ...options},
          baseUrl: 'http://127.0.0.1:${port ?? 1}/v1',
          apiKey: 'local',
        ),
        clock: clock,
        limits: limits,
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
      ),
      contextManager: const BudgetedContextManager(),
      modelExecutor: ModelExecutionCoordinator(
        model,
        rateController: rate,
        store: InMemoryModelCallReceiptStore(),
      ),
      toolCatalog: tools,
      toolSelector: const BudgetedToolSelector(),
      toolRouter: tools,
      control: control,
      approveToolCall: (_, _) async => true,
      events: (e) async {
        events.add(e);
        if (e.type == HarnessEventType.agentChunk &&
            e.lifecycle == EventLifecycle.delta) {
          onDelta?.call();
          if (!byteSeen.isCompleted) byteSeen.complete();
        }
      },
    );
  }
}

class _PausedModel implements ModelExecutor {
  _PausedModel({this.editFirst = false});
  final bool editFirst;
  _PausedModel? next;
  int calls = 0;
  final started = Completer<void>();
  final finish = Completer<ModelResponse>();
  late ModelRequest request;
  late AgentEventSink sink;
  Future<void> chunk(Map<String, Object?> payload) => sink(
    HarnessEvent(
      eventId: 'e',
      type: HarnessEventType.agentChunk,
      threadId: 't',
      sequence: 1,
      timestamp: DateTime.utc(2026),
      lifecycle: EventLifecycle.delta,
      payload: payload,
    ),
  );
  @override
  Future<ModelResponse> complete(
    ModelRequest r, {
    required AgentEventSink events,
  }) async {
    calls++;
    if (editFirst && calls == 1) return _edit('accepted');
    if (calls > 1 && next != null) return next!.complete(r, events: events);
    request = r;
    sink = events;
    started.complete();
    return finish.future;
  }
}

class _Admission implements ModelRateController {
  final entered = Completer<void>();
  final release = Completer<void>();
  int released = 0;
  @override
  Future<void> acquire(ModelRequest request) {
    entered.complete();
    return release.future;
  }

  @override
  void record(
    ModelRequest request, {
    required DateTime startedAt,
    ModelResponse? response,
    Object? error,
  }) {
    released++;
  }

  @override
  ModelPerformanceStats? performanceFor(String modelProfileId) => null;
}

// Routing and receipt recovery can copy the request before the transport
// receives it. Cancellation still arrives with the original request.
class _CopyingExecutor implements ModelExecutor, CancellableModelExecutor {
  final delegate = DartOpenAIModelExecutor();

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) => delegate.complete(request.copyWith(), events: events);

  @override
  Future<void> cancel(ModelRequest request) => delegate.cancel(request);
}

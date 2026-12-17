import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/src/agent/agent_loop_budget.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  final definition = ToolDefinition(
    toolId: 'lookup',
    functionName: 'lookup',
    description: 'Look up evidence',
    riskLevel: ToolRiskLevel.safe,
  );

  for (final limit in ['turns', 'calls', 'time']) {
    test(
      'reserves a final answer when the $limit work budget is spent',
      () async {
        final clock = ManualHarnessClock(DateTime.utc(2026, 10, 25));
        final router = _Router(
          onCall: () {
            if (limit == 'time') clock.advance(const Duration(seconds: 80));
          },
        );
        final model = _Model((request, index) {
          if (index == 0) {
            expect(request.tools, isNotEmpty);
            expect(
              request.messages.any(
                (m) =>
                    m.role == AgentMessageRole.system &&
                    m.content.contains('2026-10-25'),
              ),
              isTrue,
            );
            return ModelResponse(
              functionCalls: [
                FunctionCall(id: 'first', name: 'lookup', arguments: {}),
                if (limit == 'time')
                  FunctionCall(id: 'optional', name: 'lookup', arguments: {}),
              ],
              finishReason: ModelFinishReason.toolCall,
            );
          }
          expect(request.tools, isEmpty);
          expect(
            request.messages.any(
              (m) => m.content.contains('Execution phase: final response'),
            ),
            isTrue,
          );
          expect(
            request.messages.any(
              (m) =>
                  m.role == AgentMessageRole.tool &&
                  m.content.contains('verified evidence'),
            ),
            isTrue,
          );
          return ModelResponse(
            message: AgentMessage(
              role: AgentMessageRole.assistant,
              content: 'Answer based on verified evidence.',
            ),
            finishReason: ModelFinishReason.stop,
          );
        });
        final result = await const HarnessAgentLoop().run(
          AgentLoopRequest(
            goal: 'Look up evidence and answer',
            llmConfig: LLMConfig(model: 'test'),
            clock: clock,
            toolDiscoveryPolicy: const ToolDiscoveryPolicy(enabled: false),
            limits: RunLimits(
              continuous: false,
              maxDuration: const Duration(seconds: 120),
              maxAgentTurns: limit == 'turns' ? 2 : 8,
              maxToolCalls: limit == 'calls' ? 1 : 12,
            ),
          ),
          contextManager: BudgetedContextManager(),
          modelExecutor: model,
          toolCatalog: InMemoryToolCatalog([definition]),
          toolSelector: const IndexedToolSelector(),
          toolRouter: router,
          events: (_) async {},
        );
        expect(result.exitReason, AgentLoopExitReason.completed);
        expect(result.finalMessage?.content, contains('verified evidence'));
        expect(router.calls, 1);
        expect(model.requests, hasLength(2));
        expect(
          result.messages.any((m) => m.content.contains('Current date (UTC)')),
          isFalse,
        );
        if (limit == 'time') {
          expect(
            result.messages.where((m) => m.role == AgentMessageRole.tool),
            hasLength(2),
          );
        }
      },
    );
  }

  test('slow model responses are included in the final-response reserve', () {
    final clock = ManualHarnessClock(DateTime.utc(2026, 10, 25));
    final budget = AgentLoopBudget(
      limits: const RunLimits(
        continuous: false,
        maxDuration: Duration(seconds: 120),
      ),
      clock: clock,
    );
    budget.lastModelDuration = const Duration(seconds: 15);
    clock.advance(const Duration(seconds: 70));
    expect(budget.shouldFinalize(turn: 3, toolCalls: 4), isTrue);
    expect(budget.remaining, const Duration(seconds: 50));
  });

  test('continuous segments do not present their limits as a task budget', () {
    final clock = ManualHarnessClock(DateTime.utc(2026, 10, 25));
    final budget = AgentLoopBudget(
      limits: const RunLimits(maxDuration: Duration(seconds: 120)),
      clock: clock,
    );
    clock.advance(const Duration(seconds: 80));
    expect(budget.remainingToolTime, const Duration(seconds: 40));
    final context = budget.context(turn: 5, toolCalls: 4).content;
    expect(context, contains('continues automatically'));
    expect(context, isNot(contains('Remaining budget')));
  });

  test(
    'continuous turns preserve the system prefix as the clock advances',
    () async {
      final clock = ManualHarnessClock(DateTime.utc(2026, 10, 25, 23, 58));
      final model = _Model((request, index) {
        if (index == 0) {
          return ModelResponse(
            functionCalls: [
              FunctionCall(id: 'first', name: 'lookup', arguments: {}),
            ],
          );
        }
        return ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content: 'Done',
          ),
        );
      });
      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          goal: 'Look up evidence',
          llmConfig: LLMConfig(model: 'test'),
          clock: clock,
          toolDiscoveryPolicy: const ToolDiscoveryPolicy(enabled: false),
          workspaceContext: WorkspaceExecutionContext(
            workspaceId: 'test-workspace',
            workspaceRevision: 1,
            canonicalRoot: '/test',
            workingDirectory: '/test',
          ),
        ),
        contextManager: BudgetedContextManager(),
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([definition]),
        toolSelector: const IndexedToolSelector(),
        toolRouter: _Router(
          onCall: () => clock.advance(const Duration(seconds: 30)),
        ),
        events: (_) async {},
      );
      expect(result.exitReason, AgentLoopExitReason.completed);
      expect(model.requests, hasLength(2));
      Iterable<String> systemPrefix(ModelRequest request) => request.messages
          .takeWhile((message) => message.role == AgentMessageRole.system)
          .map((message) => message.content);
      final prefix = systemPrefix(model.requests.first);
      expect(prefix.first, startsWith("Complete the user's requested task"));
      expect(prefix.elementAt(1), startsWith('Workspace ID: test-workspace'));
      expect(prefix.last, contains('Current date (UTC): 2026-10-25.'));
      expect(systemPrefix(model.requests.last), orderedEquals(prefix));
      clock.advance(const Duration(minutes: 2));
      final nextDay = AgentLoopBudget(limits: const RunLimits(), clock: clock);
      expect(
        nextDay.context(turn: 1, toolCalls: 0).content,
        contains('Current date (UTC): 2026-10-26.'),
      );
    },
  );

  test(
    'continuous runs yield after a tool batch reaches a segment limit',
    () async {
      final router = _Router();
      final model = _Model(
        (request, index) => ModelResponse(
          functionCalls: [
            FunctionCall(id: 'first', name: 'lookup', arguments: {}),
            FunctionCall(id: 'second', name: 'lookup', arguments: {}),
          ],
          finishReason: ModelFinishReason.toolCall,
        ),
      );
      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          goal: 'Look up evidence',
          llmConfig: LLMConfig(model: 'test'),
          toolDiscoveryPolicy: const ToolDiscoveryPolicy(enabled: false),
          limits: const RunLimits(maxToolCalls: 1),
        ),
        contextManager: BudgetedContextManager(),
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([definition]),
        toolSelector: const IndexedToolSelector(),
        toolRouter: router,
        events: (_) async {},
      );
      expect(result.exitReason, AgentLoopExitReason.yielded);
      expect(router.calls, 1);
      expect(
        result.messages.last.content,
        contains('retry the call in the next segment'),
      );
    },
  );

  test('a completed tool deadline cannot cancel later Run work', () async {
    final clock = ManualHarnessClock();
    final control = ExecutionControl();
    final coordinator = ToolExecutionCoordinator(_Router(), clock: clock);
    await coordinator.executeReliable(
      const ToolRoute(toolId: 'lookup', functionName: 'lookup'),
      FunctionCall(id: 'done', name: 'lookup', arguments: {}),
      context: const ToolExecutionContext(
        idempotencyKey: 'done',
        callId: 'done',
      ),
      timeout: const Duration(seconds: 1),
      control: control,
    );
    clock.advance(const Duration(seconds: 2));
    await Future<void>.delayed(Duration.zero);
    expect(control.cancelRequested, isFalse);
  });

  test(
    'one tool timeout cancels its delegate without poisoning Run control',
    () async {
      final clock = ManualHarnessClock();
      final control = ExecutionControl();
      final router = _BlockedRouter();
      final coordinator = ToolExecutionCoordinator(router, clock: clock);
      final pending = coordinator.executeReliable(
        const ToolRoute(toolId: 'lookup', functionName: 'lookup'),
        FunctionCall(id: 'blocked', name: 'lookup', arguments: {}),
        context: const ToolExecutionContext(
          idempotencyKey: 'blocked',
          callId: 'blocked',
        ),
        timeout: const Duration(seconds: 1),
        control: control,
      );
      await router.started.future;
      final checked = expectLater(pending, throwsA(isA<ExecutionTimedOut>()));
      clock.advance(const Duration(seconds: 1));
      await checked;
      expect(router.cancellations, 1);
      expect(control.cancelRequested, isFalse);
      final next = await coordinator.executeReliable(
        const ToolRoute(toolId: 'lookup', functionName: 'lookup'),
        FunctionCall(id: 'next', name: 'lookup', arguments: {}),
        context: const ToolExecutionContext(
          idempotencyKey: 'next',
          callId: 'next',
        ),
        control: control,
      );
      expect(next.result, {'ok': true});
    },
  );

  test('late cancellation cannot replace a terminal run timeout', () async {
    final clock = ManualHarnessClock(DateTime.utc(2026, 10, 25));
    final loop = _LateLoop();
    final engine = InMemoryHarnessEngine(
      clock: clock,
      agentLoop: loop,
      modelExecutor: _Model((_, __) => throw StateError('unused')),
      toolCatalog: InMemoryToolCatalog([]),
      toolRouter: _Router(),
    );
    addTearDown(engine.dispose);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'timeout',
        threadId: 'timeout-thread',
        goal: 'Answer',
        llmConfig: LLMConfig(model: 'test'),
        limits: const RunLimits(
          continuous: false,
          maxDuration: Duration(seconds: 2),
        ),
      ),
    );
    await loop.started.future;
    clock.advance(const Duration(seconds: 2));
    expect((await handle.result).error?.code, 'run_timeout');
    loop.finish.complete();
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(
      (await engine.readRunResult(handle.runId))?.error?.code,
      'run_timeout',
    );
  });
}

class _Model implements ModelExecutor {
  final ModelResponse Function(ModelRequest, int) respond;
  final List<ModelRequest> requests = [];
  _Model(this.respond);
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return respond(request, requests.length - 1);
  }
}

class _Router implements ToolRouter {
  final void Function()? onCall;
  int calls = 0;
  _Router({this.onCall});
  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall call) async {
    calls++;
    onCall?.call();
    return ToolReturn(id: call.id, result: {'evidence': 'verified evidence'});
  }
}

class _BlockedRouter implements ToolRouter, CancellableToolRouter {
  final started = Completer<void>();
  int cancellations = 0;
  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall call) {
    if (call.id == 'blocked') {
      started.complete();
      return Completer<ToolReturn>().future;
    }
    return Future.value(ToolReturn(id: call.id, result: {'ok': true}));
  }

  @override
  Future<void> cancel(ToolRoute route, FunctionCall call) async {
    cancellations++;
  }
}

class _LateLoop implements AgentLoop {
  final started = Completer<void>();
  final finish = Completer<void>();
  @override
  Future<AgentLoopResult> run(
    AgentLoopRequest request, {
    required ContextManager contextManager,
    required ModelExecutor modelExecutor,
    required ToolCatalog toolCatalog,
    required ToolSelector toolSelector,
    required ToolRouter toolRouter,
    required AgentEventSink events,
    ExecutionControl? control,
    ToolApprovalHandler? approveToolCall,
    HarnessUsageHook? usageHook,
  }) async {
    started.complete();
    await finish.future;
    return AgentLoopResult(
      turns: 1,
      exitReason: AgentLoopExitReason.cancelled,
      error: HarnessError(
        code: 'run_cancelled',
        message: 'Late cancellation',
        source: 'test',
      ),
    );
  }
}

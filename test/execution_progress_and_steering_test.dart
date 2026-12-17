import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  for (final releaseImmediately in [true, false]) {
    test(
      'steer supersedes model authorization; immediate=$releaseImmediately',
      () async {
        final entered = Completer<void>();
        final review = Completer<ToolAuthorizationResult>();
        final control = ExecutionControl();
        var calls = 0;
        final provider = _provider((call) {
          calls++;
          return {'ok': true};
        });
        final model = _Model(repeat: false);
        final result = _run(
          provider,
          model,
          control: control,
          classify: (tool, call) {
            entered.complete();
            return review.future;
          },
        );
        await entered.future;
        control.requestSteer(
          AgentMessage(
            role: AgentMessageRole.user,
            content: 'Do not execute the tool. Explain only.',
            metadata: const {'harnessSteer': true, 'steerCommandId': 'steer-1'},
          ),
        );
        if (releaseImmediately) {
          review.complete(
            const ToolAuthorizationResult(
              outcome: ToolAuthorizationOutcome.allow,
              reason: 'stale',
            ),
          );
        }
        final completed = await result.timeout(const Duration(seconds: 2));
        expect(completed.exitReason, AgentLoopExitReason.completed);
        expect(calls, 0);
        expect(
          model.requests.last.messages.any(
            (m) => m.content.contains('Explain only.'),
          ),
          isTrue,
        );
        if (!releaseImmediately) {
          review.complete(
            const ToolAuthorizationResult(
              outcome: ToolAuthorizationOutcome.allow,
              reason: 'late',
            ),
          );
          await Future<void>.delayed(Duration.zero);
          expect(calls, 0);
        }
      },
    );
  }

  test('progress reaches Harness before completion, with deadline and cancellation', () async {
    final entered = Completer<ToolExecutionContext>();
    final finish = Completer<void>();
    final events = <HarnessEvent>[];
    final provider = _provider((call) async {
      await call.execution.reportProgress(
        const ToolProgress(
          message: 'Processed one record',
          completed: 1,
          total: 2,
        ),
      );
      entered.complete(call.execution);
      await finish.future;
      return {'ok': true};
    });
    final pending = _run(provider, _Model(repeat: false), events: events);
    final execution = await entered.future;
    expect(execution.deadline, isNotNull);
    expect(execution.cancellation, isNotNull);
    expect(
      events.where((event) => event.type == HarnessEventType.toolCompleted),
      isEmpty,
    );
    final progress = events.singleWhere(
      (event) => event.type == HarnessEventType.toolData,
    );
    expect(progress.callId, 'call-1');
    expect((progress.payload['progress'] as Map)['completed'], 1);
    finish.complete();
    expect((await pending).exitReason, AgentLoopExitReason.completed);
    final count = events.length;
    await execution.reportProgress(const ToolProgress(message: 'late'));
    expect(events.length, count);
  });

  for (final timeout in [false, true]) {
    test(
      'cooperative ${timeout ? 'deadline' : 'cancel'} preserves unknown side effect',
      () async {
        final clock = ManualHarnessClock();
        final entered = Completer<ToolExecutionContext>();
        final observedCancel = Completer<void>();
        final provider = _provider((call) async {
          entered.complete(call.execution);
          await call.execution.cancellation!.whenCancelled;
          observedCancel.complete();
          call.execution.cancellation!.throwIfCancelled();
          return {'ok': true};
        }, sideEffect: true);
        final store = InMemoryToolReceiptStore();
        final coordinator = ToolExecutionCoordinator(
          provider,
          store: store,
          clock: clock,
        );
        final control = ExecutionControl();
        final operation = coordinator.executeReliable(
          const ToolRoute(
            toolId: 'work',
            functionName: 'work',
            sideEffect: true,
          ),
          FunctionCall(id: 'call', name: 'work', arguments: {}),
          context: const ToolExecutionContext(
            idempotencyKey: 'key',
            callId: 'call',
            sideEffect: true,
          ),
          timeout: const Duration(seconds: 2),
          control: control,
        );
        final assertion = expectLater(
          operation,
          timeout
              ? throwsA(isA<ExecutionTimedOut>())
              : throwsA(isA<ExecutionCancelled>()),
        );
        final execution = await entered.future;
        expect(execution.deadline, clock.now.add(const Duration(seconds: 2)));
        if (timeout) {
          clock.advance(const Duration(seconds: 2));
        } else {
          control.requestCancel();
        }
        await assertion;
        await observedCancel.future;
        final receipt = await store.loadReceipt('key');
        expect(receipt!.status, ToolReceiptStatus.unknown);
        expect(receipt.sideEffectStatus, ToolSideEffectStatus.unknown);
      },
    );
  }

  test(
    'repeated unchanged results get one strategy change then pause visibly',
    () async {
      var calls = 0;
      final model = _Model(repeat: true);
      final result = await _run(
        _provider((call) {
          calls++;
          return {'value': 'unchanged'};
        }),
        model,
      );
      expect(calls, 6);
      expect(result.exitReason, AgentLoopExitReason.paused);
      expect(result.error?.code, 'no_progress');
      expect(result.error?.details['requiresUserInput'], isTrue);
      expect(
        result.messages.where(
          (m) => m.metadata['harnessNoProgressIntervention'] == true,
        ),
        hasLength(1),
      );
      expect(model.requests, hasLength(6));
    },
  );

  test('pagination, changed outcomes and active polling do not trigger no-progress', () async {
    final tracker = NoProgressTracker([]);
    for (var index = 0; index < 9; index++) {
      for (final sample in [
        (
          name: 'list',
          args: <String, dynamic>{'page': index},
          result: {'value': 'same'},
        ),
        (name: 'read', args: <String, dynamic>{}, result: {'value': index}),
        (
          name: 'job.status',
          args: <String, dynamic>{'id': 'job'},
          result: {'status': 'running'},
        ),
      ]) {
        final observation = await tracker.observe(
          functionName: sample.name,
          arguments: sample.args,
          result: sample.result,
          failed: false,
          policy: const BoundedNoProgressPolicy(),
        );
        expect(observation.decision, isNull);
      }
    }
  });
}

CallbackToolProvider _provider(
  CallbackToolHandler handler, {
  bool sideEffect = false,
}) => CallbackToolProvider([
  CallbackTool(
    definition: ToolDefinition(
      toolId: 'work',
      functionName: 'work',
      description: 'Do work',
      sideEffect: sideEffect,
    ),
    handler: handler,
  ),
]);

Future<AgentLoopResult> _run(
  CallbackToolProvider provider,
  _Model model, {
  ExecutionControl? control,
  List<HarnessEvent>? events,
  Future<ToolAuthorizationResult> Function(ToolDefinition, FunctionCall)?
  classify,
}) => const HarnessAgentLoop().run(
  AgentLoopRequest(
    threadId: 'thread',
    turnId: 'turn',
    runId: 'run',
    goal: 'Do work',
    llmConfig: LLMConfig(model: 'fake'),
    clock: ManualHarnessClock(),
    limits: const RunLimits(maxAgentTurns: 12),
    toolPolicy: ToolPolicy(
      approvalMode: classify == null
          ? ToolApprovalMode.fullAccess
          : ToolApprovalMode.systemOne,
    ),
    classifyToolAuthorization: classify,
  ),
  contextManager: const BudgetedContextManager(),
  modelExecutor: model,
  toolCatalog: provider,
  toolSelector: const BudgetedToolSelector(),
  toolRouter: provider,
  control: control,
  events: (event) async {
    events?.add(event);
  },
);

final class _Model implements ModelExecutor {
  final bool repeat;
  final List<ModelRequest> requests = [];
  _Model({required this.repeat});
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    final call = repeat || requests.length == 1;
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: call ? '' : 'Explained.',
      ),
      functionCalls: call
          ? [
              FunctionCall(
                id: 'call-${requests.length}',
                name: 'work',
                arguments: {},
              ),
            ]
          : [],
      finishReason: call ? ModelFinishReason.toolCall : ModelFinishReason.stop,
    );
  }
}

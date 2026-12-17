import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

const _progress =
    'I still need to prepare the output.\n```sh\nnext_command\n```';
const _goal = 'Create an executable in the workspace then test it.';

String _verdict(String status, {String? outcome, String? ref}) => jsonEncode({
  'status': status,
  if (outcome != null) 'outcome': outcome,
  'checks': [
    {
      'id': 'artifact',
      'description': 'Artifact present and valid',
      'status': status,
      'evidenceRefs': [if (ref != null) 'tool:$ref'],
    },
  ],
});

final class _Fixture implements ModelExecutor, CancellableModelExecutor {
  final List<String> calls;
  final String answer;
  final String verdict;
  final ModelFinishReason verifierFinish;
  final bool stall;
  final entered = Completer<ModelRequest>();
  final cancelled = Completer<void>();
  final reply = Completer<ModelResponse>();
  final executed = <String>[];
  final bus = InMemoryEventBus();
  final clock = ManualHarnessClock(DateTime.utc(2026));
  int workers = 0;
  int reviews = 0;
  late final InMemoryHarnessEngine engine;

  _Fixture(
    this.verdict, {
    this.calls = const ['read'],
    this.answer = _progress,
    this.stall = false,
    this.verifierFinish = ModelFinishReason.stop,
  }) {
    final tools = CallbackToolProvider([
      for (final name in ['read', 'write', 'check'])
        CallbackTool(
          definition: ToolDefinition(
            toolId: 'fixture-$name',
            functionName: name,
            description: 'Fixture $name',
            sideEffect: name == 'write',
          ),
          handler: (call) {
            executed.add(name);
            return {'observed': name == 'read' ? 'input only' : 'valid output'};
          },
        ),
    ]);
    engine = InMemoryHarnessEngine(
      modelExecutor: this,
      toolCatalog: tools,
      toolRouter: tools,
      verifyDeliverables: true,
      clock: clock,
      eventBus: bus,
    );
    addTearDown(engine.dispose);
  }

  Future<HarnessRunHandle> start({String goal = _goal, bool ask = false}) =>
      engine.start(
        HarnessRequest(
          requestId: 'fixture',
          threadId: 'thread',
          goal: goal,
          llmConfig: LLMConfig(model: 'fixture'),
          toolPolicy: ToolPolicy(
            approvalMode: ask
                ? ToolApprovalMode.ask
                : ToolApprovalMode.fullAccess,
          ),
        ),
      );

  Future<HarnessResult> settle(HarnessRunHandle handle) async {
    await handle.events
        .firstWhere(
          (e) => {
            HarnessEventType.runPaused,
            HarnessEventType.runCompleted,
            HarnessEventType.runCancelled,
            HarnessEventType.runFailed,
          }.contains(e.type),
        )
        .timeout(const Duration(seconds: 4));
    return (await engine.readRunResult(handle.runId))!;
  }

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (request.routingRole == ModelSelectionRole.verifier) {
      reviews++;
      if (!entered.isCompleted) entered.complete(request);
      if (stall) return reply.future;
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: verdict,
        ),
        finishReason: verifierFinish,
      );
    }
    if (workers++ < calls.length) {
      final name = calls[workers - 1];
      return ModelResponse(
        functionCalls: [FunctionCall(id: name, name: name, arguments: {})],
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: answer),
      finishReason: ModelFinishReason.stop,
    );
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    if (request.routingRole == ModelSelectionRole.verifier &&
        !cancelled.isCompleted) {
      cancelled.complete();
    }
  }
}

void main() {
  for (final verdict in [
    _verdict('unknown'),
    _verdict('pass', outcome: 'delivered', ref: 'read'),
  ]) {
    test(
      'ordinary steps and read-only work cannot certify delivery: $verdict',
      () async {
        final f = _Fixture(verdict);
        final result = await f.settle(await f.start());
        expect(result.steps, hasLength(2));
        expect(result.status, RunStatus.paused);
        expect(result.error?.code, 'verification_unknown');
        expect(f.reviews, 1);
        final request = await f.entered.future;
        expect(request.tools, isEmpty);
        expect(request.messages.first.content, contains('fenced commands'));
        expect(request.messages.last.content, contains(_goal));
        expect(request.messages.last.content, contains('tool:read'));
        expect(request.messages.last.content, contains('next_command'));
        expect(f.executed, ['read']);
        final events = f.bus.history('thread').map((e) => e.type);
        expect(events, contains(HarnessEventType.runVerification));
        expect(events, isNot(contains(HarnessEventType.planCompleted)));
        expect(events, isNot(contains(HarnessEventType.runCompleted)));
      },
    );
  }

  test(
    'a delivery request with no tools and no evidence still pauses',
    () async {
      final f = _Fixture(_verdict('unknown'), calls: [], answer: '准备继续。');
      final result = await f.settle(await f.start(goal: '请生成文件并验证能否正常使用'));
      expect(result.status, RunStatus.paused);
      expect(f.reviews, 1);
      expect(f.executed, isEmpty);
    },
  );

  for (final goal in [
    'Why is the sky blue?',
    'Show a code example of a loop.',
    'How do I create a file and test it?',
    'Explain how to update the project.',
    '只需说明如何创建可执行文件。',
    '无需修改文件，给出示例即可。',
    '只需解释原理。',
  ]) {
    test('plain response without a verifier for $goal', () async {
      final f = _Fixture('', calls: [], answer: 'Here is an explanation.');
      final result = await f.settle(await f.start(goal: goal));
      expect(result.status, RunStatus.completed);
      expect(result.verification, isNull);
      expect(f.reviews, 0);
    });
  }

  for (final (goal, outcome, answer) in [
    (
      'Give an example that writes data with a write command to a file.',
      'answer_only',
      'Example code only.',
    ),
    (
      'Create a runnable project.',
      'blocked',
      'The required source is inaccessible. Please grant access.',
    ),
  ]) {
    test('$outcome can close without a delivery pass', () async {
      final f = _Fixture(
        jsonEncode({'outcome': outcome}),
        calls: [],
        answer: answer,
      );
      final result = await f.settle(await f.start(goal: goal));
      expect(result.status, RunStatus.completed);
      expect(result.verification, isNull);
      expect(result.output, answer);
      expect(f.reviews, 1);
      expect(f.executed, isEmpty);
    });
  }

  test('existing state can be verified without rewriting it', () async {
    final f = _Fixture(
      _verdict('pass', outcome: 'already_satisfied', ref: 'check'),
      calls: ['check'],
      answer: 'The output already passes validation.',
    );
    final result = await f.settle(
      await f.start(goal: 'Update the project if needed and test it.'),
    );
    expect(result.status, RunStatus.completed);
    expect(result.verification?.status, VerificationStatus.pass);
    expect(f.executed, ['check']);
  });

  for (final finish in [ModelFinishReason.stop, ModelFinishReason.length]) {
    test(
      'approved write is executed once, verifier finishes with $finish',
      () async {
        final f = _Fixture(
          _verdict('pass', outcome: 'delivered', ref: 'write'),
          calls: ['write', 'check'],
          answer: 'Delivered and checked.',
          verifierFinish: finish,
        );
        final handle = await f.start(ask: true);
        final settled = f.settle(handle);
        for (final id in ['write', 'check']) {
          final approval = await f.engine
              .subscribe('thread')
              .firstWhere(
                (e) =>
                    e.type == HarnessEventType.approvalRequired &&
                    e.callId == id,
              )
              .timeout(const Duration(seconds: 3));
          expect(f.executed, isNot(contains(id)));
          expect(f.reviews, 0);
          await f.engine.submit(
            ResolveApproval(
              commandId: 'approve-$id',
              threadId: 'thread',
              targetRunId: handle.runId,
              callId: approval.callId!,
              approved: true,
            ),
          );
        }
        final result = await settled;
        expect(
          result.status,
          finish == ModelFinishReason.stop
              ? RunStatus.completed
              : RunStatus.paused,
        );
        expect(f.reviews, 1);
        expect(f.executed, ['write', 'check']);
      },
    );
  }

  for (final cancel in [true, false]) {
    test(
      'delivery review ${cancel ? "cancel" : "timeout"} cannot repeat a write',
      () async {
        final f = _Fixture('', calls: ['write'], stall: true);
        final handle = await f.start();
        final settled = f.settle(handle);
        await f.entered.future.timeout(const Duration(seconds: 3));
        await Future<void>.delayed(Duration.zero);
        if (cancel) {
          await handle.cancel();
        } else {
          f.clock.advance(const Duration(seconds: 60));
        }
        final result = await settled;
        await f.cancelled.future.timeout(const Duration(seconds: 3));
        expect(result.status, cancel ? RunStatus.cancelled : RunStatus.paused);
        if (!cancel) expect(result.error?.code, 'verification_unknown');
        expect(f.executed, ['write']);
        expect(f.reviews, 1);
      },
    );
  }
}

import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  for (final restart in [false, true]) {
    test(
      'expired paused write requires a fresh approval (restart=$restart)',
      () async {
        final f = _Fixture();
        final old = await f.pauseWrite();
        f.clock.advance(const Duration(minutes: 15));
        if (restart) {
          await f.restart();
          final paused = (await f.events(HarnessEventType.runPaused)).last;
          expect(paused.payload['reason'], 'recovered_after_restart');
          expect(paused.payload['pendingApproval'], isNull);
        }
        expect(
          (await f.engine.readRunSummary(f.runId))!.pendingApproval,
          isNull,
        );
        expect(
          (await f.engine.readRunResult(f.runId))!.summary!.pendingApproval,
          isNull,
        );
        if (restart) {
          // Recovery must close the historical card before exposing the pause.
          expect(
            (await f.events(HarnessEventType.approvalResolved)).single.sequence,
            lessThan(
              (await f.events(HarnessEventType.runPaused)).last.sequence,
            ),
          );
          await f.restart();
        }
        f.model.retry = true;
        final fresh = f.next(HarnessEventType.approvalRequired, 'fresh');
        await f.resume();
        final current = await fresh;
        expect(f.writes, isEmpty);
        expect(f.model.failure['code'], 'approval_expired');
        expect(f.model.failure['message'], contains('expectedHash'));
        expect(f.model.failure['retryable'], false);
        expect(f.model.failure['details']['executed'], false);
        final failed = (await f.events(HarnessEventType.toolFailed)).single;
        expect(failed.callId, 'old');
        expect(failed.payload['code'], 'approval_expired');
        expect(failed.payload['source'], 'approval_gate');
        final resolved = (await f.events(HarnessEventType.approvalResolved))
            .single;
        expect(resolved.payload['reason'], 'approval_expired');
        expect(resolved.payload['approved'], false);
        expect(
          current.payload['bindingHash'],
          isNot(old.payload['bindingHash']),
        );
        await f.decide(old);
        expect(f.writes, isEmpty);
        await f.decide(current);
        await f.finish();
        expect(f.writes, ['fresh']);
      },
    );

    test(
      'unexpired paused write retains binding and deadline (restart=$restart)',
      () async {
        final f = _Fixture();
        final old = await f.pauseWrite();
        f.clock.advance(const Duration(minutes: 14));
        if (restart) await f.restart();
        final pending = (await f.engine.readRunSummary(f.runId))!
            .pendingApproval!;
        expect(pending.bindingHash, old.payload['bindingHash']);
        expect(pending.toJson()['expiresAt'], old.payload['expiresAt']);
        await f.decide(old);
        await f.resume();
        await f.finish();
        expect(f.writes, ['old']);
      },
    );
  }

  for (final before in [false, true]) {
    test(
      'decision before expiry=$before cannot authorize late execution',
      () async {
        final f = _Fixture();
        final old = await f.pauseWrite();
        final resolved = f.next(HarnessEventType.approvalResolved);
        if (before) {
          await f.decide(old);
          await resolved;
        }
        f.clock.advance(const Duration(minutes: 16));
        if (!before) {
          await f.decide(old);
          await resolved;
        }
        await f.restart();
        await f.resume();
        await f.finish();
        expect(f.model.failure['code'], 'approval_expired');
        expect(f.writes, isEmpty);
        expect(
          (await f.events(HarnessEventType.approvalResolved))
              .where((event) => event.payload['reason'] == 'approval_expired'),
          hasLength(1),
        );
      },
    );
  }

  test('no approval handler still reports approval_required', () async {
    final f = _Fixture();
    await const HarnessAgentLoop().run(
      AgentLoopRequest(
        threadId: 'thread',
        turnId: 'turn',
        runId: 'run',
        goal: 'Replace App.tsx',
        llmConfig: LLMConfig(model: 'test'),
        clock: f.clock,
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
      ),
      contextManager: const BudgetedContextManager(),
      modelExecutor: f.model,
      toolCatalog: f.tools,
      toolSelector: const BudgetedToolSelector(),
      toolRouter: f.tools,
      events: (_) async {},
    );
    expect(f.model.failure['code'], 'approval_required');
    expect(f.writes, isEmpty);
  });

  test('a repeated expired call ID cannot open another approval', () async {
    final f = _Fixture();
    await f.pauseWrite();
    f.clock.advance(const Duration(minutes: 16));
    f.model.retry = true;
    f.model.reuseId = true;
    await f.resume();
    await f.finish();
    expect(f.writes, isEmpty);
    expect(await f.events(HarnessEventType.approvalRequired), hasLength(1));
  });

  test('live approval expires at its deadline without a pause', () async {
    final f = _Fixture();
    await f.startWrite();
    f.clock.advance(const Duration(minutes: 15));
    expect(f.engine.approvalCoordinator.pending(), isEmpty);
    await f.finish();
    expect(f.model.failure['code'], 'approval_expired');
    expect(f.writes, isEmpty);
  });

  test(
    'explicit refusal is distinct from expiry and missing approval',
    () async {
      final f = _Fixture();
      final old = await f.pauseWrite();
      await f.decide(old, approved: false);
      await f.resume();
      await f.finish();
      expect(f.model.failure['code'], 'approval_denied');
      expect(f.writes, isEmpty);
    },
  );
}

final class _Fixture {
  final clock = ManualHarnessClock(DateTime.utc(2026, 12, 12, 15, 5, 16));
  final store = InMemoryHarnessPersistence();
  final model = _Model();
  final writes = <String>[];
  late final tools = CallbackToolProvider([
    CallbackTool(
      definition: ToolDefinition(
        toolId: 'editor',
        functionName: 'TextFileEdit_write',
        description: 'Write file',
        sideEffect: true,
      ),
      handler: (call) {
        writes.add(call.functionCall.id);
        return {'ok': true};
      },
    ),
  ]);
  late InMemoryHarnessEngine engine;
  late String runId;

  Future<void> restart() async {
    await engine.dispose();
    await startEngine();
  }

  Future<void> startEngine() async {
    engine = await InMemoryHarnessEngine.restoreFrom(
      persistence: store,
      modelExecutor: model,
      toolCatalog: tools,
      toolRouter: tools,
      clock: clock,
      requireApprovalBinding: true,
    );
    addTearDown(engine.dispose);
  }

  Future<HarnessEvent> next(HarnessEventType type, [String? id]) => engine
      .subscribe('thread')
      .firstWhere((e) => e.type == type && (id == null || e.callId == id))
      .timeout(const Duration(seconds: 3));

  Future<List<HarnessEvent>> events(HarnessEventType type) async =>
      (await store.readEvents('thread')).where((e) => e.type == type).toList();

  Future<HarnessEvent> startWrite() async {
    await startEngine();
    final required = next(HarnessEventType.approvalRequired);
    final run = await engine.start(
      HarnessRequest(
        requestId: 'request',
        threadId: 'thread',
        goal: 'Replace App.tsx',
        llmConfig: LLMConfig(model: 'test'),
        limits: const RunLimits(maxDuration: Duration(hours: 2)),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
      ),
    );
    runId = run.runId;
    return required;
  }

  Future<HarnessEvent> pauseWrite() async {
    final old = await startWrite();
    final paused = next(HarnessEventType.runPaused);
    await engine.submit(
      PauseRun(commandId: 'pause', threadId: 'thread', targetRunId: runId),
    );
    await paused;
    expect(writes, isEmpty);
    return old;
  }

  Future<void> resume() async {
    await engine.submit(
      ResumeRun(commandId: 'resume', threadId: 'thread', targetRunId: runId),
    );
  }

  Future<void> decide(HarnessEvent event, {bool approved = true}) async {
    await engine.submit(
      ResolveApproval(
        commandId: 'decision-${event.callId}',
        threadId: 'thread',
        targetRunId: runId,
        callId: event.callId!,
        approved: approved,
        bindingHash: event.payload['bindingHash'] as String,
      ),
    );
  }

  Future<void> finish() async {
    final result = await engine
        .waitForRun(runId)
        .timeout(const Duration(seconds: 3));
    expect(result.status, RunStatus.completed);
  }
}

final class _Model implements ModelExecutor {
  Map failure = {};
  var turn = 0;
  bool retry = false;
  bool reuseId = false;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    turn++;
    if (turn == 2) {
      final result = request.messages.lastWhere((m) => m.toolCallId == 'old');
      failure = jsonDecode(result.content) as Map;
    }
    if (turn == 1 || (turn == 2 && retry)) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: turn == 1 || reuseId ? 'old' : 'fresh',
            name: 'TextFileEdit_write',
            arguments: {
              'path': 'src/App.tsx',
              'overwrite': true,
              'content': 'new',
              'expectedHash': 'v$turn',
            },
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done.'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

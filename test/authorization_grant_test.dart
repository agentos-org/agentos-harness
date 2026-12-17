import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'explicit exact approval survives checkpoint restart without raw arguments',
    () async {
      final f = _Fixture();
      addTearDown(() => f.engine.dispose());
      final first = await f.start('one');
      final pending = await f.pending(first);
      expect(pending.operationPreview?.diff, '-old\n+new');
      expect(pending.authorizationScopeHash, isNotEmpty);
      await f.approve(first, pending);
      expect((await first.result).status, RunStatus.completed);
      final requiredEvents = (await f.store.readEvents('thread'))
          .where((event) => event.type == HarnessEventType.approvalRequired)
          .toList();
      expect(requiredEvents, hasLength(1));
      expect(requiredEvents.single.payload['bindingHash'], pending.bindingHash);
      expect(
        requiredEvents.single.payload['operationPreview'],
        pending.operationPreview!.toJson(),
      );
      final checkpoint = (await f.store.loadCheckpoint('thread'))!;
      expect(checkpoint.authorizationGrants, hasLength(1));
      expect(
        jsonEncode(checkpoint.authorizationGrants.single.toJson()),
        isNot(contains('secret-value')),
      );
      final roundTrip = HarnessCheckpoint.fromJson(checkpoint.toJson());
      expect(
        roundTrip.authorizationGrants.single.toJson(),
        checkpoint.authorizationGrants.single.toJson(),
      );
      await f.engine.dispose();
      await f.store.saveCheckpoint(roundTrip);
      f.approvals = InMemoryApprovalCoordinator(clock: f.clock);
      f.engine = await InMemoryHarnessEngine.restoreFrom(
        persistence: f.store,
        modelExecutor: f.model,
        toolCatalog: f.catalog,
        toolRouter: f.provider,
        approvalCoordinator: f.approvals,
        clock: f.clock,
      );
      final second = await f.start('two');
      expect(
        (await second.result.timeout(const Duration(seconds: 2))).status,
        RunStatus.completed,
      );
      expect(f.approvals.pending(), isEmpty);
      expect(f.calls, 2);
    },
  );

  for (final change in [
    'arguments',
    'actor',
    'schema',
    'expired',
    'revoked',
    'policy',
  ]) {
    test('remembered approval does not escape $change scope', () async {
      final f = _Fixture();
      addTearDown(() => f.engine.dispose());
      final first = await f.start('first');
      await f.approve(first, await f.pending(first));
      await first.result;
      if (change == 'schema') {
        f.catalog.replace([
          f.definition(description: 'Changed operation contract'),
        ]);
      }
      if (change == 'expired') f.clock.advance(const Duration(hours: 1));
      if (change == 'revoked') {
        await f.engine.submit(
          const RevokeAuthorizationGrants(
            commandId: 'revoke',
            threadId: 'thread',
            actorId: 'owner',
          ),
        );
      }
      if (change == 'policy')
        await f.engine.submit(
          UpdateDefaultToolPolicy(
            commandId: 'policy',
            threadId: 'thread',
            toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.onRisk),
          ),
        );
      final second = await f.start(
        'second',
        actor: change == 'actor' ? 'other' : 'owner',
        args: change == 'arguments' ? {'value': 'different'} : null,
      );
      final pending = await f.pending(second);
      expect(f.calls, 1);
      await f.approve(second, pending, remember: false);
      expect((await second.result).status, RunStatus.completed);
    });
  }

  for (final invalid in ['missing_binding', 'wrong_binding', 'wrong_actor']) {
    test('cannot create a grant with $invalid', () async {
      final f = _Fixture();
      addTearDown(() => f.engine.dispose());
      final handle = await f.start('first');
      final pending = await f.pending(handle);
      await f.engine.submit(
        ResolveApproval(
          commandId: 'invalid',
          threadId: 'thread',
          targetRunId: handle.runId,
          callId: pending.callId,
          approved: true,
          rememberForThread: true,
          bindingHash: invalid == 'missing_binding'
              ? null
              : invalid == 'wrong_binding'
              ? 'wrong'
              : pending.bindingHash,
          actorId: invalid == 'wrong_actor' ? 'other' : 'owner',
        ),
      );
      expect(
        (await f.store.loadCheckpoint('thread'))!.authorizationGrants,
        isEmpty,
      );
      expect(f.calls, 0);
      await f.approve(handle, pending, remember: false);
      await handle.result;
    });
  }

  test(
    'ask mode never remembers and revocation cannot remove another actor grant',
    () async {
      final f = _Fixture();
      addTearDown(() => f.engine.dispose());
      final first = await f.start('one');
      await f.approve(first, await f.pending(first));
      await first.result;
      await f.engine.submit(
        const RevokeAuthorizationGrants(
          commandId: 'other-revoke',
          threadId: 'thread',
          actorId: 'other',
        ),
      );
      expect(
        (await f.store.loadCheckpoint('thread'))!.authorizationGrants,
        hasLength(1),
      );
      final second = await f.start('two', mode: ToolApprovalMode.ask);
      await f.approve(second, await f.pending(second));
      await second.result;
      expect(
        (await f.store.loadCheckpoint('thread'))!.authorizationGrants,
        hasLength(1),
      );
    },
  );

  test('expired pending approval cannot create a grant', () async {
    final f = _Fixture();
    addTearDown(() => f.engine.dispose());
    final handle = await f.start('expired-pending');
    final pending = await f.pending(handle);
    f.clock.advance(pending.expiresAt!.difference(f.clock.now));
    await f.approve(handle, pending);
    await handle.result.timeout(const Duration(seconds: 2));
    expect(f.calls, 0);
    expect(
      (await f.store.loadCheckpoint('thread'))!.authorizationGrants,
      isEmpty,
    );
  });

  for (final interrupt in ['revoke', 'steer']) {
    test('late approval cannot restore a grant after $interrupt', () async {
      final f = _Fixture(delayedResolve: true);
      addTearDown(() => f.engine.dispose());
      final handle = await f.start('remember-race');
      final pending = await f.pending(handle);
      final approvals = f.approvals as _DelayedResolveApprovals;
      final resolving = f.approve(handle, pending);
      await approvals.resolving.future;
      if (interrupt == 'revoke') {
        await f.engine.submit(
          const RevokeAuthorizationGrants(
            commandId: 'revoke-during-resolve',
            threadId: 'thread',
            actorId: 'owner',
          ),
        );
      } else {
        await f.engine.submit(
          SubmitTurn(
            commandId: 'steer-during-resolve',
            threadId: 'thread',
            actorId: 'owner',
            input: 'Explain only; do not update.',
            queueMode: TurnQueueMode.steer,
          ),
        );
      }
      approvals.release.complete();
      await resolving;
      await handle.result.timeout(const Duration(seconds: 2));
      expect(
        (await f.store.loadCheckpoint('thread'))!.authorizationGrants,
        isEmpty,
      );
    });
  }

  test('new grant commands and bound previews round-trip', () {
    final command = ResolveApproval(
      commandId: 'approve',
      threadId: 'thread',
      targetRunId: 'run',
      callId: 'call',
      approved: true,
      rememberForThread: true,
      bindingHash: 'bound',
    );
    expect(
      (harnessCommandFromJson(
        harnessCommandToJson(command),
      ) as ResolveApproval).rememberForThread,
      isTrue,
    );
    const revoke = RevokeAuthorizationGrants(
      commandId: 'revoke',
      threadId: 'thread',
      grantId: 'grant',
    );
    expect(
      (harnessCommandFromJson(
        harnessCommandToJson(revoke),
      ) as RevokeAuthorizationGrants).grantId,
      'grant',
    );
    final approval = HarnessApprovalRequest(
      threadId: 'thread',
      turnId: 'turn',
      runId: 'run',
      callId: 'call',
      toolId: 'tool',
      functionName: 'op',
      functionCall: FunctionCall(id: 'call', name: 'op', arguments: {}),
      authorizationScopeHash: 'scope',
      operationPreview: const ToolOperationPreview(
        summary: 'Edit',
        diff: '-a\n+b',
      ),
    );
    expect(
      HarnessApprovalRequest.fromJson(approval.toJson()).bindingHash,
      approval.bindingHash,
    );
    expect(
      () => HarnessApprovalRequest.fromJson({
        ...approval.toJson(),
        'authorizationScopeHash': 'tampered',
      }),
      throwsFormatException,
    );
  });
}

final class _Fixture {
  final clock = ManualHarnessClock(DateTime.utc(2026, 11, 13));
  final store = InMemoryHarnessPersistence();
  final model = _GrantModel();
  late ApprovalCoordinator approvals;
  late InMemoryToolCatalog catalog;
  late CallbackToolProvider provider;
  late InMemoryHarnessEngine engine;
  var calls = 0;
  _Fixture({bool delayedResolve = false}) {
    final coordinator = InMemoryApprovalCoordinator(clock: clock);
    approvals = delayedResolve
        ? _DelayedResolveApprovals(coordinator)
        : coordinator;
    catalog = InMemoryToolCatalog([definition()]);
    provider = CallbackToolProvider([
      CallbackTool(
        definition: definition(),
        handler: (_) {
          calls++;
          return {'ok': true};
        },
      ),
    ]);
    engine = InMemoryHarnessEngine(
      persistence: store,
      modelExecutor: model,
      toolCatalog: catalog,
      toolRouter: provider,
      approvalCoordinator: approvals,
      clock: clock,
    );
  }
  ToolDefinition definition({String description = 'Change a record'}) =>
      ToolDefinition(
        toolId: 'records',
        functionName: 'record_update',
        description: description,
        sideEffect: true,
        operationPreview: (args, workspace) => const ToolOperationPreview(
          summary: 'Update record',
          affectedResources: ['record-1'],
          change: 'Replace value',
          diff: '-old\n+new',
        ),
      );
  Future<HarnessRunHandle> start(
    String id, {
    String actor = 'owner',
    Map<String, dynamic>? args,
    ToolApprovalMode mode = ToolApprovalMode.onRisk,
  }) async {
    model.arguments = args ?? {'value': 'secret-value'};
    return engine.start(
      HarnessRequest(
        requestId: id,
        threadId: 'thread',
        actorId: actor,
        goal: 'Update record',
        llmConfig: LLMConfig(model: 'test'),
        toolPolicy: ToolPolicy(approvalMode: mode),
        limits: const RunLimits(maxAgentTurns: 4),
      ),
    );
  }

  Future<HarnessApprovalRequest> pending(HarnessRunHandle handle) async {
    for (var i = 0; i < 200; i++) {
      final pending = approvals.pending(runId: handle.runId);
      if (pending.isNotEmpty) return pending.single;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    throw StateError('Expected pending approval; calls=$calls');
  }

  Future<void> approve(
    HarnessRunHandle handle,
    HarnessApprovalRequest pending, {
    bool remember = true,
  }) async {
    await engine.submit(
      ResolveApproval(
        commandId: 'approve:${handle.runId}',
        threadId: 'thread',
        targetRunId: handle.runId,
        callId: pending.callId,
        approved: true,
        actorId: pending.actorId,
        bindingHash: pending.bindingHash,
        rememberForThread: remember,
      ),
    );
  }
}

final class _GrantModel implements ModelExecutor {
  Map<String, dynamic> arguments = {};
  final Map<String?, int> counts = {};
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final count = counts.update(
      request.runId,
      (value) => value + 1,
      ifAbsent: () => 1,
    );
    return count == 1
        ? ModelResponse(
            functionCalls: [
              FunctionCall(
                id: 'call:${request.runId}',
                name: 'record_update',
                arguments: arguments,
              ),
            ],
            finishReason: ModelFinishReason.toolCall,
          )
        : ModelResponse(
            message: AgentMessage(
              role: AgentMessageRole.assistant,
              content: 'Updated.',
            ),
            finishReason: ModelFinishReason.stop,
          );
  }
}

final class _DelayedResolveApprovals implements ApprovalCoordinator {
  final ApprovalCoordinator delegate;
  final resolving = Completer<void>();
  final release = Completer<void>();
  _DelayedResolveApprovals(this.delegate);
  @override
  Future<bool> request(HarnessApprovalRequest request) =>
      delegate.request(request);
  @override
  List<HarnessApprovalRequest> pending({String? runId}) =>
      delegate.pending(runId: runId);
  @override
  Future<void> cancelRun(String runId) => delegate.cancelRun(runId);
  @override
  Future<bool> resolve(HarnessApprovalDecision decision) async {
    resolving.complete();
    await release.future;
    return delegate.resolve(decision);
  }
}

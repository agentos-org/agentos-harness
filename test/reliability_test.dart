import 'dart:async';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'heuristic complexity routing scales bounded execution budgets',
    () async {
      final policy = HeuristicComplexityPolicy();
      final catalog = ToolCatalogSnapshot(
        tools: const [],
        createdAt: DateTime.utc(2026, 1, 1),
      );
      final base = const RunLimits(continuous: false);
      final simple = await policy.classify(
        ComplexityRequest(goal: 'say hello', catalog: catalog, limits: base),
      );
      final complex = await policy.classify(
        ComplexityRequest(
          goal:
              'research the available options, compare the trade-offs, then '
              'design and implement a migration workflow with an audit report',
          catalog: catalog,
          limits: base,
        ),
      );

      expect(simple.complexity, TaskComplexity.simple);
      expect(complex.complexity, TaskComplexity.complex);
      expect(
        simple.effectiveLimits.maxAgentTurns,
        lessThan(complex.effectiveLimits.maxAgentTurns),
      );
      expect(
        simple.effectiveLimits.maxToolCalls,
        lessThan(complex.effectiveLimits.maxToolCalls),
      );
      expect(
        simple.effectiveLimits.maxDuration,
        lessThan(complex.effectiveLimits.maxDuration),
      );
      expect(complex.budget.enableAdaptivePlanning, isTrue);
      expect(
        ComplexityDecision.fromJson(complex.toJson()).effectiveLimits.toJson(),
        complex.effectiveLimits.toJson(),
      );
    },
  );

  test('continuous runs retain the caller execution limits', () async {
    final policy = HeuristicComplexityPolicy();
    final base = const RunLimits();
    final decision = await policy.classify(
      ComplexityRequest(
        goal: 'find large files',
        catalog: ToolCatalogSnapshot(
          tools: const [],
          createdAt: DateTime.utc(2026),
        ),
        limits: base,
      ),
    );
    expect(decision.effectiveLimits.maxDuration, base.maxDuration);
    expect(decision.effectiveLimits.maxAgentTurns, base.maxAgentTurns);
    expect(decision.effectiveLimits.maxToolCalls, base.maxToolCalls);
    expect(decision.effectiveLimits.toolTimeout, base.toolTimeout);
  });

  test('tool receipts replay a completed side effect exactly once', () async {
    final store = InMemoryToolReceiptStore();
    final router = _CountingRouter();
    final coordinator = ToolExecutionCoordinator(router, store: store);
    final route = const ToolRoute(
      toolId: 'writer',
      functionName: 'write_record',
      sideEffect: true,
    );
    final call = FunctionCall(
      id: 'call-1',
      name: 'write_record',
      arguments: {'value': 'x'},
    );
    final context = const ToolExecutionContext(
      idempotencyKey: 'run-1:step-1:attempt-1',
      callId: 'call-1',
      runId: 'run-1',
      stepId: 'step-1',
      sideEffect: true,
    );

    final first = await coordinator.executeReliable(
      route,
      call,
      context: context,
      timeout: const Duration(seconds: 1),
    );
    final replay = await coordinator.executeReliable(
      route,
      call,
      context: context,
      timeout: const Duration(seconds: 1),
    );

    expect(first.result, {'written': true});
    expect(replay.result, first.result);
    expect(router.calls, 1);
    expect(
      (await store.loadReceipt(context.idempotencyKey))?.status,
      ToolReceiptStatus.completed,
    );
  });

  test('strict side-effect mode requires provider idempotency', () async {
    final coordinator = ToolExecutionCoordinator(
      _CountingRouter(),
      requireProviderIdempotency: true,
    );
    await expectLater(
      coordinator.executeReliable(
        const ToolRoute(
          toolId: 'writer',
          functionName: 'write_record',
          sideEffect: true,
        ),
        FunctionCall(
          id: 'strict-call',
          name: 'write_record',
          arguments: const {},
        ),
        context: const ToolExecutionContext(
          idempotencyKey: 'strict-call',
          callId: 'strict-call',
          sideEffect: true,
        ),
      ),
      throwsA(isA<ToolProviderCapabilityException>()),
    );
  });

  test(
    'strict side-effect mode forwards the Run lease fencing token',
    () async {
      final runtime = _FencedRuntime();
      final coordinator = ToolExecutionCoordinator(
        RuntimeToolRouter(runtime),
        requireProviderFencing: true,
      );
      final result = await coordinator.executeReliable(
        const ToolRoute(
          toolId: 'writer',
          functionName: 'write_record',
          sideEffect: true,
        ),
        FunctionCall(
          id: 'fenced-call',
          name: 'write_record',
          arguments: const {},
        ),
        context: const ToolExecutionContext(
          idempotencyKey: 'fenced-call',
          callId: 'fenced-call',
          runLeaseId: 'lease-1',
          sideEffect: true,
        ),
      );

      expect(result.result['fenced'], true);
      expect(runtime.runLeaseIds, ['lease-1']);
      await expectLater(
        coordinator.executeReliable(
          const ToolRoute(
            toolId: 'writer',
            functionName: 'write_record',
            sideEffect: true,
          ),
          FunctionCall(
            id: 'unfenced-call',
            name: 'write_record',
            arguments: const {},
          ),
          context: const ToolExecutionContext(
            idempotencyKey: 'unfenced-call',
            callId: 'unfenced-call',
            sideEffect: true,
          ),
        ),
        throwsA(isA<ToolProviderCapabilityException>()),
      );
    },
  );

  test('approval binding and expiry fail closed', () async {
    final coordinator = InMemoryApprovalCoordinator();
    final request = HarnessApprovalRequest(
      threadId: 'approval-binding-thread',
      turnId: 'approval-binding-turn',
      runId: 'approval-binding-run',
      callId: 'approval-binding-call',
      toolId: 'writer',
      functionName: 'write_record',
      functionCall: FunctionCall(
        id: 'approval-binding-call',
        name: 'write_record',
        arguments: const {'value': 'safe'},
      ),
      expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 1)),
    );
    final waiting = coordinator.request(request);
    expect(
      await coordinator.resolve(
        const HarnessApprovalDecision(
          runId: 'approval-binding-run',
          callId: 'approval-binding-call',
          approved: true,
          bindingHash: 'wrong',
        ),
      ),
      isFalse,
    );
    expect(
      await coordinator.resolve(
        HarnessApprovalDecision(
          runId: request.runId,
          callId: request.callId,
          approved: true,
          bindingHash: request.bindingHash,
        ),
      ),
      isTrue,
    );
    expect(await waiting, isTrue);
    expect(
      await coordinator.request(
        HarnessApprovalRequest(
          threadId: request.threadId,
          turnId: request.turnId,
          runId: 'expired-run',
          callId: request.callId,
          toolId: request.toolId,
          functionName: request.functionName,
          functionCall: request.functionCall,
          expiresAt: DateTime.now().toUtc().subtract(
            const Duration(seconds: 1),
          ),
        ),
      ),
      isFalse,
    );
  });

  test(
    'receipt reconciliation finalizes an unknown call without re-execution',
    () async {
      final store = InMemoryToolReceiptStore();
      final router = _CountingRouter();
      final coordinator = ToolExecutionCoordinator(router, store: store);
      const route = ToolRoute(
        toolId: 'writer',
        functionName: 'write_record',
        sideEffect: true,
      );
      final call = FunctionCall(
        id: 'call-reconcile',
        name: 'write_record',
        arguments: const {},
      );
      const context = ToolExecutionContext(
        idempotencyKey: 'reconcile:run:step:1',
        callId: 'call-reconcile',
        sideEffect: true,
      );
      await store.claim(
        ToolCallReceipt(
          idempotencyKey: context.idempotencyKey,
          callId: context.callId,
          toolId: route.toolId,
          functionName: route.functionName,
          status: ToolReceiptStatus.unknown,
          sideEffectStatus: ToolSideEffectStatus.unknown,
          startedAt: DateTime.now().toUtc(),
          error: HarnessError(
            code: 'provider_timeout',
            message: 'provider status was not observed',
          ),
        ),
      );

      await coordinator.reconcileReceipt(
        context.idempotencyKey,
        status: ToolReceiptStatus.completed,
        sideEffectStatus: ToolSideEffectStatus.completed,
        result: {'written': true},
      );
      final replay = await coordinator.executeReliable(
        route,
        call,
        context: context,
        timeout: const Duration(seconds: 1),
      );

      expect(replay.result, {'written': true});
      expect(router.calls, 0);
    },
  );

  test('tool argument validation rejects malformed calls before routing', () {
    final definition = ToolDefinition(
      toolId: 'writer',
      functionName: 'write_record',
      description: 'Writes a record',
      sideEffect: true,
      inputSchema: const {
        'type': 'object',
        'required': ['value'],
        'additionalProperties': false,
        'properties': {
          'value': {'type': 'string'},
        },
      },
    );
    final error = const ToolArgumentValidator().validate(
      definition,
      const <String, Object?>{'unexpected': true},
    );
    expect(error, contains('value'));
  });

  test('admission controller enforces global and actor capacity', () async {
    final controller = InMemoryRunAdmissionController(
      maxActiveRuns: 1,
      maxActiveRunsPerActor: 1,
    );
    const limits = RunLimits(maxAgentTurns: 2, maxOutputTokens: 100);
    final first = await controller.acquire(
      const RunAdmissionRequest(
        threadId: 'thread-1',
        runId: 'run-1',
        actorId: 'actor-1',
        limits: limits,
      ),
    );
    final blocked = await controller.acquire(
      const RunAdmissionRequest(
        threadId: 'thread-2',
        runId: 'run-2',
        actorId: 'actor-2',
        limits: limits,
      ),
    );
    expect(first, isNotNull);
    expect(first!.reservedOutputTokens, 200);
    expect(blocked, isNull);
    await controller.release(first);
    expect(
      await controller.acquire(
        const RunAdmissionRequest(
          threadId: 'thread-2',
          runId: 'run-2',
          actorId: 'actor-2',
          limits: limits,
        ),
      ),
      isNotNull,
    );
  });

  test(
    'waitable admission is FIFO and responds to control cancellation',
    () async {
      final controller = InMemoryRunAdmissionController(maxActiveRuns: 1);
      const limits = RunLimits(maxAgentTurns: 1, maxOutputTokens: 10);
      final first = await controller.acquire(
        const RunAdmissionRequest(
          threadId: 'wait-thread-1',
          runId: 'wait-run-1',
          limits: limits,
        ),
      );
      expect(first, isNotNull);

      final secondWaiting = controller.acquireOrWait(
        const RunAdmissionRequest(
          threadId: 'wait-thread-2',
          runId: 'wait-run-2',
          limits: limits,
        ),
        timeout: const Duration(seconds: 1),
      );
      final thirdWaiting = controller.acquireOrWait(
        const RunAdmissionRequest(
          threadId: 'wait-thread-3',
          runId: 'wait-run-3',
          limits: limits,
        ),
        timeout: const Duration(seconds: 1),
      );
      await Future<void>.value();
      expect(controller.waitingRequests, 2);

      await controller.release(first!);
      final second = await secondWaiting;
      expect(second?.runId, 'wait-run-2');
      await controller.release(second!);
      final third = await thirdWaiting;
      expect(third?.runId, 'wait-run-3');
      await controller.release(third!);

      final blocker = await controller.acquire(
        const RunAdmissionRequest(
          threadId: 'wait-thread-blocker',
          runId: 'wait-run-blocker',
          limits: limits,
        ),
      );
      expect(blocker, isNotNull);
      final control = ExecutionControl();
      final cancelled = controller.acquireOrWait(
        const RunAdmissionRequest(
          threadId: 'wait-thread-4',
          runId: 'wait-run-4',
          limits: limits,
        ),
        timeout: const Duration(seconds: 1),
        control: control,
      );
      final laterWaiting = controller.acquireOrWait(
        const RunAdmissionRequest(
          threadId: 'wait-thread-5',
          runId: 'wait-run-5',
          limits: limits,
        ),
        timeout: const Duration(seconds: 1),
      );
      control.requestCancel();
      expect(await cancelled, isNull);
      expect(controller.waitingRequests, 1);
      await controller.release(blocker!);
      final later = await laterWaiting;
      expect(later?.runId, 'wait-run-5');
      await controller.release(later!);
    },
  );

  test(
    'leased queue applies backoff and dead-letters poison commands',
    () async {
      final queue = InMemoryCommandQueue();
      await queue.enqueue(
        const SubmitTurn(
          commandId: 'poison-command',
          threadId: 'poison-thread',
          input: 'work',
        ),
      );
      final first = await queue.claimNext(
        'poison-thread',
        workerId: 'worker-1',
        leaseDuration: const Duration(seconds: 1),
      );
      expect(first?.deliveryAttempt, 1);
      await queue.retryClaim(first!, delay: const Duration(milliseconds: 20));
      expect(
        await queue.claimNext(
          'poison-thread',
          workerId: 'worker-2',
          leaseDuration: const Duration(seconds: 1),
        ),
        isNull,
      );
      await Future<void>.delayed(const Duration(milliseconds: 25));
      final second = await queue.claimNext(
        'poison-thread',
        workerId: 'worker-2',
        leaseDuration: const Duration(seconds: 1),
      );
      expect(second?.deliveryAttempt, 2);
      await queue.deadLetter(second!, reason: 'repeated failure');
      expect(queue.pending('poison-thread'), isEmpty);
      expect(
        queue.deadLetters('poison-thread').single.reason,
        'repeated failure',
      );
    },
  );

  test(
    'strict event persistence rejects duplicate and stale sequences',
    () async {
      final persistence = InMemoryHarnessPersistence();
      HarnessEvent event(String id, int sequence) => HarnessEvent(
        eventId: id,
        threadId: 'event-thread',
        sequence: sequence,
        timestamp: DateTime.now().toUtc(),
        type: HarnessEventType.commandQueued,
        lifecycle: EventLifecycle.info,
        payload: const {},
      );
      expect(await persistence.appendEventIfNext(event('event-1', 1)), isTrue);
      expect(await persistence.appendEventIfNext(event('event-1', 1)), isFalse);
      expect(await persistence.appendEventIfNext(event('stale', 1)), isFalse);
      expect(await persistence.appendEventIfNext(event('event-2', 2)), isTrue);
    },
  );

  test(
    'durable approval can be resolved by a separate coordinator instance',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'agentos-harness-approval-',
      );
      try {
        final requester = JsonFileApprovalCoordinator(
          directory.path,
          pollInterval: const Duration(milliseconds: 5),
        );
        final resolver = JsonFileApprovalCoordinator(
          directory.path,
          pollInterval: const Duration(milliseconds: 5),
        );
        final request = HarnessApprovalRequest(
          threadId: 'approval-thread',
          turnId: 'approval-turn',
          runId: 'approval-run',
          callId: 'approval-call',
          toolId: 'writer',
          functionName: 'write_record',
          functionCall: FunctionCall(
            id: 'approval-call',
            name: 'write_record',
            arguments: const {},
          ),
        );
        final waiting = requester.request(request);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        await resolver.resolve(
          const HarnessApprovalDecision(
            runId: 'approval-run',
            callId: 'approval-call',
            approved: true,
            actorId: 'approver-1',
          ),
        );
        expect(await waiting, isTrue);
      } finally {
        await directory.delete(recursive: true);
      }
    },
  );

  test('JSON persistence redacts secrets by default', () async {
    final directory = await Directory.systemTemp.createTemp(
      'agentos-harness-secret-',
    );
    try {
      final persistence = JsonFileHarnessPersistence(directory.path);
      await persistence.saveCheckpoint(
        HarnessCheckpoint(
          threadId: 'secret-thread',
          defaultConfig: LLMConfig(model: 'model', apiKey: 'do-not-persist'),
          configVersion: 1,
          sequence: 0,
        ),
      );
      final raw = await File(
        '${directory.path}/secret-thread.checkpoint.json',
      ).readAsString();
      expect(raw, isNot(contains('do-not-persist')));
    } finally {
      await directory.delete(recursive: true);
    }
  });

  test(
    'artifact maintenance lists oldest artifacts and deletes explicitly',
    () async {
      final store = InMemoryContextArtifactStore();
      final first = await store.put('first');
      final second = await store.put('second');

      expect(
        (await store.listArtifacts(limit: 1)).single.artifactId,
        first.artifactId,
      );
      expect(await store.delete(first.artifactId), isTrue);
      expect(await store.get(first.artifactId), isNull);
      expect(
        (await store.listArtifacts()).single.artifactId,
        second.artifactId,
      );
      expect(await store.delete(first.artifactId), isFalse);
    },
  );

  test(
    'pending side-effect receipts fail closed and are not retried',
    () async {
      final store = InMemoryToolReceiptStore();
      final router = _CountingRouter();
      final coordinator = ToolExecutionCoordinator(router, store: store);
      final route = const ToolRoute(
        toolId: 'writer',
        functionName: 'write_record',
        sideEffect: true,
      );
      final call = FunctionCall(
        id: 'call-2',
        name: 'write_record',
        arguments: const {},
      );
      final context = const ToolExecutionContext(
        idempotencyKey: 'run-2:step-1:attempt-1',
        callId: 'call-2',
        sideEffect: true,
      );
      await store.claim(
        ToolCallReceipt(
          idempotencyKey: context.idempotencyKey,
          callId: context.callId,
          toolId: route.toolId,
          functionName: route.functionName,
          status: ToolReceiptStatus.pending,
          sideEffectStatus: ToolSideEffectStatus.accepted,
          startedAt: DateTime.now().toUtc(),
        ),
      );

      await expectLater(
        coordinator.executeReliable(
          route,
          call,
          context: context,
          timeout: const Duration(seconds: 1),
        ),
        throwsA(isA<ToolReceiptReconciliationRequired>()),
      );
      expect(router.calls, 0);
    },
  );

  test('plan executor does not retry an unknown side effect', () async {
    var attempts = 0;
    final result = await const DependencyPlanExecutor().execute(
      PlanExecutionRequest(
        plan: HarnessPlan(
          planId: 'side-effect-plan',
          version: 1,
          steps: [
            PlanStepSpec(
              stepId: 'write',
              title: 'write',
              kind: PlanStepKind.tool,
              maxAttempts: 3,
            ),
          ],
        ),
        handler: (step, {required attempt}) async {
          attempts++;
          return PlanStepExecution(
            status: StepStatus.failed,
            error: HarnessError(
              code: 'unknown_side_effect',
              message: 'reconcile first',
              details: const {'sideEffectStatus': 'unknown'},
            ),
          );
        },
      ),
    );

    expect(attempts, 1);
    expect(result.completed, isFalse);
    expect(result.error?.details['sideEffectStatus'], 'unknown');
  });

  test(
    'in-memory command claims have one owner and recover after expiry',
    () async {
      final queue = InMemoryCommandQueue();
      await queue.enqueue(
        const SubmitTurn(
          commandId: 'command-1',
          threadId: 'thread-1',
          input: 'work',
        ),
      );
      final first = await queue.claimNext(
        'thread-1',
        workerId: 'worker-1',
        leaseDuration: Duration(milliseconds: 20),
      );
      final second = await queue.claimNext(
        'thread-1',
        workerId: 'worker-2',
        leaseDuration: const Duration(seconds: 1),
      );
      expect(first, isNotNull);
      expect(second, isNull);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      final recovered = await queue.claimNext(
        'thread-1',
        workerId: 'worker-2',
        leaseDuration: const Duration(seconds: 1),
      );
      expect(recovered, isNotNull);
      await queue.ackClaim(recovered!);
      expect(queue.pending('thread-1'), isEmpty);
    },
  );

  test('run lease prevents two workers from owning one run', () async {
    final store = InMemoryHarnessPersistence();
    final first = await store.acquireRunLease(
      'run-1',
      workerId: 'worker-1',
      leaseDuration: const Duration(seconds: 1),
    );
    final second = await store.acquireRunLease(
      'run-1',
      workerId: 'worker-2',
      leaseDuration: const Duration(seconds: 1),
    );
    expect(first, isNotNull);
    expect(second, isNull);
    expect(
      await store.renewRunLease(
        first!,
        leaseDuration: const Duration(seconds: 1),
      ),
      isTrue,
    );
    await store.releaseRunLease(first);
    expect(
      await store.acquireRunLease(
        'run-1',
        workerId: 'worker-2',
        leaseDuration: const Duration(seconds: 1),
      ),
      isNotNull,
    );
  });

  test('stale checkpoints cannot overwrite a newer Run owner', () async {
    final store = InMemoryHarnessPersistence();
    final first = (await store.acquireRunLease(
      'fenced-run',
      workerId: 'worker-1',
      leaseDuration: const Duration(seconds: 1),
    ))!;
    await store.releaseRunLease(first);
    final second = (await store.acquireRunLease(
      'fenced-run',
      workerId: 'worker-2',
      leaseDuration: const Duration(seconds: 1),
    ))!;

    HarnessCheckpoint snapshot(int sequence, String? leaseId) {
      return HarnessCheckpoint(
        threadId: 'fenced-thread',
        defaultConfig: LLMConfig(model: 'fenced-model'),
        configVersion: 1,
        sequence: sequence,
        runs: [
          HarnessRunCheckpoint(
            runId: 'fenced-run',
            turnId: 'fenced-turn',
            status: RunStatus.running,
            config: LLMConfig(model: 'fenced-model'),
            configVersion: 1,
            runLeaseId: leaseId,
          ),
        ],
      );
    }

    await store.saveCheckpoint(snapshot(2, second.leaseId));
    await store.saveCheckpoint(snapshot(3, first.leaseId));

    final persisted = await store.loadCheckpoint('fenced-thread');
    expect(persisted?.sequence, 2);
    expect(persisted?.runs.single.runLeaseId, second.leaseId);
  });

  test(
    'JSON persistence atomically fences receipts, leases, and queue claims',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'agentos-harness-reliability-',
      );
      try {
        final persistence = JsonFileHarnessPersistence(directory.path);
        final router = _CountingRouter();
        final route = const ToolRoute(
          toolId: 'writer',
          functionName: 'write_record',
          sideEffect: true,
        );
        final call = FunctionCall(
          id: 'call-file',
          name: 'write_record',
          arguments: const {},
        );
        final context = const ToolExecutionContext(
          idempotencyKey: 'file:run:step:1',
          callId: 'call-file',
          sideEffect: true,
        );
        await ToolExecutionCoordinator(
          router,
          store: persistence,
        ).executeReliable(
          route,
          call,
          context: context,
          timeout: const Duration(seconds: 1),
        );
        final peerRouter = _CountingRouter();
        await ToolExecutionCoordinator(
          peerRouter,
          store: persistence,
        ).executeReliable(
          route,
          call,
          context: context,
          timeout: const Duration(seconds: 1),
        );
        expect(router.calls, 1);
        expect(peerRouter.calls, 0);

        final leaseStore = JsonFileHarnessPersistence(directory.path);
        final lease = await persistence.acquireRunLease(
          'file-run',
          workerId: 'worker-1',
          leaseDuration: const Duration(seconds: 1),
        );
        expect(
          await leaseStore.acquireRunLease(
            'file-run',
            workerId: 'worker-2',
            leaseDuration: const Duration(seconds: 1),
          ),
          isNull,
        );
        await persistence.releaseRunLease(lease!);

        final queueFile = '${directory.path}/commands.json';
        final queue = await JsonFileCommandQueue.open(queueFile);
        await queue.enqueue(
          const SubmitTurn(
            commandId: 'file-command',
            threadId: 'file-thread',
            input: 'work',
          ),
        );
        final queuePeer = await JsonFileCommandQueue.open(queueFile);
        final claims = await Future.wait([
          queue.claimNext(
            'file-thread',
            workerId: 'worker-1',
            leaseDuration: const Duration(seconds: 1),
          ),
          queuePeer.claimNext(
            'file-thread',
            workerId: 'worker-2',
            leaseDuration: const Duration(seconds: 1),
          ),
        ]);
        expect(claims.whereType<CommandClaim>(), hasLength(1));
      } finally {
        await directory.delete(recursive: true);
      }
    },
  );
}

final class _CountingRouter implements ToolRouter {
  var calls = 0;

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) async {
    calls++;
    return ToolReturn(id: functionCall.id, result: {'written': true});
  }
}

final class _FencedRuntime implements ToolRuntime, FencedToolRuntime {
  final runLeaseIds = <String>[];

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async =>
      ToolReturn(id: functionCall.id, result: const {'fenced': false});

  @override
  Future<ToolReturn> callFenced(
    String toolId,
    FunctionCall functionCall, {
    required String idempotencyKey,
    required String runLeaseId,
  }) async {
    runLeaseIds.add(runLeaseId);
    return ToolReturn(id: functionCall.id, result: const {'fenced': true});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

import 'dart:async';

import '../agent/model_executor.dart';
import '../agent/model_receipts.dart';
import '../api/harness_command.dart';
import '../api/harness_result.dart';
import '../context/llm_config.dart';
import '../control/command_queue.dart';
import '../events/harness_event.dart';
import '../persistence/harness_checkpoint.dart';
import '../persistence/harness_persistence.dart';
import '../persistence/run_lease.dart';
import '../tools/tool_receipts.dart';

/// A machine-readable result from an adapter conformance run.
final class HarnessAdapterConformanceReport {
  final String adapterName;
  final List<String> checks;
  final List<String> failures;

  const HarnessAdapterConformanceReport({
    required this.adapterName,
    this.checks = const [],
    this.failures = const [],
  });

  bool get passed => failures.isEmpty;

  String get summary {
    if (passed) {
      return '$adapterName passed ${checks.length} conformance checks';
    }
    return '$adapterName failed ${failures.length} of ${checks.length} '
        'conformance checks: ${failures.join('; ')}';
  }

  void throwIfFailed() {
    if (!passed) {
      throw HarnessAdapterConformanceException(summary);
    }
  }

  static HarnessAdapterConformanceReport combine(
    String adapterName,
    Iterable<HarnessAdapterConformanceReport> reports,
  ) {
    final all = reports.toList(growable: false);
    return HarnessAdapterConformanceReport(
      adapterName: adapterName,
      checks: all.expand((report) => report.checks).toList(growable: false),
      failures: all
          .expand(
            (report) => report.failures.map(
              (failure) => '${report.adapterName}: $failure',
            ),
          )
          .toList(growable: false),
    );
  }
}

final class HarnessAdapterConformanceException implements Exception {
  final String message;

  const HarnessAdapterConformanceException(this.message);

  @override
  String toString() => message;
}

/// Reusable contract checks for Harness-owned adapter boundaries.
///
/// The suite deliberately writes only IDs under [prefix]. Callers should use
/// a scratch namespace or an isolated test adapter. Optional capabilities are
/// tested when the adapter implements them; the base contract remains useful
/// for simpler adapters.
final class HarnessAdapterConformance {
  const HarnessAdapterConformance._();

  static Future<HarnessAdapterConformanceReport> runAll({
    required HarnessPersistence persistence,
    CommandQueue? commandQueue,
    ToolReceiptStore? toolReceiptStore,
    ModelCallReceiptStore? modelCallReceiptStore,
    String prefix = 'adapter-conformance',
  }) async {
    final reports = <HarnessAdapterConformanceReport>[
      await persistenceAdapter(persistence, prefix: '$prefix:persistence'),
    ];
    final effectiveQueue = commandQueue;
    if (effectiveQueue != null) {
      reports.add(
        await commandQueueAdapter(effectiveQueue, prefix: '$prefix:queue'),
      );
    }
    final effectiveToolStore =
        toolReceiptStore ??
        (persistence is ToolReceiptStore
            ? persistence as ToolReceiptStore
            : null);
    if (effectiveToolStore != null) {
      reports.add(
        await toolReceiptAdapter(
          effectiveToolStore,
          prefix: '$prefix:tool-receipts',
        ),
      );
    }
    final effectiveModelStore =
        modelCallReceiptStore ??
        (persistence is ModelCallReceiptStore
            ? persistence as ModelCallReceiptStore
            : null);
    if (effectiveModelStore != null) {
      reports.add(
        await modelReceiptAdapter(
          effectiveModelStore,
          prefix: '$prefix:model-receipts',
        ),
      );
    }
    return HarnessAdapterConformanceReport.combine(prefix, reports);
  }

  static Future<HarnessAdapterConformanceReport> persistenceAdapter(
    HarnessPersistence adapter, {
    String prefix = 'adapter-conformance:persistence',
  }) async {
    final builder = _ReportBuilder('persistence<$prefix>');
    final threadId = '$prefix:thread';
    final checkpoint = HarnessCheckpoint(
      threadId: threadId,
      defaultConfig: LLMConfig(model: 'conformance-model'),
      configVersion: 1,
      sequence: 1,
    );
    await builder.check('checkpoint round trip', () async {
      await adapter.saveCheckpoint(checkpoint);
      final loaded = await adapter.loadCheckpoint(threadId);
      if (loaded?.threadId != threadId || loaded?.sequence != 1) {
        throw StateError('checkpoint was not restored with its identity');
      }
      if (loaded!.validateInvariants(strict: true).isNotEmpty) {
        throw StateError('restored checkpoint violates strict invariants');
      }
      final all = await adapter.loadCheckpoints();
      if (!all.any((candidate) => candidate.threadId == threadId)) {
        throw StateError('checkpoint listing omitted the saved thread');
      }
    });

    final firstEvent = HarnessEvent(
      eventId: '$prefix:event:1',
      threadId: threadId,
      sequence: 1,
      timestamp: DateTime.now().toUtc(),
      type: HarnessEventType.runStarted,
      lifecycle: EventLifecycle.started,
    );
    await builder.check('event append and replay', () async {
      await adapter.appendEvent(firstEvent);
      final events = await adapter.readEvents(threadId);
      if (events.length != 1 || events.single.eventId != firstEvent.eventId) {
        throw StateError('event journal did not replay the appended event');
      }
    });

    if (adapter case final StrictEventPersistence strictEvents) {
      final secondEvent = HarnessEvent(
        eventId: '$prefix:event:2',
        threadId: threadId,
        sequence: 2,
        timestamp: DateTime.now().toUtc(),
        type: HarnessEventType.runCompleted,
        lifecycle: EventLifecycle.completed,
      );
      await builder.check('strict event ordering and deduplication', () async {
        if (!await strictEvents.appendEventIfNext(secondEvent)) {
          throw StateError('strict adapter rejected the next event');
        }
        if (await strictEvents.appendEventIfNext(secondEvent)) {
          throw StateError('strict adapter accepted a duplicate event');
        }
        final stale = HarnessEvent(
          eventId: '$prefix:event:stale',
          threadId: threadId,
          sequence: 1,
          timestamp: DateTime.now().toUtc(),
          type: HarnessEventType.agentError,
          lifecycle: EventLifecycle.failed,
        );
        if (await strictEvents.appendEventIfNext(stale)) {
          throw StateError('strict adapter accepted a stale sequence');
        }
      });
    }

    if (adapter case final AtomicHarnessPersistence atomic) {
      final committedEvent = HarnessEvent(
        eventId: '$prefix:event:3',
        threadId: threadId,
        sequence: 3,
        timestamp: DateTime.now().toUtc(),
        type: HarnessEventType.runCompleted,
        lifecycle: EventLifecycle.completed,
      );
      final committedCheckpoint = HarnessCheckpoint(
        threadId: threadId,
        defaultConfig: LLMConfig(model: 'conformance-model'),
        configVersion: 1,
        sequence: 3,
      );
      await builder.check('atomic event and checkpoint commit', () async {
        if (!await atomic.commitEventAndCheckpoint(
          committedEvent,
          committedCheckpoint,
        )) {
          throw StateError('atomic adapter rejected a fresh commit');
        }
        final loaded = await adapter.loadCheckpoint(threadId);
        if (loaded?.sequence != 3) {
          throw StateError('atomic commit did not publish its checkpoint');
        }
      });
    }

    if (adapter case final StrictRecoveryPersistence strictRecovery) {
      await builder.check('strict recovery declaration', () async {
        if (!strictRecovery.strictRecoveryEnabled) {
          throw StateError('adapter declares non-strict recovery decoding');
        }
      });
    }

    if (adapter case final RunLeaseStore leases) {
      await builder.check('run lease ownership and renewal', () async {
        final runId = '$prefix:run';
        final first = await leases.acquireRunLease(
          runId,
          workerId: '$prefix:worker-a',
          leaseDuration: const Duration(seconds: 2),
        );
        if (first == null) throw StateError('first worker could not acquire');
        final second = await leases.acquireRunLease(
          runId,
          workerId: '$prefix:worker-b',
          leaseDuration: const Duration(seconds: 2),
        );
        if (second != null) throw StateError('two workers owned one Run');
        if (!await leases.renewRunLease(
          first,
          leaseDuration: const Duration(seconds: 2),
        )) {
          throw StateError('current worker could not renew its lease');
        }
        if (leases case final RunLeaseVerifier verifier) {
          if (!await verifier.isCurrentRunLease(first)) {
            throw StateError('renewed lease was not visible as current');
          }
        }
        await leases.releaseRunLease(first);
        final reacquired = await leases.acquireRunLease(
          runId,
          workerId: '$prefix:worker-b',
          leaseDuration: const Duration(seconds: 2),
        );
        if (reacquired == null) {
          throw StateError('released Run lease could not be reacquired');
        }
        await leases.releaseRunLease(reacquired);
      });
    }

    return builder.build();
  }

  static Future<HarnessAdapterConformanceReport> commandQueueAdapter(
    CommandQueue adapter, {
    String prefix = 'adapter-conformance:queue',
  }) async {
    final builder = _ReportBuilder('command-queue<$prefix>');
    final threadId = '$prefix:thread';
    final command = SubmitTurn(
      commandId: '$prefix:command',
      threadId: threadId,
      input: 'adapter conformance',
    );
    await builder.check('enqueue and claim', () async {
      final receipt = await adapter.enqueue(command);
      if (receipt.status != CommandStatus.queued) {
        throw StateError('command was not queued: ${receipt.status}');
      }
      if (adapter case final LeasedCommandQueue leased) {
        final claim = await leased.claimNext(
          threadId,
          workerId: '$prefix:worker',
          leaseDuration: const Duration(seconds: 2),
        );
        if (claim == null || claim.commandId != command.commandId) {
          throw StateError('queued command was not claimable');
        }
        if (claim.deliveryAttempt != 1) {
          throw StateError('first claim did not have deliveryAttempt=1');
        }
        if (!await leased.renewClaim(
          claim,
          leaseDuration: const Duration(seconds: 2),
        )) {
          throw StateError('command claim could not be renewed');
        }
        await leased.ackClaim(claim);
      } else {
        final taken = adapter.takeNext(threadId);
        if (taken?.commandId != command.commandId) {
          throw StateError('queued command was not returned by takeNext');
        }
      }
      if (adapter.pending(threadId).isNotEmpty) {
        throw StateError('acknowledged command remained pending');
      }
    });

    if (adapter is LeasedCommandQueue && adapter is DeadLetterCommandQueue) {
      final leased = adapter;
      final deadLetterQueue = adapter as DeadLetterCommandQueue;
      final poison = SubmitTurn(
        commandId: '$prefix:poison',
        threadId: threadId,
        input: 'poison',
      );
      await builder.check('dead-letter retention and replay', () async {
        await adapter.enqueue(poison);
        final claim = await leased.claimNext(
          threadId,
          workerId: '$prefix:poison-worker',
          leaseDuration: const Duration(seconds: 2),
        );
        if (claim == null) throw StateError('poison command was not claimable');
        await deadLetterQueue.deadLetter(claim, reason: 'conformance');
        final records = deadLetterQueue.deadLetters(threadId);
        if (!records.any((record) => record.commandId == poison.commandId)) {
          throw StateError('poison command was not retained in the DLQ');
        }
        if (adapter case final DeadLetterReplayQueue replay) {
          final replayId = '$prefix:poison:replay';
          final replayReceipt = await replay.requeueDeadLetter(
            threadId,
            poison.commandId,
            newCommandId: replayId,
          );
          if (replayReceipt.status != CommandStatus.queued ||
              replayReceipt.commandId != replayId) {
            throw StateError('DLQ replay did not enqueue a new command ID');
          }
          final replayClaim = await leased.claimNext(
            threadId,
            workerId: '$prefix:replay-worker',
            leaseDuration: const Duration(seconds: 2),
          );
          if (replayClaim?.commandId != replayId) {
            throw StateError('replayed command was not claimable');
          }
          await leased.ackClaim(replayClaim!);
          if (deadLetterQueue.deadLetters(threadId).isNotEmpty) {
            throw StateError('replayed DLQ record was not removed');
          }
        }
      });
    }

    return builder.build();
  }

  static Future<HarnessAdapterConformanceReport> toolReceiptAdapter(
    ToolReceiptStore adapter, {
    String prefix = 'adapter-conformance:tool-receipts',
  }) async {
    final builder = _ReportBuilder('tool-receipts<$prefix>');
    final pending = ToolCallReceipt(
      idempotencyKey: '$prefix:key',
      callId: '$prefix:call',
      toolId: 'conformance-tool',
      functionName: 'conformance',
      status: ToolReceiptStatus.pending,
      sideEffectStatus: ToolSideEffectStatus.accepted,
      startedAt: DateTime.now().toUtc(),
    );
    await builder.check('completed receipt replay', () async {
      final first = await adapter.claim(pending);
      if (first.status != ToolReceiptClaimStatus.claimed) {
        throw StateError('fresh tool receipt was not claimed');
      }
      await adapter.saveReceipt(
        pending.copyWith(
          status: ToolReceiptStatus.completed,
          sideEffectStatus: ToolSideEffectStatus.completed,
          completedAt: DateTime.now().toUtc(),
          result: const <String, dynamic>{'ok': true},
        ),
      );
      final replay = await adapter.claim(pending);
      if (replay.status != ToolReceiptClaimStatus.replay) {
        throw StateError('completed tool receipt was not replayable');
      }
    });

    if (adapter case final ToolReceiptReconciliationStore reconciliation) {
      await builder.check('unknown receipt reconciliation', () async {
        final unknownPending = ToolCallReceipt(
          idempotencyKey: '$prefix:unknown',
          callId: '$prefix:unknown-call',
          toolId: pending.toolId,
          functionName: pending.functionName,
          status: ToolReceiptStatus.pending,
          sideEffectStatus: pending.sideEffectStatus,
          startedAt: DateTime.now().toUtc(),
        );
        final unknown = unknownPending.copyWith(
          status: ToolReceiptStatus.unknown,
          sideEffectStatus: ToolSideEffectStatus.unknown,
          completedAt: DateTime.now().toUtc(),
          error: HarnessError(
            code: 'conformance_unknown',
            message: 'injected uncertainty',
            source: 'conformance',
          ),
        );
        final unknownClaim = await adapter.claim(unknownPending);
        if (unknownClaim.status != ToolReceiptClaimStatus.claimed) {
          throw StateError('unknown receipt was not claimable');
        }
        await adapter.saveReceipt(unknown);
        final resolved = await reconciliation.reconcileReceipt(
          '$prefix:unknown',
          status: ToolReceiptStatus.completed,
          sideEffectStatus: ToolSideEffectStatus.completed,
          result: const <String, dynamic>{'reconciled': true},
        );
        if (resolved.status != ToolReceiptStatus.completed ||
            resolved.sideEffectStatus != ToolSideEffectStatus.completed) {
          throw StateError('tool receipt reconciliation did not finalize');
        }
      });
    }

    return builder.build();
  }

  static Future<HarnessAdapterConformanceReport> modelReceiptAdapter(
    ModelCallReceiptStore adapter, {
    String prefix = 'adapter-conformance:model-receipts',
  }) async {
    final builder = _ReportBuilder('model-receipts<$prefix>');
    final pending = ModelCallReceipt(
      idempotencyKey: '$prefix:key',
      requestHash: '$prefix:hash',
      threadId: '$prefix:thread',
      runId: '$prefix:run',
      model: 'conformance-model',
      status: ModelReceiptStatus.pending,
      startedAt: DateTime.now().toUtc(),
    );
    await builder.check('completed receipt replay', () async {
      final first = await adapter.claimModelCall(pending);
      if (first.status != ModelReceiptClaimStatus.claimed) {
        throw StateError('fresh model receipt was not claimed');
      }
      await adapter.saveModelReceipt(
        pending.copyWith(
          status: ModelReceiptStatus.completed,
          completedAt: DateTime.now().toUtc(),
          response: ModelResponse(
            message: AgentMessage(
              role: AgentMessageRole.assistant,
              content: 'conformance',
            ),
            finishReason: ModelFinishReason.stop,
          ),
        ),
      );
      final replay = await adapter.claimModelCall(pending);
      if (replay.status != ModelReceiptClaimStatus.replay) {
        throw StateError('completed model receipt was not replayable');
      }
    });

    if (adapter case final ModelCallReceiptReconciliationStore reconciliation) {
      await builder.check('unknown receipt reconciliation', () async {
        final unknownKey = '$prefix:unknown';
        final unknown = ModelCallReceipt(
          idempotencyKey: unknownKey,
          requestHash: pending.requestHash,
          threadId: pending.threadId,
          turnId: pending.turnId,
          runId: pending.runId,
          stepId: pending.stepId,
          model: pending.model,
          status: ModelReceiptStatus.unknown,
          startedAt: DateTime.now().toUtc(),
          completedAt: DateTime.now().toUtc(),
          error: HarnessError(
            code: 'conformance_unknown',
            message: 'injected uncertainty',
            source: 'conformance',
          ),
        );
        final claim = await adapter.claimModelCall(
          ModelCallReceipt(
            idempotencyKey: unknownKey,
            requestHash: pending.requestHash,
            threadId: pending.threadId,
            turnId: pending.turnId,
            runId: pending.runId,
            stepId: pending.stepId,
            model: pending.model,
            status: ModelReceiptStatus.pending,
            startedAt: DateTime.now().toUtc(),
          ),
        );
        if (claim.status != ModelReceiptClaimStatus.claimed) {
          throw StateError('unknown model receipt was not claimable');
        }
        await adapter.saveModelReceipt(unknown);
        final resolved = await reconciliation.reconcileModelCall(
          unknownKey,
          status: ModelReceiptStatus.completed,
          response: ModelResponse(
            message: AgentMessage(
              role: AgentMessageRole.assistant,
              content: 'reconciled',
            ),
            finishReason: ModelFinishReason.stop,
          ),
        );
        if (resolved.status != ModelReceiptStatus.completed ||
            resolved.response == null) {
          throw StateError('model receipt reconciliation did not finalize');
        }
      });
    }

    return builder.build();
  }
}

final class _ReportBuilder {
  final String adapterName;
  final List<String> _checks = [];
  final List<String> _failures = [];

  _ReportBuilder(this.adapterName);

  Future<void> check(String name, FutureOr<void> Function() action) async {
    _checks.add(name);
    try {
      await action();
    } catch (error) {
      _failures.add('$name: $error');
    }
  }

  HarnessAdapterConformanceReport build() => HarnessAdapterConformanceReport(
    adapterName: adapterName,
    checks: List.unmodifiable(_checks),
    failures: List.unmodifiable(_failures),
  );
}

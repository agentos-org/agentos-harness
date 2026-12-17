import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:opentool_dart/opentool_client.dart';

import '../api/harness_result.dart';
import '../control/execution_control.dart';
import '../control/harness_clock.dart';
import 'tool_catalog.dart';
import 'tool_result.dart';
import 'tool_router.dart';

enum ToolReceiptStatus {
  pending,
  completed,
  failed,
  unknown,
  compensated,
  retryable,
}

extension ToolReceiptStatusWireName on ToolReceiptStatus {
  String get wireName => name;

  static ToolReceiptStatus? tryParse(Object? value) {
    if (value is! String) return null;
    return ToolReceiptStatus.values.cast<ToolReceiptStatus?>().firstWhere(
      (status) => status!.name == value || status.wireName == value,
      orElse: () => null,
    );
  }
}

enum ToolSideEffectStatus {
  notApplicable,
  notStarted,
  accepted,
  completed,
  unknown,
  compensated,
}

extension ToolSideEffectStatusWireName on ToolSideEffectStatus {
  String get wireName => switch (this) {
    ToolSideEffectStatus.notApplicable => 'not_applicable',
    ToolSideEffectStatus.notStarted => 'not_started',
    ToolSideEffectStatus.accepted => 'accepted',
    ToolSideEffectStatus.completed => 'completed',
    ToolSideEffectStatus.unknown => 'unknown',
    ToolSideEffectStatus.compensated => 'compensated',
  };

  static ToolSideEffectStatus? tryParse(Object? value) {
    if (value is! String) return null;
    for (final status in ToolSideEffectStatus.values) {
      if (status.wireName == value || status.name == value) return status;
    }
    return null;
  }
}

/// Durable identity and execution metadata for one tool invocation.
final class ToolCallReceipt {
  final String idempotencyKey;
  final String callId;
  final String toolId;
  final String functionName;
  final String? threadId;
  final String? turnId;
  final String? runId;
  final String? stepId;

  /// Hash of the model-provided arguments, when captured by a newer writer.
  /// Null remains valid for legacy receipts and host-authored reconciliations.
  final String? argumentsHash;
  final ToolReceiptStatus status;
  final ToolSideEffectStatus sideEffectStatus;
  final DateTime startedAt;
  final DateTime? completedAt;
  final Map<String, dynamic>? result;
  final HarnessError? error;
  final String? compensationKey;

  const ToolCallReceipt({
    required this.idempotencyKey,
    required this.callId,
    required this.toolId,
    required this.functionName,
    this.threadId,
    this.turnId,
    this.runId,
    this.stepId,
    this.argumentsHash,
    required this.status,
    required this.sideEffectStatus,
    required this.startedAt,
    this.completedAt,
    this.result,
    this.error,
    this.compensationKey,
  });

  ToolCallReceipt copyWith({
    ToolReceiptStatus? status,
    ToolSideEffectStatus? sideEffectStatus,
    DateTime? completedAt,
    Map<String, dynamic>? result,
    HarnessError? error,
    String? compensationKey,
  }) => ToolCallReceipt(
    idempotencyKey: idempotencyKey,
    callId: callId,
    toolId: toolId,
    functionName: functionName,
    threadId: threadId,
    turnId: turnId,
    runId: runId,
    stepId: stepId,
    argumentsHash: argumentsHash,
    status: status ?? this.status,
    sideEffectStatus: sideEffectStatus ?? this.sideEffectStatus,
    startedAt: startedAt,
    completedAt: completedAt ?? this.completedAt,
    result: result ?? this.result,
    error: error ?? this.error,
    compensationKey: compensationKey ?? this.compensationKey,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'idempotencyKey': idempotencyKey,
    'callId': callId,
    'toolId': toolId,
    'functionName': functionName,
    'threadId': threadId,
    'turnId': turnId,
    'runId': runId,
    'stepId': stepId,
    'argumentsHash': argumentsHash,
    'status': status.wireName,
    'sideEffectStatus': sideEffectStatus.wireName,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'completedAt': completedAt?.toUtc().toIso8601String(),
    'result': result,
    'error': error?.toJson(),
    'compensationKey': compensationKey,
  };

  factory ToolCallReceipt.fromJson(Map<String, Object?> json) {
    final status = ToolReceiptStatusWireName.tryParse(json['status']);
    final sideEffectStatus = ToolSideEffectStatusWireName.tryParse(
      json['sideEffectStatus'],
    );
    if (status == null || sideEffectStatus == null) {
      throw const FormatException('Invalid tool call receipt');
    }
    final resultValue = json['result'];
    final errorValue = json['error'];
    return ToolCallReceipt(
      idempotencyKey: json['idempotencyKey'] as String? ?? '',
      callId: json['callId'] as String? ?? '',
      toolId: json['toolId'] as String? ?? '',
      functionName: json['functionName'] as String? ?? '',
      threadId: json['threadId'] as String?,
      turnId: json['turnId'] as String?,
      runId: json['runId'] as String?,
      stepId: json['stepId'] as String?,
      argumentsHash: json['argumentsHash'] as String?,
      status: status,
      sideEffectStatus: sideEffectStatus,
      startedAt:
          DateTime.tryParse(json['startedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      completedAt: DateTime.tryParse(json['completedAt'] as String? ?? ''),
      result: resultValue is Map
          ? resultValue.map((key, value) => MapEntry(key.toString(), value))
          : null,
      error: errorValue is Map
          ? HarnessError.fromJson(_asObjectMap(errorValue))
          : null,
      compensationKey: json['compensationKey'] as String?,
    );
  }
}

HarnessError toolReceiptReconciliationError(ToolCallReceipt receipt) {
  return HarnessError(
    code: 'tool_receipt_reconciliation_required',
    message:
        'Tool call ${receipt.idempotencyKey} requires reconciliation before '
        'it can be executed again',
    source: 'tool_receipt',
    retryable: false,
    details: <String, Object?>{
      'idempotencyKey': receipt.idempotencyKey,
      'callId': receipt.callId,
      'toolId': receipt.toolId,
      'functionName': receipt.functionName,
      'receiptStatus': receipt.status.wireName,
      'sideEffectStatus': receipt.sideEffectStatus.wireName,
      if (receipt.threadId != null) 'threadId': receipt.threadId,
      if (receipt.turnId != null) 'turnId': receipt.turnId,
      if (receipt.runId != null) 'runId': receipt.runId,
      if (receipt.stepId != null) 'stepId': receipt.stepId,
    },
  );
}

enum ToolReceiptClaimStatus {
  claimed,
  replay,
  reconciliationRequired,
  conflict,
}

final class ToolReceiptClaim {
  final ToolReceiptClaimStatus status;
  final ToolCallReceipt receipt;

  const ToolReceiptClaim({required this.status, required this.receipt});
}

/// Store contract for the Harness-side idempotency fence.
///
/// Implementations must make [claim] atomic for a given key. A pending or
/// unknown receipt is deliberately not re-executed automatically: the host
/// must reconcile it or explicitly compensate it before deciding what to do.
abstract interface class ToolReceiptStore {
  Future<ToolReceiptClaim> claim(ToolCallReceipt pending);

  Future<ToolCallReceipt?> loadReceipt(String idempotencyKey);

  Future<void> saveReceipt(ToolCallReceipt receipt);
}

/// Optional query and retention port for Harness receipt maintenance.
abstract interface class ToolReceiptMaintenanceStore {
  Future<List<ToolCallReceipt>> listReceipts({
    String? runId,
    Set<ToolReceiptStatus> statuses,
  });

  Future<int> purgeReceipts({required DateTime before, String? runId});
}

/// Optional durable reconciliation port for a host that can inspect an
/// external provider and decide the final state of an unknown invocation.
///
/// This is separate from [ToolReceiptStore] so existing adapters do not need
/// to implement a potentially destructive operation. Implementations must
/// apply the transition atomically and must never turn a completed receipt
/// back into a failure or a second execution.
abstract interface class ToolReceiptReconciliationStore {
  Future<ToolCallReceipt> reconcileReceipt(
    String idempotencyKey, {
    required ToolReceiptStatus status,
    required ToolSideEffectStatus sideEffectStatus,
    Map<String, dynamic>? result,
    HarnessError? error,
    String? compensationKey,
  });
}

final class ToolReceiptReconciliationException implements Exception {
  final String message;

  const ToolReceiptReconciliationException(this.message);

  @override
  String toString() => message;
}

final class ToolProviderCapabilityException implements Exception {
  final String message;

  const ToolProviderCapabilityException(this.message);

  @override
  String toString() => message;
}

final class InMemoryToolReceiptStore
    implements
        ToolReceiptStore,
        ToolReceiptReconciliationStore,
        ToolReceiptMaintenanceStore {
  final Map<String, ToolCallReceipt> _receipts = {};

  @override
  Future<ToolReceiptClaim> claim(ToolCallReceipt pending) async {
    final existing = _receipts[pending.idempotencyKey];
    if (existing == null) {
      _receipts[pending.idempotencyKey] = pending;
      return ToolReceiptClaim(
        status: ToolReceiptClaimStatus.claimed,
        receipt: pending,
      );
    }
    if (!_sameInvocation(existing, pending)) {
      return ToolReceiptClaim(
        status: ToolReceiptClaimStatus.conflict,
        receipt: existing,
      );
    }
    if (existing.status == ToolReceiptStatus.completed &&
        existing.result != null) {
      return ToolReceiptClaim(
        status: ToolReceiptClaimStatus.replay,
        receipt: existing,
      );
    }
    if (existing.status == ToolReceiptStatus.retryable) {
      _receipts[pending.idempotencyKey] = pending;
      return ToolReceiptClaim(
        status: ToolReceiptClaimStatus.claimed,
        receipt: pending,
      );
    }
    return ToolReceiptClaim(
      status: ToolReceiptClaimStatus.reconciliationRequired,
      receipt: existing,
    );
  }

  @override
  Future<ToolCallReceipt?> loadReceipt(String idempotencyKey) async {
    return _receipts[idempotencyKey];
  }

  @override
  Future<List<ToolCallReceipt>> listReceipts({
    String? runId,
    Set<ToolReceiptStatus> statuses = const {},
  }) async {
    final values =
        _receipts.values
            .where((receipt) => runId == null || receipt.runId == runId)
            .where(
              (receipt) =>
                  statuses.isEmpty || statuses.contains(receipt.status),
            )
            .toList()
          ..sort((left, right) => left.startedAt.compareTo(right.startedAt));
    return List.unmodifiable(values);
  }

  @override
  Future<int> purgeReceipts({required DateTime before, String? runId}) async {
    final cutoff = before.toUtc();
    final keys = _receipts.entries
        .where(
          (entry) =>
              entry.value.startedAt.isBefore(cutoff) &&
              (runId == null || entry.value.runId == runId),
        )
        .map((entry) => entry.key)
        .toList(growable: false);
    for (final key in keys) {
      _receipts.remove(key);
    }
    return keys.length;
  }

  @override
  Future<void> saveReceipt(ToolCallReceipt receipt) async {
    final existing = _receipts[receipt.idempotencyKey];
    // Never let a late failure overwrite a completed receipt.
    if (existing?.status == ToolReceiptStatus.completed &&
        receipt.status != ToolReceiptStatus.compensated) {
      return;
    }
    _receipts[receipt.idempotencyKey] = receipt;
  }

  @override
  Future<ToolCallReceipt> reconcileReceipt(
    String idempotencyKey, {
    required ToolReceiptStatus status,
    required ToolSideEffectStatus sideEffectStatus,
    Map<String, dynamic>? result,
    HarnessError? error,
    String? compensationKey,
  }) async {
    final existing = _receipts[idempotencyKey];
    if (existing == null) {
      throw ToolReceiptReconciliationException(
        'Unknown tool receipt: $idempotencyKey',
      );
    }
    final reconciled = reconcileToolReceiptState(
      existing,
      status: status,
      sideEffectStatus: sideEffectStatus,
      result: result,
      error: error,
      compensationKey: compensationKey,
    );
    _receipts[idempotencyKey] = reconciled;
    return reconciled;
  }
}

/// Raised when retrying a call could duplicate an external side effect.
final class ToolReceiptReconciliationRequired implements Exception {
  final ToolCallReceipt receipt;

  const ToolReceiptReconciliationRequired(this.receipt);

  @override
  String toString() =>
      'Tool call ${receipt.idempotencyKey} requires reconciliation before '
      'it can be executed again';
}

/// Adds a durable idempotency fence and explicit side-effect status handling
/// around a legacy or context-aware [ToolRouter].
final class ToolExecutionCoordinator
    implements
        ToolRouter,
        ContextualToolRouter,
        FencedToolRouter,
        CancellableToolRouter,
        WorkspaceToolApproval {
  final ToolRouter delegate;
  final void Function(ToolRoute, ToolExecutionContext)? validateScope;
  final ToolReceiptStore? store;
  final bool requireProviderIdempotency;
  final bool requireProviderFencing;
  final HarnessClock clock;
  final Future<Set<String>> Function()? disabledToolIdsProvider;

  const ToolExecutionCoordinator(
    this.delegate, {
    this.store,
    this.validateScope,
    this.requireProviderIdempotency = false,
    this.requireProviderFencing = false,
    this.clock = const SystemHarnessClock(),
    this.disabledToolIdsProvider,
  });

  @override
  Future<WorkspaceFileAccess?> workspaceApproval(
    ToolRoute route,
    FunctionCall call,
    ToolExecutionContext context,
  ) async {
    final router = delegate;
    if (router is WorkspaceToolApproval) {
      return (router as WorkspaceToolApproval).workspaceApproval(
        route,
        call,
        context,
      );
    }
    return null;
  }

  @override
  bool get supportsProviderFencing =>
      delegate is FencedToolRouter &&
      (delegate as FencedToolRouter).supportsProviderFencing;

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) {
    return executeReliable(
      route,
      functionCall,
      context: ToolExecutionContext(
        idempotencyKey: functionCall.id,
        callId: functionCall.id,
        sideEffect: route.sideEffect,
      ),
    );
  }

  @override
  Future<ToolReturn> executeWithContext(
    ToolRoute route,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  }) {
    return executeReliable(route, functionCall, context: context);
  }

  Future<ToolReturn> executeReliable(
    ToolRoute route,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
    Duration? timeout,
    ExecutionControl? control,
    HarnessClock? deadlineClock,
  }) async {
    validateScope?.call(route, context);
    final disabledToolIds =
        await disabledToolIdsProvider?.call() ?? const <String>{};
    if (disabledToolIds.contains(route.toolId) ||
        (route.preferenceId != null &&
            disabledToolIds.contains(route.preferenceId))) {
      throw StateError(
        'Tool ${route.functionName} was disabled before execution',
      );
    }
    if (context.sideEffect && requireProviderIdempotency) {
      final capable = delegate is IdempotentToolRouter
          ? delegate as IdempotentToolRouter
          : null;
      if (capable == null || !capable.supportsProviderIdempotency) {
        throw ToolProviderCapabilityException(
          'Side-effecting tool ${route.functionName} requires provider '
          'idempotency support',
        );
      }
    }
    if (context.sideEffect && requireProviderFencing) {
      if (context.runLeaseId == null || !supportsProviderFencing) {
        throw ToolProviderCapabilityException(
          'Side-effecting tool ${route.functionName} requires provider '
          'lease fencing support and an active Run lease token',
        );
      }
    }
    final pending = ToolCallReceipt(
      idempotencyKey: context.idempotencyKey,
      callId: context.callId,
      toolId: route.toolId,
      functionName: route.functionName,
      threadId: context.threadId,
      turnId: context.turnId,
      runId: context.runId,
      stepId: context.stepId,
      argumentsHash: toolCallArgumentsFingerprint(
        context.preparedWorkspaceCall ?? functionCall,
      ),
      status: ToolReceiptStatus.pending,
      sideEffectStatus: context.sideEffect
          ? ToolSideEffectStatus.accepted
          : ToolSideEffectStatus.notApplicable,
      startedAt: DateTime.now().toUtc(),
    );
    final receiptStore = store;
    if (receiptStore != null) {
      final claim = await receiptStore.claim(pending);
      switch (claim.status) {
        case ToolReceiptClaimStatus.claimed:
          break;
        case ToolReceiptClaimStatus.replay:
          final result = claim.receipt.result;
          if (result == null) {
            throw ToolReceiptReconciliationRequired(claim.receipt);
          }
          return ToolReturn(
            id: functionCall.id,
            result: Map<String, dynamic>.from(result),
          );
        case ToolReceiptClaimStatus.reconciliationRequired:
        case ToolReceiptClaimStatus.conflict:
          throw ToolReceiptReconciliationRequired(claim.receipt);
      }
    }

    final activeClock = deadlineClock ?? clock;
    var deadline = context.deadline;
    if (timeout != null) {
      final requestedDeadline = activeClock.now.add(timeout);
      if (deadline == null || requestedDeadline.isBefore(deadline)) {
        deadline = requestedDeadline;
      }
    }
    final cancellation = ToolCancellationToken();
    var acceptingProgress = true;
    void cancelActive() {
      if (acceptingProgress) cancellation.cancel();
    }

    context.cancellation?.whenCancelled.then((_) => cancelActive());
    final controlSubscription = control?.signals.listen((signal) {
      if (signal == ExecutionSignal.cancel) cancelActive();
    });
    if (context.cancellation?.isCancelled == true ||
        control?.cancelRequested == true) {
      cancellation.cancel();
    }
    final executionContext = context.withExecution(
      deadline: deadline,
      cancellation: cancellation,
      onProgress: (progress) async {
        if (!acceptingProgress || cancellation.isCancelled) return;
        await context.reportProgress(progress);
      },
    );
    try {
      validateScope?.call(route, context);
      control?.throwIfInterrupted();
      cancellation.throwIfCancelled();
      context.validateAuthorization?.call();
      final remaining = deadline?.difference(activeClock.now);
      if (remaining != null && remaining <= Duration.zero) {
        throw const ExecutionTimedOut('tool');
      }
      final operation = _delegateExecute(route, functionCall, executionContext);
      final raced = Future.any<ToolReturn>([
        operation,
        cancellation.whenCancelled.then<ToolReturn>(
          (_) => throw const ExecutionCancelled(),
        ),
      ]);
      final returned = remaining == null
          ? await raced
          : await Future.any<ToolReturn>(<Future<ToolReturn>>[
              raced,
              activeClock.delay(remaining).then<ToolReturn>((_) {
                // This deadline belongs to one call, not the shared Run.
                // Future.any retains this callback even after a fast tool
                // has completed; mutating Run control here would cancel a
                // later model request when that old deadline fires.
                throw const ExecutionTimedOut('tool');
              }),
            ]);
      ToolResultFailure.check(returned.result);
      final completed = pending.copyWith(
        status: ToolReceiptStatus.completed,
        sideEffectStatus: context.sideEffect
            ? ToolSideEffectStatus.completed
            : ToolSideEffectStatus.notApplicable,
        completedAt: DateTime.now().toUtc(),
        result: Map<String, dynamic>.from(returned.result),
      );
      await receiptStore?.saveReceipt(completed);
      control?.throwIfInterrupted();
      return returned;
    } on ExecutionCancelled catch (error) {
      cancellation.cancel();
      await _cancelDelegate(route, functionCall);
      await receiptStore?.saveReceipt(
        pending.copyWith(
          status: ToolReceiptStatus.unknown,
          sideEffectStatus: context.sideEffect
              ? ToolSideEffectStatus.unknown
              : ToolSideEffectStatus.notStarted,
          completedAt: DateTime.now().toUtc(),
          error: HarnessError(
            code: 'tool_cancelled',
            message: error.toString(),
            source: 'execution_control',
          ),
        ),
      );
      rethrow;
    } on ExecutionTimedOut catch (error) {
      cancellation.cancel();
      await _cancelDelegate(route, functionCall);
      await receiptStore?.saveReceipt(
        pending.copyWith(
          status: ToolReceiptStatus.unknown,
          sideEffectStatus: context.sideEffect
              ? ToolSideEffectStatus.unknown
              : ToolSideEffectStatus.notStarted,
          completedAt: DateTime.now().toUtc(),
          error: HarnessError(
            code: 'tool_timeout',
            message: error.toString(),
            source: 'tool_runtime',
            retryable: true,
          ),
        ),
      );
      rethrow;
    } on ExecutionSteered {
      await receiptStore?.saveReceipt(
        pending.copyWith(
          status: ToolReceiptStatus.failed,
          sideEffectStatus: ToolSideEffectStatus.notStarted,
          completedAt: activeClock.now,
          error: HarnessError(
            code: 'tool_superseded_by_steering',
            message: 'A new instruction superseded this call before dispatch',
            source: 'execution_control',
          ),
        ),
      );
      rethrow;
    } catch (error, stackTrace) {
      if (control?.cancelRequested == true || cancellation.isCancelled) {
        await _cancelDelegate(route, functionCall);
        await receiptStore?.saveReceipt(
          pending.copyWith(
            status: ToolReceiptStatus.unknown,
            sideEffectStatus: context.sideEffect
                ? ToolSideEffectStatus.unknown
                : ToolSideEffectStatus.notStarted,
            completedAt: DateTime.now().toUtc(),
            error: HarnessError(
              code: 'tool_cancelled',
              message: 'Tool cancellation was requested after the call started',
              source: 'execution_control',
            ),
          ),
        );
        throw const ExecutionCancelled();
      }
      await receiptStore?.saveReceipt(
        pending.copyWith(
          status: ToolReceiptStatus.failed,
          sideEffectStatus: context.sideEffect
              ? ToolSideEffectStatus.unknown
              : ToolSideEffectStatus.notStarted,
          completedAt: DateTime.now().toUtc(),
          result: error is ToolResultFailure
              ? Map<String, dynamic>.from(
                  error.error.details['response'] as Map,
                )
              : null,
          error: error is ToolResultFailure
              ? error.error
              : HarnessError(
                  code: 'tool_call_failed',
                  message: error.toString(),
                  source: 'tool_runtime',
                  retryable: !context.sideEffect,
                ),
        ),
      );
      Error.throwWithStackTrace(error, stackTrace);
    } finally {
      acceptingProgress = false;
      await controlSubscription?.cancel();
    }
  }

  Future<ToolCallReceipt> compensateReceipt(
    ToolRoute route,
    FunctionCall functionCall, {
    required ToolCallReceipt receipt,
    required String compensationKey,
  }) async {
    if (compensationKey.trim().isEmpty) {
      throw ArgumentError.value(
        compensationKey,
        'compensationKey',
        'must not be empty',
      );
    }
    final compensatable = delegate;
    if (compensatable is! CompensatableToolRouter) {
      throw StateError(
        'The configured ToolRouter does not support compensation',
      );
    }
    await (compensatable as CompensatableToolRouter).compensate(
      route,
      functionCall,
      idempotencyKey: receipt.idempotencyKey,
      compensationKey: compensationKey,
    );
    final compensated = receipt.copyWith(
      status: ToolReceiptStatus.compensated,
      sideEffectStatus: ToolSideEffectStatus.compensated,
      completedAt: DateTime.now().toUtc(),
      compensationKey: compensationKey,
    );
    await store?.saveReceipt(compensated);
    return compensated;
  }

  /// Applies a host-owned final decision to a pending or unknown receipt.
  /// The operation is intentionally explicit; it never calls the tool.
  Future<ToolCallReceipt> reconcileReceipt(
    String idempotencyKey, {
    required ToolReceiptStatus status,
    required ToolSideEffectStatus sideEffectStatus,
    Map<String, dynamic>? result,
    HarnessError? error,
    String? compensationKey,
  }) async {
    final receiptStore = store;
    if (receiptStore is! ToolReceiptReconciliationStore) {
      throw StateError(
        'The configured ToolReceiptStore does not support reconciliation',
      );
    }
    return (receiptStore as ToolReceiptReconciliationStore).reconcileReceipt(
      idempotencyKey,
      status: status,
      sideEffectStatus: sideEffectStatus,
      result: result,
      error: error,
      compensationKey: compensationKey,
    );
  }

  @override
  Future<void> cancel(ToolRoute route, FunctionCall functionCall) {
    return _cancelDelegate(route, functionCall);
  }

  Future<ToolReturn> _delegateExecute(
    ToolRoute route,
    FunctionCall functionCall,
    ToolExecutionContext context,
  ) {
    final contextual = delegate;
    if (contextual is ContextualToolRouter) {
      return (contextual as ContextualToolRouter).executeWithContext(
        route,
        functionCall,
        context: context,
      );
    }
    return delegate.execute(route, functionCall);
  }

  Future<void> _cancelDelegate(
    ToolRoute route,
    FunctionCall functionCall,
  ) async {
    final cancellable = delegate;
    if (cancellable is CancellableToolRouter) {
      try {
        await (cancellable as CancellableToolRouter)
            .cancel(route, functionCall)
            .timeout(const Duration(seconds: 2), onTimeout: () {});
      } catch (_) {
        // Cancellation is best effort; the receipt remains the source of truth.
      }
    }
  }
}

bool _sameInvocation(ToolCallReceipt left, ToolCallReceipt right) =>
    left.callId == right.callId &&
    left.toolId == right.toolId &&
    left.functionName == right.functionName &&
    (left.argumentsHash == null ||
        right.argumentsHash == null ||
        left.argumentsHash == right.argumentsHash);

/// Stable hash for the JSON arguments sent to a tool.
String toolCallArgumentsFingerprint(FunctionCall functionCall) {
  return sha256
      .convert(utf8.encode(jsonEncode(_canonicalize(functionCall.arguments))))
      .toString();
}

/// Applies and validates one host-owned receipt transition without invoking a
/// tool. Storage adapters should call this while holding their receipt lock.
ToolCallReceipt reconcileToolReceiptState(
  ToolCallReceipt existing, {
  required ToolReceiptStatus status,
  required ToolSideEffectStatus sideEffectStatus,
  Map<String, dynamic>? result,
  HarnessError? error,
  String? compensationKey,
}) {
  if (status == ToolReceiptStatus.pending) {
    throw const ToolReceiptReconciliationException(
      'A reconciliation cannot move a receipt back to pending',
    );
  }
  if (status == ToolReceiptStatus.retryable) {
    if (sideEffectStatus != ToolSideEffectStatus.notStarted &&
        sideEffectStatus != ToolSideEffectStatus.notApplicable) {
      throw const ToolReceiptReconciliationException(
        'A retryable receipt must prove that no side effect started',
      );
    }
    if (error?.retryable != true) {
      throw const ToolReceiptReconciliationException(
        'A retryable receipt requires an explicitly retryable error',
      );
    }
  }
  if (status == ToolReceiptStatus.completed && result == null) {
    throw const ToolReceiptReconciliationException(
      'A completed reconciliation requires the provider result',
    );
  }
  if (status == ToolReceiptStatus.failed && error == null) {
    throw const ToolReceiptReconciliationException(
      'A failed reconciliation requires an error',
    );
  }
  if (status == ToolReceiptStatus.unknown && error == null) {
    throw const ToolReceiptReconciliationException(
      'An unknown reconciliation requires an error',
    );
  }
  if (status == ToolReceiptStatus.compensated &&
      (compensationKey == null || compensationKey.trim().isEmpty)) {
    throw const ToolReceiptReconciliationException(
      'A compensated reconciliation requires compensationKey',
    );
  }
  if (existing.status == ToolReceiptStatus.completed &&
      status != ToolReceiptStatus.compensated) {
    throw const ToolReceiptReconciliationException(
      'A completed receipt cannot be overwritten by reconciliation',
    );
  }
  if (existing.status == ToolReceiptStatus.compensated &&
      status != ToolReceiptStatus.compensated) {
    throw const ToolReceiptReconciliationException(
      'A compensated receipt cannot be overwritten by reconciliation',
    );
  }
  if (existing.status == status &&
      existing.sideEffectStatus == sideEffectStatus &&
      (result == null || _mapsEqual(existing.result, result)) &&
      (compensationKey == null ||
          existing.compensationKey == compensationKey)) {
    return existing;
  }
  return ToolCallReceipt(
    idempotencyKey: existing.idempotencyKey,
    callId: existing.callId,
    toolId: existing.toolId,
    functionName: existing.functionName,
    argumentsHash: existing.argumentsHash,
    status: status,
    sideEffectStatus: sideEffectStatus,
    startedAt: existing.startedAt,
    completedAt: DateTime.now().toUtc(),
    result: result,
    error: error,
    compensationKey: compensationKey,
  );
}

Object? _canonicalize(Object? value) {
  if (value is Map) {
    final entries =
        value.entries
            .map(
              (entry) =>
                  MapEntry(entry.key.toString(), _canonicalize(entry.value)),
            )
            .toList()
          ..sort((left, right) => left.key.compareTo(right.key));
    return <String, Object?>{
      for (final entry in entries) entry.key: entry.value,
    };
  }
  if (value is Iterable) {
    return value.map(_canonicalize).toList(growable: false);
  }
  return value;
}

bool _mapsEqual(Map<String, dynamic>? left, Map<String, dynamic> right) {
  if (left == null || left.length != right.length) return false;
  for (final entry in right.entries) {
    if (!left.containsKey(entry.key) || left[entry.key] != entry.value) {
      return false;
    }
  }
  return true;
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import '../api/harness_result.dart';
import '../control/execution_control.dart';
import '../control/harness_clock.dart';
import '../events/harness_event.dart';
import 'model_executor.dart';
import 'model_rate.dart';
import 'model_selection.dart';

enum ModelReceiptStatus { pending, completed, unknown, failed, retryable }

extension ModelReceiptStatusWireName on ModelReceiptStatus {
  String get wireName => name;

  static ModelReceiptStatus? tryParse(Object? value) {
    if (value is! String) return null;
    for (final status in ModelReceiptStatus.values) {
      if (status.name == value || status.wireName == value) return status;
    }
    return null;
  }
}

/// Durable identity and response metadata for one model request.
final class ModelCallReceipt {
  final String idempotencyKey;
  final String requestHash;
  final String? threadId;
  final String? turnId;
  final String? runId;
  final String? stepId;
  final String model;
  final ModelReceiptStatus status;
  final DateTime startedAt;
  final DateTime? completedAt;
  final ModelResponse? response;
  final HarnessError? error;

  const ModelCallReceipt({
    required this.idempotencyKey,
    required this.requestHash,
    required this.model,
    required this.status,
    required this.startedAt,
    this.threadId,
    this.turnId,
    this.runId,
    this.stepId,
    this.completedAt,
    this.response,
    this.error,
  });

  ModelCallReceipt copyWith({
    ModelReceiptStatus? status,
    DateTime? completedAt,
    ModelResponse? response,
    HarnessError? error,
  }) => ModelCallReceipt(
    idempotencyKey: idempotencyKey,
    requestHash: requestHash,
    threadId: threadId,
    turnId: turnId,
    runId: runId,
    stepId: stepId,
    model: model,
    status: status ?? this.status,
    startedAt: startedAt,
    completedAt: completedAt ?? this.completedAt,
    response: response ?? this.response,
    error: error ?? this.error,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'idempotencyKey': idempotencyKey,
    'requestHash': requestHash,
    'threadId': threadId,
    'turnId': turnId,
    'runId': runId,
    'stepId': stepId,
    'model': model,
    'status': status.wireName,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'completedAt': completedAt?.toUtc().toIso8601String(),
    'response': response?.toJson(),
    'error': error?.toJson(),
  };

  factory ModelCallReceipt.fromJson(Map<String, Object?> json) {
    final status = ModelReceiptStatusWireName.tryParse(json['status']);
    if (status == null) {
      throw const FormatException('Invalid model call receipt status');
    }
    final responseValue = json['response'];
    final errorValue = json['error'];
    return ModelCallReceipt(
      idempotencyKey: json['idempotencyKey'] as String? ?? '',
      requestHash: json['requestHash'] as String? ?? '',
      threadId: json['threadId'] as String?,
      turnId: json['turnId'] as String?,
      runId: json['runId'] as String?,
      stepId: json['stepId'] as String?,
      model: json['model'] as String? ?? '',
      status: status,
      startedAt:
          DateTime.tryParse(json['startedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      completedAt: DateTime.tryParse(json['completedAt'] as String? ?? ''),
      response: responseValue is Map
          ? ModelResponse.fromJson(_asObjectMap(responseValue))
          : null,
      error: errorValue is Map
          ? HarnessError.fromJson(_asObjectMap(errorValue))
          : null,
    );
  }
}

HarnessError modelReceiptReconciliationError(ModelCallReceipt receipt) {
  return HarnessError(
    code: 'model_receipt_reconciliation_required',
    message:
        'Model call ${receipt.idempotencyKey} requires reconciliation before '
        'it can be executed again',
    source: 'model_receipt',
    retryable: false,
    details: <String, Object?>{
      'idempotencyKey': receipt.idempotencyKey,
      'receiptStatus': receipt.status.wireName,
      'model': receipt.model,
      if (receipt.threadId != null) 'threadId': receipt.threadId,
      if (receipt.turnId != null) 'turnId': receipt.turnId,
      if (receipt.runId != null) 'runId': receipt.runId,
      if (receipt.stepId != null) 'stepId': receipt.stepId,
    },
  );
}

enum ModelReceiptClaimStatus {
  claimed,
  replay,
  reconciliationRequired,
  conflict,
}

final class ModelReceiptClaim {
  final ModelReceiptClaimStatus status;
  final ModelCallReceipt receipt;

  const ModelReceiptClaim({required this.status, required this.receipt});
}

/// Harness-side durable fence for model calls. It prevents an ambiguous
/// request from being sent again after recovery; it cannot make a Provider
/// idempotent when the Provider does not support request replay.
abstract interface class ModelCallReceiptStore {
  Future<ModelReceiptClaim> claimModelCall(ModelCallReceipt pending);

  Future<ModelCallReceipt?> loadModelReceipt(String idempotencyKey);

  Future<void> saveModelReceipt(ModelCallReceipt receipt);
}

/// Optional query and retention port for Harness model-receipt maintenance.
abstract interface class ModelCallReceiptMaintenanceStore {
  Future<List<ModelCallReceipt>> listModelReceipts({
    String? runId,
    Set<ModelReceiptStatus> statuses,
  });

  Future<int> purgeModelReceipts({required DateTime before, String? runId});
}

abstract interface class ModelCallReceiptReconciliationStore {
  Future<ModelCallReceipt> reconcileModelCall(
    String idempotencyKey, {
    required ModelReceiptStatus status,
    ModelResponse? response,
    HarnessError? error,
  });
}

final class ModelReceiptReconciliationException implements Exception {
  final String message;

  const ModelReceiptReconciliationException(this.message);

  @override
  String toString() => message;
}

final class ModelReceiptReconciliationRequired implements Exception {
  final ModelCallReceipt receipt;

  const ModelReceiptReconciliationRequired(this.receipt);

  @override
  String toString() =>
      'Model call ${receipt.idempotencyKey} requires reconciliation before '
      'it can be executed again';
}

final class ModelProviderReceiptCapabilityException implements Exception {
  final String message;

  const ModelProviderReceiptCapabilityException(this.message);

  @override
  String toString() => message;
}

/// Marker thrown by a model adapter when it can prove that a failed request
/// was not accepted by the provider and is therefore safe to retry.
///
/// A timeout, cancellation, or an ordinary transport exception is never
/// treated as safe automatically: it remains an unknown receipt and requires
/// reconciliation. Adapters should use this type only for a pre-send failure
/// or an equivalent provider-level idempotency guarantee.
final class ModelRetryableException implements Exception {
  final HarnessError error;

  ModelRetryableException(this.error) {
    if (!error.retryable) {
      throw ArgumentError.value(
        error,
        'error',
        'Model retry errors must be explicitly retryable',
      );
    }
  }

  @override
  String toString() => '${error.code}: ${error.message}';
}

typedef ModelRetryClassifier = bool Function(Object error);

bool _defaultModelRetryClassifier(Object error) =>
    error is ModelRetryableException && error.error.retryable;

/// Bounded retry policy for explicitly safe model failures.
///
/// The classifier is an adapter boundary: if it returns `true`, the adapter
/// is asserting that the provider did not accept the request (or that the
/// stable provider idempotency key makes another send safe). It must never
/// classify an ambiguous timeout or cancellation as retryable.
final class ModelRetryPolicy {
  final int maxAttempts;
  final Duration initialDelay;
  final Duration maxDelay;
  final double multiplier;
  final double jitterRatio;
  final ModelRetryClassifier classifier;
  final HarnessClock clock;

  const ModelRetryPolicy({
    this.maxAttempts = 1,
    this.initialDelay = Duration.zero,
    this.maxDelay = const Duration(seconds: 5),
    this.multiplier = 2,
    this.jitterRatio = 0,
    this.classifier = _defaultModelRetryClassifier,
    this.clock = const SystemHarnessClock(),
  });

  List<String> validate() {
    final errors = <String>[];
    if (maxAttempts <= 0) errors.add('maxAttempts must be greater than zero');
    if (initialDelay < Duration.zero) {
      errors.add('initialDelay must not be negative');
    }
    if (maxDelay < initialDelay) {
      errors.add('maxDelay must be at least initialDelay');
    }
    if (multiplier < 1) errors.add('multiplier must be at least 1');
    if (jitterRatio < 0 || jitterRatio > 1) {
      errors.add('jitterRatio must be in the range [0, 1]');
    }
    return List.unmodifiable(errors);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'maxAttempts': maxAttempts,
    'initialDelayMs': initialDelay.inMilliseconds,
    'maxDelayMs': maxDelay.inMilliseconds,
    'multiplier': multiplier,
    'jitterRatio': jitterRatio,
    'classifier': classifier.runtimeType.toString(),
  };

  bool shouldRetry(Object error, int attempt) =>
      attempt < maxAttempts && classifier(error);

  Duration delayFor(int attempt) {
    if (attempt <= 0 || initialDelay <= Duration.zero) {
      return Duration.zero;
    }
    final exponent = math.pow(multiplier, attempt - 1).toDouble();
    final uncapped = initialDelay.inMicroseconds * exponent;
    final capped = math.min(uncapped, maxDelay.inMicroseconds.toDouble());
    final jitter = jitterRatio == 0
        ? 1.0
        : 1 - jitterRatio + math.Random().nextDouble() * jitterRatio * 2;
    final micros = (capped * jitter).round();
    return Duration(microseconds: micros.clamp(0, maxDelay.inMicroseconds));
  }

  Future<void> waitBeforeRetry(int attempt, {ExecutionControl? control}) async {
    final delay = delayFor(attempt);
    if (delay <= Duration.zero) {
      control?.throwIfInterrupted();
      return;
    }
    await clock.delay(delay);
    control?.throwIfInterrupted();
  }
}

/// Adds a durable model-response fence around a [ModelExecutor].
final class ModelExecutionCoordinator
    implements ModelExecutor, FencedModelExecutor, CancellableModelExecutor {
  final ModelExecutor delegate;
  final ModelCallReceiptStore? store;
  final bool requireReceipt;
  final ModelRetryPolicy retryPolicy;
  final ModelFailoverHandler? onFailure;
  final ModelRateController? rateController;

  const ModelExecutionCoordinator(
    this.delegate, {
    this.store,
    this.requireReceipt = false,
    this.retryPolicy = const ModelRetryPolicy(),
    this.onFailure,
    this.rateController,
  });

  bool get supportsProviderFencing => delegate is FencedModelExecutor;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) => _complete(request, events: events);

  @override
  Future<ModelResponse> completeFenced(
    ModelRequest request, {
    required AgentEventSink events,
    required String runLeaseId,
  }) {
    final fenced = delegate;
    if (fenced is! FencedModelExecutor) {
      throw const ModelProviderCapabilityException(
        'Provider fencing is required but the model adapter does not expose '
        'FencedModelExecutor',
      );
    }
    return _complete(
      request,
      events: events,
      runLeaseId: runLeaseId,
      fenced: true,
    );
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    final cancellable = delegate;
    if (cancellable is CancellableModelExecutor) {
      await (cancellable as CancellableModelExecutor).cancel(request);
    }
  }

  Future<ModelResponse> _complete(
    ModelRequest request, {
    required AgentEventSink events,
    String? runLeaseId,
    bool fenced = false,
  }) async {
    final receiptStore = store;
    if (requireReceipt && receiptStore == null) {
      throw const ModelProviderReceiptCapabilityException(
        'A ModelCallReceiptStore is required for reliable model execution',
      );
    }
    var currentRequest = request;
    ModelCallReceipt pendingFor(ModelRequest value) {
      final key = value.idempotencyKey ?? modelRequestFingerprint(value);
      return ModelCallReceipt(
        idempotencyKey: key,
        requestHash: modelRequestFingerprint(value),
        threadId: value.threadId,
        turnId: value.turnId,
        runId: value.runId,
        stepId: value.stepId,
        model: value.llmConfig.model,
        status: ModelReceiptStatus.pending,
        startedAt: DateTime.now().toUtc(),
      );
    }

    var pending = pendingFor(currentRequest);
    var attempt = 1;
    while (true) {
      if (receiptStore != null) {
        final claim = await receiptStore.claimModelCall(pending);
        switch (claim.status) {
          case ModelReceiptClaimStatus.claimed:
            break;
          case ModelReceiptClaimStatus.replay:
            final response = claim.receipt.response;
            if (response == null) {
              throw ModelReceiptReconciliationRequired(claim.receipt);
            }
            return response.copyWith(replayed: true);
          case ModelReceiptClaimStatus.conflict:
            final previous = claim.receipt;
            final response = previous.response;
            // A vision tool call has one approval and one model receipt.
            // Changed inputs must not turn a replay into another inspection.
            if (currentRequest.routingBindingKey != 'vision' &&
                previous.status == ModelReceiptStatus.completed &&
                response?.finishReason == ModelFinishReason.length &&
                response!.functionCalls.isEmpty &&
                response.toolCalls.isEmpty) {
              // Old checkpoints can retain the pre-retry key after truncation.
              // Preserve that completed receipt and identify the new input.
              currentRequest = currentRequest.copyWith(
                idempotencyKey:
                    '${previous.idempotencyKey}:output-limit-recovery:${pending.requestHash}',
              );
              pending = pendingFor(currentRequest);
              continue;
            }
            throw ModelReceiptReconciliationRequired(previous);
          case ModelReceiptClaimStatus.reconciliationRequired:
            throw ModelReceiptReconciliationRequired(claim.receipt);
        }
      }

      DateTime? providerStartedAt;
      try {
        currentRequest.timing?.enqueue();
        await rateController?.acquire(currentRequest);
        // An acquired slot must be released even if cancellation won the
        // race with acquire(). The catch paths use this timestamp to do so.
        providerStartedAt = DateTime.now().toUtc();
        currentRequest.control?.throwIfInterrupted();
        currentRequest.timing?.dispatch();
        final response = fenced
            ? await (delegate as FencedModelExecutor).completeFenced(
                currentRequest,
                events: events,
                runLeaseId: runLeaseId!,
              )
            : await delegate.complete(currentRequest, events: events);
        // A non-cooperative provider can finish after the call timed out.
        // Never publish its answer as a completed, replayable receipt.
        currentRequest.control?.throwIfCancelled();
        validateModelUsageOrThrow(response.usage);
        rateController?.record(
          currentRequest,
          startedAt: providerStartedAt,
          response: response,
        );
        // Persistence failures after record() must not release a second slot.
        providerStartedAt = null;
        await receiptStore?.saveModelReceipt(
          pending.copyWith(
            status: ModelReceiptStatus.completed,
            completedAt: DateTime.now().toUtc(),
            response: response,
          ),
        );
        return response;
      } on ExecutionCancelled catch (error) {
        if (providerStartedAt != null) {
          rateController?.record(
            currentRequest,
            startedAt: providerStartedAt,
            error: error,
          );
        }
        await _saveUnknown(receiptStore, pending, error);
        rethrow;
      } on ExecutionTimedOut catch (error) {
        if (providerStartedAt != null) {
          rateController?.record(
            currentRequest,
            startedAt: providerStartedAt,
            error: error,
          );
        }
        await _saveUnknown(receiptStore, pending, error);
        rethrow;
      } catch (error, stackTrace) {
        if (providerStartedAt != null) {
          rateController?.record(
            currentRequest,
            startedAt: providerStartedAt,
            error: error,
          );
        }
        if (currentRequest.control?.cancelRequested == true) {
          await _saveUnknown(receiptStore, pending, const ExecutionCancelled());
          throw const ExecutionCancelled();
        }
        if (retryPolicy.shouldRetry(error, attempt)) {
          await _saveRetryable(receiptStore, pending, error);
          if (currentRequest.threadId != null) {
            await events(
              HarnessEvent(
                eventId:
                    '${currentRequest.runId ?? currentRequest.threadId}:model-retry:$attempt',
                threadId: currentRequest.threadId!,
                turnId: currentRequest.turnId,
                runId: currentRequest.runId,
                stepId: currentRequest.stepId,
                sequence: 0,
                timestamp: DateTime.now().toUtc(),
                type: HarnessEventType.modelRetry,
                lifecycle: EventLifecycle.info,
                payload: <String, Object?>{
                  'attempt': attempt,
                  'nextAttempt': attempt + 1,
                  'maxAttempts': retryPolicy.maxAttempts,
                  'error': _retryError(error).toJson(),
                },
              ),
            );
          }
          await retryPolicy.waitBeforeRetry(
            attempt,
            control: currentRequest.control,
          );
          attempt++;
          continue;
        }
        final providerFailure = classifyModelProviderFailure(error);
        if (providerFailure != null) {
          final fallback =
              providerFailure.safeToFailover &&
                  currentRequest.routingBindingKey != 'vision'
              ? await onFailure?.call(currentRequest, providerFailure)
              : null;
          if (fallback != null) {
            final fallbackKey = fallback.idempotencyKey;
            final nextRequest =
                fallbackKey == null || fallbackKey == pending.idempotencyKey
                ? fallback.copyWith(
                    idempotencyKey:
                        '${pending.idempotencyKey}:failover:${fallback.llmConfig.model}',
                  )
                : fallback;
            await _saveRetryable(receiptStore, pending, providerFailure);
            if (currentRequest.threadId != null) {
              await events(
                HarnessEvent(
                  eventId:
                      '${currentRequest.runId ?? currentRequest.threadId}:model-failover:$attempt',
                  threadId: currentRequest.threadId!,
                  turnId: currentRequest.turnId,
                  runId: currentRequest.runId,
                  stepId: currentRequest.stepId,
                  sequence: 0,
                  timestamp: DateTime.now().toUtc(),
                  type: HarnessEventType.modelFailover,
                  lifecycle: EventLifecycle.info,
                  payload: <String, Object?>{
                    'fromModel': currentRequest.llmConfig.model,
                    'toModel': nextRequest.llmConfig.model,
                    'failure': providerFailure.toHarnessError().toJson(),
                  },
                ),
              );
            }
            currentRequest = nextRequest;
            pending = pendingFor(currentRequest);
            attempt = 1;
            continue;
          }
          if (providerFailure.safeToFailover) {
            await _saveRetryable(receiptStore, pending, providerFailure);
          } else {
            await _saveFailed(receiptStore, pending, providerFailure);
          }
          Error.throwWithStackTrace(providerFailure, stackTrace);
        }
        if (retryPolicy.classifier(error)) {
          // Preserve a safe-to-retry receipt after the bounded policy is
          // exhausted. A later operator or scheduler may retry explicitly.
          await _saveRetryable(receiptStore, pending, error);
        } else {
          await _saveUnknown(receiptStore, pending, error);
        }
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
  }

  Future<void> _saveRetryable(
    ModelCallReceiptStore? receiptStore,
    ModelCallReceipt pending,
    Object error,
  ) async {
    final normalized = _retryError(error);
    await receiptStore?.saveModelReceipt(
      pending.copyWith(
        status: ModelReceiptStatus.retryable,
        completedAt: DateTime.now().toUtc(),
        error: normalized,
      ),
    );
  }

  HarnessError _retryError(Object error) => error is ModelRetryableException
      ? error.error
      : error is ModelProviderFailure
      ? error.toHarnessError()
      : HarnessError(
          code: 'model_retryable_failure',
          message: error.toString(),
          source: 'model_executor',
          retryable: true,
        );

  Future<void> _saveFailed(
    ModelCallReceiptStore? receiptStore,
    ModelCallReceipt pending,
    Object error,
  ) async {
    await receiptStore?.saveModelReceipt(
      pending.copyWith(
        status: ModelReceiptStatus.failed,
        completedAt: DateTime.now().toUtc(),
        error: error is ModelProviderFailure
            ? error.toHarnessError()
            : HarnessError(
                code: 'model_call_failed',
                message: error.toString(),
                source: 'model_executor',
                retryable: false,
              ),
      ),
    );
  }

  Future<void> _saveUnknown(
    ModelCallReceiptStore? receiptStore,
    ModelCallReceipt pending,
    Object error,
  ) async {
    await receiptStore?.saveModelReceipt(
      pending.copyWith(
        status: ModelReceiptStatus.unknown,
        completedAt: DateTime.now().toUtc(),
        error: HarnessError(
          code: error is ExecutionTimedOut
              ? 'model_timeout'
              : error is ExecutionCancelled
              ? 'model_cancelled'
              : 'model_call_unknown',
          message: error.toString(),
          source: 'model_executor',
          retryable: false,
        ),
      ),
    );
  }

  Future<ModelCallReceipt> reconcileModelCall(
    String idempotencyKey, {
    required ModelReceiptStatus status,
    ModelResponse? response,
    HarnessError? error,
  }) async {
    final receiptStore = store;
    if (receiptStore is! ModelCallReceiptReconciliationStore) {
      throw StateError(
        'The configured ModelCallReceiptStore does not support reconciliation',
      );
    }
    return (receiptStore as ModelCallReceiptReconciliationStore)
        .reconcileModelCall(
          idempotencyKey,
          status: status,
          response: response,
          error: error,
        );
  }
}

final class InMemoryModelCallReceiptStore
    implements
        ModelCallReceiptStore,
        ModelCallReceiptReconciliationStore,
        ModelCallReceiptMaintenanceStore {
  final Map<String, ModelCallReceipt> _receipts = {};

  @override
  Future<ModelReceiptClaim> claimModelCall(ModelCallReceipt pending) async {
    final existing = _receipts[pending.idempotencyKey];
    if (existing == null) {
      _receipts[pending.idempotencyKey] = pending;
      return ModelReceiptClaim(
        status: ModelReceiptClaimStatus.claimed,
        receipt: pending,
      );
    }
    if (existing.requestHash != pending.requestHash) {
      return ModelReceiptClaim(
        status: ModelReceiptClaimStatus.conflict,
        receipt: existing,
      );
    }
    if (existing.status == ModelReceiptStatus.completed &&
        existing.response != null) {
      return ModelReceiptClaim(
        status: ModelReceiptClaimStatus.replay,
        receipt: existing,
      );
    }
    if (existing.status == ModelReceiptStatus.retryable) {
      _receipts[pending.idempotencyKey] = pending;
      return ModelReceiptClaim(
        status: ModelReceiptClaimStatus.claimed,
        receipt: pending,
      );
    }
    return ModelReceiptClaim(
      status: ModelReceiptClaimStatus.reconciliationRequired,
      receipt: existing,
    );
  }

  @override
  Future<ModelCallReceipt?> loadModelReceipt(String idempotencyKey) async {
    return _receipts[idempotencyKey];
  }

  @override
  Future<List<ModelCallReceipt>> listModelReceipts({
    String? runId,
    Set<ModelReceiptStatus> statuses = const {},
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
  Future<int> purgeModelReceipts({
    required DateTime before,
    String? runId,
  }) async {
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
  Future<void> saveModelReceipt(ModelCallReceipt receipt) async {
    final existing = _receipts[receipt.idempotencyKey];
    if (existing?.status == ModelReceiptStatus.completed) {
      return;
    }
    _receipts[receipt.idempotencyKey] = receipt;
  }

  @override
  Future<ModelCallReceipt> reconcileModelCall(
    String idempotencyKey, {
    required ModelReceiptStatus status,
    ModelResponse? response,
    HarnessError? error,
  }) async {
    final existing = _receipts[idempotencyKey];
    if (existing == null) {
      throw ModelReceiptReconciliationException(
        'Unknown model call receipt: $idempotencyKey',
      );
    }
    final reconciled = reconcileModelCallState(
      existing,
      status: status,
      response: response,
      error: error,
    );
    _receipts[idempotencyKey] = reconciled;
    return reconciled;
  }
}

ModelCallReceipt reconcileModelCallState(
  ModelCallReceipt existing, {
  required ModelReceiptStatus status,
  ModelResponse? response,
  HarnessError? error,
}) {
  if (status == ModelReceiptStatus.pending) {
    throw const ModelReceiptReconciliationException(
      'A reconciliation cannot move a model receipt back to pending',
    );
  }
  if (status == ModelReceiptStatus.retryable && error?.retryable != true) {
    throw const ModelReceiptReconciliationException(
      'A retryable model receipt requires an explicitly retryable error',
    );
  }
  if (status == ModelReceiptStatus.completed && response == null) {
    throw const ModelReceiptReconciliationException(
      'A completed model reconciliation requires a response',
    );
  }
  if ((status == ModelReceiptStatus.failed ||
          status == ModelReceiptStatus.unknown) &&
      error == null) {
    throw const ModelReceiptReconciliationException(
      'A failed or unknown model reconciliation requires an error',
    );
  }
  if (existing.status == ModelReceiptStatus.completed) {
    throw const ModelReceiptReconciliationException(
      'A completed model receipt cannot be overwritten',
    );
  }
  return ModelCallReceipt(
    idempotencyKey: existing.idempotencyKey,
    requestHash: existing.requestHash,
    threadId: existing.threadId,
    turnId: existing.turnId,
    runId: existing.runId,
    stepId: existing.stepId,
    model: existing.model,
    status: status,
    startedAt: existing.startedAt,
    completedAt: DateTime.now().toUtc(),
    response: response,
    error: error,
  );
}

String modelRequestFingerprint(ModelRequest request) {
  final payload = <String, Object?>{
    'threadId': request.threadId,
    'turnId': request.turnId,
    'runId': request.runId,
    'stepId': request.stepId,
    'provider': request.llmConfig.provider,
    'baseUrl': request.llmConfig.baseUrl,
    'model': request.llmConfig.model,
    'modelProfileId': request.modelProfileId,
    'routingRole': request.routingRole?.wireName,
    'routingBindingKey': request.routingBindingKey,
    'routingPolicy': request.routingPolicy?.toJson(),
    'rateLimits': request.rateLimits?.toJson(),
    'llmConfig': request.llmConfig.toRedactedMap(),
    'messages': request.messages.map((message) => message.toJson()).toList(),
    'tools': request.tools.map((tool) => tool.toModelSchema()).toList(),
    'toolPolicy': request.toolPolicy.toJson(),
    'limits': request.limits.toJson(),
    'modelCapabilities': request.modelCapabilities?.toJson(),
  };
  return sha256
      .convert(utf8.encode(jsonEncode(_canonicalize(payload))))
      .toString();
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

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

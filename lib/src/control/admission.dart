import 'dart:async';

import '../core/limits.dart';
import 'execution_control.dart';
import 'harness_clock.dart';

/// Controls what the Engine does when a Run cannot reserve capacity yet.
///
/// The compatible default is fail-fast. Set [waitForCapacity] to true for a
/// durable Harness-side backpressure boundary: the Run remains in an explicit
/// admission-wait state, observes cancellation/pause, and eventually fails
/// with a retryable timeout if capacity does not become available.
final class AdmissionWaitPolicy {
  final bool waitForCapacity;
  final Duration retryDelay;
  final Duration maxWait;

  const AdmissionWaitPolicy({
    this.waitForCapacity = false,
    this.retryDelay = const Duration(milliseconds: 250),
    this.maxWait = const Duration(minutes: 5),
  });

  List<String> validate() {
    final errors = <String>[];
    if (retryDelay < Duration.zero) {
      errors.add('retryDelay must not be negative');
    }
    if (waitForCapacity && maxWait <= Duration.zero) {
      errors.add('maxWait must be greater than zero when waiting is enabled');
    }
    return errors;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'waitForCapacity': waitForCapacity,
    'retryDelayMs': retryDelay.inMilliseconds,
    'maxWaitMs': maxWait.inMilliseconds,
  };
}

/// The resource reservation requested before a Run is allowed to call a model
/// or a tool. Reservations are deliberately conservative upper bounds; a
/// host may replace this in-memory implementation with a tenant/quota service.
final class RunAdmissionRequest {
  final String threadId;
  final String runId;
  final String? actorId;
  final RunLimits limits;

  const RunAdmissionRequest({
    required this.threadId,
    required this.runId,
    this.actorId,
    required this.limits,
  });

  int get reservedToolCalls => limits.maxToolCalls;

  int get reservedOutputTokens =>
      _saturatingProduct(limits.maxAgentTurns, limits.maxOutputTokens);
}

final class RunAdmissionLease {
  final String admissionId;
  final String runId;
  final String? actorId;
  final int reservedOutputTokens;
  final int reservedToolCalls;
  final DateTime acquiredAt;

  const RunAdmissionLease({
    required this.admissionId,
    required this.runId,
    this.actorId,
    required this.reservedOutputTokens,
    required this.reservedToolCalls,
    required this.acquiredAt,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'admissionId': admissionId,
    'runId': runId,
    'actorId': actorId,
    'reservedOutputTokens': reservedOutputTokens,
    'reservedToolCalls': reservedToolCalls,
    'acquiredAt': acquiredAt.toUtc().toIso8601String(),
  };
}

/// A non-null result admits a Run. `null` means the configured capacity or
/// quota is exhausted and the caller should fail before doing external work.
abstract interface class RunAdmissionController {
  Future<RunAdmissionLease?> acquire(RunAdmissionRequest request);

  Future<void> release(RunAdmissionLease lease);
}

/// Optional FIFO wait boundary for a controller that can wake waiters when a
/// lease is released. The Engine falls back to bounded polling for controllers
/// that only implement [RunAdmissionController].
abstract interface class WaitableRunAdmissionController
    implements RunAdmissionController {
  Future<RunAdmissionLease?> acquireOrWait(
    RunAdmissionRequest request, {
    required Duration timeout,
    ExecutionControl? control,
  });
}

/// Process-local admission controller for embedding and deterministic tests.
///
/// Set a limit to `null` for that dimension to remain unbounded. The controller
/// is intentionally actor-aware so a host can enforce both global and tenant
/// fairness without making the Engine know about billing or identity.
final class InMemoryRunAdmissionController
    implements WaitableRunAdmissionController {
  final HarnessClock clock;
  final int? maxActiveRuns;
  final int? maxActiveRunsPerActor;
  final int? maxReservedOutputTokens;
  final int? maxReservedToolCalls;

  final Map<String, RunAdmissionLease> _leases = {};
  final Map<String, int> _activeByActor = {};
  final List<_AdmissionWaiter> _waiters = [];
  var _counter = 0;

  InMemoryRunAdmissionController({
    this.clock = const SystemHarnessClock(),
    this.maxActiveRuns,
    this.maxActiveRunsPerActor,
    this.maxReservedOutputTokens,
    this.maxReservedToolCalls,
  }) {
    _validateCap(maxActiveRuns, 'maxActiveRuns');
    _validateCap(maxActiveRunsPerActor, 'maxActiveRunsPerActor');
    _validateCap(maxReservedOutputTokens, 'maxReservedOutputTokens');
    _validateCap(maxReservedToolCalls, 'maxReservedToolCalls');
  }

  int get activeRuns => _leases.length;

  int get reservedOutputTokens => _leases.values.fold<int>(
    0,
    (total, lease) => _saturatingAdd(total, lease.reservedOutputTokens),
  );

  int get reservedToolCalls => _leases.values.fold<int>(
    0,
    (total, lease) => _saturatingAdd(total, lease.reservedToolCalls),
  );

  int get waitingRequests => _waiters.length;

  @override
  Future<RunAdmissionLease?> acquire(RunAdmissionRequest request) async {
    _validateRequest(request);
    final existing = _leases[request.runId];
    if (existing != null) return existing;
    if (_waiters.isNotEmpty) return null;
    return _tryAcquire(request);
  }

  /// Waits in FIFO order and wakes when a compatible lease is released.
  ///
  /// Requests that can never fit within the configured caps return `null`
  /// immediately. A timeout or control signal also returns `null`; callers
  /// should inspect their control state to distinguish interruption from a
  /// capacity timeout.
  @override
  Future<RunAdmissionLease?> acquireOrWait(
    RunAdmissionRequest request, {
    required Duration timeout,
    ExecutionControl? control,
  }) async {
    _validateRequest(request);
    final existing = _leases[request.runId];
    if (existing != null) return existing;
    if (control?.cancelRequested == true || control?.pauseRequested == true) {
      return null;
    }
    final immediate = _waiters.isEmpty ? _tryAcquire(request) : null;
    if (immediate != null) return immediate;
    if (!_canEverFit(request) || timeout <= Duration.zero) return null;

    final waiter = _AdmissionWaiter(request);
    _waiters.add(waiter);
    waiter.timeout = clock.delay(timeout).then((_) {
      _completeWaiter(waiter, null);
      _drainWaiters();
    });
    if (control != null) {
      waiter.controlSubscription = control.signals.listen((_) {
        _completeWaiter(waiter, null);
        _drainWaiters();
      });
    }
    _drainWaiters();
    return waiter.future;
  }

  @override
  Future<void> release(RunAdmissionLease lease) async {
    final existing = _leases[lease.runId];
    if (existing?.admissionId != lease.admissionId) return;
    _leases.remove(lease.runId);
    final actor = _actorKey(existing!.actorId);
    final count = (_activeByActor[actor] ?? 1) - 1;
    if (count <= 0) {
      _activeByActor.remove(actor);
    } else {
      _activeByActor[actor] = count;
    }
    _drainWaiters();
  }

  void _validateRequest(RunAdmissionRequest request) {
    if (request.threadId.trim().isEmpty || request.runId.trim().isEmpty) {
      throw ArgumentError('threadId and runId must not be empty');
    }
    final limitErrors = request.limits.validate();
    if (limitErrors.isNotEmpty) {
      throw ArgumentError(limitErrors.join('; '));
    }
  }

  RunAdmissionLease? _tryAcquire(RunAdmissionRequest request) {
    final existing = _leases[request.runId];
    if (existing != null) return existing;
    if (maxActiveRuns != null && activeRuns >= maxActiveRuns!) return null;
    final actor = _actorKey(request.actorId);
    final actorActive = _activeByActor[actor] ?? 0;
    if (maxActiveRunsPerActor != null &&
        actorActive >= maxActiveRunsPerActor!) {
      return null;
    }
    final outputTokens = request.reservedOutputTokens;
    if (maxReservedOutputTokens != null &&
        _saturatingAdd(reservedOutputTokens, outputTokens) >
            maxReservedOutputTokens!) {
      return null;
    }
    final toolCalls = request.reservedToolCalls;
    if (maxReservedToolCalls != null &&
        _saturatingAdd(reservedToolCalls, toolCalls) > maxReservedToolCalls!) {
      return null;
    }

    _counter++;
    final lease = RunAdmissionLease(
      admissionId: 'admission-$_counter',
      runId: request.runId,
      actorId: request.actorId,
      reservedOutputTokens: outputTokens,
      reservedToolCalls: toolCalls,
      acquiredAt: clock.now,
    );
    _leases[request.runId] = lease;
    _activeByActor[actor] = actorActive + 1;
    return lease;
  }

  bool _canEverFit(RunAdmissionRequest request) {
    if (maxActiveRuns != null && maxActiveRuns! <= 0) return false;
    if (maxActiveRunsPerActor != null && maxActiveRunsPerActor! <= 0) {
      return false;
    }
    if (maxReservedOutputTokens != null &&
        request.reservedOutputTokens > maxReservedOutputTokens!) {
      return false;
    }
    if (maxReservedToolCalls != null &&
        request.reservedToolCalls > maxReservedToolCalls!) {
      return false;
    }
    return true;
  }

  void _drainWaiters() {
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.first;
      if (!_canEverFit(waiter.request)) {
        _completeWaiter(waiter, null);
        continue;
      }
      final lease = _tryAcquire(waiter.request);
      if (lease == null) {
        // Preserve FIFO fairness. A request that currently cannot use the
        // available dimension (for example, its actor quota) must not be
        // bypassed by a later request.
        return;
      }
      _completeWaiter(waiter, lease);
    }
  }

  void _completeWaiter(_AdmissionWaiter waiter, RunAdmissionLease? lease) {
    if (waiter.completer.isCompleted) return;
    _waiters.remove(waiter);
    unawaited(waiter.controlSubscription?.cancel());
    waiter.completer.complete(lease);
  }

  void _validateCap(int? value, String name) {
    if (value != null && value < 0) {
      throw ArgumentError.value(value, name, 'must not be negative');
    }
  }

  String _actorKey(String? actorId) =>
      actorId == null || actorId.trim().isEmpty ? '<anonymous>' : actorId;
}

final class _AdmissionWaiter {
  final RunAdmissionRequest request;
  final Completer<RunAdmissionLease?> completer =
      Completer<RunAdmissionLease?>();
  Future<void>? timeout;
  StreamSubscription<ExecutionSignal>? controlSubscription;

  _AdmissionWaiter(this.request);

  Future<RunAdmissionLease?> get future => completer.future;
}

int _saturatingProduct(int left, int right) {
  const max = 1 << 62;
  if (left <= 0 || right <= 0) return 0;
  if (left > max ~/ right) return max;
  return left * right;
}

int _saturatingAdd(int left, int right) {
  const max = 1 << 62;
  if (left >= max - right) return max;
  return left + right;
}

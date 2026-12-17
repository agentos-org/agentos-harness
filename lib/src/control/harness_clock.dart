import 'dart:async';

/// Time and delay boundary used by deterministic Harness scheduling tests.
///
/// Production integrations can use [SystemHarnessClock]. Tests can inject a
/// manual clock so retry backoff is advanced without sleeping the isolate.
abstract interface class HarnessClock {
  DateTime get now;

  Future<void> delay(Duration duration);
}

extension HarnessClockDeadline on HarnessClock {
  /// Returns the non-negative duration remaining until [deadline].
  Duration remainingUntil(DateTime deadline) {
    final remaining = deadline.toUtc().difference(now);
    return remaining.isNegative ? Duration.zero : remaining;
  }

  /// Returns whether [deadline] has passed according to this clock.
  bool isExpired(DateTime? deadline) {
    final value = deadline;
    return value != null && !value.toUtc().isAfter(now);
  }

  /// Waits until [deadline] using the clock's delay implementation.
  Future<void> delayUntil(DateTime deadline) => delay(remainingUntil(deadline));
}

final class SystemHarnessClock implements HarnessClock {
  const SystemHarnessClock();

  @override
  DateTime get now => DateTime.now().toUtc();

  @override
  Future<void> delay(Duration duration) {
    if (duration <= Duration.zero) return Future<void>.value();
    return Future<void>.delayed(duration);
  }
}

/// A manually advanced clock for deterministic tests and embedded schedulers.
final class ManualHarnessClock implements HarnessClock {
  DateTime _now;
  final List<_PendingDelay> _pending = <_PendingDelay>[];

  ManualHarnessClock([DateTime? initial])
    : _now = (initial ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true))
          .toUtc();

  @override
  DateTime get now => _now;

  int get pendingDelays => _pending.length;

  @override
  Future<void> delay(Duration duration) {
    if (duration <= Duration.zero) return Future<void>.value();
    final pending = _PendingDelay(dueAt: _now.add(duration));
    _pending.add(pending);
    return pending.future;
  }

  void advance(Duration duration) {
    if (duration < Duration.zero) {
      throw ArgumentError.value(duration, 'duration', 'must not be negative');
    }
    _now = _now.add(duration);
    final ready = _pending
        .where((delay) => !delay.dueAt.isAfter(_now))
        .toList(growable: false);
    _pending.removeWhere((delay) => !delay.dueAt.isAfter(_now));
    for (final delay in ready) {
      delay.complete();
    }
  }

  void completeAll() {
    final ready = List<_PendingDelay>.from(_pending);
    _pending.clear();
    for (final delay in ready) {
      delay.complete();
    }
  }
}

final class _PendingDelay {
  final DateTime dueAt;
  final _completer = Completer<void>();

  _PendingDelay({required this.dueAt});

  Future<void> get future => _completer.future;

  void complete() {
    if (!_completer.isCompleted) _completer.complete();
  }
}

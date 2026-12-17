import 'dart:async';
import 'dart:io';

/// Idle budget shared by a Codex backend's dedicated app-servers and local relay.
final class CodexProcessRetention {
  final int maxIdle;
  final Duration idleTimeout;
  final _idle = <Object, ({Timer timer, Future<void> Function() close})>{};
  final _closing = <Future<void>>{};

  CodexProcessRetention({
    this.maxIdle = 4,
    this.idleTimeout = const Duration(minutes: 10),
  }) {
    if (maxIdle < 0 || idleTimeout.isNegative) {
      throw ArgumentError('Codex idle limits must be nonnegative');
    }
  }

  factory CodexProcessRetention.fromEnvironment([
    Map<String, String>? environment,
  ]) {
    final env = environment ?? Platform.environment;
    int read(String key, int fallback) {
      final raw = env[key];
      if (raw == null || raw.isEmpty) return fallback;
      final value = int.tryParse(raw);
      if (value == null || value < 0) throw ArgumentError('Invalid $key');
      return value;
    }

    return CodexProcessRetention(
      maxIdle: read('HARNESS_CODEX_MAX_IDLE_PROCESSES', 4),
      idleTimeout: Duration(
        milliseconds: read('HARNESS_CODEX_PROCESS_IDLE_MS', 600000),
      ),
    );
  }

  void activate(Object process) => _idle.remove(process)?.timer.cancel();

  void release(Object process, Future<void> Function() close) {
    activate(process);
    _idle[process] = (
      timer: Timer(idleTimeout, () => _evict(process)),
      close: close,
    );
    while (_idle.length > maxIdle) {
      _evict(_idle.keys.first);
    }
  }

  void _evict(Object process) {
    final entry = _idle.remove(process);
    if (entry == null) return;
    entry.timer.cancel();
    // The owner detaches the entry synchronously, before its first await.
    final closing = entry.close();
    _closing.add(closing);
    unawaited(
      closing.then<void>(
        (_) => _closing.remove(closing),
        onError: (Object _, StackTrace _) => _closing.remove(closing),
      ),
    );
  }

  Future<void> waitForClosing() => Future.wait(_closing.toList());
}

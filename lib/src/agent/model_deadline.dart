import 'dart:async';

import '../control/execution_control.dart';
import '../control/harness_clock.dart';
import '../core/limits.dart';
import '../events/harness_event.dart';
import 'model_attempt_timing.dart';
import 'model_executor.dart';

/// Only payload growth counts. In particular, role, usage, finish, tool IDs
/// and keepalives cannot keep an otherwise stalled stream alive.
String? modelProgressKind(HarnessEvent event) {
  if (event.type != HarnessEventType.agentChunk ||
      event.lifecycle != EventLifecycle.delta) {
    return null;
  }
  bool nonBlank(Object? value) => value is String && value.trim().isNotEmpty;
  final deltas = event.payload['toolCallDeltas'];
  if (deltas is List &&
      deltas.any((d) => d is Map && nonBlank(d['arguments']))) {
    return 'tool_arguments';
  }
  if (nonBlank(event.payload['reasoning'])) return 'reasoning';
  if (nonBlank(event.payload['text'])) {
    return const {'thought', 'reasoning'}.contains(event.payload['kind'])
        ? 'reasoning'
        : 'text';
  }
  return null;
}

/// One watchdog per model call. Progress moves the next check forward without
/// allocating a new timer for every token. Check on delivery too, so a delayed
/// timer cannot let a late chunk revive an expired request.
final class ModelDeadline {
  final HarnessClock clock;
  final DateTime? runDeadline;
  final RunLimits limits;
  final Duration firstProgressTimeout;
  final DateTime started;
  final ExecutionControl control;
  final ModelAttemptTiming? timing;
  final _result = Completer<ModelResponse>();
  bool? _stream;
  DateTime? _last;
  String? _kind;
  int? _lastFragment;
  int _repeats = 0;
  DateTime? _wake;
  Timer? _timer;
  bool _closed = false;

  ModelDeadline(ModelRequest request, this.clock, this.runDeadline)
    : limits = request.limits,
      firstProgressTimeout = request.effectiveFirstProgressTimeout,
      control = request.control!,
      timing = request.timing,
      started = clock.now,
      _stream = request.modelCapabilities?.supportsStreaming == false
          ? false
          : switch (request.llmConfig.providerOptions?['stream']) {
              final bool enabled => enabled,
              _ => null,
            };

  ({DateTime at, String reason}) get _next {
    final streaming = _stream == true;
    final explicit = limits.explicitModelTimeout;
    final hard =
        streaming &&
            (explicit == null || limits.modelStreamMaxDuration < explicit)
        ? limits.modelStreamMaxDuration
        : limits.modelTimeout;
    var at = started.add(hard);
    var reason = 'model_deadline';
    if (streaming) {
      final progress =
          _last?.add(limits.modelIdleTimeout) ??
          started.add(firstProgressTimeout);
      if (progress.isBefore(at)) {
        at = progress;
        reason = _last == null ? 'first_progress' : 'stream_idle';
      }
    }
    if (runDeadline != null && !runDeadline!.isAfter(at)) {
      return (at: runDeadline!, reason: 'run_budget');
    }
    return (at: at, reason: reason);
  }

  bool observe(HarnessEvent event) {
    if (_closed || _result.isCompleted || _expired()) return false;
    if (event.type != HarnessEventType.agentChunk) return true;
    final previous = _stream;
    if (event.lifecycle == EventLifecycle.started) {
      // Native agent transports can spend time inside their own approvals
      // and tools. Only watch the stream when the adapter exposes one.
      final stream = event.payload['stream'];
      if (stream is bool) {
        _stream = stream;
      } else if (event.payload.containsKey('transport')) {
        _stream = false;
      }
    } else if (event.lifecycle == EventLifecycle.delta) {
      _stream ??= true;
    }
    if (_stream == true) {
      if (previous != true && _expired()) return false;
      final kind = modelProgressKind(event);
      if (kind != null && _freshDelta(event, kind)) {
        _last = clock.now;
        _kind = kind;
      }
    }
    _schedule();
    return true;
  }

  bool _freshDelta(HarnessEvent event, String kind) {
    final data = event.payload;
    final fragment = kind == 'tool_arguments'
        ? Object.hashAll(
            (data['toolCallDeltas'] as List)
                .whereType<Map>()
                .map((d) => d['arguments'])
                .whereType<String>()
                .where((s) => s.trim().isNotEmpty),
          )
        : Object.hash(data['text'], data['reasoning']);
    // Adjacent equal tokens can be legitimate. Limit their idle credit,
    // without dropping bytes or letting changing IDs/usage renew it.
    _repeats = fragment == _lastFragment ? _repeats + 1 : 1;
    _lastFragment = fragment;
    return _repeats <= 16;
  }

  void observeStaged(int units, int upstreamMs, int stagedMs) {
    if (_closed ||
        _result.isCompleted ||
        _stream == false ||
        control.cancelRequested ||
        control.pauseRequested ||
        _expired()) {
      return;
    }
    if (_stream == null) {
      _stream = true;
      if (_expired()) return;
    }
    _last = clock.now;
    _kind = 'staged_tool_arguments';
    timing?.staged(units, upstreamMs, stagedMs);
    _schedule();
  }

  bool _expired() {
    final next = _next;
    final now = clock.now;
    if (now.isBefore(next.at)) return false;
    timing?.timeout();
    _result.completeError(
      ExecutionTimedOut(
        'model',
        details: {
          'timeoutReason': next.reason,
          'deadlineMs': next.at.difference(started).inMilliseconds,
          if (_last != null)
            'lastProgressMs': _last!.difference(started).inMilliseconds,
          if (_kind != null) 'lastProgressKind': _kind,
        },
      ),
      StackTrace.current,
    );
    control.requestCancel();
    return true;
  }

  void _schedule() {
    final at = _next.at;
    if (_wake != null && !at.isBefore(_wake!)) return;
    _wake = at;
    void check() {
      if (_closed || _result.isCompleted || _wake != at) return;
      _wake = null;
      if (!_expired()) _schedule();
    }

    if (clock is SystemHarnessClock) {
      _timer?.cancel();
      _timer = Timer(clock.remainingUntil(at), check);
    } else {
      clock.delayUntil(at).then((_) => check());
    }
  }

  Future<ModelResponse> run(Future<ModelResponse> Function() start) {
    if (!_expired()) {
      _schedule();
      Future.sync(start).then(
        (value) {
          if (!_closed && !_result.isCompleted && !_expired()) {
            _result.complete(value);
          }
        },
        onError: (Object error, StackTrace stack) {
          if (!_closed && !_result.isCompleted) {
            _result.completeError(error, stack);
          }
        },
      );
    }
    return _result.future;
  }

  void close() {
    _closed = true;
    _timer?.cancel();
  }
}

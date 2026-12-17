import '../control/harness_clock.dart';
import '../core/harness_id.dart';

/// One logical model call, including any existing provider retry/failover.
/// Only elapsed times and status codes cross the diagnostic boundary.
final class ModelAttemptTiming {
  final HarnessClock clock;
  final String id = newHarnessId('attempt');
  final DateTime started;
  final Stopwatch _watch = Stopwatch()..start();
  final _attempts = <Map<String, int>>[];
  int? _cancelRequestedMs;
  int? _timeoutMs;
  int _deltaCount = 0;
  int _inFlight = 0;
  Duration _forwarded = Duration.zero;
  Duration _forwardStart = Duration.zero;

  // Measure time awaiting the local sink, including a pending write if the
  // deadline wins. Overlapping callbacks count once toward wall time.
  void beginDeltaForward() {
    _deltaCount++;
    if (_inFlight++ == 0) _forwardStart = elapsed;
  }

  void endDeltaForward() {
    if (--_inFlight == 0) _forwarded += elapsed - _forwardStart;
  }

  Duration get _forwardDuration =>
      _inFlight == 0 ? _forwarded : _forwarded + (elapsed - _forwardStart);

  ModelAttemptTiming(this.clock) : started = clock.now;

  Duration get elapsed => clock is SystemHarnessClock
      ? _watch.elapsed
      : clock.now.difference(started);
  int get ms => elapsed.inMilliseconds;

  void enqueue() => _attempts.add({'queuedAtMs': ms});

  Map<String, int> get _current {
    // A standalone adapter may not have a coordinator or admission queue.
    if (_attempts.isEmpty) _attempts.add({});
    return _attempts.last;
  }

  void dispatch() {
    final current = _current;
    current['dispatchMs'] = ms;
    current['queueMs'] = current['dispatchMs']! - current['queuedAtMs']!;
  }

  void sent() => _current['sendMs'] = ms;
  void headers(int status) {
    _current['responseHeadersMs'] = ms;
    _current['httpStatus'] = status;
  }

  void firstByte() => _current['firstByteMs'] ??= ms;
  void progress() {
    final current = _current;
    final now = ms;
    current['firstProgressMs'] ??= now;
    current['lastDownstreamMs'] = now;
  }

  // Gateway offsets start at the adapter's first subscription. Only the
  // local receive time is used for deadlines.
  void staged(int units, int upstreamMs, int stagedMs) {
    final current = _current;
    current['gatewayLastUpstreamMs'] = upstreamMs;
    current['gatewayLastStagedMs'] = stagedMs;
    current['gatewayStagedUnits'] = units;
    current['lastStagedSignalMs'] = ms;
    current['stagedSignalCount'] = (current['stagedSignalCount'] ?? 0) + 1;
  }

  void cancel() => _cancelRequestedMs ??= ms;
  void timeout() {
    _timeoutMs ??= ms;
    cancel();
  }

  void closeClient() => _current['clientClosedMs'] ??= ms;

  Map<String, Object?> snapshot() => {
    'attemptId': id,
    'deltaForwardCount': _deltaCount,
    'deltaForwardMs': _forwardDuration.inMilliseconds,
    if (_cancelRequestedMs != null) 'cancelRequestedMs': _cancelRequestedMs,
    if (_timeoutMs != null) 'timeoutMs': _timeoutMs,
    'providerAttempts': [
      for (final attempt in _attempts)
        {
          ...attempt,
          if (attempt.containsKey('queuedAtMs') &&
              !attempt.containsKey('dispatchMs'))
            'queueMs': ms - attempt['queuedAtMs']!,
        },
    ],
  };
}

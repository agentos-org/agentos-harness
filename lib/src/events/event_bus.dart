import 'dart:async';

import 'harness_event.dart';

abstract interface class EventBus {
  Stream<HarnessEvent> subscribe(String threadId, {int afterSequence = 0});

  Future<void> publish(HarnessEvent event);
}

/// Event-bus capability used with [AtomicHarnessPersistence]. The Engine
/// calls [publishCommitted] only after the event and checkpoint have committed
/// together, so a custom durable bus can participate without inheriting the
/// reference [PersistentEventBus] implementation.
abstract interface class AtomicEventBus {
  Future<void> publishCommitted(HarnessEvent event);
}

/// The retained event range for one Thread.
final class EventReplayWindow {
  final int? earliestSequence;
  final int? latestSequence;

  const EventReplayWindow({this.earliestSequence, this.latestSequence});

  bool get isEmpty => earliestSequence == null || latestSequence == null;

  bool hasGapAfter(int afterSequence) {
    final earliest = earliestSequence;
    return earliest != null && afterSequence < earliest - 1;
  }
}

/// Signals that a reconnect cursor is older than the retained event journal.
final class EventReplayGap implements Exception {
  final String threadId;
  final int afterSequence;
  final int earliestSequence;

  const EventReplayGap({
    required this.threadId,
    required this.afterSequence,
    required this.earliestSequence,
  });

  @override
  String toString() =>
      'Event replay gap for $threadId: cursor $afterSequence is before '
      'retained sequence $earliestSequence';
}

/// Signals that a subscriber cannot keep up with the live event stream.
final class EventStreamOverflow implements Exception {
  final String threadId;
  final int maxBufferedEvents;

  const EventStreamOverflow({
    required this.threadId,
    required this.maxBufferedEvents,
  });

  @override
  String toString() =>
      'Event stream overflow for $threadId: maximum buffered events '
      '$maxBufferedEvents exceeded';
}

/// Optional persistence capability used to distinguish a valid empty replay
/// from a cursor that points before a compacted journal.
abstract interface class EventReplayMetadata {
  Future<EventReplayWindow> eventWindow(String threadId);
}

/// Optional indexed read path for fetching the persisted events of one Run.
/// Implementations should use a runId index when their storage supports it.
abstract interface class RunScopedEventJournal {
  Future<List<HarnessEvent>> readRunEvents(
    String threadId,
    String runId, {
    int afterSequence = 0,
  });

  Future<EventReplayWindow> runEventWindow(String threadId, String runId);
}

/// Optional run-filtered subscription used by history views that load details
/// only when a user expands a Run.
abstract interface class RunScopedEventBus {
  Stream<HarnessEvent> subscribeRun(
    String threadId,
    String runId, {
    int afterSequence = 0,
  });
}

/// Per-subscriber bounded bridge between a broadcast live stream and a
/// single-subscription output stream. It provides a bounded replay/live
/// buffer while a consumer is paused or while durable history is replaying.
final class EventStreamBuffer {
  final String threadId;
  final int afterSequence;
  final int maxBufferedEvents;
  final StreamController<HarnessEvent> _output =
      StreamController<HarnessEvent>();
  final Completer<void> _ready = Completer<void>();
  final List<HarnessEvent> _pending = <HarnessEvent>[];
  Stream<HarnessEvent>? _source;
  StreamSubscription<HarnessEvent>? _sourceSubscription;
  var _replaying = true;
  var _paused = false;
  var _closed = false;
  var _highWatermark = 0;

  EventStreamBuffer({
    required this.threadId,
    required this.afterSequence,
    this.maxBufferedEvents = 4096,
  }) {
    if (afterSequence < 0) {
      throw ArgumentError.value(
        afterSequence,
        'afterSequence',
        'must not be negative',
      );
    }
    if (maxBufferedEvents <= 0) {
      throw ArgumentError.value(
        maxBufferedEvents,
        'maxBufferedEvents',
        'must be greater than zero',
      );
    }
    _highWatermark = afterSequence;
    _output.onListen = () {
      _attachSource();
      _paused = false;
      if (!_ready.isCompleted) _ready.complete();
      _flush();
    };
    _output.onPause = () => _paused = true;
    _output.onResume = () {
      _paused = false;
      _flush();
    };
    _output.onCancel = () async {
      await _sourceSubscription?.cancel();
      _sourceSubscription = null;
    };
  }

  Stream<HarnessEvent> get stream => _output.stream;

  void attach(Stream<HarnessEvent> source) {
    _source = source;
    if (_ready.isCompleted) _attachSource();
  }

  void _attachSource() {
    if (_sourceSubscription != null || _source == null || _closed) return;
    _sourceSubscription = _source!.listen(
      _addLive,
      onError: (Object error, StackTrace stackTrace) {
        unawaited(fail(error, stackTrace));
      },
      onDone: () {
        unawaited(close());
      },
    );
  }

  Future<void> replay(Iterable<HarnessEvent> history) async {
    await _ready.future;
    if (_closed) return;
    for (final event in history) {
      _enqueue(event);
      if (_closed) return;
    }
    _replaying = false;
    _flush();
  }

  Future<void> fail(Object error, [StackTrace? stackTrace]) async {
    await _ready.future;
    if (_closed) return;
    _closed = true;
    _output.addError(error, stackTrace ?? StackTrace.current);
    await _sourceSubscription?.cancel();
    _sourceSubscription = null;
    await _output.close();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sourceSubscription?.cancel();
    _sourceSubscription = null;
    await _output.close();
  }

  void _addLive(HarnessEvent event) {
    if (_closed) return;
    if (_replaying || _paused) {
      _enqueue(event);
      return;
    }
    _deliver(event);
  }

  void _enqueue(HarnessEvent event) {
    if (event.sequence <= _highWatermark ||
        _pending.any((candidate) => candidate.sequence == event.sequence)) {
      return;
    }
    if (_pending.length >= maxBufferedEvents) {
      unawaited(
        fail(
          EventStreamOverflow(
            threadId: threadId,
            maxBufferedEvents: maxBufferedEvents,
          ),
        ),
      );
      return;
    }
    _pending.add(event);
  }

  void _flush() {
    if (_closed || _replaying || _paused || !_ready.isCompleted) return;
    while (_pending.isNotEmpty && !_paused && !_closed) {
      final event = _pending.removeAt(0);
      _deliver(event);
    }
  }

  void _deliver(HarnessEvent event) {
    if (_closed || event.sequence <= _highWatermark) return;
    _highWatermark = event.sequence;
    _output.add(event);
  }
}

/// Process-local event bus for the default engine and deterministic tests.
///
/// Use [PersistentEventBus] with a [HarnessPersistence] implementation when
/// the event journal must survive process restarts.
final class InMemoryEventBus implements EventBus, EventReplayMetadata {
  final Map<String, List<HarnessEvent>> _history = {};
  final Map<String, StreamController<HarnessEvent>> _controllers = {};
  final int maxHistoryEvents;
  final int maxBufferedEvents;

  InMemoryEventBus({this.maxHistoryEvents = 0, this.maxBufferedEvents = 4096}) {
    if (maxHistoryEvents < 0) {
      throw ArgumentError.value(
        maxHistoryEvents,
        'maxHistoryEvents',
        'must not be negative',
      );
    }
    if (maxBufferedEvents <= 0) {
      throw ArgumentError.value(
        maxBufferedEvents,
        'maxBufferedEvents',
        'must be greater than zero',
      );
    }
  }

  @override
  Stream<HarnessEvent> subscribe(String threadId, {int afterSequence = 0}) {
    final buffer = EventStreamBuffer(
      threadId: threadId,
      afterSequence: afterSequence,
      maxBufferedEvents: maxBufferedEvents,
    );
    final source = _controllers.putIfAbsent(
      threadId,
      () => StreamController<HarnessEvent>.broadcast(),
    );
    buffer.attach(source.stream);
    unawaited(_replay(threadId, buffer, afterSequence));
    return buffer.stream;
  }

  Future<void> _replay(
    String threadId,
    EventStreamBuffer buffer,
    int afterSequence,
  ) async {
    final window = await eventWindow(threadId);
    if (window.hasGapAfter(afterSequence)) {
      await buffer.fail(
        EventReplayGap(
          threadId: threadId,
          afterSequence: afterSequence,
          earliestSequence: window.earliestSequence!,
        ),
      );
      return;
    }
    await buffer.replay(_history[threadId] ?? const <HarnessEvent>[]);
  }

  @override
  Future<void> publish(HarnessEvent event) async {
    final history = _history.putIfAbsent(
      event.threadId,
      () => <HarnessEvent>[],
    );
    history.add(event);
    if (maxHistoryEvents > 0) {
      while (history.length > maxHistoryEvents) {
        history.removeAt(0);
      }
    }
    _controllers[event.threadId]?.add(event);
  }

  @override
  Future<EventReplayWindow> eventWindow(String threadId) async {
    final history = _history[threadId];
    if (history == null || history.isEmpty) return const EventReplayWindow();
    return EventReplayWindow(
      earliestSequence: history.first.sequence,
      latestSequence: history.last.sequence,
    );
  }

  List<HarnessEvent> history(String threadId) {
    return List.unmodifiable(_history[threadId] ?? const []);
  }

  Future<void> dispose() async {
    for (final controller in _controllers.values) {
      await controller.close();
    }
    _controllers.clear();
  }
}

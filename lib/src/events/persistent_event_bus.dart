import 'dart:async';

import '../persistence/harness_persistence.dart';
import 'event_bus.dart';
import 'harness_event.dart';

/// EventBus implementation backed by [HarnessPersistence].
///
/// A subscriber is attached to the live channel before history is read. Any
/// events published during the asynchronous replay are buffered and then
/// de-duplicated by sequence, preserving reconnect safety.
final class PersistentEventBus
    implements EventBus, AtomicEventBus, RunScopedEventBus {
  final HarnessPersistence persistence;
  final Map<String, StreamController<HarnessEvent>> _controllers = {};
  final int maxBufferedEvents;

  PersistentEventBus(this.persistence, {this.maxBufferedEvents = 4096}) {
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
    return _subscribe(threadId, afterSequence: afterSequence);
  }

  @override
  Stream<HarnessEvent> subscribeRun(
    String threadId,
    String runId, {
    int afterSequence = 0,
  }) {
    if (runId.trim().isEmpty) {
      throw ArgumentError.value(runId, 'runId', 'must not be empty');
    }
    return _subscribe(threadId, afterSequence: afterSequence, runId: runId);
  }

  Stream<HarnessEvent> _subscribe(
    String threadId, {
    required int afterSequence,
    String? runId,
  }) {
    final buffer = EventStreamBuffer(
      threadId: threadId,
      afterSequence: afterSequence,
      maxBufferedEvents: maxBufferedEvents,
    );
    final source = _controllers.putIfAbsent(
      threadId,
      () => StreamController<HarnessEvent>.broadcast(),
    );
    final sourceStream = runId == null
        ? source.stream
        : source.stream.where((event) => _eventBelongsToRun(event, runId));
    buffer.attach(sourceStream);
    unawaited(_replay(threadId, buffer, afterSequence, runId: runId));
    return buffer.stream;
  }

  Future<void> _replay(
    String threadId,
    EventStreamBuffer buffer,
    int afterSequence, {
    String? runId,
  }) async {
    final metadata = persistence;
    final runJournal = persistence;
    // Event sequence numbers are Thread-wide. A Run-specific replay can have
    // natural gaps where other Runs emitted events, so thread gap detection
    // must only run for an unfiltered replay.
    if (runId == null && metadata is EventReplayMetadata) {
      final window = await (metadata as EventReplayMetadata).eventWindow(
        threadId,
      );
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
    }
    final history = runId != null && runJournal is RunScopedEventJournal
        ? await (runJournal as RunScopedEventJournal).readRunEvents(
            threadId,
            runId,
            afterSequence: afterSequence,
          )
        : (await persistence.readEvents(
            threadId,
            afterSequence: afterSequence,
          )).where(
            (event) => runId == null || _eventBelongsToRun(event, runId),
          );
    if (runId == null &&
        history.isNotEmpty &&
        history.first.sequence > afterSequence + 1) {
      await buffer.fail(
        EventReplayGap(
          threadId: threadId,
          afterSequence: afterSequence,
          earliestSequence: history.first.sequence,
        ),
      );
      return;
    }
    await buffer.replay(history);
  }

  bool _eventBelongsToRun(HarnessEvent event, String runId) =>
      event.runId == runId || event.payload['runId'] == runId;

  @override
  Future<void> publish(HarnessEvent event) async {
    final ordered = persistence;
    final appended = ordered is StrictEventPersistence
        ? await (ordered as StrictEventPersistence).appendEventIfNext(event)
        : await _appendLegacy(event);
    if (!appended) return;
    _controllers[event.threadId]?.add(event);
  }

  /// Publishes an event whose durable append was already committed together
  /// with its checkpoint by an [AtomicHarnessPersistence] adapter.
  @override
  Future<void> publishCommitted(HarnessEvent event) async {
    _controllers[event.threadId]?.add(event);
  }

  Future<bool> _appendLegacy(HarnessEvent event) async {
    await persistence.appendEvent(event);
    return true;
  }

  Future<void> dispose() async {
    for (final controller in _controllers.values) {
      await controller.close();
    }
    _controllers.clear();
  }
}

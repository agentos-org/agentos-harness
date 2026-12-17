import 'dart:async';

import '../engine/harness_engine.dart';
import '../api/harness_result.dart';
import 'harness_event.dart';

/// A provider-free event DTO for the public Harness event boundary.
///
/// The DTO preserves the stable notification shape that integrations need:
/// an event [type], a lifecycle, and structured [data]. Harness correlation
/// fields remain at the envelope level so clients can resume or filter a
/// stream without parsing the payload.
final class HarnessEventDto {
  final String eventId;
  final String threadId;
  final String? turnId;
  final String? runId;
  final String? stepId;
  final String? callId;
  final int sequence;
  final DateTime timestamp;
  final String type;
  final String lifecycle;
  final Map<String, Object?> data;

  HarnessEventDto({
    required this.eventId,
    required this.threadId,
    required this.sequence,
    required this.timestamp,
    required this.type,
    required this.lifecycle,
    Map<String, Object?> data = const {},
    this.turnId,
    this.runId,
    this.stepId,
    this.callId,
  }) : data = Map.unmodifiable(data);

  factory HarnessEventDto.fromJson(Map<String, Object?> json) {
    final dataValue = json['data'] ?? json['payload'];
    return HarnessEventDto(
      eventId: json['eventId'] as String? ?? 'remote-event',
      threadId: json['threadId'] as String? ?? 'remote-thread',
      turnId: json['turnId'] as String?,
      runId: json['runId'] as String?,
      stepId: json['stepId'] as String?,
      callId: json['callId'] as String?,
      sequence: (json['sequence'] as num?)?.toInt() ?? 0,
      timestamp:
          DateTime.tryParse(json['timestamp'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      type: json['type'] as String? ?? 'agent.error',
      lifecycle: json['lifecycle'] as String? ?? 'info',
      data: _asObjectMap(dataValue),
    );
  }

  factory HarnessEventDto.fromHarness(HarnessEvent event) {
    return HarnessEventDto(
      eventId: event.eventId,
      threadId: event.threadId,
      turnId: event.turnId,
      runId: event.runId,
      stepId: event.stepId,
      callId: event.callId,
      sequence: event.sequence,
      timestamp: event.timestamp,
      type: event.type.wireName,
      lifecycle: event.lifecycle.name,
      data: event.payload,
    );
  }

  /// Serializes to the public Harness event shape.
  ///
  /// The internal event object remains available to in-process Harness
  /// consumers through [HarnessEngine.subscribe].
  Map<String, Object?> toJson() {
    return <String, Object?>{
      'eventId': eventId,
      'threadId': threadId,
      'turnId': turnId,
      'runId': runId,
      'stepId': stepId,
      'callId': callId,
      'sequence': sequence,
      'timestamp': timestamp.toUtc().toIso8601String(),
      'type': type,
      'lifecycle': lifecycle,
      'data': data,
    };
  }
}

typedef HarnessEventTransformer = HarnessEventDto? Function(HarnessEvent event);

/// Converts the internal event stream to the public Harness notification
/// stream. The default transformer keeps all event types, including planning,
/// context, approval, configuration, and Skill notifications.
final class HarnessEventProjector {
  final HarnessEventTransformer? transformer;

  const HarnessEventProjector({this.transformer});

  HarnessEventDto? project(HarnessEvent event) {
    return transformer?.call(event) ?? HarnessEventDto.fromHarness(event);
  }

  Stream<HarnessEventDto> projectStream(Stream<HarnessEvent> source) async* {
    await for (final event in source) {
      final projected = project(event);
      if (projected != null) yield projected;
    }
  }

  /// Pumps a Harness subscription into a callback-style push consumer.
  Future<void> push(
    Stream<HarnessEvent> source,
    FutureOr<void> Function(HarnessEventDto event) sink,
  ) async {
    await for (final event in projectStream(source)) {
      await sink(event);
    }
  }
}

extension HarnessEventStream on Stream<HarnessEvent> {
  Stream<HarnessEventDto> asHarnessEvents({
    HarnessEventTransformer? transformer,
  }) {
    return HarnessEventProjector(transformer: transformer).projectStream(this);
  }
}

extension HarnessEngineEventStream on HarnessEngine {
  /// Subscribes using the public Harness notification shape.
  Stream<HarnessEventDto> subscribeEvents(
    String threadId, {
    int afterSequence = 0,
    HarnessEventTransformer? transformer,
  }) {
    return subscribe(
      threadId,
      afterSequence: afterSequence,
    ).asHarnessEvents(transformer: transformer);
  }
}

extension HarnessRunHandleEventStream on HarnessRunHandle {
  /// The run-scoped public Harness notification stream.
  Stream<HarnessEventDto> get harnessEvents => events.asHarnessEvents();
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

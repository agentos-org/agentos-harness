import 'dart:async';
import 'dart:convert';

import '../api/harness_result.dart';
import '../engine/harness_engine.dart';
import '../events/harness_event.dart';
import '../events/harness_event_projection.dart';

/// Severity used by the human-readable Harness process log.
enum HarnessProcessLogLevel { debug, info, warning, error }

/// A compact, human-readable view of one Harness lifecycle event.
///
/// This is deliberately derived from [HarnessEvent] or [HarnessEventDto]. It
/// is not a second execution protocol and it does not replace the structured
/// event stream. The original event sequence and correlation IDs are retained
/// so a log line can be joined back to the event journal.
final class HarnessProcessLogEntry {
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
  final HarnessProcessLogLevel level;
  final String message;
  final Map<String, Object?> data;
  final bool includeIdentifiers;

  HarnessProcessLogEntry({
    required this.eventId,
    required this.threadId,
    required this.sequence,
    required this.timestamp,
    required this.type,
    required this.lifecycle,
    required this.level,
    required this.message,
    Map<String, Object?> data = const {},
    this.turnId,
    this.runId,
    this.stepId,
    this.callId,
    this.includeIdentifiers = true,
  }) : data = Map.unmodifiable(data);

  /// A one-line rendering suitable for `stdout.writeln` or a `.log` file.
  String get line => const HarnessProcessLogTextFormatter().format(this);

  bool get isTerminal =>
      type == 'run.completed' ||
      type == 'run.failed' ||
      type == 'run.cancelled';

  Map<String, Object?> toJson() => <String, Object?>{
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
    'level': level.name,
    'message': message,
    'data': data,
    'line': line,
  };
}

/// Renders process entries in the same conventional application-log layout
/// used by [HarnessTraceTextFormatter].
final class HarnessProcessLogTextFormatter {
  final String loggerName;
  final bool includeData;

  const HarnessProcessLogTextFormatter({
    this.loggerName = 'harness-process',
    this.includeData = false,
  });

  String format(HarnessProcessLogEntry entry) {
    final timestamp = entry.timestamp.toUtc().toIso8601String();
    final scope = [
      if (entry.runId != null && entry.runId!.isNotEmpty) entry.runId,
      if (entry.turnId != null && entry.turnId!.isNotEmpty) entry.turnId,
      if (entry.stepId != null && entry.stepId!.isNotEmpty) entry.stepId,
      if ((entry.runId == null || entry.runId!.isEmpty) &&
          (entry.turnId == null || entry.turnId!.isEmpty) &&
          (entry.stepId == null || entry.stepId!.isEmpty) &&
          entry.threadId.isNotEmpty)
        entry.threadId,
    ].join('/');
    final fields = [
      'seq=${entry.sequence}',
      if (entry.includeIdentifiers && scope.isNotEmpty) 'scope=$scope',
      'type=${entry.type}',
    ].join(' ');
    final data = includeData && entry.data.isNotEmpty
        ? ' data=${jsonEncode(entry.data)}'
        : '';
    return '$timestamp ${entry.level.name.toUpperCase()} [$loggerName] '
        '$fields ${entry.message}$data';
  }
}

/// Allows an application to localize or customize the process log text.
typedef HarnessProcessLogMessageBuilder = String Function(
  String type,
  String lifecycle,
  Map<String, Object?> data,
);

/// Sink used by an Engine or a process-log stream consumer.
typedef HarnessProcessLogSink = FutureOr<void> Function(
  HarnessProcessLogEntry entry,
);

/// Converts structured Harness events into concise process log entries.
///
/// Agent token deltas are suppressed by default because they can produce a
/// very noisy log. Set [includeAgentDeltas] to `true` when a token-level trace
/// is useful. Set [includeData] to `true` only when the sink is appropriate for
/// model output and tool-result data, since those fields may contain sensitive
/// business content.
final class HarnessProcessLogFormatter {
  final bool includeAgentDeltas;
  final bool includeData;
  final bool includeIdentifiers;
  final int maxTextLength;
  final HarnessProcessLogMessageBuilder? messageBuilder;

  const HarnessProcessLogFormatter({
    this.includeAgentDeltas = false,
    this.includeData = false,
    this.includeIdentifiers = true,
    this.maxTextLength = 240,
    this.messageBuilder,
  }) : assert(maxTextLength > 0);

  HarnessProcessLogEntry? format(HarnessEvent event) {
    return _format(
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
      payload: event.payload,
    );
  }

  /// Formats the event representation received by a remote HTTP client. The
  /// resulting log entry has the same shape as a local one.
  HarnessProcessLogEntry? formatRemote(HarnessEventDto event) {
    return _format(
      eventId: event.eventId,
      threadId: event.threadId,
      turnId: event.turnId,
      runId: event.runId,
      stepId: event.stepId,
      callId: event.callId,
      sequence: event.sequence,
      timestamp: event.timestamp,
      type: event.type,
      lifecycle: event.lifecycle,
      payload: event.data,
    );
  }

  String? formatLine(HarnessEvent event) => format(event)?.line;

  String? formatRemoteLine(HarnessEventDto event) => formatRemote(event)?.line;

  HarnessProcessLogEntry? _format({
    required String eventId,
    required String threadId,
    required String? turnId,
    required String? runId,
    required String? stepId,
    required String? callId,
    required int sequence,
    required DateTime timestamp,
    required String type,
    required String lifecycle,
    required Map<String, Object?> payload,
  }) {
    if (type == 'agent.chunk' &&
        lifecycle == EventLifecycle.delta.name &&
        !includeAgentDeltas) {
      return null;
    }
    final message =
        messageBuilder?.call(type, lifecycle, payload) ??
        _defaultMessage(type, lifecycle, payload);
    final safeMessage = _singleLine(message, maxTextLength);
    // Queue notifications are emitted before a run is launched, so their
    // envelope has no runId yet. The Engine still puts the assigned IDs in the
    // payload; promote them for a useful correlation scope in the display log.
    final effectiveTurnId = turnId ?? _string(payload['turnId']);
    final effectiveRunId = runId ?? _string(payload['runId']);
    return HarnessProcessLogEntry(
      eventId: eventId,
      threadId: threadId,
      turnId: effectiveTurnId,
      runId: effectiveRunId,
      stepId: stepId,
      callId: callId,
      sequence: sequence,
      timestamp: timestamp,
      type: type,
      lifecycle: lifecycle,
      level: _level(type, lifecycle),
      message: safeMessage,
      data: includeData ? _boundedMap(payload, maxTextLength) : const {},
      includeIdentifiers: includeIdentifiers,
    );
  }

  HarnessProcessLogLevel _level(String type, String lifecycle) {
    if (lifecycle == EventLifecycle.failed.name ||
        type.endsWith('.failed') ||
        type == 'agent.error') {
      return HarnessProcessLogLevel.error;
    }
    if (lifecycle == EventLifecycle.delta.name) {
      return HarnessProcessLogLevel.debug;
    }
    if (type == 'run.paused' ||
        type == 'approval.required' ||
        type == 'context.budget_exceeded' ||
        type == 'command.queued' ||
        type == 'tool.cancelled') {
      return HarnessProcessLogLevel.warning;
    }
    return HarnessProcessLogLevel.info;
  }

  String _defaultMessage(
    String type,
    String lifecycle,
    Map<String, Object?> data,
  ) {
    final commandType = _string(data['commandType']);
    final reason =
        _string(data['reason']) ??
        _string(data['rationale']) ??
        _string(data['message']) ??
        _string(data['error']);
    final functionCall = _asMap(data['functionCall']);
    final functionName =
        _string(data['functionName']) ?? _string(functionCall?['name']);
    final toolId = _string(data['toolId']);
    final output =
        _string(data['output']) ??
        _string(data['content']) ??
        _string(data['text']);
    final finishReason = _string(data['finishReason']);
    final llmConfig = _asMap(data['llmConfig']);
    final model = _string(data['model']) ?? _string(llmConfig?['model']);

    return switch (type) {
      'command.queued' =>
        'Command queued${commandType == null ? '' : ': $commandType'}',
      'command.accepted' =>
        'Command accepted${commandType == null ? '' : ': $commandType'}',
      'command.rejected' => 'Command rejected${_suffix(reason)}',
      'run.started' => 'Run started${_suffix(model, prefix: 'model=')}',
      'run.paused' => 'Run paused; resume is required',
      'run.resumed' => 'Run resumed',
      'run.cancelled' => 'Run cancelled${_suffix(reason)}',
      'run.completed' => 'Run completed${_suffix(output)}',
      'run.failed' => 'Run failed${_suffix(reason)}',
      'plan.started' =>
        'Plan started${_suffix(_string(data['planId']))}'
            '${_suffix(_string(data['stepCount']), prefix: 'steps=')}',
      'plan.updated' => 'Plan updated',
      'plan.completed' => 'Plan completed',
      'plan.revised' => 'Plan revised',
      'plan.critique_started' => 'Plan critic started',
      'plan.critiqued' =>
        'Plan critic decision${_suffix(_string(data['action']))}',
      'plan.replanning' =>
        'Plan re-planning${_suffix(_string(data['action']))}',
      'turn.started' => 'Turn started${_suffix(_string(data['input']))}',
      'turn.paused' => 'Turn paused',
      'turn.resumed' => 'Turn resumed',
      'turn.cancelled' => 'Turn cancelled',
      'turn.superseded' => 'Turn superseded; replacement queued',
      'turn.forked' => 'Turn forked',
      'step.started' =>
        'Step started${_suffix(_string(data['title']))}'
            '${_suffix(_string(data['attempt']), prefix: 'attempt=')}',
      'step.completed' => 'Step completed${_suffix(_string(data['stepId']))}',
      'step.failed' =>
        'Step failed${_suffix(reason ?? _string(data['stepId']))}',
      'agent.chunk' => switch (lifecycle) {
        'started' =>
          'Model request started${_suffix(model, prefix: 'model=')}'
              '${_suffix(_string(data['attemptId']), prefix: 'id=')}',
        'delta' => _modelDeltaMessage(data),
        'completed' =>
          'Model response completed'
              '${_suffix(finishReason, prefix: 'finish=')}'
              '${_suffix(_string(data['functionCallCount']), prefix: 'toolCalls=')}',
        'failed' => 'Model request failed${_suffix(reason)}',
        _ => 'Model event',
      },
      'model.request_timing' =>
        'Model request ${data['steered'] == true ? 'steered' : data['interrupted'] ?? lifecycle}${_suffix(_string(data['model']))}'
            '${_suffix(_string(data['attemptId']), prefix: 'id=')}'
            '${_suffix(_string(data['cancelRequestedMs']), prefix: 'cancelMs=')}'
            '${_suffix(_string(data['timeoutReason']), prefix: 'timeoutReason=')}'
            '${_suffix(_string(data['lastProgressMs']), prefix: 'lastProgressMs=')}'
            '${_suffix(_string(data['durationMs']), prefix: 'durationMs=')}'
            '${_suffix(_string(data['deltaForwardCount']), prefix: 'deltaForwardCount=')}'
            '${_suffix(_string(data['deltaForwardMs']), prefix: 'deltaForwardMs=')}'
            '${_providerTimings(data['providerAttempts'])}'
            '${_suffix(_string(data['timeToFirstVisibleOutputMs']), prefix: 'firstOutputMs=')}',
      'agent.message' =>
        '${_string(data['role']) ?? 'Agent'} message${_suffix(output)}',
      'agent.function_call' => 'Model requested tool${_suffix(functionName)}',
      'agent.done' => 'Agent output ready${_suffix(output)}',
      'agent.error' => 'Agent error${_suffix(reason)}',
      'tool.started' => 'Tool started${_toolSuffix(toolId, functionName)}',
      'tool.data' => 'Tool data${_suffix(_string(data['data']))}',
      'tool.completed' => 'Tool completed${_toolSuffix(toolId, functionName)}',
      'tool.failed' =>
        'Tool failed${_toolSuffix(toolId, functionName)}${_suffix(reason)}',
      'tool.cancelled' =>
        'Tool cancellation requested${_toolSuffix(toolId, functionName)}; '
            'side-effect status is unknown',
      'context.selected' =>
        'Context selected${_suffix(_count(data['toolIds']), prefix: 'tools=')}',
      'context.compacted' =>
        'Context compacted${_suffix(_string(data['estimatedTokens']), prefix: 'tokens=')}',
      'context.externalized' =>
        'Context externalized${_suffix(_count(data['artifactIds']), prefix: 'artifacts=')}',
      'context.retrieved' =>
        'Context retrieved${_suffix(_count(data['artifactIds']), prefix: 'artifacts=')}',
      'context.budget_exceeded' => 'Context budget exceeded',
      'skill.resolution_started' => 'Skill resolution started',
      'skill.selected' =>
        'Skills selected${_suffix(_count(data['skillIds']), prefix: 'count=')}',
      'skill.loaded' => 'Skill loaded${_suffix(_string(data['skillId']))}',
      'skill.activated' => 'Skills activated',
      'skill.resolution_failed' => 'Skill resolution failed${_suffix(reason)}',
      'approval.required' =>
        'Approval required${_toolSuffix(toolId, functionName)}',
      'approval.resolved' =>
        'Approval ${data['approved'] == true ? 'granted' : 'denied'}',
      'config.updated' => 'Default model configuration updated',
      'config.resolved' => 'Model configuration resolved',
      'config.bound' => 'Model configuration bound to run',
      'run.model_rebound' => 'Paused run rebound to a new model',
      _ => 'Harness event: $type ($lifecycle)',
    };
  }

  String _providerTimings(Object? attempts) {
    if (attempts is! List || attempts.isEmpty) return '';
    final last = attempts.last;
    if (last is! Map) return '';
    // Use only numeric milestones. The event retains the full attempt list.
    return [
      for (final key in const [
        'queueMs',
        'sendMs',
        'responseHeadersMs',
        'firstByteMs',
        'firstProgressMs',
        'clientClosedMs',
      ])
        if (last[key] is int) ' $key=${last[key]}',
    ].join();
  }

  String _modelDeltaMessage(Map<String, Object?> data) {
    final text = _string(data['text']);
    if (text != null) return 'Model delta: $text';
    final reasoning = _string(data['reasoning']);
    if (reasoning != null) return 'Model reasoning delta: $reasoning';
    if (data['toolCallDeltas'] is List) return 'Model tool-call delta';
    return 'Model delta';
  }

  String _toolSuffix(String? toolId, String? functionName) {
    final value = [
      if (toolId != null && toolId.isNotEmpty) toolId,
      if (functionName != null && functionName.isNotEmpty) functionName,
    ].join('.');
    return value.isEmpty ? '' : ': $value';
  }

  String _suffix(String? value, {String prefix = ''}) {
    if (value == null || value.isEmpty) return '';
    return ': ${prefix.isEmpty ? value : '$prefix$value'}';
  }

  String? _string(Object? value) {
    if (value == null) return null;
    if (value is String) return value.isEmpty ? null : value;
    if (value is num || value is bool) return value.toString();
    return _singleLine(value.toString(), maxTextLength);
  }

  String? _count(Object? value) {
    if (value is Iterable) return value.length.toString();
    if (value is Map) return value.length.toString();
    return _string(value);
  }
}

/// Projects local or remote Harness events into a stream that can be printed,
/// stored, or shown in a UI.
final class HarnessProcessLogProjector {
  final HarnessProcessLogFormatter formatter;

  const HarnessProcessLogProjector({
    this.formatter = const HarnessProcessLogFormatter(),
  });

  HarnessProcessLogEntry? project(HarnessEvent event) =>
      formatter.format(event);

  HarnessProcessLogEntry? projectRemote(HarnessEventDto event) =>
      formatter.formatRemote(event);

  Stream<HarnessProcessLogEntry> projectStream(
    Stream<HarnessEvent> source,
  ) async* {
    await for (final event in source) {
      final entry = project(event);
      if (entry != null) yield entry;
    }
  }

  Stream<HarnessProcessLogEntry> projectRemoteStream(
    Stream<HarnessEventDto> source,
  ) async* {
    await for (final event in source) {
      final entry = projectRemote(event);
      if (entry != null) yield entry;
    }
  }

  Future<void> push(
    Stream<HarnessEvent> source,
    HarnessProcessLogSink sink,
  ) async {
    await for (final entry in projectStream(source)) {
      await sink(entry);
    }
  }

  Future<void> pushRemote(
    Stream<HarnessEventDto> source,
    HarnessProcessLogSink sink,
  ) async {
    await for (final entry in projectRemoteStream(source)) {
      await sink(entry);
    }
  }
}

extension HarnessProcessLogEventStream on Stream<HarnessEvent> {
  Stream<HarnessProcessLogEntry> asHarnessProcessLogs({
    HarnessProcessLogFormatter formatter = const HarnessProcessLogFormatter(),
  }) {
    return HarnessProcessLogProjector(formatter: formatter).projectStream(this);
  }
}

extension HarnessProcessLogRemoteStream on Stream<HarnessEventDto> {
  Stream<HarnessProcessLogEntry> asHarnessProcessLogs({
    HarnessProcessLogFormatter formatter = const HarnessProcessLogFormatter(),
  }) {
    return HarnessProcessLogProjector(formatter: formatter)
        .projectRemoteStream(this);
  }
}

extension HarnessProcessLogEngine on HarnessEngine {
  /// Subscribes to a local Engine as a human-readable process log stream.
  Stream<HarnessProcessLogEntry> subscribeProcessLogs(
    String threadId, {
    int afterSequence = 0,
    HarnessProcessLogFormatter formatter = const HarnessProcessLogFormatter(),
  }) {
    return subscribe(
      threadId,
      afterSequence: afterSequence,
    ).asHarnessProcessLogs(formatter: formatter);
  }
}

extension HarnessProcessLogRunHandle on HarnessRunHandle {
  /// Projects the run-scoped native event stream into process log entries.
  Stream<HarnessProcessLogEntry> get processLogs =>
      events.asHarnessProcessLogs();
}

String _singleLine(String value, int maxLength) {
  final normalized = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (normalized.length <= maxLength) return normalized;
  if (maxLength <= 1) return normalized.substring(0, maxLength);
  return '${normalized.substring(0, maxLength - 1)}…';
}

Map<String, Object?> _boundedMap(
  Map<String, Object?> value,
  int maxTextLength,
) {
  return value.map(
    (key, item) => MapEntry(key, _boundedValue(item, maxTextLength)),
  );
}

Object? _boundedValue(Object? value, int maxTextLength) {
  if (value is String) return _singleLine(value, maxTextLength);
  if (value is Map) {
    return value.map(
      (key, item) =>
          MapEntry(key.toString(), _boundedValue(item, maxTextLength)),
    );
  }
  if (value is Iterable) {
    return value
        .take(32)
        .map((item) => _boundedValue(item, maxTextLength))
        .toList(growable: false);
  }
  return value;
}

Map<String, Object?>? _asMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  return null;
}

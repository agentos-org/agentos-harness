import 'dart:async';
import 'dart:convert';

/// Direction of a diagnostic message at a Harness boundary.
enum HarnessTraceDirection { send, receive }

/// Boundary that produced or consumed a diagnostic message.
enum HarnessTraceChannel { harness, model, tool, http, sse }

/// A host-provided second-stage redactor. It receives the already bounded and
/// credential-redacted payload and must return a JSON-compatible map.
typedef HarnessTraceRedactor = Map<String, Object?> Function(
  Map<String, Object?> payload,
);

/// Controls verbosity and payload safety for the opt-in wire trace.
///
/// Trace is intended for development and integration tests. Payloads are
/// included by default because the purpose of this trace is to show what was
/// sent and received, while credential-like fields are always redacted.
final class HarnessTraceOptions {
  final bool includePayload;
  final bool includeModelDeltas;
  final bool includeToolResults;
  final int maxTextLength;
  final HarnessTraceRedactor? redactor;

  const HarnessTraceOptions({
    this.includePayload = true,
    this.includeModelDeltas = false,
    this.includeToolResults = true,
    this.maxTextLength = 4000,
    this.redactor,
  }) : assert(maxTextLength > 0);
}

/// One diagnostic message crossing a Harness, Model, Tool, HTTP, or SSE
/// boundary.
final class HarnessTraceEntry {
  final DateTime timestamp;
  final HarnessTraceDirection direction;
  final HarnessTraceChannel channel;
  final String operation;
  final String? threadId;
  final String? turnId;
  final String? runId;
  final String? stepId;
  final Map<String, Object?> payload;

  HarnessTraceEntry({
    required this.direction,
    required this.channel,
    required this.operation,
    Map<String, Object?> payload = const {},
    DateTime? timestamp,
    this.threadId,
    this.turnId,
    this.runId,
    this.stepId,
  }) : timestamp = timestamp ?? DateTime.now().toUtc(),
       payload = Map.unmodifiable(payload);

  /// Text output suitable for a test or integration `.log` file.
  ///
  /// The default formatter keeps the entry on one line so every trace event
  /// remains a separately searchable log record. Use
  /// [HarnessTraceTextFormatter] directly when a different logger name or a
  /// readable multi-line payload is preferred.
  String get line => const HarnessTraceTextFormatter().format(this);

  Map<String, Object?> toJson() => <String, Object?>{
    'timestamp': timestamp.toUtc().toIso8601String(),
    'direction': direction.name,
    'channel': channel.name,
    'operation': operation,
    'threadId': threadId,
    'turnId': turnId,
    'runId': runId,
    'stepId': stepId,
    'payload': payload,
    'line': line,
  };
}

/// Renders trace entries in a conventional application-log layout.
///
/// The default is a single line so it works well with terminal output and
/// line-oriented collectors. Set [multilinePayload] for a readable local
/// `.log` file when request/response bodies need to be inspected manually.
final class HarnessTraceTextFormatter {
  final String loggerName;
  final bool multilinePayload;

  const HarnessTraceTextFormatter({
    this.loggerName = 'harness-trace',
    this.multilinePayload = false,
  });

  String format(HarnessTraceEntry entry) {
    final timestamp = entry.timestamp.toUtc().toIso8601String();
    final level = entry.operation.toLowerCase().contains('error')
        ? 'ERROR'
        : 'DEBUG';
    final direction = entry.direction == HarnessTraceDirection.send
        ? 'OUT'
        : 'IN';
    final scope = [
      if (entry.runId != null && entry.runId!.isNotEmpty) entry.runId,
      if (entry.turnId != null && entry.turnId!.isNotEmpty) entry.turnId,
      if (entry.stepId != null && entry.stepId!.isNotEmpty) entry.stepId,
      if ((entry.runId == null || entry.runId!.isEmpty) &&
          (entry.turnId == null || entry.turnId!.isEmpty) &&
          (entry.stepId == null || entry.stepId!.isEmpty) &&
          entry.threadId != null &&
          entry.threadId!.isNotEmpty)
        entry.threadId,
    ].join('/');
    final correlation = scope.isEmpty ? '' : ' scope=$scope';
    final header =
        '$timestamp $level [$loggerName] $direction '
        '${entry.channel.name}.${entry.operation}$correlation';
    if (entry.payload.isEmpty) return header;
    if (!multilinePayload) {
      return '$header payload=${jsonEncode(entry.payload)}';
    }
    final pretty = const JsonEncoder.withIndent('  ').convert(entry.payload);
    return '$header payload:\n$pretty';
  }
}

/// Receives opt-in diagnostic trace entries.
typedef HarnessTraceSink = FutureOr<void> Function(HarnessTraceEntry entry);

/// Redacts credential-like fields and bounds recursively nested values before
/// they are written to a diagnostic trace.
Map<String, Object?> tracePayload(
  Map<String, Object?> payload, {
  HarnessTraceOptions options = const HarnessTraceOptions(),
}) {
  if (!options.includePayload) return const {'omitted': true};
  final bounded = _traceMap(payload, options);
  final redactor = options.redactor;
  if (redactor == null) return bounded;
  // Re-run the built-in redaction after the host hook so a hook cannot
  // accidentally re-introduce a credential-like field.
  return _traceMap(redactor(Map.unmodifiable(bounded)), options);
}

Map<String, Object?> _traceMap(
  Map<String, Object?> payload,
  HarnessTraceOptions options,
) {
  return payload.map((key, value) {
    final normalized = key.toLowerCase().replaceAll('-', '_');
    if (_isSensitiveKey(normalized) ||
        normalized == 'data_base64' ||
        normalized == 'database64' ||
        (normalized == 'value' && payload['kind'] == 'base64')) {
      return MapEntry(key, '<redacted>');
    }
    return MapEntry(key, _traceValue(value, options));
  });
}

Object? _traceValue(Object? value, HarnessTraceOptions options) {
  if (value is String) {
    if (value.startsWith('data:image/')) return '<redacted-image>';
    if (value.length <= options.maxTextLength) return value;
    return '${value.substring(0, options.maxTextLength - 1)}…';
  }
  if (value is Map) {
    return _traceMap(
      value.map((key, item) => MapEntry(key.toString(), item)),
      options,
    );
  }
  if (value is Iterable) {
    return value
        .take(64)
        .map((item) => _traceValue(item, options))
        .toList(growable: false);
  }
  return value;
}

bool _isSensitiveKey(String key) {
  if (key == 'api_key' || key == 'apikey' || key == 'authorization') {
    return true;
  }
  return key.contains('password') ||
      key.contains('secret') ||
      key.endsWith('_token') ||
      key == 'token' ||
      key == 'credential';
}

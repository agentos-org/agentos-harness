import 'dart:convert';
import 'dart:math';

import '../agent/agent_message.dart';
import '../api/harness_result.dart';

/// Text-only input to the completion gate. Count JSON escaping, separators and
/// attribution against the budget, including when a receipt is itself JSON.
({String json, Set<String> toolRefs}) buildVerificationContext({
  required int maxBytes,
  required String goal,
  required String proposedAnswer,
  required List<AgentMessage> steers,
  required List<AgentMessage> messages,
  required List<ToolCallRecord> toolCalls,
}) {
  final evidence = _packEvidence(messages, toolCalls, maxBytes ~/ 2);
  final calls = <Map<String, Object?>>[];
  final corrections = <String>[];
  final context = <String, Object?>{
    'goal': '',
    if (steers.isNotEmpty) 'originalGoal': '',
    'corrections': corrections,
    'proposedAnswer': '',
    'toolCalls': calls,
    'evidence': evidence,
    if (evidence.length < toolCalls.length) 'evidenceTruncated': true,
    'toolCallsTruncated': true,
  };

  final current = steers.isEmpty ? goal : steers.last.content;
  final fields = steers.isEmpty ? 2 : 3;
  final cap = min(maxBytes ~/ 6, (maxBytes - _size(context)) ~/ fields);
  context['goal'] = _bounded(current, cap);
  if (steers.isNotEmpty) context['originalGoal'] = _bounded(goal, cap);
  context['proposedAnswer'] = _bounded(proposedAnswer, cap);
  var spare = maxBytes - _size(context);
  for (final message in steers.reversed.take(4)) {
    if (spare < 20) break;
    final text = _bounded(message.content, min(500, spare - 3));
    spare -= _size(text) + (corrections.isEmpty ? 0 : 1);
    corrections.insert(0, text);
  }
  for (final call in toolCalls.reversed.take(20)) {
    final entry = {
      'id': 'tool:${call.callId}',
      'function': call.functionName,
      'status': call.status,
      'sideEffectStatus': call.sideEffectStatus,
    };
    final cost = _size(entry) + (calls.isEmpty ? 0 : 1);
    if (cost > spare) break;
    spare -= cost;
    calls.add(entry);
  }
  if (calls.length == toolCalls.length) context.remove('toolCallsTruncated');
  return (
    json: jsonEncode(context),
    toolRefs: {for (final item in evidence) item['id'] as String},
  );
}

List<Map<String, Object?>> _packEvidence(
  List<AgentMessage> messages,
  List<ToolCallRecord> calls,
  int budget,
) {
  final results = <String, AgentMessage>{};
  // Reused call IDs cannot identify which receipt a verdict cites.
  final unique = <String>{};
  final ambiguous = <String>{};
  for (final call in calls) {
    if (!unique.add(call.callId)) ambiguous.add(call.callId);
  }
  final sources = <String, Map>{};
  for (final message in messages) {
    final id = message.toolCallId;
    if (message.role == AgentMessageRole.tool && id != null) {
      results[id] = message;
    }
    final functions = message.metadata['functionCalls'];
    if (message.role != AgentMessageRole.assistant || functions is! List) {
      continue;
    }
    for (final call in functions.whereType<Map>()) {
      if (call['id'] case final String id) sources[id] = call;
    }
  }

  final packed = <int, Map<String, Object?>>{};
  // One byte for '[', then charge each item its following comma or ']'.
  var remaining = budget - 1;
  // Prioritize completed calls over historical errors, but retain the original
  // chronology and independent IDs even for repeated reads of the same source.
  for (final completed in [true, false]) {
    final pending = <_Receipt>[];
    for (var i = calls.length - 1; i >= 0 && remaining >= 32; i--) {
      final call = calls[i];
      if ((call.status == 'completed' && call.error == null) != completed) {
        continue;
      }
      if (ambiguous.contains(call.callId)) continue;
      final message = results[call.callId];
      if (message == null ||
          call.callId.isEmpty ||
          message.content.trim().isEmpty) {
        continue;
      }
      final receipt = _Receipt(
        i,
        call,
        message.content,
        sources[call.callId],
        metadataLimit: min(256, budget ~/ 8),
      );
      // Reserve a useful excerpt per call before growing any individual one.
      final cost = _size(receipt.entry) + 1 + receipt.reservation;
      if (cost > remaining) continue;
      remaining -= cost;
      pending.add(receipt);
    }
    // Small receipts return their unused share to longer ones.
    pending.sort((a, b) => a.bytes.compareTo(b.bytes));
    for (var i = 0; i < pending.length; i++) {
      final receipt = pending[i];
      final reserved = receipt.reservation;
      final cap = reserved + remaining ~/ (pending.length - i);
      final content = _bounded(receipt.content, cap);
      remaining -= _size(content) - 2 - reserved;
      packed[receipt.index] = receipt.entry..['content'] = content;
    }
  }
  return [for (final index in packed.keys.toList()..sort()) packed[index]!];
}

final class _Receipt {
  final int index;
  final Map<String, Object?> entry;
  String content;
  late final int bytes = _size(content) - 2; // Quotes included in entry.

  int get reservation => min(bytes, 96);

  _Receipt(
    this.index,
    ToolCallRecord call,
    this.content,
    Map? source, {
    required int metadataLimit,
  }) : entry = {
         'id': 'tool:${call.callId}',
         'status': call.status,
         'content': '',
       } {
    // A tool result must never choose its own reference. Only propagate
    // source selectors, never the full arguments (prompts, secrets, etc.).
    final args = source != null && source['name'] == call.functionName
        ? source['arguments']
        : null;
    if (args is Map) {
      for (final key in [
        'path',
        'filePath',
        'imageId',
        'artifactId',
        'resourceId',
      ]) {
        if (args[key] case final String value) {
          entry['source'] = {key: _bounded(value, metadataLimit)};
          break;
        }
      }
    }

    // Preserve arbitrary text, structured results and already-clipped JSON
    // verbatim unless the tool provided a dedicated observation.
    if (!content.trimLeft().startsWith('{')) return;
    final Map<String, dynamic> result;
    try {
      result = jsonDecode(content) as Map<String, dynamic>;
    } on FormatException {
      return;
    }
    final observation = result['observation'];
    if (observation is! String || observation.trim().isEmpty) return;
    content = observation;
    if (result['truncated'] == true) entry['truncated'] = true;
    // Avoid repeating resource lists, token counters and other diagnostics.
    // Keep source identifiers and qualifications separate from the text.
    // Keep other result fields (including counterevidence such as an exit
    // code). Strip only the observation envelope's redundant diagnostics.
    const diagnostics = {
      'observation',
      'usage',
      'reasoningChars',
      'contentChars',
      'maxOutputTokens',
      'images',
      'imageResources',
      'vision',
      'modelId',
      'truncated',
    };
    result.removeWhere((key, _) => diagnostics.contains(key));
    final image = result['image'];
    if (image is Map && image['imageId'] == result['imageId']) {
      image.remove('imageId');
    }
    if (result.isNotEmpty) {
      entry['details'] = _size(result) <= metadataLimit
          ? result
          : _bounded(jsonEncode(result), metadataLimit);
    }
  }
}

int _size(Object? value) => utf8.encode(jsonEncode(value)).length;

/// Take both ends, without splitting a Unicode scalar or a JSON escape.
String _bounded(String text, int cap) {
  if (text.length <= cap && _size(text) - 2 <= cap) return text;
  const marker = ' [truncated] ';
  var low = 0;
  var high = min(text.length, cap - marker.length);
  String excerpt(int units) {
    var left = (units + 1) ~/ 2;
    var right = text.length - units ~/ 2;
    if (left > 0 && _highSurrogate(text.codeUnitAt(left - 1))) left--;
    if (right > 0 && _highSurrogate(text.codeUnitAt(right - 1))) right++;
    return '${text.substring(0, left)}$marker${text.substring(min(right, text.length))}';
  }

  while (low < high) {
    final mid = (low + high + 1) ~/ 2;
    if (_size(excerpt(mid)) - 2 <= cap) {
      low = mid;
    } else {
      high = mid - 1;
    }
  }
  return excerpt(low);
}

bool _highSurrogate(int code) => code >= 0xd800 && code <= 0xdbff;

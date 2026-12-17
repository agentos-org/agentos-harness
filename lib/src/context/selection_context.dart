import 'dart:convert';

import '../agent/agent_message.dart';

/// A bounded view of real conversation turns shared by selection and review.
/// Tool observations (including synthetic image user messages) are separate
/// from user intent. History is removed as complete user/assistant groups.
final class SelectionContext {
  const SelectionContext._();

  static Map<String, Object?> fromMessages(
    List<AgentMessage> messages, {
    required String instruction,
    int maxBytes = 8192,
  }) {
    final conversation = <Map<String, Object?>>[];
    for (final message in messages) {
      if (message.metadata['harnessToolImages'] == true ||
          (message.role != AgentMessageRole.user &&
              message.role != AgentMessageRole.assistant) ||
          message.content.trim().isEmpty) {
        continue;
      }
      if (message.role == AgentMessageRole.assistant &&
          message.metadata['functionCalls'] != null) {
        continue;
      }
      conversation.add({
        'role': message.role.name,
        'content': message.content,
        if (message.metadata['harnessTurnId'] is String)
          'turnId': message.metadata['harnessTurnId'],
      });
    }
    return fit(
      {
        'recentConversation': conversation,
        'recentToolResults': messages
            .where((m) => m.role == AgentMessageRole.tool)
            .toList()
            .reversed
            .take(3)
            .map((m) => {'content': m.content, 'callId': m.toolCallId})
            .toList(),
      },
      instruction: instruction,
      maxBytes: maxBytes,
    );
  }

  static Map<String, Object?> fit(
    Map<String, Object?> context, {
    required String instruction,
    required int maxBytes,
  }) {
    if (maxBytes < 512) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'must be at least 512');
    }
    final history = <List<Map<String, Object?>>>[];
    var group = <Map<String, Object?>>[];
    final raw = context['recentConversation'];
    String? progress = context['currentProgress'] as String?;
    if (raw is List) {
      for (final item in raw.whereType<Map>()) {
        if (item['content'] is! String) continue;
        final entry = Map<String, Object?>.from(item);
        if (entry['role'] == 'user') {
          if (group.length > 1) history.add(group);
          group = [entry];
        } else if (entry['role'] == 'assistant') {
          progress = entry['content'] as String;
          if (group.isNotEmpty) group.add(entry);
        }
      }
      // The current user's execution messages belong in progress, not in a
      // historical completed turn. A changed/steered instruction is kept below.
      if (group.length > 1 && group.first['content'] != instruction) {
        history.add(group);
      }
    }
    final kept = <List<Map<String, Object?>>>[];
    final execution = <Object?>[];
    var current = instruction;
    var truncated = false;
    Map<String, Object?> result() => {
      'goal': current,
      if (kept.isNotEmpty) 'originalTask': kept.first.first['content'],
      'recentConversation': [
        for (final pair in kept) ...pair,
        {'role': 'user', 'content': current},
      ],
      if (progress != null && progress.isNotEmpty) 'currentProgress': progress,
      if (execution.isNotEmpty) 'recentExecutionContext': execution,
      'contextAudit': {
        'budgetBytes': maxBytes,
        'retainedHistoryGroups': kept.length,
        'omittedHistoryGroups': history.length - kept.length,
        'instructionTruncated': truncated,
        'usedBytes': 0,
      },
    };
    int size() => utf8.encode(jsonEncode(result())).length + 8;
    // Progress is optional; current intent always takes precedence.
    if (size() > maxBytes) progress = null;
    if (size() > maxBytes) {
      truncated = true;
      final runes = instruction.runes.toList();
      var low = 0;
      var high = runes.length;
      while (low < high) {
        final mid = (low + high + 1) ~/ 2;
        current = '${String.fromCharCodes(runes.take(mid))}…';
        if (size() <= maxBytes) {
          low = mid;
        } else {
          high = mid - 1;
        }
      }
      current = '${String.fromCharCodes(runes.take(low))}…';
    }
    // Retain a contiguous suffix of complete turns, never half a pair.
    for (final pair in history.reversed) {
      kept.insert(0, pair);
      if (size() > maxBytes) {
        kept.removeAt(0);
        break;
      }
    }
    final observations = context['recentToolResults'];
    if (observations is List) {
      for (final observation in observations.take(3)) {
        execution.add(observation);
        if (size() > maxBytes) {
          execution.removeLast();
          break;
        }
      }
    }
    final packed = result();
    for (var i = 0; i < 3; i++) {
      (packed['contextAudit'] as Map)['usedBytes'] = utf8
          .encode(jsonEncode(packed))
          .length;
    }
    // Reserve audit accounting overhead too. Very small budgets are rejected
    // by the caller rather than submitting an oversized request.
    return packed;
  }
}

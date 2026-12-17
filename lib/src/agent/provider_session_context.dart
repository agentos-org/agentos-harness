import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../persistence/provider_session_store.dart';
import 'agent_message.dart';
import 'content_part.dart';

String? providerAssistantDigest(String? text) =>
    text == null || text.trim().isEmpty
    ? null
    : sha256.convert(utf8.encode(text)).toString();

int _anchor(List<AgentMessage> messages, ProviderSessionBinding binding) {
  final digest = binding.lastAssistantDigest;
  if (digest == null) return -1;
  return messages.lastIndexWhere(
    (message) =>
        message.role == AgentMessageRole.assistant &&
        providerAssistantDigest(message.content) == digest,
  );
}

/// An edited or compacted transcript must not resume an unrelated native
/// history. A caller that supplies only a new user message remains supported.
bool providerSessionDiverged(
  List<AgentMessage> messages,
  ProviderSessionBinding binding,
) =>
    binding.hasStartedTurn &&
    binding.lastAssistantDigest != null &&
    messages.any(
      (message) =>
          message.role == AgentMessageRole.assistant &&
          message.content.trim().isNotEmpty,
    ) &&
    _anchor(messages, binding) < 0;

List<AgentMessage> providerSessionInput(
  List<AgentMessage> messages,
  ProviderSessionBinding? binding, {
  bool hasStartedTurn = false,
}) {
  if (!(binding?.hasStartedTurn ?? hasStartedTurn)) return messages;
  final anchor = binding == null ? -1 : _anchor(messages, binding);
  final Iterable<AgentMessage> subsequent;
  if (anchor < 0) {
    final user = messages.reversed
        .where(
          (message) =>
              message.role == AgentMessageRole.user &&
              (message.hasMedia || message.content.trim().isNotEmpty),
        )
        .firstOrNull;
    if (user == null && binding == null) return messages;
    subsequent = [?user];
  } else {
    subsequent = messages
        .skip(anchor + 1)
        .where((message) => message.role != AgentMessageRole.system);
  }
  return [
    ...messages.where((message) => message.role == AgentMessageRole.system),
    ...subsequent,
  ];
}

/// Formats the transcript for native engines that accept a single user prompt.
/// Keep each image in place among the role-labelled text and adjacent images.
List<AgentContentPart> providerPromptParts(
  List<AgentMessage> messages, {
  bool bareUser = false,
  bool includeToolCallIds = false,
}) {
  final parts = <AgentContentPart>[];
  final text = StringBuffer();
  void flushText() {
    if (text.isEmpty) return;
    parts.add(TextContentPart(text.toString()));
    text.clear();
  }

  for (final message in messages) {
    if (!message.hasMedia && message.content.trim().isEmpty) continue;
    if (text.isNotEmpty) text.write('\n\n');
    if (!bareUser) {
      text.write('[${message.role.name}]');
      if (includeToolCallIds && message.toolCallId != null) {
        text.write(' (${message.toolCallId})');
      }
      text.write('\n');
    }
    if (!message.hasMedia) {
      text.write(bareUser ? message.content : message.content.trim());
      continue;
    }
    for (final part in message.contentParts) {
      switch (part) {
        case TextContentPart():
          text.write(part.text);
        case ImageContentPart():
          flushText();
          parts.add(part);
      }
    }
  }
  flushText();
  return parts.isEmpty ? const [TextContentPart('Continue.')] : parts;
}

import '../context/llm_config.dart';
import 'agent_message.dart';
import 'content_part.dart';

/// Capabilities supplied by the model registry/provider adapter for one
/// concrete [LLMConfig] binding.
///
/// `contextWindowSize` is intentionally required here. The Harness may keep
/// the legacy optional value on [LLMConfig] for compatibility, but a resolved
/// capability snapshot must never silently guess the model's context window.
final class ModelCapabilities {
  final Set<AgentInputModality> inputModalities;
  final bool supportsReasoning;
  final bool supportsToolCall;
  final bool supportsStreaming;
  final int contextWindowSize;
  final Map<String, Object?> metadata;

  ModelCapabilities({
    Set<AgentInputModality> inputModalities = const {AgentInputModality.text},
    required this.supportsReasoning,
    required this.supportsToolCall,
    required this.supportsStreaming,
    required this.contextWindowSize,
    Map<String, Object?> metadata = const {},
  }) : inputModalities = Set.unmodifiable(inputModalities),
       metadata = Map.unmodifiable(metadata) {
    if (inputModalities.isEmpty) {
      throw ArgumentError.value(
        inputModalities,
        'inputModalities',
        'must contain at least one modality',
      );
    }
    if (contextWindowSize <= 0) {
      throw ArgumentError.value(
        contextWindowSize,
        'contextWindowSize',
        'must be greater than zero',
      );
    }
  }

  bool accepts(AgentInputModality modality) =>
      inputModalities.contains(modality);

  bool get supportsVision => accepts(AgentInputModality.image);

  Map<String, Object?> toJson() => <String, Object?>{
    'inputModalities': inputModalities.map((value) => value.name).toList(),
    'supportsVision': supportsVision,
    'supportsReasoning': supportsReasoning,
    'supportsToolCall': supportsToolCall,
    'supportsStreaming': supportsStreaming,
    'contextWindowSize': contextWindowSize,
    'metadata': metadata,
  };

  factory ModelCapabilities.fromJson(Map<String, Object?> json) {
    final providerCapabilities = _asObjectMap(json['capabilities']);
    final modalitiesValue =
        json['inputModalities'] ??
        json['input_modalities'] ??
        providerCapabilities['inputModalities'];
    final modalities = <AgentInputModality>{};
    if (modalitiesValue is List) {
      for (final value in modalitiesValue) {
        final name = value is String ? value : null;
        final modality = AgentInputModality.values.where(
          (candidate) => candidate.name == name,
        );
        if (modality.isNotEmpty) modalities.add(modality.first);
      }
    }
    final vision =
        _readBool(json, 'supportsVision') ??
        _readBool(json, 'vision') ??
        _readBool(providerCapabilities, 'vision') ??
        _readBool(providerCapabilities, 'supportsVision') ??
        false;
    if (vision) modalities.add(AgentInputModality.image);
    if (modalities.isEmpty) modalities.add(AgentInputModality.text);

    final contextWindow =
        _readInt(json, 'contextWindowSize') ??
        _readInt(json, 'context_window_size') ??
        _readInt(providerCapabilities, 'contextWindowSize');
    if (contextWindow == null) {
      throw const FormatException(
        'Model capabilities must include contextWindowSize',
      );
    }
    return ModelCapabilities(
      inputModalities: modalities,
      supportsReasoning:
          _readBool(json, 'supportsReasoning') ??
          _readBool(json, 'supportsThinking') ??
          _readBool(json, 'thinking') ??
          _readBool(json, 'reasoning') ??
          _readBool(providerCapabilities, 'reasoning') ??
          _readBool(providerCapabilities, 'thinking') ??
          false,
      supportsToolCall:
          _readBool(json, 'supportsToolCall') ??
          _readBool(json, 'supportsToolCalling') ??
          _readBool(json, 'toolCall') ??
          _readBool(providerCapabilities, 'toolCall') ??
          true,
      supportsStreaming:
          _readBool(json, 'supportsStreaming') ??
          _readBool(json, 'streaming') ??
          _readBool(providerCapabilities, 'streaming') ??
          true,
      contextWindowSize: contextWindow,
      metadata: _asObjectMap(json['metadata']),
    );
  }
}

abstract interface class ModelCapabilityResolver {
  Future<ModelCapabilities> resolve(LLMConfig config);
}

typedef ModelCapabilityLookup = Future<ModelCapabilities> Function(
  LLMConfig config,
);

final class CallbackModelCapabilityResolver implements ModelCapabilityResolver {
  final ModelCapabilityLookup callback;

  const CallbackModelCapabilityResolver(this.callback);

  @override
  Future<ModelCapabilities> resolve(LLMConfig config) => callback(config);
}

final class ModelCapabilityException implements Exception {
  final String message;

  const ModelCapabilityException(this.message);

  @override
  String toString() => message;
}

/// Validates Harness messages before a provider adapter is called.
final class ModelCapabilityGate {
  const ModelCapabilityGate._();

  /// Text that stands in for an image the bound model cannot read.
  static const omittedImagePlaceholder =
      '[Image omitted: the bound model does not accept image input]';

  /// Returns the model-facing view of a conversation.
  ///
  /// A thread can outlive the model it started with: an image may have been
  /// sent to a vision model and the user can later switch to a text-only
  /// model. Rejecting the whole conversation for an image that is only part of
  /// the history would leave the thread unusable, so when the bound model does
  /// not accept images every image outside the latest user message is replaced
  /// by [omittedImagePlaceholder]. The latest user message is never rewritten,
  /// so an image submitted to a text-only model is still rejected by
  /// [validateMessages]. The input list and its messages are not modified; the
  /// stored transcript keeps the original images for vision-capable models.
  static List<AgentMessage> messagesForModel({
    required List<AgentMessage> messages,
    required ModelCapabilities? capabilities,
  }) {
    final resolved = capabilities;
    if (resolved == null || resolved.accepts(AgentInputModality.image)) {
      return messages;
    }
    return withoutHistoricalImages(messages);
  }

  /// Projects history for a text-only model or provider connection.
  static List<AgentMessage> withoutHistoricalImages(
    List<AgentMessage> messages,
  ) {
    final latestUserIndex = messages.lastIndexWhere(
      (message) => message.role == AgentMessageRole.user,
    );
    var changed = false;
    final projected = <AgentMessage>[];
    for (var index = 0; index < messages.length; index++) {
      final message = messages[index];
      if (index == latestUserIndex ||
          !message.inputModalities.contains(AgentInputModality.image)) {
        projected.add(message);
        continue;
      }
      projected.add(_withoutImages(message));
      changed = true;
    }
    return changed ? List<AgentMessage>.unmodifiable(projected) : messages;
  }

  static AgentMessage _withoutImages(AgentMessage message) {
    final parts = <AgentContentPart>[];
    var hasContent = false;
    var lastWasPlaceholder = false;
    for (final part in message.contentParts) {
      if (part is ImageContentPart) {
        parts.add(
          TextContentPart(
            hasContent ? '\n$omittedImagePlaceholder' : omittedImagePlaceholder,
          ),
        );
        hasContent = true;
        lastWasPlaceholder = true;
      } else if (part is TextContentPart &&
          lastWasPlaceholder &&
          part.text.isNotEmpty) {
        // Keep the placeholder on its own line instead of gluing it to text.
        parts.add(TextContentPart('\n${part.text}'));
        lastWasPlaceholder = false;
      } else {
        parts.add(part);
        if (part is TextContentPart && part.text.isNotEmpty) {
          hasContent = true;
          lastWasPlaceholder = false;
        }
      }
    }
    return AgentMessage(
      role: message.role,
      contentParts: parts,
      toolCallId: message.toolCallId,
      metadata: message.metadata,
    );
  }

  static void validateMessages({
    required List<AgentMessage> messages,
    required ModelCapabilities? capabilities,
  }) {
    final mediaMessages = <int>[];
    final requiredModalities = <AgentInputModality>{};
    for (var index = 0; index < messages.length; index++) {
      final messageModalities = messages[index].inputModalities;
      if (messageModalities.contains(AgentInputModality.image)) {
        mediaMessages.add(index);
      }
      requiredModalities.addAll(messageModalities);
    }
    if (requiredModalities.isEmpty) return;
    final resolved = capabilities;
    if (resolved == null) {
      if (mediaMessages.isNotEmpty) {
        throw const ModelCapabilityException(
          'Image input requires a resolved model capability snapshot',
        );
      }
      return;
    }
    for (final modality in requiredModalities) {
      if (!resolved.accepts(modality)) {
        throw ModelCapabilityException(
          'Model ${modality.name} input is not supported by the bound model',
        );
      }
    }
  }

  static void validateReasoning({
    required Map<String, Object?> providerOptions,
    required ModelCapabilities? capabilities,
  }) {
    if (!reasoningRequested(providerOptions)) return;
    final resolved = capabilities;
    if (resolved == null) {
      throw const ModelCapabilityException(
        'Reasoning requires a resolved model capability snapshot',
      );
    }
    if (!resolved.supportsReasoning) {
      throw const ModelCapabilityException(
        'Reasoning was requested, but the bound model does not support it',
      );
    }
  }
}

/// Recognizes the provider option spellings used by OpenAI-compatible
/// gateways while keeping the public Harness capability name `Reasoning`.
bool reasoningRequested(Map<String, Object?> options) {
  final enabled =
      options['enableReasoning'] ??
      options['enable_reasoning'] ??
      options['enableThinking'] ??
      options['enable_thinking'];
  if (enabled == true) return true;
  final effort = options['reasoningEffort'] ?? options['reasoning_effort'];
  return effort is String && effort.trim().isNotEmpty;
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

bool? _readBool(Map<String, Object?> json, String key) {
  final value = json[key];
  return value is bool ? value : null;
}

int? _readInt(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is num) return value.toInt();
  return value is String ? int.tryParse(value) : null;
}

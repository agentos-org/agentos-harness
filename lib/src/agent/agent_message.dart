import 'content_part.dart';

enum AgentMessageRole { system, user, assistant, tool }

final class AgentMessage {
  final AgentMessageRole role;
  final List<AgentContentPart> contentParts;
  final String? toolCallId;
  final Map<String, Object?> metadata;

  AgentMessage({
    required this.role,
    String content = '',
    List<AgentContentPart> contentParts = const [],
    this.toolCallId,
    Map<String, Object?> metadata = const {},
  }) : contentParts = List.unmodifiable(_mergeContent(content, contentParts)),
       metadata = Map.unmodifiable(metadata);

  /// Text projection retained for existing text-only integrations and for
  /// final result rendering. Provider adapters should use [contentParts].
  String get content =>
      contentParts.whereType<TextContentPart>().map((part) => part.text).join();

  Set<AgentInputModality> get inputModalities => contentParts
      .map(
        (part) => switch (part.type) {
          AgentContentPartType.text => AgentInputModality.text,
          AgentContentPartType.image => AgentInputModality.image,
        },
      )
      .toSet();

  bool get hasMedia =>
      contentParts.any((part) => part.type != AgentContentPartType.text);

  /// Reasoning metadata alone is not a valid assistant chat message on the
  /// provider wire. Keep it in the ledger, but omit it from model history.
  bool get isEmptyAssistant =>
      role == AgentMessageRole.assistant &&
      content.trim().isEmpty &&
      !hasMedia &&
      !(metadata['functionCalls'] is List &&
          (metadata['functionCalls'] as List).isNotEmpty);

  int get estimatedContentTokens =>
      contentParts.fold(0, (total, part) => total + part.estimatedTokens);

  Map<String, Object?> toJson() => <String, Object?>{
    'role': role.name,
    'content': content,
    if (hasMedia)
      'contentParts': contentParts
          .map((part) => part.toJson())
          .toList(growable: false),
    'toolCallId': toolCallId,
    'metadata': metadata,
  };

  factory AgentMessage.fromJson(Map<String, Object?> json) {
    final roleName = json['role'] as String?;
    final role = AgentMessageRole.values.firstWhere(
      (value) => value.name == roleName,
      orElse: () => AgentMessageRole.user,
    );
    final partsValue = json['contentParts'] ?? json['parts'];
    final parts = partsValue is List
        ? partsValue
              .whereType<Map>()
              .map(
                (value) => AgentContentPart.fromJson(
                  value.map((key, value) => MapEntry(key.toString(), value)),
                ),
              )
              .toList(growable: false)
        : const <AgentContentPart>[];
    return AgentMessage(
      role: role,
      content: partsValue is List && parts.isNotEmpty
          ? ''
          : json['content'] as String? ?? '',
      contentParts: parts,
      toolCallId: json['toolCallId'] as String?,
      metadata: _asObjectMap(json['metadata']),
    );
  }
}

List<AgentContentPart> _mergeContent(
  String legacyContent,
  List<AgentContentPart> contentParts,
) {
  if (legacyContent.isEmpty) return contentParts;
  return <AgentContentPart>[TextContentPart(legacyContent), ...contentParts];
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

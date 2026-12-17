import 'dart:convert';

/// Content part types understood by the Harness message model.
///
/// The Harness keeps media references transport-neutral. Native callers can
/// use URLs, base64 data, or an application-owned asset identifier; an HTTP
/// server should normally use URL/base64/asset rather than a local file path.
enum AgentContentPartType { text, image }

/// Input modalities understood by the Harness message model.
enum AgentInputModality { text, image, audio, video, file }

enum MediaReferenceKind { url, base64, asset }

final class MediaReference {
  final MediaReferenceKind kind;
  final String value;
  final String? mimeType;

  const MediaReference({required this.kind, required this.value, this.mimeType})
    : assert(value != '');

  factory MediaReference.url(String value, {String? mimeType}) =>
      MediaReference(
        kind: MediaReferenceKind.url,
        value: value,
        mimeType: mimeType,
      );

  factory MediaReference.base64(String value, {String? mimeType}) =>
      MediaReference(
        kind: MediaReferenceKind.base64,
        value: value,
        mimeType: mimeType,
      );

  factory MediaReference.asset(String assetId, {String? mimeType}) =>
      MediaReference(
        kind: MediaReferenceKind.asset,
        value: assetId,
        mimeType: mimeType,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind.name,
    'value': value,
    'mimeType': mimeType,
  };

  factory MediaReference.fromJson(Map<String, Object?> json) {
    final kindName = json['kind'] as String? ?? 'url';
    final kind = MediaReferenceKind.values.firstWhere(
      (value) => value.name == kindName,
      orElse: () => MediaReferenceKind.url,
    );
    final value = json['value'] as String? ?? '';
    if (value.trim().isEmpty) {
      throw const FormatException('A media reference value is required');
    }
    return MediaReference(
      kind: kind,
      value: value,
      mimeType: json['mimeType'] as String?,
    );
  }
}

/// A provider-neutral content part. Provider adapters decide how a part is
/// encoded for their own API.
sealed class AgentContentPart {
  const AgentContentPart();

  AgentContentPartType get type;

  /// A conservative estimate used by the context manager. Providers may
  /// apply a more precise estimate in an adapter or usage hook.
  int get estimatedTokens;

  Map<String, Object?> toJson();

  factory AgentContentPart.fromJson(Map<String, Object?> json) {
    final typeName = json['type'] as String? ?? 'text';
    return switch (typeName) {
      'text' => TextContentPart(json['text'] as String? ?? ''),
      'image' => ImageContentPart.fromJson(json),
      _ => throw FormatException('Unsupported content part type: $typeName'),
    };
  }
}

final class TextContentPart extends AgentContentPart {
  final String text;

  const TextContentPart(this.text);

  @override
  AgentContentPartType get type => AgentContentPartType.text;

  @override
  int get estimatedTokens => (text.length / 4).ceil();

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': type.name,
    'text': text,
  };
}

final class ImageContentPart extends AgentContentPart {
  final MediaReference source;
  final String? detail;
  final int estimatedImageTokens;
  final Map<String, Object?> metadata;

  ImageContentPart({
    required this.source,
    this.detail,
    this.estimatedImageTokens = 256,
    Map<String, Object?> metadata = const {},
  }) : metadata = Map.unmodifiable(metadata) {
    if (estimatedImageTokens < 0) {
      throw ArgumentError.value(
        estimatedImageTokens,
        'estimatedImageTokens',
        'must not be negative',
      );
    }
  }

  @override
  AgentContentPartType get type => AgentContentPartType.image;

  @override
  int get estimatedTokens => estimatedImageTokens;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'type': type.name,
    'source': source.toJson(),
    'detail': detail,
    'estimatedImageTokens': estimatedImageTokens,
    'metadata': metadata,
  };

  factory ImageContentPart.fromJson(Map<String, Object?> json) {
    final sourceValue = json['source'];
    if (sourceValue is! Map) {
      throw const FormatException('An image content part requires a source');
    }
    return ImageContentPart(
      source: MediaReference.fromJson(
        sourceValue.map((key, value) => MapEntry(key.toString(), value)),
      ),
      detail: json['detail'] as String?,
      estimatedImageTokens:
          (json['estimatedImageTokens'] as num?)?.toInt() ?? 256,
      metadata: _asObjectMap(json['metadata']),
    );
  }
}

/// Encodes an arbitrary Harness content value for diagnostics. This is kept
/// here so adapters do not need to know about concrete content subclasses.
String encodeAgentContentParts(Iterable<AgentContentPart> parts) =>
    jsonEncode(parts.map((part) => part.toJson()).toList());

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

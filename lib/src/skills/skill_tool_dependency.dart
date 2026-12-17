import 'dart:convert';

/// A tool dependency declared by a Skill through the standard SKILL.md
/// `metadata` map. Metadata values are strings in the Agent Skills format, so
/// the dependency payload itself is JSON encoded.
final class SkillToolDependency {
  final String provider;
  final String toolId;
  final String? versionConstraint;
  final Set<String> functions;
  final bool required;
  final bool autoStart;
  final Map<String, Object?> metadata;

  SkillToolDependency({
    this.provider = 'opentool',
    required this.toolId,
    this.versionConstraint,
    Set<String> functions = const {},
    this.required = true,
    this.autoStart = true,
    Map<String, Object?> metadata = const {},
  }) : functions = Set.unmodifiable(functions),
       metadata = Map.unmodifiable(metadata) {
    if (provider.trim().isEmpty) {
      throw ArgumentError.value(provider, 'provider', 'must not be empty');
    }
    if (toolId.trim().isEmpty) {
      throw ArgumentError.value(toolId, 'toolId', 'must not be empty');
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'provider': provider,
    'toolId': toolId,
    'versionConstraint': versionConstraint,
    'functions': functions.toList(),
    'required': required,
    'autoStart': autoStart,
    'metadata': metadata,
  };

  factory SkillToolDependency.fromJson(Map<String, Object?> json) {
    final functionsValue = json['functions'];
    return SkillToolDependency(
      provider: json['provider'] as String? ?? 'opentool',
      toolId: json['toolId'] as String? ?? json['id'] as String? ?? '',
      versionConstraint:
          json['versionConstraint'] as String? ?? json['version'] as String?,
      functions: functionsValue is List
          ? functionsValue.whereType<String>().toSet()
          : const {},
      required: json['required'] as bool? ?? true,
      autoStart: json['autoStart'] as bool? ?? true,
      metadata: _asObjectMap(json['metadata']),
    );
  }

  /// The canonical extension key. It is namespaced so it remains a valid
  /// standard Skill metadata entry without inventing a top-level frontmatter
  /// field.
  static const metadataKey = 'com.opentool-hub.dependencies';

  /// Reads the JSON string stored under [metadataKey]. A map/list value is
  /// accepted as a lenient path for programmatic SkillDefinition objects, but
  /// file catalogs keep the standard string-valued metadata contract.
  static List<SkillToolDependency> fromMetadata(Map<String, Object?> metadata) {
    final raw = metadata[metadataKey];
    if (raw == null) return const [];
    Object? decoded = raw;
    if (raw is String) {
      if (raw.trim().isEmpty) return const [];
      try {
        decoded = jsonDecode(raw);
      } on FormatException catch (error) {
        throw FormatException(
          'Skill metadata $metadataKey must contain valid JSON: $error',
        );
      }
    }
    final entries = decoded is Map ? decoded['dependencies'] : decoded;
    if (entries is! List) {
      throw FormatException(
        'Skill metadata $metadataKey must be a JSON array of dependencies',
      );
    }
    return entries
        .whereType<Map>()
        .map(
          (entry) => SkillToolDependency.fromJson(
            entry.map((key, value) => MapEntry(key.toString(), value)),
          ),
        )
        .toList(growable: false);
  }

  static String encodeMetadata(Iterable<SkillToolDependency> dependencies) =>
      jsonEncode(
        dependencies.map((dependency) => dependency.toJson()).toList(),
      );
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

import 'dart:convert';

import 'skill_tool_dependency.dart';

/// A stable reference to a Skill revision.
///
/// A null [version] means "resolve the catalog's current revision" at a new
/// Turn boundary. Resumed Runs use the concrete revision saved in their
/// activation snapshot.
final class SkillReference {
  final String skillId;
  final String? version;

  const SkillReference({required this.skillId, this.version});

  Map<String, Object?> toJson() => <String, Object?>{
    'skillId': skillId,
    'version': version,
  };

  factory SkillReference.fromJson(Map<String, Object?> json) => SkillReference(
    skillId: json['skillId'] as String? ?? '',
    version: json['version'] as String?,
  );

  @override
  bool operator ==(Object other) =>
      other is SkillReference &&
      other.skillId == skillId &&
      other.version == version;

  @override
  int get hashCode => Object.hash(skillId, version);
}

enum SkillKind { instruction, workflow }

enum SkillTrustLevel { trusted, verified, untrusted }

/// A resource declared by a Skill. Resources are references in the manifest
/// and are loaded only when a [SkillLoader] is asked for them.
final class SkillResourceReference {
  final String resourceId;
  final String name;
  final String? mediaType;
  final String resourceRef;
  final String? description;
  final bool required;

  SkillResourceReference({
    required this.resourceId,
    required this.name,
    required this.resourceRef,
    this.mediaType,
    this.description,
    this.required = false,
  }) {
    if (resourceId.trim().isEmpty) {
      throw ArgumentError.value(resourceId, 'resourceId', 'must not be empty');
    }
    if (name.trim().isEmpty) {
      throw ArgumentError.value(name, 'name', 'must not be empty');
    }
    if (resourceRef.trim().isEmpty) {
      throw ArgumentError.value(
        resourceRef,
        'resourceRef',
        'must not be empty',
      );
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'resourceId': resourceId,
    'name': name,
    'mediaType': mediaType,
    'resourceRef': resourceRef,
    'description': description,
    'required': required,
  };

  factory SkillResourceReference.fromJson(Map<String, Object?> json) {
    return SkillResourceReference(
      resourceId: json['resourceId'] as String? ?? '',
      name: json['name'] as String? ?? json['resourceId'] as String? ?? '',
      mediaType: json['mediaType'] as String?,
      resourceRef: json['resourceRef'] as String? ?? '',
      description: json['description'] as String?,
      required: json['required'] as bool? ?? false,
    );
  }
}

/// The tool boundary declared by a Skill.
///
/// A null allow-list means that this Skill does not add a restriction. If one
/// or more active Skills declare an allow-list, the activation's effective
/// allow-list is the union of those declarations. Global [ToolPolicy] remains
/// authoritative and is always applied afterwards.
final class SkillToolScope {
  final Set<String>? allowedToolIds;
  final Set<String> requiredToolIds;
  final Set<String> deniedToolIds;

  SkillToolScope({
    Set<String>? allowedToolIds,
    Set<String> requiredToolIds = const {},
    Set<String> deniedToolIds = const {},
  }) : allowedToolIds = allowedToolIds == null
           ? null
           : Set.unmodifiable(allowedToolIds),
       requiredToolIds = Set.unmodifiable(requiredToolIds),
       deniedToolIds = Set.unmodifiable(deniedToolIds);

  Map<String, Object?> toJson() => <String, Object?>{
    'allowedToolIds': allowedToolIds?.toList(),
    'requiredToolIds': requiredToolIds.toList(),
    'deniedToolIds': deniedToolIds.toList(),
  };

  factory SkillToolScope.fromJson(Map<String, Object?> json) {
    Set<String>? readOptionalSet(Object? value) {
      if (value is! List) return null;
      return value.whereType<String>().toSet();
    }

    Set<String> readSet(Object? value) {
      if (value is! List) return <String>{};
      return value.whereType<String>().toSet();
    }

    return SkillToolScope(
      allowedToolIds: readOptionalSet(json['allowedToolIds']),
      requiredToolIds: readSet(json['requiredToolIds']),
      deniedToolIds: readSet(json['deniedToolIds']),
    );
  }
}

/// Manifest metadata for a Skill. The instruction body is deliberately not
/// required to be present here; catalogs can return metadata first and let a
/// loader materialize the body only after selection.
final class SkillDefinition {
  final String skillId;
  final String name;
  final String version;
  final String description;
  final SkillKind kind;
  final Set<String> tags;
  final String? instructionRef;
  final String? inlineInstructions;
  final List<SkillResourceReference> resources;
  final List<SkillReference> dependencies;
  final List<SkillToolDependency> toolDependencies;
  final SkillToolScope toolScope;
  final SkillTrustLevel trust;
  final String? source;
  final int? estimatedInstructionTokens;
  final String? contentHash;
  final Map<String, Object?> metadata;

  SkillDefinition({
    required this.skillId,
    required this.name,
    required this.version,
    required this.description,
    this.kind = SkillKind.instruction,
    Set<String> tags = const {},
    this.instructionRef,
    this.inlineInstructions,
    List<SkillResourceReference> resources = const [],
    List<SkillReference> dependencies = const [],
    List<SkillToolDependency> toolDependencies = const [],
    SkillToolScope? toolScope,
    this.trust = SkillTrustLevel.trusted,
    this.source,
    this.estimatedInstructionTokens,
    this.contentHash,
    Map<String, Object?> metadata = const {},
  }) : tags = Set.unmodifiable(tags),
       resources = List.unmodifiable(resources),
       dependencies = List.unmodifiable(dependencies),
       toolDependencies = List.unmodifiable(toolDependencies),
       toolScope = toolScope ?? SkillToolScope(),
       metadata = Map.unmodifiable(metadata) {
    if (skillId.trim().isEmpty) {
      throw ArgumentError.value(skillId, 'skillId', 'must not be empty');
    }
    if (name.trim().isEmpty) {
      throw ArgumentError.value(name, 'name', 'must not be empty');
    }
    if (version.trim().isEmpty) {
      throw ArgumentError.value(version, 'version', 'must not be empty');
    }
    if (estimatedInstructionTokens != null && estimatedInstructionTokens! < 0) {
      throw ArgumentError.value(
        estimatedInstructionTokens,
        'estimatedInstructionTokens',
        'must not be negative',
      );
    }
  }

  SkillReference get reference =>
      SkillReference(skillId: skillId, version: version);

  int get estimatedTokens {
    if (estimatedInstructionTokens != null) return estimatedInstructionTokens!;
    final inline = inlineInstructions;
    if (inline == null || inline.isEmpty) return 0;
    return (inline.length / 4).ceil();
  }

  Map<String, Object?> toJson({bool includeInlineInstructions = false}) {
    return <String, Object?>{
      'skillId': skillId,
      'name': name,
      'version': version,
      'description': description,
      'kind': kind.name,
      'tags': tags.toList(),
      'instructionRef': instructionRef,
      if (includeInlineInstructions) 'inlineInstructions': inlineInstructions,
      'resources': resources.map((resource) => resource.toJson()).toList(),
      'dependencies': dependencies
          .map((dependency) => dependency.toJson())
          .toList(),
      'toolDependencies': toolDependencies
          .map((dependency) => dependency.toJson())
          .toList(),
      'toolScope': toolScope.toJson(),
      'trust': trust.name,
      'source': source,
      'estimatedInstructionTokens': estimatedInstructionTokens,
      'contentHash': contentHash,
      'metadata': metadata,
    };
  }

  factory SkillDefinition.fromJson(Map<String, Object?> json) {
    final resourcesValue = json['resources'];
    final dependenciesValue = json['dependencies'];
    final toolDependenciesValue = json['toolDependencies'];
    final metadata = _asObjectMap(json['metadata']);
    final kindName = json['kind'] as String?;
    final trustName = json['trust'] as String?;
    return SkillDefinition(
      skillId: json['skillId'] as String? ?? '',
      name: json['name'] as String? ?? json['skillId'] as String? ?? '',
      version: json['version'] as String? ?? '1.0.0',
      description: json['description'] as String? ?? '',
      kind: SkillKind.values.firstWhere(
        (value) => value.name == kindName,
        orElse: () => SkillKind.instruction,
      ),
      tags: _stringSet(json['tags']),
      instructionRef: json['instructionRef'] as String?,
      inlineInstructions: json['inlineInstructions'] as String?,
      resources: resourcesValue is List
          ? resourcesValue
                .whereType<Map>()
                .map(
                  (value) =>
                      SkillResourceReference.fromJson(_asObjectMap(value)),
                )
                .toList()
          : const [],
      dependencies: dependenciesValue is List
          ? dependenciesValue
                .whereType<Map>()
                .map((value) => SkillReference.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      toolDependencies: toolDependenciesValue is List
          ? toolDependenciesValue
                .whereType<Map>()
                .map(
                  (value) => SkillToolDependency.fromJson(_asObjectMap(value)),
                )
                .toList()
          : SkillToolDependency.fromMetadata(metadata),
      toolScope: SkillToolScope.fromJson(_asObjectMap(json['toolScope'])),
      trust: SkillTrustLevel.values.firstWhere(
        (value) => value.name == trustName,
        orElse: () => SkillTrustLevel.trusted,
      ),
      source: json['source'] as String?,
      estimatedInstructionTokens: (json['estimatedInstructionTokens'] as num?)
          ?.toInt(),
      contentHash: json['contentHash'] as String?,
      metadata: metadata,
    );
  }
}

/// Caller intent for Skill resolution. This is deliberately separate from a
/// Skill manifest and from ToolPolicy: it says what the Turn wants, not what a
/// Skill is allowed to do.
final class SkillSelectionSpec {
  final List<SkillReference> required;
  final List<SkillReference> preferred;
  final Set<String> excludedSkillIds;
  final bool autoSelect;
  final int? maxActiveSkills;
  final int? maxInstructionTokens;

  const SkillSelectionSpec({
    this.required = const [],
    this.preferred = const [],
    this.excludedSkillIds = const {},
    this.autoSelect = false,
    this.maxActiveSkills,
    this.maxInstructionTokens,
  }) : assert(maxActiveSkills == null || maxActiveSkills > 0),
       assert(maxInstructionTokens == null || maxInstructionTokens >= 0);

  bool get hasIntent =>
      required.isNotEmpty ||
      preferred.isNotEmpty ||
      excludedSkillIds.isNotEmpty ||
      autoSelect;

  List<String> validate() {
    final errors = <String>[];
    if (maxActiveSkills != null && maxActiveSkills! <= 0) {
      errors.add('maxActiveSkills must be greater than zero');
    }
    if (maxInstructionTokens != null && maxInstructionTokens! < 0) {
      errors.add('maxInstructionTokens must not be negative');
    }
    return errors;
  }

  SkillSelectionSpec lockedTo(Iterable<SkillReference> references) {
    return SkillSelectionSpec(
      required: List.unmodifiable(references),
      autoSelect: false,
      maxActiveSkills: maxActiveSkills,
      maxInstructionTokens: maxInstructionTokens,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'required': required.map((reference) => reference.toJson()).toList(),
    'preferred': preferred.map((reference) => reference.toJson()).toList(),
    'excludedSkillIds': excludedSkillIds.toList(),
    'autoSelect': autoSelect,
    'maxActiveSkills': maxActiveSkills,
    'maxInstructionTokens': maxInstructionTokens,
  };

  factory SkillSelectionSpec.fromJson(Map<String, Object?> json) {
    final requiredValue = json['required'];
    final preferredValue = json['preferred'];
    return SkillSelectionSpec(
      required: requiredValue is List
          ? requiredValue
                .whereType<Map>()
                .map((value) => SkillReference.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      preferred: preferredValue is List
          ? preferredValue
                .whereType<Map>()
                .map((value) => SkillReference.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      excludedSkillIds: _stringSet(json['excludedSkillIds']),
      autoSelect: json['autoSelect'] as bool? ?? false,
      maxActiveSkills: (json['maxActiveSkills'] as num?)?.toInt(),
      maxInstructionTokens: (json['maxInstructionTokens'] as num?)?.toInt(),
    );
  }
}

/// A loaded resource body. The default coordinator does not load optional
/// resources until a loader is explicitly asked for them.
final class SkillResourceContent {
  final SkillResourceReference reference;
  final String content;
  final String? contentHash;

  SkillResourceContent({
    required this.reference,
    required this.content,
    this.contentHash,
  });
}

/// Materialized content for one selected Skill.
final class SkillBundle {
  final SkillDefinition definition;
  final String instructions;
  final List<SkillResourceContent> resources;

  SkillBundle({
    required this.definition,
    this.instructions = '',
    List<SkillResourceContent> resources = const [],
  }) : resources = List.unmodifiable(resources);
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

Set<String> _stringSet(Object? value) {
  if (value is! List) return <String>{};
  return value.whereType<String>().toSet();
}

/// Keeps the analyzer from treating the JSON import as accidental when this
/// file is used in a very small native build. It also documents that Skill
/// payloads are JSON-compatible by contract.
String encodeSkillJson(Object value) => jsonEncode(value);

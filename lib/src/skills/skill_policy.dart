import 'skill_definition.dart';

/// Harness policy for Skill activation. It is separate from selection intent
/// so an application can reuse the same requested Skill set under different
/// tenant, trust, or deployment policies.
final class SkillPolicy {
  final Set<SkillTrustLevel> allowedTrustLevels;
  final Set<String>? allowedSkillIds;
  final Set<String> deniedSkillIds;
  final bool allowAutomaticSelection;
  final int defaultMaxActiveSkills;
  final int defaultMaxInstructionTokens;

  SkillPolicy({
    Set<SkillTrustLevel> allowedTrustLevels = const {
      SkillTrustLevel.trusted,
      SkillTrustLevel.verified,
    },
    Set<String>? allowedSkillIds,
    Set<String> deniedSkillIds = const {},
    this.allowAutomaticSelection = false,
    this.defaultMaxActiveSkills = 8,
    this.defaultMaxInstructionTokens = 0,
  }) : allowedTrustLevels = Set.unmodifiable(allowedTrustLevels),
       allowedSkillIds = allowedSkillIds == null
           ? null
           : Set.unmodifiable(allowedSkillIds),
       deniedSkillIds = Set.unmodifiable(deniedSkillIds) {
    if (defaultMaxActiveSkills <= 0) {
      throw ArgumentError.value(
        defaultMaxActiveSkills,
        'defaultMaxActiveSkills',
        'must be greater than zero',
      );
    }
    if (defaultMaxInstructionTokens < 0) {
      throw ArgumentError.value(
        defaultMaxInstructionTokens,
        'defaultMaxInstructionTokens',
        'must not be negative',
      );
    }
  }

  bool canActivate(SkillDefinition skill) {
    if (deniedSkillIds.contains(skill.skillId)) return false;
    final allowedIds = allowedSkillIds;
    if (allowedIds != null && !allowedIds.contains(skill.skillId)) {
      return false;
    }
    return allowedTrustLevels.contains(skill.trust);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'allowedTrustLevels': allowedTrustLevels
        .map((value) => value.name)
        .toList(),
    'allowedSkillIds': allowedSkillIds?.toList(),
    'deniedSkillIds': deniedSkillIds.toList(),
    'allowAutomaticSelection': allowAutomaticSelection,
    'defaultMaxActiveSkills': defaultMaxActiveSkills,
    'defaultMaxInstructionTokens': defaultMaxInstructionTokens,
  };

  factory SkillPolicy.fromJson(Map<String, Object?> json) {
    final trustValue = json['allowedTrustLevels'];
    final trustLevels = trustValue is List
        ? trustValue
              .whereType<String>()
              .map(
                (name) => SkillTrustLevel.values.firstWhere(
                  (value) => value.name == name,
                  orElse: () => SkillTrustLevel.untrusted,
                ),
              )
              .toSet()
        : <SkillTrustLevel>{SkillTrustLevel.trusted, SkillTrustLevel.verified};
    Set<String>? readOptionalSet(Object? value) {
      if (value is! List) return null;
      return value.whereType<String>().toSet();
    }

    return SkillPolicy(
      allowedTrustLevels: trustLevels,
      allowedSkillIds: readOptionalSet(json['allowedSkillIds']),
      deniedSkillIds: json['deniedSkillIds'] is List
          ? (json['deniedSkillIds'] as List).whereType<String>().toSet()
          : const {},
      allowAutomaticSelection:
          json['allowAutomaticSelection'] as bool? ?? false,
      defaultMaxActiveSkills:
          (json['defaultMaxActiveSkills'] as num?)?.toInt() ?? 8,
      defaultMaxInstructionTokens:
          (json['defaultMaxInstructionTokens'] as num?)?.toInt() ?? 0,
    );
  }
}

import 'skill_definition.dart';

final class SkillCatalogSnapshot {
  final List<SkillDefinition> skills;
  final DateTime createdAt;

  SkillCatalogSnapshot({
    required List<SkillDefinition> skills,
    required this.createdAt,
  }) : skills = List.unmodifiable(skills);

  SkillDefinition? find(SkillReference reference) {
    final matches = skills
        .where(
          (skill) =>
              skill.skillId == reference.skillId &&
              (reference.version == null || skill.version == reference.version),
        )
        .toList();
    if (matches.isEmpty) return null;
    matches.sort((left, right) {
      final version = right.version.compareTo(left.version);
      if (version != 0) return version;
      return left.skillId.compareTo(right.skillId);
    });
    return matches.first;
  }
}

abstract interface class SkillCatalog {
  Future<void> refresh();

  Future<SkillCatalogSnapshot> snapshot();
}

/// A process-local catalog for embedding, tests, and applications that own
/// their Skill discovery.
final class InMemorySkillCatalog implements SkillCatalog {
  List<SkillDefinition> _skills;
  DateTime _updatedAt;

  InMemorySkillCatalog(Iterable<SkillDefinition> skills, {DateTime? updatedAt})
    : _skills = List<SkillDefinition>.from(skills),
      _updatedAt = updatedAt ?? DateTime.now().toUtc();

  void replace(Iterable<SkillDefinition> skills) {
    _skills = List<SkillDefinition>.from(skills);
    _updatedAt = DateTime.now().toUtc();
  }

  @override
  Future<void> refresh() async {}

  @override
  Future<SkillCatalogSnapshot> snapshot() async =>
      SkillCatalogSnapshot(skills: _skills, createdAt: _updatedAt);
}

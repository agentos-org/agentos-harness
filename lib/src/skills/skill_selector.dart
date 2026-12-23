import '../context/llm_config.dart';
import '../core/limits.dart';
import 'skill_catalog.dart';
import 'skill_definition.dart';
import 'skill_policy.dart';

enum SkillSelectionStatus { selected, omitted, rejected }

final class SkillSelectionDecision {
  final String skillId;
  final String? version;
  final SkillSelectionStatus status;
  final String reason;
  final int score;

  const SkillSelectionDecision({
    required this.skillId,
    this.version,
    required this.status,
    required this.reason,
    this.score = 0,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'skillId': skillId,
    'version': version,
    'status': status.name,
    'reason': reason,
    'score': score,
  };
}

final class SkillSelection {
  final List<SkillDefinition> selected;
  final List<SkillSelectionDecision> decisions;
  final int estimatedInstructionTokens;
  final bool hasMoreCandidates;

  SkillSelection({
    List<SkillDefinition> selected = const [],
    List<SkillSelectionDecision> decisions = const [],
    required this.estimatedInstructionTokens,
    this.hasMoreCandidates = false,
  }) : selected = List.unmodifiable(selected),
       decisions = List.unmodifiable(decisions);

  Map<String, Object?> toJson() => <String, Object?>{
    'selected': selected.map((skill) => skill.toJson()).toList(),
    'decisions': decisions.map((decision) => decision.toJson()).toList(),
    'estimatedInstructionTokens': estimatedInstructionTokens,
    'hasMoreCandidates': hasMoreCandidates,
  };
}

final class SkillSelectionRequest {
  final String goal;
  final String? domain;
  final LLMConfig llmConfig;
  final SkillCatalogSnapshot catalog;
  final SkillSelectionSpec spec;
  final SkillPolicy policy;
  final RunLimits limits;

  const SkillSelectionRequest({
    required this.goal,
    this.domain,
    required this.llmConfig,
    required this.catalog,
    required this.spec,
    required this.policy,
    required this.limits,
  });
}

abstract interface class SkillSelector {
  Future<SkillSelection> select(SkillSelectionRequest request);
}

final class SkillSelectionException implements Exception {
  final String message;

  const SkillSelectionException(this.message);

  @override
  String toString() => message;
}

/// Deterministic metadata selector. A retrieval or vector implementation can
/// replace this boundary without changing the AgentLoop or Skill loader.
final class IndexedSkillSelector implements SkillSelector {
  const IndexedSkillSelector();

  @override
  Future<SkillSelection> select(SkillSelectionRequest request) async {
    final validationErrors = request.spec.validate();
    if (validationErrors.isNotEmpty) {
      throw ArgumentError(validationErrors.join('; '));
    }
    final byId = <String, List<SkillDefinition>>{};
    for (final skill in request.catalog.skills) {
      byId.putIfAbsent(skill.skillId, () => <SkillDefinition>[]).add(skill);
    }

    final selected = <SkillDefinition>[];
    final decisions = <SkillSelectionDecision>[];
    final selectedIds = <String>{};
    final maxSkills =
        request.spec.maxActiveSkills ?? request.policy.defaultMaxActiveSkills;
    final instructionLimit =
        request.spec.maxInstructionTokens ??
        request.policy.defaultMaxInstructionTokens;
    var estimatedTokens = 0;
    var hasMoreCandidates = false;

    SkillDefinition? resolve(SkillReference reference) {
      final candidates = byId[reference.skillId];
      if (candidates == null || candidates.isEmpty) return null;
      final matching = candidates
          .where(
            (skill) =>
                reference.version == null || skill.version == reference.version,
          )
          .toList();
      if (matching.isEmpty) return null;
      matching.sort((left, right) => right.version.compareTo(left.version));
      return matching.first;
    }

    void addExplicit(SkillReference reference, {required bool required}) {
      if (request.spec.excludedSkillIds.contains(reference.skillId)) {
        if (required) {
          throw SkillSelectionException(
            'Required Skill ${reference.skillId} is excluded',
          );
        }
        decisions.add(
          SkillSelectionDecision(
            skillId: reference.skillId,
            version: reference.version,
            status: SkillSelectionStatus.rejected,
            reason: 'excluded_by_request',
          ),
        );
        return;
      }
      final skill = resolve(reference);
      if (skill == null) {
        if (required) {
          throw SkillSelectionException(
            'Required Skill ${reference.skillId}'
            '${reference.version == null ? '' : '@${reference.version}'}'
            ' was not found',
          );
        }
        decisions.add(
          SkillSelectionDecision(
            skillId: reference.skillId,
            version: reference.version,
            status: SkillSelectionStatus.rejected,
            reason: 'not_found',
          ),
        );
        return;
      }
      if (!request.policy.canActivate(skill)) {
        if (required) {
          throw SkillSelectionException(
            'Required Skill ${skill.skillId}@${skill.version} is not allowed',
          );
        }
        decisions.add(
          SkillSelectionDecision(
            skillId: skill.skillId,
            version: skill.version,
            status: SkillSelectionStatus.rejected,
            reason: 'rejected_by_policy',
          ),
        );
        return;
      }
      if (!selectedIds.add(skill.skillId)) return;
      if (selected.length >= maxSkills) {
        selectedIds.remove(skill.skillId);
        if (required) {
          throw SkillSelectionException(
            'Required Skill ${skill.skillId} exceeds maxActiveSkills',
          );
        }
        decisions.add(
          SkillSelectionDecision(
            skillId: skill.skillId,
            version: skill.version,
            status: SkillSelectionStatus.omitted,
            reason: 'active_skill_limit',
          ),
        );
        hasMoreCandidates = true;
        return;
      }
      final skillTokens = skill.estimatedTokens;
      if (instructionLimit > 0 &&
          estimatedTokens + skillTokens > instructionLimit) {
        selectedIds.remove(skill.skillId);
        if (required) {
          throw SkillSelectionException(
            'Required Skill ${skill.skillId} exceeds maxInstructionTokens',
          );
        }
        decisions.add(
          SkillSelectionDecision(
            skillId: skill.skillId,
            version: skill.version,
            status: SkillSelectionStatus.omitted,
            reason: 'instruction_budget',
          ),
        );
        hasMoreCandidates = true;
        return;
      }
      selected.add(skill);
      estimatedTokens += skillTokens;
      decisions.add(
        SkillSelectionDecision(
          skillId: skill.skillId,
          version: skill.version,
          status: SkillSelectionStatus.selected,
          reason: required ? 'required' : 'preferred',
        ),
      );
    }

    for (final reference in request.spec.required) {
      addExplicit(reference, required: true);
    }
    for (final reference in request.spec.preferred) {
      addExplicit(reference, required: false);
    }

    if (request.spec.autoSelect && request.policy.allowAutomaticSelection) {
      final scored =
          request.catalog.skills
              .where((skill) => !selectedIds.contains(skill.skillId))
              .where(
                (skill) =>
                    !request.spec.excludedSkillIds.contains(skill.skillId),
              )
              .where(request.policy.canActivate)
              .map((skill) => _ScoredSkill(skill, _score(request.goal, skill)))
              .where((candidate) => candidate.score > 0)
              .toList()
            ..sort((left, right) {
              final score = right.score.compareTo(left.score);
              if (score != 0) return score;
              final id = left.skill.skillId.compareTo(right.skill.skillId);
              if (id != 0) return id;
              return left.skill.version.compareTo(right.skill.version);
            });
      for (final candidate in scored) {
        if (selected.length >= maxSkills) {
          hasMoreCandidates = true;
          break;
        }
        final before = selected.length;
        addExplicit(candidate.skill.reference, required: false);
        if (selected.length > before) {
          final decision = decisions.removeLast();
          decisions.add(
            SkillSelectionDecision(
              skillId: decision.skillId,
              version: decision.version,
              status: decision.status,
              reason: 'automatic',
              score: candidate.score,
            ),
          );
        }
      }
      if (scored.length > selected.length) hasMoreCandidates = true;
    }

    return SkillSelection(
      selected: selected,
      decisions: decisions,
      estimatedInstructionTokens: estimatedTokens,
      hasMoreCandidates: hasMoreCandidates,
    );
  }

  int _score(String goal, SkillDefinition skill) {
    final goalTerms = _terms(goal.toLowerCase()).toSet();
    final skillTerms = <String>{
      ..._terms(skill.skillId),
      ..._terms(skill.name),
      ..._terms(skill.description),
      ...skill.tags.expand(_terms),
    };
    var score = 0;
    for (final term in goalTerms) {
      if (skill.tags.any((tag) => _terms(tag).contains(term))) score += 3;
      if (skillTerms.contains(term)) score += 1;
    }
    final id = skill.skillId.toLowerCase();
    if (id.length >= 3 && goal.toLowerCase().contains(id)) score += 8;
    return score;
  }

  Iterable<String> _terms(String value) sync* {
    yield* RegExp(r'[a-z0-9]+')
        .allMatches(value.toLowerCase())
        .map((match) => match.group(0)!);
    yield* RegExp(r'[\u4e00-\u9fff]')
        .allMatches(value)
        .map((match) => match.group(0)!);
  }
}

final class _ScoredSkill {
  final SkillDefinition skill;
  final int score;

  const _ScoredSkill(this.skill, this.score);
}

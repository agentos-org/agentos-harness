import 'dart:convert';

import '../agent/model_executor.dart';
import '../context/context_manager.dart';
import '../context/llm_config.dart';
import '../core/limits.dart';
import '../tools/tool_catalog.dart';
import '../tools/opentool_control.dart';
import '../tools/tool_policy.dart';
import 'skill_catalog.dart';
import 'skill_definition.dart';
import 'skill_policy.dart';
import 'skill_selector.dart';
import 'skill_tool_dependency.dart';

/// Optional host switch consulted before any automatic routing model call.
abstract interface class AutomaticSkillSelectionPolicy {
  bool get automaticSkillSelectionEnabled;
}

abstract interface class SkillLoader {
  Future<SkillBundle> load(
    SkillDefinition definition, {
    Set<String> resourceIds,
  });
}

/// Loads only inline Skill bodies. File, package, database, and remote
/// loaders belong in platform adapters.
final class InlineSkillLoader implements SkillLoader {
  const InlineSkillLoader();

  @override
  Future<SkillBundle> load(
    SkillDefinition definition, {
    Set<String> resourceIds = const {},
  }) async {
    if (definition.instructionRef != null) {
      throw SkillLoadException(
        'Skill ${definition.skillId} requires a loader for '
        '${definition.instructionRef}',
      );
    }
    return SkillBundle(
      definition: definition,
      instructions: definition.inlineInstructions ?? '',
    );
  }
}

final class SkillLoadException implements Exception {
  final String message;

  const SkillLoadException(this.message);

  @override
  String toString() => message;
}

final class SkillResolutionRequest {
  final String goal;
  final String? domain;
  final LLMConfig llmConfig;
  final SkillSelectionSpec selection;
  final SkillPolicy policy;
  final SkillCatalogSnapshot catalog;
  final ToolCatalogSnapshot toolCatalog;
  final ToolCatalog? toolCatalogRef;
  final OpenToolControlPlane? openToolControlPlane;
  final bool allowOpenToolStart;
  final ToolPolicy toolPolicy;
  final RunLimits limits;

  const SkillResolutionRequest({
    required this.goal,
    this.domain,
    required this.llmConfig,
    required this.selection,
    required this.policy,
    required this.catalog,
    required this.toolCatalog,
    this.toolCatalogRef,
    this.openToolControlPlane,
    this.allowOpenToolStart = true,
    required this.toolPolicy,
    required this.limits,
  });
}

final class SkillActivationRecord {
  final String skillId;
  final String version;
  final String? source;
  final String? contentHash;
  final int estimatedInstructionTokens;
  final List<String> loadedResourceIds;

  const SkillActivationRecord({
    required this.skillId,
    required this.version,
    this.source,
    this.contentHash,
    this.estimatedInstructionTokens = 0,
    this.loadedResourceIds = const [],
  });

  SkillReference get reference =>
      SkillReference(skillId: skillId, version: version);

  Map<String, Object?> toJson() => <String, Object?>{
    'skillId': skillId,
    'version': version,
    'source': source,
    'contentHash': contentHash,
    'estimatedInstructionTokens': estimatedInstructionTokens,
    'loadedResourceIds': loadedResourceIds,
  };

  factory SkillActivationRecord.fromJson(Map<String, Object?> json) {
    return SkillActivationRecord(
      skillId: json['skillId'] as String? ?? '',
      version: json['version'] as String? ?? '1.0.0',
      source: json['source'] as String?,
      contentHash: json['contentHash'] as String?,
      estimatedInstructionTokens:
          (json['estimatedInstructionTokens'] as num?)?.toInt() ?? 0,
      loadedResourceIds: json['loadedResourceIds'] is List
          ? (json['loadedResourceIds'] as List).whereType<String>().toList()
          : const [],
    );
  }
}

/// Skill state bound to a Run or plan Step. Atomic replacement retains the
/// identity held by an executing loop while a new skill is activated.
final class SkillActivation {
  List<SkillBundle> _bundles;
  List<SkillBundle> get bundles => _bundles;
  List<SkillSelectionDecision> _decisions;
  List<SkillSelectionDecision> get decisions => _decisions;
  List<SkillActivationRecord> _records;
  List<SkillActivationRecord> get records => _records;
  List<SkillToolDependency> _toolDependencies;
  List<SkillToolDependency> get toolDependencies => _toolDependencies;
  DateTime _activatedAt;
  DateTime get activatedAt => _activatedAt;
  int _estimatedInstructionTokens;
  int get estimatedInstructionTokens => _estimatedInstructionTokens;
  Map<String, Object?> routing;

  SkillActivation({
    List<SkillBundle> bundles = const [],
    List<SkillSelectionDecision> decisions = const [],
    List<SkillActivationRecord> records = const [],
    List<SkillToolDependency>? toolDependencies,
    DateTime? activatedAt,
    int estimatedInstructionTokens = 0,
    Map<String, Object?> routing = const {},
    // Keep the public named argument while storing activation state privately.
  }) : routing = Map.unmodifiable(routing),
       // ignore: prefer_initializing_formals
       _estimatedInstructionTokens = estimatedInstructionTokens,
       _bundles = List.unmodifiable(bundles),
       _decisions = List.unmodifiable(decisions),
       _records = List.unmodifiable(records),
       _toolDependencies = List.unmodifiable(
         toolDependencies ??
             bundles.expand((bundle) => bundle.definition.toolDependencies),
       ),
       _activatedAt = activatedAt ?? DateTime.now().toUtc();

  static SkillActivation empty() => SkillActivation();

  /// Preserve the reference held by an executing AgentLoop when skills change.
  void replaceWith(SkillActivation next) {
    routing = next.routing;
    _bundles = next.bundles;
    _decisions = next.decisions;
    _records = next.records;
    _toolDependencies = next.toolDependencies;
    _activatedAt = next.activatedAt;
    _estimatedInstructionTokens = next.estimatedInstructionTokens;
  }

  List<SkillReference> get selectedReferences =>
      records.map((record) => record.reference).toList(growable: false);

  Set<String>? get allowedToolIds {
    final declared = bundles
        .map((bundle) => bundle.definition.toolScope.allowedToolIds)
        .whereType<Set<String>>()
        .toList();
    if (declared.isEmpty) return null;
    return declared.expand((ids) => ids).toSet();
  }

  Set<String> get requiredToolIds => {
    ...bundles.expand((bundle) => bundle.definition.toolScope.requiredToolIds),
    ...toolDependencies
        .where((dependency) => dependency.required)
        .map((dependency) => dependency.toolId),
  };

  Set<String> get deniedToolIds => bundles
      .expand((bundle) => bundle.definition.toolScope.deniedToolIds)
      .where((id) => id != 'harness.skills')
      .toSet();

  bool allowsTool(String toolId) {
    if (toolId == 'harness.skills') return true;
    if (deniedToolIds.contains(toolId)) return false;
    final allowed = allowedToolIds;
    return allowed == null || allowed.contains(toolId);
  }

  List<ContextContribution> get contextContributions {
    final contributions = <ContextContribution>[];
    for (final bundle in bundles) {
      if (bundle.instructions.trim().isEmpty) continue;
      contributions.add(
        ContextContribution(
          contributionId:
              'skill:${bundle.definition.skillId}@${bundle.definition.version}',
          role: AgentMessageRole.system,
          content:
              'Active Harness Skill: ${bundle.definition.name} '
              '(${bundle.definition.skillId}@${bundle.definition.version})\n'
              '${bundle.definition.instructionRef == null ? '' : 'Skill file: ${bundle.definition.instructionRef}\n'}\n'
              '${bundle.instructions.trim()}'
              '\n\nDeclared resources: ${bundle.definition.resources.map((r) => r.resourceId).join(', ')}'
              '\nRead additional resources with harness_skills_read_resource.'
              '${bundle.resources.map((resource) => '\n\nResource ${resource.reference.resourceId}:\n${resource.content}').join()}',
          priority: 100,
          required: true,
          metadata: <String, Object?>{
            'source': 'skill',
            'skillId': bundle.definition.skillId,
            'skillVersion': bundle.definition.version,
            if (bundle.definition.source != null)
              'skillSource': bundle.definition.source,
          },
        ),
      );
    }
    return List.unmodifiable(contributions);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'routing': routing,
    'selectedReferences': selectedReferences
        .map((reference) => reference.toJson())
        .toList(),
    'records': records.map((record) => record.toJson()).toList(),
    'decisions': decisions.map((decision) => decision.toJson()).toList(),
    'toolDependencies': toolDependencies
        .map((dependency) => dependency.toJson())
        .toList(),
    'activatedAt': activatedAt.toUtc().toIso8601String(),
    'estimatedInstructionTokens': estimatedInstructionTokens,
  };

  /// Restores the durable binding metadata. The content is intentionally not
  /// restored into memory; a coordinator reloads the exact references before
  /// a recovered Run resumes.
  factory SkillActivation.fromJson(Map<String, Object?> json) {
    final recordsValue = json['records'];
    final decisionsValue = json['decisions'];
    final toolDependenciesValue = json['toolDependencies'];
    return SkillActivation(
      routing: json['routing'] is Map
          ? _asObjectMap(json['routing'])
          : const {},
      records: recordsValue is List
          ? recordsValue
                .whereType<Map>()
                .map(
                  (value) =>
                      SkillActivationRecord.fromJson(_asObjectMap(value)),
                )
                .toList()
          : const [],
      decisions: decisionsValue is List
          ? decisionsValue
                .whereType<Map>()
                .map((value) => _decisionFromJson(_asObjectMap(value)))
                .toList()
          : const [],
      toolDependencies: toolDependenciesValue is List
          ? toolDependenciesValue
                .whereType<Map>()
                .map(
                  (value) => SkillToolDependency.fromJson(_asObjectMap(value)),
                )
                .toList()
          : const [],
      activatedAt: DateTime.tryParse(json['activatedAt'] as String? ?? ''),
      estimatedInstructionTokens:
          (json['estimatedInstructionTokens'] as num?)?.toInt() ?? 0,
    );
  }
}

abstract interface class SkillCoordinator {
  Future<SkillCatalogSnapshot> snapshot();

  Future<SkillActivation> resolve(SkillResolutionRequest request);
}

/// The default when an application does not configure Skill discovery. It
/// preserves existing Harness behavior while rejecting an explicit Skill
/// request instead of silently ignoring it.
final class NoSkillCoordinator implements SkillCoordinator {
  const NoSkillCoordinator();

  @override
  Future<SkillCatalogSnapshot> snapshot() async => SkillCatalogSnapshot(
    skills: const [],
    createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );

  @override
  Future<SkillActivation> resolve(SkillResolutionRequest request) async {
    if (request.selection.hasIntent) {
      throw const SkillResolutionException(
        'Skill support is not configured for this Harness engine',
      );
    }
    return SkillActivation.empty();
  }
}

final class SkillResolutionException implements Exception {
  final String message;

  const SkillResolutionException(this.message);

  @override
  String toString() => message;
}

final class DefaultSkillCoordinator implements SkillCoordinator {
  final SkillCatalog catalog;
  final SkillLoader loader;
  final SkillSelector selector;

  const DefaultSkillCoordinator({
    required this.catalog,
    required this.loader,
    this.selector = const IndexedSkillSelector(),
  });

  @override
  Future<SkillCatalogSnapshot> snapshot() => catalog.snapshot();

  @override
  Future<SkillActivation> resolve(SkillResolutionRequest request) async {
    final selection = await selector.select(
      SkillSelectionRequest(
        goal: request.goal,
        domain: request.domain,
        llmConfig: request.llmConfig,
        catalog: request.catalog,
        spec: request.selection,
        policy: request.policy,
        limits: request.limits,
      ),
    );

    final definitions = <SkillDefinition>[];
    final seen = <SkillReference>{};
    final visiting = <SkillReference>{};
    Future<void> addWithDependencies(SkillDefinition definition) async {
      if (seen.contains(definition.reference)) return;
      if (!visiting.add(definition.reference)) {
        throw SkillResolutionException(
          'Skill dependency cycle detected at '
          '${definition.skillId}@${definition.version}',
        );
      }
      if (!request.policy.canActivate(definition)) {
        visiting.remove(definition.reference);
        throw SkillResolutionException(
          'Skill ${definition.skillId}@${definition.version} is not allowed',
        );
      }
      try {
        for (final dependency in definition.dependencies) {
          final dependencyDefinition = request.catalog.find(dependency);
          if (dependencyDefinition == null) {
            throw SkillResolutionException(
              'Skill ${definition.skillId}@${definition.version} requires '
              'missing Skill ${dependency.skillId}'
              '${dependency.version == null ? '' : '@${dependency.version}'}',
            );
          }
          await addWithDependencies(dependencyDefinition);
        }
        if (seen.add(definition.reference)) definitions.add(definition);
      } finally {
        visiting.remove(definition.reference);
      }
    }

    for (final definition in selection.selected) {
      await addWithDependencies(definition);
    }
    final maxSkills =
        request.selection.maxActiveSkills ??
        request.policy.defaultMaxActiveSkills;
    if (definitions.length > maxSkills) {
      throw SkillResolutionException(
        'Skill dependencies exceed maxActiveSkills ($maxSkills)',
      );
    }
    var availableTools = request.toolCatalog.tools;
    for (final definition in definitions) {
      for (final dependency in definition.toolDependencies) {
        if (dependency.provider.toLowerCase() != 'opentool') {
          if (dependency.required) {
            throw SkillResolutionException(
              'Skill ${definition.skillId}@${definition.version} declares '
              'unsupported tool provider ${dependency.provider}',
            );
          }
          continue;
        }
        if (_hasToolDependency(
          dependency,
          availableTools,
          request.toolPolicy,
        )) {
          continue;
        }

        final controlPlane = request.openToolControlPlane;
        final catalog = request.toolCatalogRef;
        if (dependency.autoStart &&
            request.allowOpenToolStart &&
            controlPlane != null &&
            catalog != null) {
          try {
            await controlPlane.start(
              OpenToolStartRequest(
                toolId: dependency.toolId,
                versionConstraint: dependency.versionConstraint,
                configuration: dependency.metadata,
                waitUntilReady: true,
              ),
            );
            await catalog.refresh();
            availableTools = (await catalog.snapshot()).tools;
          } catch (error) {
            if (dependency.required) {
              throw SkillResolutionException(
                'Failed to start OpenTool ${dependency.toolId} for Skill '
                '${definition.skillId}@${definition.version}: $error',
              );
            }
          }
        }

        if (!_hasToolDependency(
              dependency,
              availableTools,
              request.toolPolicy,
            ) &&
            dependency.required) {
          throw SkillResolutionException(
            'Skill ${definition.skillId}@${definition.version} requires '
            'unavailable or denied OpenTool ${dependency.toolId}',
          );
        }
      }
    }
    for (final definition in definitions) {
      for (final requiredTool in definition.toolScope.requiredToolIds) {
        if (!availableTools.any((tool) => tool.toolId == requiredTool) ||
            !request.toolPolicy.canExpose(requiredTool)) {
          throw SkillResolutionException(
            'Skill ${definition.skillId}@${definition.version} requires '
            'unavailable or denied Tool $requiredTool',
          );
        }
      }
    }

    final bundles = <SkillBundle>[];
    for (final definition in definitions) {
      try {
        bundles.add(
          await loader.load(
            definition,
            resourceIds: definition.resources
                .where((resource) => resource.required)
                .map((resource) => resource.resourceId)
                .toSet(),
          ),
        );
      } catch (error) {
        throw SkillResolutionException(
          'Failed to load Skill ${definition.skillId}@${definition.version}: '
          '$error',
        );
      }
    }

    final instructionTokens = bundles.fold<int>(
      0,
      (total, bundle) =>
          total +
          ((bundle.instructions.length +
                      bundle.resources.fold<int>(
                        0,
                        (size, r) => size + r.content.length,
                      )) /
                  4)
              .ceil(),
    );
    final instructionLimit =
        request.selection.maxInstructionTokens ??
        request.policy.defaultMaxInstructionTokens;
    if (instructionLimit > 0 && instructionTokens > instructionLimit) {
      throw SkillResolutionException(
        'Loaded Skills require $instructionTokens tokens, exceeding '
        'maxInstructionTokens ($instructionLimit)',
      );
    }

    return SkillActivation(
      bundles: bundles,
      decisions: selection.decisions,
      records: bundles
          .map(
            (bundle) => SkillActivationRecord(
              skillId: bundle.definition.skillId,
              version: bundle.definition.version,
              source: bundle.definition.source,
              contentHash: bundle.definition.contentHash,
              estimatedInstructionTokens: (bundle.instructions.length / 4)
                  .ceil(),
              loadedResourceIds: bundle.resources
                  .map((resource) => resource.reference.resourceId)
                  .toList(),
            ),
          )
          .toList(),
      estimatedInstructionTokens: instructionTokens,
    );
  }
}

bool _hasToolDependency(
  SkillToolDependency dependency,
  Iterable<ToolDefinition> tools,
  ToolPolicy policy,
) {
  final candidates = tools.where(
    (tool) =>
        tool.toolId == dependency.toolId &&
        tool.available &&
        policy.canExpose(tool.toolId),
  );
  if (dependency.functions.isEmpty) return candidates.isNotEmpty;
  final functions = candidates
      .expand<String>(
        (tool) => <String>[tool.functionName, tool.targetFunctionName],
      )
      .toSet();
  return dependency.functions.every(functions.contains);
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

SkillSelectionDecision _decisionFromJson(Map<String, Object?> json) {
  final statusName = json['status'] as String?;
  return SkillSelectionDecision(
    skillId: json['skillId'] as String? ?? '',
    version: json['version'] as String?,
    status: SkillSelectionStatus.values.firstWhere(
      (value) => value.name == statusName,
      orElse: () => SkillSelectionStatus.rejected,
    ),
    reason: json['reason'] as String? ?? '',
    score: (json['score'] as num?)?.toInt() ?? 0,
  );
}

String encodeSkillActivation(Object value) => jsonEncode(value);

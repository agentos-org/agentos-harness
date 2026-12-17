import 'dart:async';

import '../workspace/workspace.dart';

import 'dart:convert';

import '../core/limits.dart';
import '../context/decision_model_config.dart';
import 'tool_policy.dart';
import '../control/tool_operation_preview.dart';
export '../control/tool_operation_preview.dart';

/// Host-owned evidence for bounded reads. Never populated from provider text
/// or model output. Verification must cover canonical scope and resource owner.
final class TrustedReadAuthorization {
  final String policyId;
  final String revision;
  final FutureOr<bool> Function(
    Map<String, Object?> arguments,
    WorkspaceExecutionContext? workspace,
  )
  verify;
  const TrustedReadAuthorization({
    required this.policyId,
    required this.revision,
    required this.verify,
  });
}

/// Host-recognized operations whose result contracts Harness understands.
enum ToolOperationKind {
  terminalSpawn,
  terminalSpawnAndAttach,
  terminalRead,
  textFileRead,
  textFileWrite,
  textFileEdit,
}

final class ToolDefinition {
  final String toolId;

  /// Stable preference key for providers whose runtime tool IDs can change.
  final String? preferenceId;
  final String functionName;
  final String? remoteFunctionName;
  final String description;
  final String? hostExecutionFact;
  final TrustedReadAuthorization? readAuthorization;
  final ToolOperationKind? operationKind;

  /// Host-only preview; never populated from model/provider tool metadata.
  final FutureOr<ToolOperationPreview?> Function(
    Map<String, dynamic> arguments,
    WorkspaceExecutionContext? workspace,
  )?
  operationPreview;

  /// Host-only, read-only check before approval. Never exported to the model.
  final Future<String?> Function(
    Map<String, Object?> arguments,
    WorkspaceExecutionContext workspace,
  )?
  workspaceArgumentCheck;
  final Map<String, Object?> inputSchema;
  final Set<String> tags;
  final bool available;
  final bool sideEffect;
  final bool sideEffectKnown;
  final ToolRiskLevel riskLevel;

  ToolDefinition({
    required this.toolId,
    this.preferenceId,
    required this.functionName,
    this.remoteFunctionName,
    required this.description,
    this.hostExecutionFact,
    this.readAuthorization,
    this.operationKind,
    this.operationPreview,
    this.workspaceArgumentCheck,
    Map<String, Object?> inputSchema = const {},
    Set<String> tags = const {},
    this.available = true,
    this.sideEffect = false,
    this.sideEffectKnown = true,
    ToolRiskLevel? riskLevel,
  }) : inputSchema = Map.unmodifiable(inputSchema),
       tags = Set.unmodifiable(tags),
       riskLevel = _effectiveRiskLevel(sideEffect, riskLevel);

  String get targetFunctionName => remoteFunctionName ?? functionName;

  /// Provider-neutral function schema passed to a model adapter.
  Map<String, Object?> toModelSchema() => <String, Object?>{
    'name': functionName,
    'description': description,
    'parameters': inputSchema,
  };

  int get estimatedSchemaTokens {
    final characterCount = jsonEncode(toModelSchema()).length;
    return (characterCount / 4).ceil().clamp(1, 1 << 30);
  }
}

ToolRiskLevel _effectiveRiskLevel(bool sideEffect, ToolRiskLevel? requested) {
  final resolved = requested ?? ToolRiskLevel.potentiallyUnsafe;
  // Never let a sideEffect declaration silently downgrade a state-changing
  // tool to safe.
  return sideEffect && resolved == ToolRiskLevel.safe
      ? ToolRiskLevel.potentiallyUnsafe
      : resolved;
}

final class ToolRoute {
  final String toolId;
  final String? preferenceId;
  final String functionName;
  final String? remoteFunctionName;
  final bool sideEffect;

  const ToolRoute({
    required this.toolId,
    this.preferenceId,
    required this.functionName,
    this.remoteFunctionName,
    this.sideEffect = false,
  });

  String get targetFunctionName => remoteFunctionName ?? functionName;
}

final class ToolCatalogSnapshot {
  final List<ToolDefinition> tools;
  final DateTime createdAt;

  ToolCatalogSnapshot({
    required List<ToolDefinition> tools,
    required this.createdAt,
  }) : tools = List.unmodifiable(tools);
}

abstract interface class ToolCatalog {
  Future<void> refresh();

  Future<ToolCatalogSnapshot> snapshot();
}

/// A process-local catalog useful for embedding, tests, and a caller that
/// already owns discovery. A daemon-backed catalog is added at the adapter
/// boundary, but the AgentLoop only depends on this interface.
final class InMemoryToolCatalog implements ToolCatalog {
  List<ToolDefinition> _tools;
  DateTime _updatedAt;

  InMemoryToolCatalog(Iterable<ToolDefinition> tools, {DateTime? updatedAt})
    : _tools = List<ToolDefinition>.from(tools),
      _updatedAt = updatedAt ?? DateTime.now().toUtc();

  void replace(Iterable<ToolDefinition> tools) {
    _tools = List<ToolDefinition>.from(tools);
    _updatedAt = DateTime.now().toUtc();
  }

  @override
  Future<void> refresh() async {}

  @override
  Future<ToolCatalogSnapshot> snapshot() async =>
      ToolCatalogSnapshot(tools: _tools, createdAt: _updatedAt);
}

/// Combines catalogs selected by the host for one Harness runtime.
///
/// Function names are the names exposed to models, so duplicate names fail
/// closed instead of making one provider's route shadow another provider.
final class CompositeToolCatalog implements ToolCatalog {
  final List<ToolCatalog> sources;

  CompositeToolCatalog(Iterable<ToolCatalog> sources)
    : sources = List.unmodifiable(sources);

  @override
  Future<void> refresh() async {
    await Future.wait(sources.map((source) => source.refresh()));
  }

  @override
  Future<ToolCatalogSnapshot> snapshot() async {
    final snapshots = await Future.wait(
      sources.map((source) => source.snapshot()),
    );
    final tools = <ToolDefinition>[];
    final names = <String>{};
    for (final snapshot in snapshots) {
      for (final tool in snapshot.tools) {
        if (!names.add(tool.functionName)) {
          throw StateError(
            'Duplicate model function name "${tool.functionName}" in composite tool catalog',
          );
        }
        tools.add(tool);
      }
    }
    final createdAt = snapshots.isEmpty
        ? DateTime.now().toUtc()
        : snapshots
              .map((snapshot) => snapshot.createdAt)
              .reduce((left, right) => left.isAfter(right) ? left : right);
    return ToolCatalogSnapshot(tools: tools, createdAt: createdAt);
  }
}

final class ToolSelectionRequest {
  final String goal;
  final String? domain;
  final Map<String, Object?> context;
  final ToolCatalogSnapshot catalog;
  final ToolPolicy policy;
  final RunLimits limits;
  final List<ToolDefinition>? candidateTools;
  final Set<String>? allowedToolIds;
  final Set<String> deniedToolIds;
  final Set<String> requiredToolIds;
  final Set<String> pinnedToolIds;
  final Set<String> pinnedFunctionNames;
  final Set<String> requestedFunctionNames;
  final List<String>? rankedToolIds;
  final List<String>? rankedFunctionNames;

  /// Context shared by semantic ranking and lexical fallback. Raw tool output
  /// is deliberately excluded: it can swamp the actual task with unrelated text.
  String get retrievalGoal {
    final parts = <String>[goal];
    final original = context['originalTask'];
    if (original is String) parts.add(original);
    final conversation = context['recentConversation'];
    if (conversation is List) {
      for (final message in conversation.whereType<Map>()) {
        if (message['content'] is String) {
          parts.add(message['content'] as String);
        }
      }
    }
    final progress = context['currentProgress'];
    if (progress is String) parts.add(progress);
    return parts.join(' ');
  }

  /// Decision model selected by the caller for this turn.
  final DecisionModelConfig? decisionModel;

  /// Legacy compatibility field. Tool selection never dispatches calls.
  @Deprecated(
    'System One selects tool definitions; the LLM supplies arguments.',
  )
  final bool decisionModelDirectCallEnabled;

  ToolSelectionRequest({
    required this.goal,
    required this.catalog,
    required this.policy,
    required this.limits,
    this.domain,
    Map<String, Object?> context = const {},
    this.candidateTools,
    Set<String>? allowedToolIds,
    Set<String> deniedToolIds = const {},
    Set<String> requiredToolIds = const {},
    Set<String> pinnedToolIds = const {},
    Set<String> pinnedFunctionNames = const {},
    Set<String> requestedFunctionNames = const {},
    List<String>? rankedToolIds,
    List<String>? rankedFunctionNames,
    this.decisionModel,
    @Deprecated('System One no longer dispatches tool calls.')
    this.decisionModelDirectCallEnabled = true,
  }) : context = Map.unmodifiable(context),
       allowedToolIds = allowedToolIds == null
           ? null
           : Set.unmodifiable(allowedToolIds),
       deniedToolIds = Set.unmodifiable(deniedToolIds),
       requiredToolIds = Set.unmodifiable(requiredToolIds),
       pinnedToolIds = Set.unmodifiable(pinnedToolIds),
       pinnedFunctionNames = Set.unmodifiable(pinnedFunctionNames),
       requestedFunctionNames = Set.unmodifiable(requestedFunctionNames),
       rankedToolIds = rankedToolIds == null
           ? null
           : List.unmodifiable(rankedToolIds),
       rankedFunctionNames = rankedFunctionNames == null
           ? null
           : List.unmodifiable(rankedFunctionNames) {
    final decisionModelErrors = decisionModel?.validate() ?? const <String>[];
    if (decisionModelErrors.isNotEmpty) {
      throw ArgumentError(decisionModelErrors.join('; '));
    }
  }
}

final class SelectedToolSet {
  final List<ToolDefinition> tools;
  final Map<String, ToolRoute> routesByFunctionName;

  /// Legacy field retained for source compatibility. Always empty.
  @Deprecated('System One no longer dispatches tool calls.')
  final List<SelectedToolInvocation> immediateInvocations;
  final int estimatedSchemaTokens;
  final bool hasMoreCandidates;
  final List<String> missingRequiredToolIds;
  final Map<String, Object?> selectionMetadata;

  SelectedToolSet({
    List<ToolDefinition> tools = const [],
    Map<String, ToolRoute> routesByFunctionName = const {},
    @Deprecated('System One no longer dispatches tool calls.')
    List<SelectedToolInvocation> immediateInvocations = const [],
    required this.estimatedSchemaTokens,
    this.hasMoreCandidates = false,
    List<String> missingRequiredToolIds = const [],
    Map<String, Object?> selectionMetadata = const {},
  }) : tools = List.unmodifiable(tools),
       routesByFunctionName = Map.unmodifiable(routesByFunctionName),
       immediateInvocations = const <SelectedToolInvocation>[],
       missingRequiredToolIds = List.unmodifiable(missingRequiredToolIds),
       selectionMetadata = Map.unmodifiable(selectionMetadata);
}

/// Legacy value type retained for source compatibility. It is never emitted.
@Deprecated('System One no longer dispatches tool calls.')
final class SelectedToolInvocation {
  final String toolId;
  final String functionName;
  final Map<String, Object?> arguments;

  SelectedToolInvocation({
    required this.toolId,
    required this.functionName,
    required Map<String, Object?> arguments,
  }) : arguments = Map.unmodifiable(arguments);
}

abstract interface class ToolSelector {
  Future<SelectedToolSet> select(ToolSelectionRequest request);
}

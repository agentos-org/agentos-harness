import 'tool_catalog.dart';
import 'tool_policy.dart';
import 'tool_selector.dart';

/// Reserved, Harness-owned function names used for model-visible tool
/// discovery. They are deliberately namespaced to avoid colliding with a
/// host-provided tool called `search_tools` or `describe_tool`.
const harnessSearchToolsFunctionName = 'harness_search_tools';
const harnessDescribeToolFunctionName = 'harness_describe_tool';

const harnessSearchToolsId = '__harness_search_tools';
const harnessDescribeToolId = '__harness_describe_tool';

/// Controls the small discovery surface exposed to the model.
///
/// Discovery never bypasses [ToolPolicy], Skill allow/deny lists, schema
/// budgets, or the normal tool-call limit. The defaults are intentionally
/// conservative: a search call activates only a few candidates and the
/// activation set is capped for the lifetime of one AgentLoop run.
final class ToolDiscoveryPolicy {
  final bool enabled;
  final int maxSearchResults;
  final int maxActivatedToolsPerCall;
  final int maxActivatedTools;
  final int maxCalls;
  final bool exposeDescribeTool;

  const ToolDiscoveryPolicy({
    this.enabled = true,
    this.maxSearchResults = 8,
    this.maxActivatedToolsPerCall = 4,
    this.maxActivatedTools = 16,
    this.maxCalls = 8,
    this.exposeDescribeTool = false,
  });

  List<String> validate() {
    final errors = <String>[];
    if (maxSearchResults <= 0) {
      errors.add('maxSearchResults must be greater than zero');
    }
    if (maxActivatedToolsPerCall <= 0) {
      errors.add('maxActivatedToolsPerCall must be greater than zero');
    }
    if (maxActivatedTools <= 0) {
      errors.add('maxActivatedTools must be greater than zero');
    }
    if (maxCalls <= 0) {
      errors.add('maxCalls must be greater than zero');
    }
    return errors;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'enabled': enabled,
    'maxSearchResults': maxSearchResults,
    'maxActivatedToolsPerCall': maxActivatedToolsPerCall,
    'maxActivatedTools': maxActivatedTools,
    'maxCalls': maxCalls,
    'exposeDescribeTool': exposeDescribeTool,
  };
}

/// The result of a model-visible search before it is serialized into a tool
/// message. [matches] is already filtered by policy and Skill visibility.
final class ToolDiscoverySearchResult {
  final List<ToolDefinition> matches;
  final bool hasMore;

  ToolDiscoverySearchResult({
    required List<ToolDefinition> matches,
    required this.hasMore,
  }) : matches = List.unmodifiable(matches);
}

/// Builds the safe, provider-neutral discovery surface and performs the
/// host-side search behind it.
final class ToolDiscovery {
  const ToolDiscovery._();

  static List<ToolDefinition> definitions({
    ToolDiscoveryPolicy policy = const ToolDiscoveryPolicy(),
    int maxExposedTools = 64,
    int maxToolSchemaTokens = 8192,
  }) {
    if (!policy.enabled || maxExposedTools <= 1) return const [];

    final candidates = <ToolDefinition>[_searchDefinition()];
    if (policy.exposeDescribeTool && maxExposedTools >= 3) {
      candidates.add(_describeDefinition());
    }

    if (maxToolSchemaTokens == 0) return candidates;
    final selected = <ToolDefinition>[];
    var estimatedTokens = 0;
    for (final candidate in candidates) {
      final next = estimatedTokens + candidate.estimatedSchemaTokens;
      if (next >= maxToolSchemaTokens && selected.isNotEmpty) break;
      if (next > maxToolSchemaTokens) break;
      selected.add(candidate);
      estimatedTokens = next;
    }
    return selected;
  }

  static ToolDefinition _searchDefinition() => ToolDefinition(
    toolId: harnessSearchToolsId,
    functionName: harnessSearchToolsFunctionName,
    description:
        'Search the allowed tool catalog by capability. Matching tools are '
        'made available with their full input schema in the next model turn. '
        'Call an activated match directly in that turn; do not describe it '
        'first or repeat an equivalent search.',
    tags: const {'harness', 'discovery'},
    inputSchema: <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'query': <String, Object?>{
          'type': 'string',
          'description':
              'Capability, task, or natural-language phrase to search for.',
        },
        'limit': <String, Object?>{
          'type': 'integer',
          'minimum': 1,
          'maximum': 32,
          'description': 'Maximum number of matching tools to return.',
        },
      },
      'required': const ['query'],
      'additionalProperties': false,
    },
  );

  static ToolDefinition _describeDefinition() => ToolDefinition(
    toolId: harnessDescribeToolId,
    functionName: harnessDescribeToolFunctionName,
    description:
        'Describe one allowed tool by toolId or functionName. The full input '
        'schema is returned and the tool is made available in the next turn.',
    tags: const {'harness', 'discovery'},
    inputSchema: <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'toolId': <String, Object?>{'type': 'string'},
        'functionName': <String, Object?>{'type': 'string'},
      },
      'additionalProperties': false,
    },
  );

  static ToolDiscoverySearchResult search({
    required ToolCatalogSnapshot catalog,
    required String query,
    required ToolPolicy policy,
    Set<String>? allowedToolIds,
    Set<String> deniedToolIds = const {},
    int maxResults = 8,
  }) {
    final visible = _visibleTools(
      catalog,
      policy: policy,
      allowedToolIds: allowedToolIds,
      deniedToolIds: deniedToolIds,
    );
    if (visible.isEmpty || maxResults <= 0) {
      return ToolDiscoverySearchResult(matches: const [], hasMore: false);
    }

    // Search the complete snapshot before applying visibility. Otherwise a
    // broad query could fill the candidate window with denied tools and hide a
    // permitted match behind it.
    final candidates = ToolSearchIndex(catalog).search(
      query,
      maxCandidates: catalog.tools.length,
      includeFallback: false,
    );
    final visibleSet = visible.toSet();
    final ranked = candidates.where(visibleSet.contains).toList();
    final queryText = query.trim().toLowerCase();
    final wantsTerminal = RegExp(
      r'\b(terminal|shell|pty|stdout|stderr)\b|终端|命令行|标准输出|标准错误',
    ).hasMatch(queryText);
    if (wantsTerminal &&
        ranked.firstOrNull?.functionName.toLowerCase() != queryText) {
      final matched = ranked
          .where((tool) => _isTerminal(tool.operationKind))
          .firstOrNull;
      if (matched != null) {
        final wantsLaunch = RegExp(
          r'\b(run|execute|start|launch|spawn)\b|运行|执行|启动',
        ).hasMatch(queryText);
        final preferred = [
          if (wantsLaunch) ToolOperationKind.terminalSpawnAndAttach,
          ToolOperationKind.terminalRead,
        ];
        final first = <ToolDefinition>[
          for (final kind in preferred)
            ...visible.where(
              (tool) =>
                  tool.toolId == matched.toolId && tool.operationKind == kind,
            ),
        ];
        ranked
          ..removeWhere(first.contains)
          ..insertAll(0, first);
      }
    }
    final matches = ranked.take(maxResults).toList(growable: false);
    return ToolDiscoverySearchResult(
      matches: matches,
      hasMore: ranked.length > matches.length,
    );
  }

  static bool _isTerminal(ToolOperationKind? kind) =>
      kind == ToolOperationKind.terminalSpawn ||
      kind == ToolOperationKind.terminalRead ||
      kind == ToolOperationKind.terminalSpawnAndAttach;

  static ToolDefinition? find({
    required ToolCatalogSnapshot catalog,
    String? toolId,
    String? functionName,
    required ToolPolicy policy,
    Set<String>? allowedToolIds,
    Set<String> deniedToolIds = const {},
  }) {
    final normalizedToolId = toolId?.trim();
    final normalizedFunctionName = functionName?.trim();
    if ((normalizedToolId == null || normalizedToolId.isEmpty) &&
        (normalizedFunctionName == null || normalizedFunctionName.isEmpty)) {
      return null;
    }

    for (final tool in _visibleTools(
      catalog,
      policy: policy,
      allowedToolIds: allowedToolIds,
      deniedToolIds: deniedToolIds,
    )) {
      if (normalizedToolId != null &&
          normalizedToolId.isNotEmpty &&
          tool.toolId == normalizedToolId) {
        return tool;
      }
      if (normalizedFunctionName != null &&
          normalizedFunctionName.isNotEmpty &&
          tool.functionName == normalizedFunctionName) {
        return tool;
      }
    }
    return null;
  }

  static Map<String, Object?> searchResultJson(
    ToolDiscoverySearchResult result, {
    required Set<String> activatedToolIds,
    Set<String> activatedFunctionNames = const <String>{},
  }) {
    return <String, Object?>{
      'matches': result.matches
          .map(
            (tool) => <String, Object?>{
              ..._summaryJson(tool),
              'activated': activatedFunctionNames.isEmpty
                  ? activatedToolIds.contains(tool.toolId)
                  : activatedFunctionNames.contains(tool.functionName),
            },
          )
          .toList(growable: false),
      'activatedToolIds': activatedToolIds.toList(growable: false),
      'activatedFunctionNames': activatedFunctionNames.toList(growable: false),
      'hasMore': result.hasMore,
      'nextAction':
          'On the next model turn, call an activated match directly by its '
          'functionName. Its full input schema is included in the available '
          'tools. Do not call describe first or repeat an equivalent search. '
          'If matches is empty, stop searching and explain that no allowed '
          'tool is available.',
    };
  }

  static Map<String, Object?> describeJson(
    ToolDefinition tool, {
    required bool activated,
  }) {
    return <String, Object?>{
      ..._summaryJson(tool),
      'inputSchema': tool.inputSchema,
      'remoteFunctionName': tool.targetFunctionName,
      'activated': activated,
    };
  }

  static Map<String, Object?> _summaryJson(ToolDefinition tool) =>
      <String, Object?>{
        'toolId': tool.toolId,
        'functionName': tool.functionName,
        'description': tool.description,
        'tags': tool.tags.toList(growable: false),
        'available': tool.available,
        'sideEffect': tool.sideEffect,
        'riskLevel': tool.riskLevel.wireName,
        'estimatedSchemaTokens': tool.estimatedSchemaTokens,
      };

  static List<ToolDefinition> _visibleTools(
    ToolCatalogSnapshot catalog, {
    required ToolPolicy policy,
    Set<String>? allowedToolIds,
    required Set<String> deniedToolIds,
  }) {
    return catalog.tools
        .where((tool) => tool.available)
        .where((tool) => policy.canExpose(tool.toolId))
        .where(
          (tool) =>
              allowedToolIds == null || allowedToolIds.contains(tool.toolId),
        )
        .where((tool) => !deniedToolIds.contains(tool.toolId))
        .toList(growable: false);
  }
}

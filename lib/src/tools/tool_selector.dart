// Deterministic, budget-aware tool selection.
//
// Discovery can return hundreds of functions. The selector is deliberately
// independent of the model: it filters policy, scores names/descriptions,
// then applies both a schema-token budget and a hard tool-count limit before
// the model ever sees the definitions.
import 'tool_catalog.dart';

final class BudgetedToolSelector implements ToolSelector {
  final int fallbackCandidateCount;

  const BudgetedToolSelector({this.fallbackCandidateCount = 3})
    : assert(fallbackCandidateCount > 0);

  @override
  Future<SelectedToolSet> select(ToolSelectionRequest request) async {
    final candidates = (request.candidateTools ?? request.catalog.tools)
        .where(
          (tool) => tool.available && request.policy.canExpose(tool.toolId),
        )
        .where(
          (tool) =>
              request.allowedToolIds == null ||
              request.allowedToolIds!.contains(tool.toolId),
        )
        .where((tool) => !request.deniedToolIds.contains(tool.toolId))
        .toList();

    final rankedToolIds = request.rankedToolIds;
    final rankedPosition = rankedToolIds == null
        ? const <String, int>{}
        : <String, int>{
            for (var index = 0; index < rankedToolIds.length; index++)
              rankedToolIds[index]: index,
          };
    final scores = ToolSearchIndex._fromTools(candidates)
        ._scores(request.retrievalGoal);
    final scored =
        candidates.map((tool) => _ScoredTool(tool, scores[tool] ?? 0)).toList()
          ..sort((left, right) {
            final leftPosition =
                _rank(request.rankedFunctionNames, left.tool.functionName) ??
                rankedPosition[left.tool.toolId];
            final rightPosition =
                _rank(request.rankedFunctionNames, right.tool.functionName) ??
                rankedPosition[right.tool.toolId];
            if (leftPosition != null || rightPosition != null) {
              if (leftPosition == null) return 1;
              if (rightPosition == null) return -1;
              final positionOrder = leftPosition.compareTo(rightPosition);
              if (positionOrder != 0) return positionOrder;
            }
            final scoreOrder = right.score.compareTo(left.score);
            if (scoreOrder != 0) return scoreOrder;
            return _byIdentity(left.tool, right.tool);
          });

    final required = scored
        .where(
          (candidate) =>
              request.requiredToolIds.contains(candidate.tool.toolId),
        )
        .toList();
    final pinned = scored
        .where(
          (candidate) =>
              (request.pinnedToolIds.contains(candidate.tool.toolId) ||
                  request.pinnedFunctionNames.contains(
                    candidate.tool.functionName,
                  )) &&
              !request.requiredToolIds.contains(candidate.tool.toolId),
        )
        .toList();
    final relevant = scored
        .where(
          (candidate) =>
              (request.rankedToolIds?.contains(candidate.tool.toolId) ??
                  candidate.score > 0) &&
              !request.requiredToolIds.contains(candidate.tool.toolId) &&
              !(request.pinnedToolIds.contains(candidate.tool.toolId) ||
                  request.pinnedFunctionNames.contains(
                    candidate.tool.functionName,
                  )),
        )
        .toList();
    final fallback = scored
        .where(
          (candidate) =>
              !request.requiredToolIds.contains(candidate.tool.toolId) &&
              !(request.pinnedToolIds.contains(candidate.tool.toolId) ||
                  request.pinnedFunctionNames.contains(
                    candidate.tool.functionName,
                  )),
        )
        .take(fallbackCandidateCount)
        .toList();
    final requested = scored.where(
      (candidate) =>
          request.requestedFunctionNames.contains(
            candidate.tool.functionName,
          ) &&
          !request.requiredToolIds.contains(candidate.tool.toolId),
    );
    final ordered = <_ScoredTool>[
      ...required,
      ...requested,
      ...[...pinned, ...(relevant.isNotEmpty ? relevant : fallback)].where(
        (candidate) => !request.requestedFunctionNames.contains(
          candidate.tool.functionName,
        ),
      ),
    ];

    final selected = <ToolDefinition>[];
    final routes = <String, ToolRoute>{};
    var estimatedTokens = 0;
    var hasMoreCandidates = candidates.length > ordered.length;
    final missingRequired = <String>{...request.requiredToolIds}
      ..removeWhere(
        (toolId) => candidates.any((candidate) => candidate.toolId == toolId),
      );
    final schemaLimit = request.limits.maxToolSchemaTokens == 0
        ? null
        : request.limits.maxToolSchemaTokens;

    for (final candidate in ordered) {
      if (selected.length >= request.limits.maxExposedTools) {
        hasMoreCandidates = true;
        if (request.requiredToolIds.contains(candidate.tool.toolId)) {
          missingRequired.add(candidate.tool.toolId);
        }
        break;
      }

      final tool = candidate.tool;
      final route = ToolRoute(
        toolId: tool.toolId,
        functionName: tool.functionName,
        remoteFunctionName: tool.targetFunctionName,
        sideEffect: tool.sideEffect,
      );

      // A duplicate model-facing name would make a function call ambiguous.
      if (routes.containsKey(tool.functionName)) {
        hasMoreCandidates = true;
        if (request.requiredToolIds.contains(tool.toolId)) {
          missingRequired.add(tool.toolId);
        }
        continue;
      }

      final toolTokens = tool.estimatedSchemaTokens;
      if (schemaLimit != null && estimatedTokens + toolTokens > schemaLimit) {
        hasMoreCandidates = true;
        if (request.requiredToolIds.contains(tool.toolId)) {
          missingRequired.add(tool.toolId);
        }
        continue;
      }

      selected.add(tool);
      routes[tool.functionName] = route;
      estimatedTokens += toolTokens;
    }

    if (selected.length < candidates.length) {
      hasMoreCandidates = true;
    }

    return SelectedToolSet(
      tools: selected,
      routesByFunctionName: routes,
      estimatedSchemaTokens: estimatedTokens,
      hasMoreCandidates: hasMoreCandidates,
      missingRequiredToolIds: missingRequired.toList()..sort(),
    );
  }

  int? _rank(List<String>? names, String name) {
    final index = names?.indexOf(name);
    return index == null || index < 0 ? null : index;
  }
}

int _byIdentity(ToolDefinition a, ToolDefinition b) {
  final id = a.toolId.compareTo(b.toolId);
  return id != 0 ? id : a.functionName.compareTo(b.functionName);
}

typedef _Postings = Map<String, Map<ToolDefinition, int>>;

/// An inverted lexical index used to narrow a very large daemon catalog
/// before schema budgeting. It does not call a model and can be replaced by a
/// vector/search service at the same [ToolSelector] boundary.
final class ToolSearchIndex {
  final _Postings _byTerm;
  final List<ToolDefinition> _all;

  ToolSearchIndex(ToolCatalogSnapshot snapshot)
    : this._fromTools(snapshot.tools);

  ToolSearchIndex._fromTools(List<ToolDefinition> tools)
    : _all = List.unmodifiable(tools),
      _byTerm = _build(tools);

  List<ToolDefinition> search(
    String goal, {
    int maxCandidates = 128,
    bool includeFallback = true,
  }) {
    if (maxCandidates <= 0) return const [];
    final scores = _scores(goal);
    final ranked = scores.entries.toList()
      ..sort((left, right) {
        final score = right.value.compareTo(left.value);
        if (score != 0) return score;
        return _byIdentity(left.key, right.key);
      });
    final selected = ranked
        .take(maxCandidates)
        .map((entry) => entry.key)
        .toList();
    if (!includeFallback ||
        selected.length >= maxCandidates ||
        selected.length == _all.length) {
      return selected;
    }
    final seen = selected.toSet();
    for (final tool in _all) {
      if (selected.length >= maxCandidates) break;
      if (seen.add(tool)) selected.add(tool);
    }
    return selected;
  }

  Map<ToolDefinition, int> _scores(String goal) {
    final scores = <ToolDefinition, int>{};
    final terms = _terms(goal).toSet();
    for (final term in terms) {
      _byTerm[term]?.forEach((tool, weight) {
        scores[tool] = (scores[tool] ?? 0) + weight;
      });
    }
    // A complete identifier outranks prose. Also recognize qualified names
    // embedded in a sentence, without elevating generic words such as "read".
    final identifiers = {
      goal.trim().toLowerCase(),
      for (final match in _identifier.allMatches(goal)) match[0]!.toLowerCase(),
    };
    for (final name in identifiers) {
      _byTerm['=$name']?.forEach((tool, _) {
        scores[tool] = (terms.length + 1) * 12 + (scores[tool] ?? 0);
      });
    }
    return scores;
  }

  static _Postings _build(List<ToolDefinition> tools) {
    final index = <String, Map<ToolDefinition, int>>{};
    for (final tool in tools) {
      // Only the strongest field counts for a term. In particular, mentioning
      // a prerequisite in a safety warning never makes it the tool's action.
      void add(Iterable<String> terms, int weight) {
        for (final term in terms) {
          final posting = index[term] ??= {};
          if ((posting[tool] ?? 0) < weight) posting[tool] = weight;
        }
      }

      add(_terms(tool.description), 1);
      add(tool.tags.expand(_terms), 3);
      add(_terms(tool.functionName), 5);
      final method =
          tool.remoteFunctionName ?? tool.functionName.split('_').last;
      add(_terms(method), 9);
      final operation = switch (tool.operationKind) {
        ToolOperationKind.textFileRead => ('file', 'read'),
        ToolOperationKind.textFileWrite => ('file', 'write'),
        ToolOperationKind.textFileEdit => ('file', 'edit'),
        ToolOperationKind.terminalRead => ('terminal', 'read'),
        ToolOperationKind.terminalSpawn ||
        ToolOperationKind.terminalSpawnAndAttach => ('terminal', 'spawn'),
        null => null,
      };
      if (operation != null) {
        add([operation.$1], 5);
        add([operation.$2], 12);
      }
      add(['=${tool.functionName.toLowerCase()}'], 1);
    }
    return index;
  }

  static final _identifier = RegExp(r'\b\w+_\w+\b');
  static final _word = RegExp(r'[a-zA-Z0-9]+|[\u4e00-\u9fff]');
  static final _boundary = RegExp(
    r'(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])',
  );
  static const _noise = {
    'and',
    'in',
    'the',
    'to',
    'a',
    'an',
    'of',
    'for',
    'on',
    'with',
    '的',
    '在',
    '和',
  };
  static const _aliases = {
    'files': 'file',
    'filesystem': 'file',
    'directories': 'directory',
    'folders': 'directory',
    'folder': 'directory',
    'ls': 'list',
    'pty': 'terminal',
    '文件夹': 'directory',
    '文件': 'file',
    '目录': 'directory',
    '读取': 'read',
    '查看': 'read',
    '读出': 'read',
    '读': 'read',
    '列出': 'list',
    '列举': 'list',
    '写入': 'write',
    '创建': 'create',
    '编辑': 'edit',
    '修改': 'edit',
    '终端': 'terminal',
    '工作区': 'workspace',
    '输出': 'output',
  };
  static final _chinese = RegExp(
    _aliases.keys.where((key) => key.codeUnitAt(0) > 127).join('|'),
  );

  static Iterable<String> _terms(String value) sync* {
    for (final match in _word.allMatches(value)) {
      final word = match[0]!;
      final lower = word.toLowerCase();
      if (!_noise.contains(lower)) yield _aliases[lower] ?? lower;
      if (word != lower) {
        for (final part in word.split(_boundary)) {
          final term = part.toLowerCase();
          if (term != lower && !_noise.contains(term)) {
            yield _aliases[term] ?? term;
          }
        }
      }
    }
    for (final match in _chinese.allMatches(value)) {
      yield _aliases[match[0]!]!;
    }
  }
}

/// Uses [ToolSearchIndex] for candidate retrieval and delegates final policy,
/// relevance, schema and count budgeting to [BudgetedToolSelector].
final class IndexedToolSelector implements ToolSelector {
  final BudgetedToolSelector delegate;
  final int candidateMultiplier;
  final int minimumCandidates;

  const IndexedToolSelector({
    this.delegate = const BudgetedToolSelector(),
    this.candidateMultiplier = 8,
    this.minimumCandidates = 128,
  }) : assert(candidateMultiplier > 0),
       assert(minimumCandidates > 0);

  @override
  Future<SelectedToolSet> select(ToolSelectionRequest request) {
    final candidateCount =
        request.limits.maxExposedTools * candidateMultiplier < minimumCandidates
        ? minimumCandidates
        : request.limits.maxExposedTools * candidateMultiplier;
    final candidates = ToolSearchIndex(request.catalog)
        .search(request.retrievalGoal, maxCandidates: candidateCount);
    final requiredCandidates = request.catalog.tools.where(
      (tool) => request.requiredToolIds.contains(tool.toolId),
    );
    final pinnedCandidates = request.catalog.tools.where(
      (tool) =>
          request.pinnedToolIds.contains(tool.toolId) ||
          request.pinnedFunctionNames.contains(tool.functionName),
    );
    final candidateIds = candidates.map((tool) => tool.functionName).toSet();
    for (final tool in requiredCandidates) {
      if (candidateIds.add(tool.functionName)) candidates.add(tool);
    }
    for (final tool in pinnedCandidates) {
      if (candidateIds.add(tool.functionName)) candidates.add(tool);
    }
    return delegate.select(
      ToolSelectionRequest(
        goal: request.goal,
        domain: request.domain,
        context: request.context,
        catalog: request.catalog,
        policy: request.policy,
        limits: request.limits,
        candidateTools: candidates,
        allowedToolIds: request.allowedToolIds,
        deniedToolIds: request.deniedToolIds,
        requiredToolIds: request.requiredToolIds,
        pinnedToolIds: request.pinnedToolIds,
        pinnedFunctionNames: request.pinnedFunctionNames,
        rankedFunctionNames: request.rankedFunctionNames,
        rankedToolIds: request.rankedToolIds,
        decisionModel: request.decisionModel,
      ),
    );
  }
}

final class _ScoredTool {
  final ToolDefinition tool;
  final int score;

  const _ScoredTool(this.tool, this.score);
}

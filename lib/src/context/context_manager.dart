import 'dart:math' as math;

import '../agent/model_executor.dart';
import '../core/limits.dart';
import '../tools/tool_catalog.dart';
import 'llm_config.dart';

/// A non-conversational contribution to the model context. Skills use this
/// boundary so their instructions retain provenance and are not appended to
/// durable conversation history.
final class ContextContribution {
  final String contributionId;
  final AgentMessageRole role;
  final String content;
  final int priority;
  final bool required;

  /// Places shared instructions before the conversation's system messages.
  final bool prepend;
  final Map<String, Object?> metadata;

  ContextContribution({
    required this.contributionId,
    required this.role,
    required this.content,
    this.priority = 0,
    this.required = false,
    this.prepend = false,
    Map<String, Object?> metadata = const {},
  }) : metadata = Map.unmodifiable(metadata);

  AgentMessage toMessage() => AgentMessage(
    role: role,
    content: content,
    metadata: <String, Object?>{
      ...metadata,
      'contextContributionId': contributionId,
      'contextContributionPriority': priority,
    },
  );
}

final class ContextBuildRequest {
  final String goal;
  final LLMConfig llmConfig;
  final List<AgentMessage> messages;
  final List<ContextContribution> contributions;
  final List<ToolDefinition> tools;
  final Set<String> requiredToolIds;
  final Map<String, Object?> state;
  final RunLimits limits;
  final ContextSummarizer? summarizer;

  /// Optional minimum reservation when the caller sizes output after fitting input.
  final int? reservedOutputTokens;

  ContextBuildRequest({
    required this.goal,
    required this.llmConfig,
    List<AgentMessage> messages = const [],
    List<ContextContribution> contributions = const [],
    List<ToolDefinition> tools = const [],
    Set<String> requiredToolIds = const {},
    Map<String, Object?> state = const {},
    this.limits = const RunLimits(),
    this.summarizer,
    this.reservedOutputTokens,
  }) : messages = List.unmodifiable(messages),
       contributions = List.unmodifiable(contributions),
       tools = List.unmodifiable(tools),
       requiredToolIds = Set.unmodifiable(requiredToolIds),
       state = Map.unmodifiable(state);
}

/// Input supplied to a semantic context summarizer when the normal bounded
/// compactor has to omit messages.
final class ContextSummaryRequest {
  final String goal;
  final LLMConfig llmConfig;
  final List<AgentMessage> omittedMessages;
  final Map<String, Object?> state;
  final int budgetTokens;
  final int maxSummaryTokens;
  final List<AgentMessage> retainedMessages;

  ContextSummaryRequest({
    required this.goal,
    required this.llmConfig,
    required List<AgentMessage> omittedMessages,
    Map<String, Object?> state = const {},
    required this.budgetTokens,
    required this.maxSummaryTokens,
    List<AgentMessage> retainedMessages = const [],
  }) : omittedMessages = List.unmodifiable(omittedMessages),
       retainedMessages = List.unmodifiable(retainedMessages),
       state = Map.unmodifiable(state);
}

/// A semantic summary that can optionally be persisted as an artifact.
final class ContextSummary {
  final String content;
  final String? artifactId;

  const ContextSummary({required this.content, this.artifactId});

  ContextSummary copyWith({String? content, String? artifactId}) =>
      ContextSummary(
        content: content ?? this.content,
        artifactId: artifactId ?? this.artifactId,
      );

  AgentMessage toMessage() => AgentMessage(
    role: AgentMessageRole.system,
    content: 'Semantic context summary:\n$content',
    metadata: <String, Object?>{
      'contextSummary': true,
      if (artifactId != null) 'contextSummaryArtifactId': artifactId,
    },
  );
}

/// Optional semantic compaction boundary. Implementations may be extractive,
/// LLM-backed, or backed by an application-specific summarization service.
abstract interface class ContextSummarizer {
  Future<ContextSummary?> summarize(ContextSummaryRequest request);
}

/// Adapter for applications that already own a summarization function.
final class CallbackContextSummarizer implements ContextSummarizer {
  final Future<ContextSummary?> Function(ContextSummaryRequest request)
  callback;

  const CallbackContextSummarizer(this.callback);

  @override
  Future<ContextSummary?> summarize(ContextSummaryRequest request) =>
      callback(request);
}

/// A deterministic, no-extra-model-call summarizer.
///
/// It keeps goal-relevant messages and recent messages in a compact form. It
/// is intentionally conservative and serves as the default fallback when a
/// host does not provide an LLM-backed [ContextSummarizer].
final class ExtractiveContextSummarizer implements ContextSummarizer {
  final int charactersPerToken;

  const ExtractiveContextSummarizer({this.charactersPerToken = 4});

  @override
  Future<ContextSummary?> summarize(ContextSummaryRequest request) async {
    if (request.omittedMessages.isEmpty) return null;
    final maxCharacters = math.max(
      charactersPerToken,
      request.maxSummaryTokens * charactersPerToken,
    );
    final goalTerms = _terms(request.goal);
    final scored =
        request.omittedMessages.indexed.map((entry) {
          final message = entry.$2;
          final lower = message.content.toLowerCase();
          final overlap = goalTerms.where(lower.contains).length;
          final roleWeight = message.role == AgentMessageRole.user ? 3 : 1;
          return (
            index: entry.$1,
            message: message,
            score: overlap * 10 + roleWeight,
          );
        }).toList()..sort((left, right) {
          final score = right.score.compareTo(left.score);
          return score == 0 ? left.index.compareTo(right.index) : score;
        });

    final selected = <String>[];
    var used = 0;
    for (final item in scored) {
      final prefix = '${item.message.role.name}: ';
      final available = maxCharacters - used;
      if (available <= prefix.length) break;
      final content = item.message.content.trim();
      final take = math.min(content.length, available - prefix.length);
      if (take <= 0) break;
      selected.add('$prefix${content.substring(0, take)}');
      used += prefix.length + take;
      if (used >= maxCharacters) break;
    }
    if (selected.isEmpty) return null;
    return ContextSummary(content: selected.join('\n'));
  }

  Set<String> _terms(String value) => value
      .toLowerCase()
      .split(RegExp(r'[^\p{L}\p{N}_]+', unicode: true))
      .where((term) => term.length >= 3)
      .toSet();
}

final class ContextSnapshot {
  final List<AgentMessage> messages;
  final List<ToolDefinition> tools;
  final int estimatedTokens;
  final int originalEstimatedTokens;
  final int? budgetTokens;
  final bool compacted;
  final bool summaryApplied;
  final int omittedMessageCount;
  final List<String> includedContributionIds;
  final List<String> omittedContributionIds;
  final List<String> externalizedArtifactIds;
  final List<String> summaryArtifactIds;
  final List<String> retrievedArtifactIds;

  ContextSnapshot({
    List<AgentMessage> messages = const [],
    List<ToolDefinition> tools = const [],
    required this.estimatedTokens,
    this.originalEstimatedTokens = 0,
    this.budgetTokens,
    this.compacted = false,
    this.summaryApplied = false,
    this.omittedMessageCount = 0,
    List<String> includedContributionIds = const [],
    List<String> omittedContributionIds = const [],
    List<String> externalizedArtifactIds = const [],
    List<String> summaryArtifactIds = const [],
    List<String> retrievedArtifactIds = const [],
  }) : messages = List.unmodifiable(messages),
       tools = List.unmodifiable(tools),
       includedContributionIds = List.unmodifiable(includedContributionIds),
       omittedContributionIds = List.unmodifiable(omittedContributionIds),
       externalizedArtifactIds = List.unmodifiable(externalizedArtifactIds),
       summaryArtifactIds = List.unmodifiable(summaryArtifactIds),
       retrievedArtifactIds = List.unmodifiable(retrievedArtifactIds);
}

/// Builds the bounded model view from the durable Harness state.
abstract interface class ContextManager {
  Future<ContextSnapshot> build(ContextBuildRequest request);
}

typedef ContextExternalizer = Future<String> Function(
  List<AgentMessage> messages,
);

final class ContextBudgetExceeded implements Exception {
  final int estimatedTokens;
  final int budgetTokens;

  const ContextBudgetExceeded({
    required this.estimatedTokens,
    required this.budgetTokens,
  });

  @override
  String toString() =>
      'Context requires $estimatedTokens tokens, but the budget is '
      '$budgetTokens tokens';
}

/// A semantic compaction could not safely produce a replacement summary.
/// Callers should pause the Run and preserve its original transcript.
final class ContextSummaryFailed implements Exception {
  final String message;
  final Object? cause;

  const ContextSummaryFailed(this.message, {this.cause});

  @override
  String toString() => cause == null ? message : '$message: $cause';
}

/// Builds a bounded model context without requiring a second model call to
/// summarize history. It retains the initial system/goal anchors and the most
/// recent messages; dropped messages may optionally be written to an artifact
/// store for explicit later retrieval.
final class BudgetedContextManager implements ContextManager {
  final int charactersPerToken;
  final ContextExternalizer? externalizer;
  final ContextSummarizer? summarizer;

  const BudgetedContextManager({
    this.charactersPerToken = 4,
    this.externalizer,
    this.summarizer,
  }) : assert(charactersPerToken > 0);

  @override
  Future<ContextSnapshot> build(ContextBuildRequest request) async {
    final errors = request.limits.validate();
    if (errors.isNotEmpty) {
      throw ArgumentError(errors.join('; '));
    }

    final budget = _contextBudget(request);
    final orderedContributions = _orderedContributions(request.contributions);
    final originalMessages = <AgentMessage>[];
    final requiredMessageIndices = <int>{};
    final contributionIdByIndex = <int, String>{};
    void addContributions({required bool prepend}) {
      for (final contribution in orderedContributions.where(
        (contribution) => contribution.prepend == prepend,
      )) {
        final index = originalMessages.length;
        contributionIdByIndex[index] = contribution.contributionId;
        if (contribution.required) requiredMessageIndices.add(index);
        originalMessages.add(contribution.toMessage());
      }
    }

    final contributionStart = _contributionStartIndex(request.messages);
    addContributions(prepend: true);
    originalMessages.addAll(request.messages.take(contributionStart));
    addContributions(prepend: false);
    originalMessages.addAll(request.messages.skip(contributionStart));
    final originalTools = _fitTools(
      request.tools,
      request.limits.maxToolSchemaTokens == 0
          ? null
          : request.limits.maxToolSchemaTokens,
      request.requiredToolIds,
    );
    var tools = originalTools.tools;

    if (budget != null && originalTools.estimatedTokens > budget) {
      final budgetedTools = _fitTools(
        request.tools,
        budget,
        request.requiredToolIds,
      );
      if (budgetedTools.missingRequiredToolIds.isNotEmpty) {
        throw ContextBudgetExceeded(
          estimatedTokens: _estimateTools(request.tools),
          budgetTokens: budget,
        );
      }
      tools = budgetedTools.tools;
    }

    if (originalTools.missingRequiredToolIds.isNotEmpty) {
      throw ContextBudgetExceeded(
        estimatedTokens: _estimateTools(request.tools),
        budgetTokens: request.limits.maxToolSchemaTokens == 0
            ? _estimateTools(request.tools)
            : request.limits.maxToolSchemaTokens,
      );
    }

    final originalEstimated =
        _estimateMessages(originalMessages) + _estimateTools(request.tools);
    final initialEstimated =
        _estimateMessages(originalMessages) + _estimateTools(tools);
    final compactionBudget = budget == null
        ? null
        : _proactiveCompactionBudget(budget, originalMessages, request.limits);

    if (compactionBudget == null || initialEstimated <= compactionBudget) {
      return ContextSnapshot(
        messages: originalMessages,
        tools: tools,
        estimatedTokens: initialEstimated,
        originalEstimatedTokens: originalEstimated,
        budgetTokens: budget,
        includedContributionIds: orderedContributions
            .map((contribution) => contribution.contributionId)
            .toList(),
      );
    }

    final compacted = await _compactMessages(
      originalMessages,
      tools,
      compactionBudget,
      originalEstimated,
      goal: request.goal,
      llmConfig: request.llmConfig,
      state: <String, Object?>{
        ...request.state,
        if (request.messages.isNotEmpty &&
            !request.state.containsKey('contextOriginalMessageCount'))
          'contextOriginalMessageCount': request.messages.length,
      },
      requiredMessageIndices: requiredMessageIndices,
      contributionIdByIndex: contributionIdByIndex,
      activeSummarizer: request.summarizer ?? summarizer,
    );
    return compacted;
  }

  List<ContextContribution> _orderedContributions(
    List<ContextContribution> contributions,
  ) {
    final ordered = List<ContextContribution>.from(contributions)
      ..sort((left, right) => right.priority.compareTo(left.priority));
    return ordered;
  }

  int _contributionStartIndex(List<AgentMessage> messages) {
    var index = 0;
    while (index < messages.length &&
        messages[index].role == AgentMessageRole.system) {
      index++;
    }
    return index;
  }

  int? _contextBudget(ContextBuildRequest request) {
    final budgets = <int>[];
    if (request.limits.maxContextTokens > 0) {
      budgets.add(request.limits.maxContextTokens);
    }
    final contextWindow = request.llmConfig.contextWindowSize;
    if (contextWindow != null) {
      final reserve =
          request.reservedOutputTokens ?? request.llmConfig.maxTokens;
      final available = contextWindow - reserve;
      if (available <= 0) {
        throw ContextBudgetExceeded(
          estimatedTokens: reserve + 1,
          budgetTokens: math.max(0, available),
        );
      }
      budgets.add(available);
    }
    if (budgets.isEmpty) return null;
    return budgets.reduce(math.min);
  }

  int _proactiveCompactionBudget(
    int budget,
    List<AgentMessage> messages,
    RunLimits limits,
  ) {
    if (budget <= 3) return budget;
    final recent = messages
        .where((message) => message.role != AgentMessageRole.system)
        .toList(growable: false);
    final sample = recent.length <= 6
        ? recent
        : recent.sublist(recent.length - 6);
    final recentTokens = sample.fold<int>(
      0,
      (total, message) => total + _estimateMessage(message),
    );
    final averageTurnTokens = sample.isEmpty
        ? 0
        : (recentTokens / sample.length).ceil();
    final toolResults = sample
        .where((message) => message.role == AgentMessageRole.tool)
        .toList(growable: false);
    final averageToolResultTokens = toolResults.isEmpty
        ? 0
        : (toolResults.fold<int>(
                    0,
                    (total, message) => total + _estimateMessage(message),
                  ) /
                  toolResults.length)
              .ceil();
    final predictedGrowth = math.max(
      averageTurnTokens * 4,
      averageToolResultTokens * 2,
    );
    final toolResultCap = limits.maxToolResultTokens > 0
        ? limits.maxToolResultTokens
        : predictedGrowth;
    final runway = math.min(
      budget ~/ 3,
      math.max(256, math.min(toolResultCap, predictedGrowth)),
    );
    return math.max(1, budget - runway);
  }

  _FittedTools _fitTools(
    List<ToolDefinition> candidates,
    int? budget,
    Set<String> requiredToolIds,
  ) {
    final selected = <ToolDefinition>[];
    var estimatedTokens = 0;
    var hasMore = false;
    final missingRequired = <String>{...requiredToolIds};

    final ordered = <ToolDefinition>[
      ...candidates.where((tool) => requiredToolIds.contains(tool.toolId)),
      ...candidates.where((tool) => !requiredToolIds.contains(tool.toolId)),
    ];
    for (final tool in ordered) {
      final tokens = tool.estimatedSchemaTokens;
      if (budget != null && estimatedTokens + tokens > budget) {
        hasMore = true;
        if (requiredToolIds.contains(tool.toolId)) {
          missingRequired.add(tool.toolId);
        }
        continue;
      }
      selected.add(tool);
      estimatedTokens += tokens;
      missingRequired.remove(tool.toolId);
    }

    return _FittedTools(
      tools: selected,
      estimatedTokens: estimatedTokens,
      hasMore: hasMore,
      missingRequiredToolIds: missingRequired.toList()..sort(),
    );
  }

  Future<ContextSnapshot> _compactMessages(
    List<AgentMessage> messages,
    List<ToolDefinition> tools,
    int budget,
    int originalEstimated, {
    required String goal,
    required LLMConfig llmConfig,
    required Map<String, Object?> state,
    required ContextSummarizer? activeSummarizer,
    Set<int> requiredMessageIndices = const {},
    Map<int, String> contributionIdByIndex = const {},
  }) async {
    final anchorIndices = <int>{};
    int? systemAnchor;
    for (var index = 0; index < messages.length; index++) {
      if (messages[index].role == AgentMessageRole.system &&
          messages[index].metadata['contextSummary'] != true) {
        systemAnchor ??= index;
        if (!contributionIdByIndex.containsKey(index)) {
          systemAnchor = index;
          break;
        }
      }
    }
    if (systemAnchor != null) anchorIndices.add(systemAnchor);
    for (var index = 0; index < messages.length; index++) {
      if (messages[index].role == AgentMessageRole.user) {
        anchorIndices.add(index);
        break;
      }
    }
    anchorIndices.addAll(requiredMessageIndices);

    final omittedIndices = <int>{};
    final selectedIndices = <int>{...anchorIndices};
    final marker = AgentMessage(
      role: AgentMessageRole.system,
      content:
          'Earlier context was compacted by Harness. '
          'The omitted messages remain available as external artifacts.',
    );
    var usedTokens = _estimateTools(tools) + _estimateMessage(marker);

    for (final index in anchorIndices) {
      usedTokens += _estimateMessage(messages[index]);
    }

    final summaryBudget = activeSummarizer == null
        ? 0
        : math.min(
            math.min(1024, math.max(256, budget ~/ 8)),
            math.max(0, budget - usedTokens),
          );
    usedTokens += summaryBudget;

    if (usedTokens > budget) {
      throw ContextBudgetExceeded(
        estimatedTokens: usedTokens,
        budgetTokens: budget,
      );
    }

    for (var index = messages.length - 1; index >= 0; index--) {
      if (selectedIndices.contains(index)) continue;
      if (messages[index].metadata['contextSummary'] == true) {
        omittedIndices.add(index);
        continue;
      }
      final messageTokens = _estimateMessage(messages[index]);
      if (usedTokens + messageTokens <= budget) {
        selectedIndices.add(index);
        usedTokens += messageTokens;
      } else {
        omittedIndices.add(index);
      }
    }

    for (var index = 0; index < messages.length; index++) {
      if (!selectedIndices.contains(index)) omittedIndices.add(index);
    }

    final omittedMessages = omittedIndices.toList()..sort();
    final keptMessages = selectedIndices.toList()..sort();

    if (omittedMessages.isEmpty) {
      throw ContextBudgetExceeded(
        estimatedTokens: originalEstimated,
        budgetTokens: budget,
      );
    }

    final externalizedIds = <String>[];
    final externalize = externalizer;
    final omittedConversationMessages = omittedMessages
        .where((index) => !contributionIdByIndex.containsKey(index))
        .map((index) => messages[index])
        .toList();
    final summaryGenerator = activeSummarizer;
    if (summaryGenerator != null &&
        summaryBudget <= 0 &&
        omittedConversationMessages.isNotEmpty) {
      throw const ContextSummaryFailed(
        'No token budget remains for a safe context summary',
      );
    }
    if (externalize != null && omittedConversationMessages.isNotEmpty) {
      externalizedIds.add(await externalize(omittedConversationMessages));
    }

    ContextSummary? summary;
    if (summaryGenerator != null &&
        summaryBudget > 0 &&
        omittedConversationMessages.isNotEmpty) {
      summary = await summaryGenerator.summarize(
        ContextSummaryRequest(
          goal: goal,
          llmConfig: llmConfig,
          omittedMessages: omittedConversationMessages,
          state: state,
          budgetTokens: budget,
          maxSummaryTokens: summaryBudget,
          retainedMessages: keptMessages
              .map((index) => messages[index])
              .where(
                (message) =>
                    message.metadata.containsKey('contextHistoryIndex'),
              )
              .toList(growable: false),
        ),
      );
      if (summary != null && summary.content.trim().isEmpty) {
        summary = null;
      }
      if (summary == null) {
        throw const ContextSummaryFailed(
          'The context summarizer returned no usable summary',
        );
      }
      if (summary.artifactId != null) {
        externalizedIds.add(summary.artifactId!);
      }
    }

    final finalMessages = <AgentMessage>[
      ...keptMessages
          .where((index) => messages[index].role == AgentMessageRole.system)
          .map((index) => messages[index]),
      marker,
    ];
    if (summary != null) {
      final summaryMessage = summary.toMessage();
      if (_estimateMessage(summaryMessage) +
              _estimateMessage(marker) +
              _estimateTools(tools) <=
          budget) {
        finalMessages.add(summaryMessage);
      } else {
        throw const ContextSummaryFailed(
          'The generated context summary does not fit the available budget',
        );
      }
    }
    finalMessages.addAll(
      keptMessages
          .where((index) => messages[index].role != AgentMessageRole.system)
          .map((index) => messages[index]),
    );
    final estimated = _estimateMessages(finalMessages) + _estimateTools(tools);
    if (estimated > budget) {
      if (summary != null) {
        throw const ContextSummaryFailed(
          'The compacted history and summary exceed the available budget',
        );
      }
      throw ContextBudgetExceeded(
        estimatedTokens: estimated,
        budgetTokens: budget,
      );
    }

    return ContextSnapshot(
      messages: finalMessages,
      tools: tools,
      estimatedTokens: estimated,
      originalEstimatedTokens: originalEstimated,
      budgetTokens: budget,
      compacted: true,
      summaryApplied: summary != null,
      omittedMessageCount: omittedMessages.length,
      includedContributionIds: selectedIndices
          .where(contributionIdByIndex.containsKey)
          .map((index) => contributionIdByIndex[index]!)
          .toList(),
      omittedContributionIds: omittedIndices
          .where(contributionIdByIndex.containsKey)
          .map((index) => contributionIdByIndex[index]!)
          .toList(),
      externalizedArtifactIds: externalizedIds,
      summaryArtifactIds: summary?.artifactId == null
          ? const []
          : [summary!.artifactId!],
    );
  }

  int _estimateMessages(List<AgentMessage> messages) =>
      messages.fold(0, (total, message) => total + _estimateMessage(message));

  int _estimateMessage(AgentMessage message) {
    final contentTokens = message.hasMedia
        ? message.estimatedContentTokens
        : (message.content.length / charactersPerToken).ceil();
    return contentTokens + 4;
  }

  int _estimateTools(List<ToolDefinition> tools) =>
      tools.fold(0, (total, tool) => total + tool.estimatedSchemaTokens);
}

final class _FittedTools {
  final List<ToolDefinition> tools;
  final int estimatedTokens;
  final bool hasMore;
  final List<String> missingRequiredToolIds;

  const _FittedTools({
    required this.tools,
    required this.estimatedTokens,
    required this.hasMore,
    this.missingRequiredToolIds = const [],
  });
}

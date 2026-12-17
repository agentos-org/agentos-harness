import 'dart:async';
import 'dart:convert';

import '../agent/model_executor.dart';
import '../control/execution_control.dart';
import 'context_manager.dart';

/// A durable, addressable piece of context that is intentionally outside the
/// model window. Applications may replace this with object storage or a
/// database.
final class ContextArtifact {
  final String artifactId;
  final String mediaType;
  final String content;
  final DateTime createdAt;
  final Map<String, Object?> metadata;

  ContextArtifact({
    required this.artifactId,
    required this.mediaType,
    required this.content,
    DateTime? createdAt,
    Map<String, Object?> metadata = const {},
  }) : createdAt = createdAt ?? DateTime.now().toUtc(),
       metadata = Map.unmodifiable(metadata);

  int get sizeBytes => utf8.encode(content).length;

  Map<String, Object?> toJson() => <String, Object?>{
    'artifactId': artifactId,
    'mediaType': mediaType,
    'content': content,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'metadata': metadata,
  };

  factory ContextArtifact.fromJson(Map<String, Object?> json) {
    final metadataValue = json['metadata'];
    return ContextArtifact(
      artifactId: json['artifactId'] as String? ?? 'restored-artifact',
      mediaType: json['mediaType'] as String? ?? 'text/plain',
      content: json['content'] as String? ?? '',
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? ''),
      metadata: metadataValue is Map
          ? metadataValue.map((key, value) => MapEntry(key.toString(), value))
          : const {},
    );
  }
}

abstract interface class ContextArtifactStore {
  Future<ContextArtifact> put(
    String content, {
    String mediaType,
    Map<String, Object?> metadata,
  });

  Future<ContextArtifact?> get(String artifactId);
}

/// Optional maintenance boundary for artifact stores.
///
/// The Harness creates and references artifacts, but a host decides retention
/// policy. [listArtifacts] returns oldest first so a host can implement TTL or
/// quota cleanup without coupling the core to a storage backend.
abstract interface class ContextArtifactMaintenance {
  Future<List<ContextArtifact>> listArtifacts({
    DateTime? createdBefore,
    int? limit,
  });

  Future<bool> delete(String artifactId);
}

/// Optional semantic retrieval boundary for context artifacts. The Harness
/// owns how retrieved artifacts are converted into model context; the host may
/// replace this with a vector, full-text, or remote search implementation.
abstract interface class ContextArtifactRetriever {
  Future<List<ContextArtifact>> search(String query, {int limit});
}

final class InMemoryContextArtifactStore
    implements
        ContextArtifactStore,
        ContextArtifactMaintenance,
        ContextArtifactRetriever {
  final Map<String, ContextArtifact> _artifacts = {};
  var _counter = 0;

  @override
  Future<ContextArtifact> put(
    String content, {
    String mediaType = 'text/plain',
    Map<String, Object?> metadata = const {},
  }) async {
    _counter++;
    final artifact = ContextArtifact(
      artifactId: 'context-artifact-$_counter',
      mediaType: mediaType,
      content: content,
      metadata: metadata,
    );
    _artifacts[artifact.artifactId] = artifact;
    return artifact;
  }

  @override
  Future<ContextArtifact?> get(String artifactId) async =>
      _artifacts[artifactId];

  @override
  Future<List<ContextArtifact>> listArtifacts({
    DateTime? createdBefore,
    int? limit,
  }) async {
    if (limit != null && limit < 0) {
      throw ArgumentError.value(limit, 'limit', 'must not be negative');
    }
    final artifacts =
        _artifacts.values
            .where(
              (artifact) =>
                  createdBefore == null ||
                  artifact.createdAt.isBefore(createdBefore),
            )
            .toList()
          ..sort((left, right) => left.createdAt.compareTo(right.createdAt));
    final bounded = limit == null || limit >= artifacts.length
        ? artifacts
        : artifacts.sublist(0, limit);
    return List.unmodifiable(bounded);
  }

  @override
  Future<bool> delete(String artifactId) async =>
      _artifacts.remove(artifactId) != null;

  @override
  Future<List<ContextArtifact>> search(String query, {int limit = 8}) async {
    if (limit < 0) throw ArgumentError.value(limit, 'limit');
    final terms = _terms(query);
    final ranked =
        _artifacts.values
            .map((artifact) {
              final haystack = '${artifact.content} ${artifact.metadata}'
                  .toLowerCase();
              final score = terms.where(haystack.contains).length;
              return (artifact: artifact, score: score);
            })
            .where((entry) => terms.isEmpty || entry.score > 0)
            .toList()
          ..sort((left, right) {
            final score = right.score.compareTo(left.score);
            return score == 0
                ? right.artifact.createdAt.compareTo(left.artifact.createdAt)
                : score;
          });
    final bounded = limit >= ranked.length ? ranked : ranked.sublist(0, limit);
    return List.unmodifiable(bounded.map((entry) => entry.artifact));
  }

  Set<String> _terms(String value) => value
      .toLowerCase()
      .split(RegExp(r'[^\p{L}\p{N}_]+', unicode: true))
      .where((term) => term.length >= 3)
      .toSet();
}

/// Adds explicit artifact retrieval to [BudgetedContextManager]. The state
/// key `retrieveArtifactIds` is deliberately caller-controlled; compacted
/// artifacts are references, not automatically reinserted into every turn.
final class ArtifactBackedContextManager implements ContextManager {
  final ContextArtifactStore store;
  final int charactersPerToken;

  const ArtifactBackedContextManager({
    required this.store,
    this.charactersPerToken = 4,
  });

  @override
  Future<ContextSnapshot> build(ContextBuildRequest request) async {
    final retrieved = <String>[];
    final retrievedMessages = <AgentMessage>[];
    for (final artifactId in _stringList(
      request.state['retrieveArtifactIds'],
    )) {
      final artifact = await store.get(artifactId);
      if (artifact == null) continue;
      retrieved.add(artifactId);
      retrievedMessages.addAll(_messagesFromArtifact(artifact));
    }

    final delegate = BudgetedContextManager(
      charactersPerToken: charactersPerToken,
      externalizer: (messages) async {
        final payload = jsonEncode(
          messages.map((message) => message.toJson()).toList(),
        );
        final artifact = await store.put(
          payload,
          mediaType: 'application/vnd.harness.messages+json',
          metadata: <String, Object?>{
            'messageCount': messages.length,
            'threadId': request.state['threadId'],
            'runId': request.state['runId'],
          },
        );
        return artifact.artifactId;
      },
    );
    final snapshot = await delegate.build(
      ContextBuildRequest(
        goal: request.goal,
        llmConfig: request.llmConfig,
        messages: <AgentMessage>[...request.messages, ...retrievedMessages],
        contributions: request.contributions,
        tools: request.tools,
        requiredToolIds: request.requiredToolIds,
        state: request.state,
        limits: request.limits,
        summarizer: request.summarizer,
      ),
    );
    return ContextSnapshot(
      messages: snapshot.messages,
      tools: snapshot.tools,
      estimatedTokens: snapshot.estimatedTokens,
      originalEstimatedTokens: snapshot.originalEstimatedTokens,
      budgetTokens: snapshot.budgetTokens,
      compacted: snapshot.compacted,
      omittedMessageCount: snapshot.omittedMessageCount,
      includedContributionIds: snapshot.includedContributionIds,
      omittedContributionIds: snapshot.omittedContributionIds,
      externalizedArtifactIds: snapshot.externalizedArtifactIds,
      summaryApplied: snapshot.summaryApplied,
      summaryArtifactIds: snapshot.summaryArtifactIds,
      retrievedArtifactIds: retrieved,
    );
  }

  List<AgentMessage> _messagesFromArtifact(ContextArtifact artifact) {
    if (artifact.mediaType != 'application/vnd.harness.messages+json') {
      return <AgentMessage>[
        AgentMessage(
          role: AgentMessageRole.system,
          content:
              'Retrieved context artifact ${artifact.artifactId}:\n'
              '${artifact.content}',
        ),
      ];
    }
    try {
      final value = jsonDecode(artifact.content);
      if (value is List) {
        return value
            .whereType<Map>()
            .map((item) => AgentMessage.fromJson(_asObjectMap(item)))
            .toList();
      }
    } catch (_) {
      // Treat a malformed artifact as text so retrieval remains observable.
    }
    return <AgentMessage>[
      AgentMessage(
        role: AgentMessageRole.system,
        content:
            'Retrieved context artifact ${artifact.artifactId}:\n'
            '${artifact.content}',
      ),
    ];
  }

  List<String> _stringList(Object? value) {
    if (value is! List) return const [];
    return value.whereType<String>().toList(growable: false);
  }

  Map<String, Object?> _asObjectMap(Object? value) {
    if (value is Map<String, Object?>) return value;
    if (value is Map) {
      return value.map((key, value) => MapEntry(key.toString(), value));
    }
    return const {};
  }
}

/// Context manager with optional semantic summarization and artifact search.
///
/// Existing callers that need strict deterministic behavior can continue to
/// use [BudgetedContextManager] or [ArtifactBackedContextManager]. This
/// implementation adds an extractive summary by default and lets a host
/// inject an LLM-backed [ContextSummarizer] without coupling the core to a
/// particular model provider.
final class SemanticContextManager implements ContextManager {
  final ContextArtifactStore store;
  final ContextArtifactRetriever? retriever;
  final ContextSummarizer summarizer;
  final int charactersPerToken;
  final int maxRetrievedArtifacts;

  SemanticContextManager({
    required this.store,
    this.retriever,
    ContextSummarizer? summarizer,
    this.charactersPerToken = 4,
    this.maxRetrievedArtifacts = 8,
  }) : summarizer = summarizer ?? const ExtractiveContextSummarizer() {
    if (charactersPerToken <= 0) {
      throw ArgumentError.value(
        charactersPerToken,
        'charactersPerToken',
        'must be greater than zero',
      );
    }
    if (maxRetrievedArtifacts < 0) {
      throw ArgumentError.value(
        maxRetrievedArtifacts,
        'maxRetrievedArtifacts',
        'must not be negative',
      );
    }
  }

  @override
  Future<ContextSnapshot> build(ContextBuildRequest request) async {
    final retrievedIds = <String>{};
    final retrievedMessages = <AgentMessage>[];

    Future<void> addArtifact(String artifactId) async {
      if (!retrievedIds.add(artifactId)) return;
      final artifact = await store.get(artifactId);
      if (artifact == null) {
        retrievedIds.remove(artifactId);
        return;
      }
      retrievedMessages.addAll(_messagesFromArtifact(artifact));
    }

    for (final artifactId in _stringList(
      request.state['retrieveArtifactIds'],
    )) {
      await addArtifact(artifactId);
    }

    final priorSummary = await _latestSummary(request);
    final coveredMessageCount = priorSummary == null
        ? 0
        : _intValue(priorSummary.metadata['coveredMessageCount']);
    final historyMessages = <AgentMessage>[];
    final firstUserIndex = request.messages.indexWhere(
      (message) => message.role == AgentMessageRole.user,
    );
    final indexedMessages = request.messages.indexed
        .map(
          (entry) => _withMetadata(entry.$2, <String, Object?>{
            ...entry.$2.metadata,
            'contextHistoryIndex': entry.$1,
          }),
        )
        .toList(growable: false);
    final anchorIndexes = <int>{
      for (var index = 0; index < indexedMessages.length; index++)
        if (indexedMessages[index].role == AgentMessageRole.system ||
            index == firstUserIndex)
          index,
    };
    final anchors = indexedMessages
        .where(
          (message) => anchorIndexes.contains(
            _intValue(message.metadata['contextHistoryIndex']),
          ),
        )
        .toList(growable: false);
    final retainedMessages = priorSummary == null
        ? const <AgentMessage>[]
        : _retainedMessages(priorSummary.metadata['retainedMessages']);
    final retainedIndexes = retainedMessages
        .where((message) => message.metadata.containsKey('contextHistoryIndex'))
        .map((message) => _intValue(message.metadata['contextHistoryIndex']))
        .toSet();
    historyMessages.addAll(anchors);
    if (priorSummary != null) {
      historyMessages.add(
        AgentMessage(
          role: AgentMessageRole.system,
          content: priorSummary.content,
          metadata: <String, Object?>{
            'contextSummary': true,
            'contextSummaryArtifactId': priorSummary.artifactId,
            'contextSummaryVersion': _intValue(
              priorSummary.metadata['summaryVersion'],
            ),
          },
        ),
      );
    }
    historyMessages.addAll(
      retainedMessages.where(
        (message) => !anchorIndexes.contains(
          _intValue(message.metadata['contextHistoryIndex']),
        ),
      ),
    );
    historyMessages.addAll(
      indexedMessages.where((message) {
        final index = _intValue(message.metadata['contextHistoryIndex']);
        return index >= coveredMessageCount &&
            index != firstUserIndex &&
            !retainedIndexes.contains(index) &&
            !anchors.contains(message);
      }),
    );

    final query = request.state['contextQuery'];
    final search = retriever;
    if (search != null && query is String && query.trim().isNotEmpty) {
      final results = await search.search(query, limit: maxRetrievedArtifacts);
      for (final artifact in results) {
        if (artifact.metadata['kind'] == 'context_summary') continue;
        await addArtifact(artifact.artifactId);
      }
    }

    final persistentSummarizer = _persistedSummarizer(
      request,
      request.summarizer ?? summarizer,
    );
    final delegate = BudgetedContextManager(
      charactersPerToken: charactersPerToken,
      summarizer: persistentSummarizer,
      externalizer: (messages) async {
        final payload = jsonEncode(
          messages.map((message) => message.toJson()).toList(),
        );
        final artifact = await store.put(
          payload,
          mediaType: 'application/vnd.harness.messages+json',
          metadata: <String, Object?>{
            'kind': 'context_messages',
            'messageCount': messages.length,
            'threadId': request.state['threadId'],
            'runId': request.state['runId'],
          },
        );
        return artifact.artifactId;
      },
    );
    final snapshot = await delegate.build(
      ContextBuildRequest(
        goal: request.goal,
        llmConfig: request.llmConfig,
        messages: <AgentMessage>[...historyMessages, ...retrievedMessages],
        contributions: request.contributions,
        tools: request.tools,
        requiredToolIds: request.requiredToolIds,
        state: <String, Object?>{
          ...request.state,
          'contextOriginalMessageCount': request.messages.length,
          if (priorSummary != null)
            'contextSummaryVersion': _intValue(
              priorSummary.metadata['summaryVersion'],
            ),
        },
        limits: request.limits,
        summarizer: persistentSummarizer,
      ),
    );
    final sanitizedMessages = snapshot.messages
        .map(_withoutHistoryIndex)
        .toList(growable: false);
    return ContextSnapshot(
      messages: sanitizedMessages,
      tools: snapshot.tools,
      estimatedTokens: snapshot.estimatedTokens,
      originalEstimatedTokens: snapshot.originalEstimatedTokens,
      budgetTokens: snapshot.budgetTokens,
      compacted: snapshot.compacted,
      summaryApplied: snapshot.summaryApplied,
      omittedMessageCount: snapshot.omittedMessageCount,
      includedContributionIds: snapshot.includedContributionIds,
      omittedContributionIds: snapshot.omittedContributionIds,
      externalizedArtifactIds: snapshot.externalizedArtifactIds,
      summaryArtifactIds: snapshot.summaryArtifactIds,
      retrievedArtifactIds: retrievedIds.toList(growable: false),
    );
  }

  ContextSummarizer _persistedSummarizer(
    ContextBuildRequest request,
    ContextSummarizer delegate,
  ) {
    return CallbackContextSummarizer((summaryRequest) async {
      late final ContextSummary? summary;
      try {
        summary = await delegate.summarize(summaryRequest);
      } on ContextSummaryFailed {
        rethrow;
      } on ExecutionPaused {
        rethrow;
      } on ExecutionCancelled {
        rethrow;
      } on ExecutionSteered {
        rethrow;
      } catch (error) {
        throw ContextSummaryFailed(
          'Context summarization failed; original messages were retained',
          cause: error,
        );
      }
      if (summary == null || summary.content.trim().isEmpty) return null;
      if (summary.artifactId != null) return summary;
      final version =
          _intValue(summaryRequest.state['contextSummaryVersion']) + 1;
      final artifact = await store.put(
        summary.content,
        mediaType: 'text/plain',
        metadata: <String, Object?>{
          'kind': 'context_summary',
          'threadId': request.state['threadId'],
          'runId': request.state['runId'],
          'summaryVersion': version,
          'coveredMessageCount': _intValue(
            summaryRequest.state['contextOriginalMessageCount'],
          ),
          'retainedMessages': jsonEncode(
            summaryRequest.retainedMessages
                .map((message) => message.toJson())
                .toList(growable: false),
          ),
        },
      );
      return summary.copyWith(artifactId: artifact.artifactId);
    });
  }

  Future<ContextArtifact?> _latestSummary(ContextBuildRequest request) async {
    final candidateIds = _stringList(request.state['contextArtifactIds']);
    final candidates = <ContextArtifact>[];
    for (final artifactId in candidateIds.reversed) {
      final artifact = await store.get(artifactId);
      if (artifact?.metadata['kind'] == 'context_summary') {
        candidates.add(artifact!);
        break;
      }
    }
    final search = retriever;
    final threadId = request.state['threadId'];
    final runId = request.state['runId'];
    if (search != null && threadId is String && runId is String) {
      final results = await search.search(
        'context_summary $threadId $runId',
        limit: maxRetrievedArtifacts,
      );
      candidates.addAll(
        results.where(
          (artifact) =>
              artifact.metadata['kind'] == 'context_summary' &&
              artifact.metadata['threadId'] == threadId &&
              artifact.metadata['runId'] == runId,
        ),
      );
    }
    if (candidates.isEmpty) return null;
    candidates.sort((left, right) {
      final version = _intValue(
        left.metadata['summaryVersion'],
      ).compareTo(_intValue(right.metadata['summaryVersion']));
      return version == 0 ? left.createdAt.compareTo(right.createdAt) : version;
    });
    return candidates.last;
  }

  List<AgentMessage> _retainedMessages(Object? value) {
    if (value is! String || value.isEmpty) return const [];
    try {
      final decoded = jsonDecode(value);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((message) => AgentMessage.fromJson(_asObjectMap(message)))
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  AgentMessage _withMetadata(
    AgentMessage message,
    Map<String, Object?> metadata,
  ) => AgentMessage(
    role: message.role,
    contentParts: message.contentParts,
    toolCallId: message.toolCallId,
    metadata: metadata,
  );

  AgentMessage _withoutHistoryIndex(AgentMessage message) {
    if (!message.metadata.containsKey('contextHistoryIndex')) return message;
    final metadata = Map<String, Object?>.from(message.metadata)
      ..remove('contextHistoryIndex');
    return _withMetadata(message, metadata);
  }

  int _intValue(Object? value) => value is num ? value.toInt() : 0;

  List<AgentMessage> _messagesFromArtifact(ContextArtifact artifact) {
    if (artifact.mediaType != 'application/vnd.harness.messages+json') {
      return <AgentMessage>[
        AgentMessage(
          role: AgentMessageRole.system,
          content:
              'Retrieved context artifact ${artifact.artifactId}:\n'
              '${artifact.content}',
        ),
      ];
    }
    try {
      final value = jsonDecode(artifact.content);
      if (value is List) {
        return value
            .whereType<Map>()
            .map((item) => AgentMessage.fromJson(_asObjectMap(item)))
            .toList();
      }
    } catch (_) {
      // Treat a malformed artifact as text so retrieval remains observable.
    }
    return <AgentMessage>[
      AgentMessage(
        role: AgentMessageRole.system,
        content:
            'Retrieved context artifact ${artifact.artifactId}:\n'
            '${artifact.content}',
      ),
    ];
  }

  List<String> _stringList(Object? value) {
    if (value is! List) return const [];
    return value.whereType<String>().toList(growable: false);
  }

  Map<String, Object?> _asObjectMap(Object? value) {
    if (value is Map<String, Object?>) return value;
    if (value is Map) {
      return value.map((key, value) => MapEntry(key.toString(), value));
    }
    return const {};
  }
}

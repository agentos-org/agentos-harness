import '../agent/agent_message.dart';
import '../api/harness_result.dart';
import '../workspace/workspace.dart';

/// Conversation returned by the HTTP boundary, including host title/revision.
/// Remote hosts may redact workspace paths; [workspaceReference] preserves that
/// reference without inventing an executable local workspace context.
final class HarnessRemoteThread {
  final String threadId;
  final String? title;
  final int? revision;
  final String? modelId;
  final List<AgentMessage> messages;
  final DateTime updatedAt;
  final String? activeRunId;
  final int queuedCommandCount;
  final int runCount;
  final bool hasPausedRun;
  final List<HarnessRunSummary> runSummaries;
  final Set<String> supersededTurnIds;
  final Map<String, Object?>? workspaceReference;
  final int workspaceBindingVersion;

  HarnessRemoteThread({
    required this.threadId,
    required this.updatedAt,
    this.title,
    this.revision,
    this.modelId,
    List<AgentMessage> messages = const [],
    this.activeRunId,
    this.queuedCommandCount = 0,
    this.runCount = 0,
    this.hasPausedRun = false,
    List<HarnessRunSummary> runSummaries = const [],
    Set<String> supersededTurnIds = const {},
    Map<String, Object?>? workspaceReference,
    this.workspaceBindingVersion = 0,
  }) : messages = List.unmodifiable(messages),
       runSummaries = List.unmodifiable(runSummaries),
       supersededTurnIds = Set.unmodifiable(supersededTurnIds),
       workspaceReference = workspaceReference == null
           ? null
           : Map.unmodifiable(workspaceReference);

  WorkspaceExecutionContext? get workspaceContext {
    final value = workspaceReference;
    if (value == null || value['canonicalRoot'] == null) return null;
    return WorkspaceExecutionContext.fromJson(value);
  }

  factory HarnessRemoteThread.fromJson(Map<String, Object?> json) {
    final threadId = json['threadId'];
    final timestamp = json['updatedAt'];
    final updatedAt = timestamp is String ? DateTime.tryParse(timestamp) : null;
    if (threadId is! String || threadId.isEmpty || updatedAt == null) {
      throw const FormatException(
        'Invalid Harness thread identity or timestamp',
      );
    }
    final version = json['schemaVersion'] ?? 1;
    if (version != 1) {
      throw FormatException('Unsupported thread schema: $version');
    }
    return HarnessRemoteThread(
      threadId: threadId,
      updatedAt: updatedAt,
      title: json['title'] as String?,
      revision: (json['revision'] as num?)?.toInt(),
      modelId: json['modelId'] as String?,
      messages: _objects(json['messages']).map(AgentMessage.fromJson).toList(),
      activeRunId: json['activeRunId'] as String?,
      queuedCommandCount: (json['queuedCommandCount'] as num?)?.toInt() ?? 0,
      runCount: (json['runCount'] as num?)?.toInt() ?? 0,
      hasPausedRun: json['hasPausedRun'] as bool? ?? false,
      runSummaries: _objects(json['runSummaries'])
          .map(HarnessRunSummary.fromJson)
          .toList(),
      supersededTurnIds: (json['supersededTurnIds'] as List? ?? const [])
          .cast<String>()
          .toSet(),
      workspaceReference: json['workspaceContext'] is Map
          ? Map<String, Object?>.from(json['workspaceContext'] as Map)
          : null,
      workspaceBindingVersion:
          (json['workspaceBindingVersion'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'threadId': threadId,
    'title': title,
    'revision': revision,
    'modelId': modelId,
    'messages': messages.map((message) => message.toJson()).toList(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'activeRunId': activeRunId,
    'queuedCommandCount': queuedCommandCount,
    'runCount': runCount,
    'hasPausedRun': hasPausedRun,
    'runSummaries': runSummaries.map((summary) => summary.toJson()).toList(),
    'supersededTurnIds': supersededTurnIds.toList(),
    'workspaceContext': workspaceReference,
    'workspaceBindingVersion': workspaceBindingVersion,
  };
}

Iterable<Map<String, Object?>> _objects(Object? value) =>
    (value as List? ?? const []).map(
      (item) => Map<String, Object?>.from(item as Map),
    );

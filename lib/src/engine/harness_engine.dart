import '../api/harness_command.dart';
import '../api/harness_request.dart';
import '../api/harness_result.dart';
import '../agent/model_receipts.dart';
import '../agent/model_executor.dart';
import '../events/harness_event.dart';
import '../tools/tool_receipts.dart';
import '../testing/replay.dart';
import '../workspace/workspace.dart';

/// Lifecycle state of a Harness engine process.
enum HarnessEngineLifecycleState { running, draining, disposed }

/// Outcome of a graceful engine drain.
final class HarnessDrainResult {
  final bool completed;
  final bool timedOut;
  final bool cancellationRequested;
  final int activeRunCount;
  final int pendingCommandCount;
  final DateTime startedAt;
  final DateTime completedAt;

  const HarnessDrainResult({
    required this.completed,
    required this.timedOut,
    required this.cancellationRequested,
    required this.activeRunCount,
    required this.pendingCommandCount,
    required this.startedAt,
    required this.completedAt,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'completed': completed,
    'timedOut': timedOut,
    'cancellationRequested': cancellationRequested,
    'activeRunCount': activeRunCount,
    'pendingCommandCount': pendingCommandCount,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'completedAt': completedAt.toUtc().toIso8601String(),
  };
}

/// Per-thread operator information that avoids exposing prompts or secrets.
final class HarnessThreadOperationalSnapshot {
  final String threadId;
  final String? activeRunId;
  final int queuedCommandCount;
  final int runCount;
  final int pausedRunCount;
  final int waitingForAdmissionCount;
  final int waitingForApprovalCount;
  final int waitingForHumanInputCount;

  const HarnessThreadOperationalSnapshot({
    required this.threadId,
    this.activeRunId,
    this.queuedCommandCount = 0,
    this.runCount = 0,
    this.pausedRunCount = 0,
    this.waitingForAdmissionCount = 0,
    this.waitingForApprovalCount = 0,
    this.waitingForHumanInputCount = 0,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'threadId': threadId,
    'activeRunId': activeRunId,
    'queuedCommandCount': queuedCommandCount,
    'runCount': runCount,
    'pausedRunCount': pausedRunCount,
    'waitingForAdmissionCount': waitingForAdmissionCount,
    'waitingForApprovalCount': waitingForApprovalCount,
    'waitingForHumanInputCount': waitingForHumanInputCount,
  };

  factory HarnessThreadOperationalSnapshot.fromJson(
    Map<String, Object?> json,
  ) => HarnessThreadOperationalSnapshot(
    threadId: json['threadId'] as String? ?? '',
    activeRunId: json['activeRunId'] as String?,
    queuedCommandCount: _nonNegativeInt(json['queuedCommandCount']),
    runCount: _nonNegativeInt(json['runCount']),
    pausedRunCount: _nonNegativeInt(json['pausedRunCount']),
    waitingForAdmissionCount: _nonNegativeInt(json['waitingForAdmissionCount']),
    waitingForApprovalCount: _nonNegativeInt(json['waitingForApprovalCount']),
    waitingForHumanInputCount: _nonNegativeInt(
      json['waitingForHumanInputCount'],
    ),
  );
}

/// Lightweight, non-secret snapshot for operators and recovery workers.
final class HarnessOperationalSnapshot {
  static const currentSchemaVersion = 1;

  final DateTime capturedAt;
  final HarnessEngineLifecycleState lifecycle;
  final int threadCount;
  final int activeRunCount;
  final int pausedRunCount;
  final int waitingForAdmissionCount;
  final int waitingForApprovalCount;
  final int waitingForHumanInputCount;
  final int pendingCommandCount;
  final int? unresolvedToolReceiptCount;
  final int? unresolvedModelReceiptCount;
  final List<HarnessThreadOperationalSnapshot> threads;

  const HarnessOperationalSnapshot({
    required this.capturedAt,
    required this.lifecycle,
    required this.threadCount,
    required this.activeRunCount,
    required this.pausedRunCount,
    required this.waitingForAdmissionCount,
    required this.waitingForApprovalCount,
    required this.waitingForHumanInputCount,
    required this.pendingCommandCount,
    required this.unresolvedToolReceiptCount,
    required this.unresolvedModelReceiptCount,
    required this.threads,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': currentSchemaVersion,
    'capturedAt': capturedAt.toUtc().toIso8601String(),
    'lifecycle': lifecycle.name,
    'threadCount': threadCount,
    'activeRunCount': activeRunCount,
    'pausedRunCount': pausedRunCount,
    'waitingForAdmissionCount': waitingForAdmissionCount,
    'waitingForApprovalCount': waitingForApprovalCount,
    'waitingForHumanInputCount': waitingForHumanInputCount,
    'pendingCommandCount': pendingCommandCount,
    'unresolvedToolReceiptCount': unresolvedToolReceiptCount,
    'unresolvedModelReceiptCount': unresolvedModelReceiptCount,
    'threads': threads.map((thread) => thread.toJson()).toList(),
  };

  factory HarnessOperationalSnapshot.fromJson(Map<String, Object?> json) {
    final version = (json['schemaVersion'] as num?)?.toInt() ?? 1;
    if (version > currentSchemaVersion) {
      throw FormatException(
        'Unsupported Harness operational snapshot version: $version',
      );
    }
    final rawThreads = json['threads'];
    final threads = rawThreads is List
        ? rawThreads
              .whereType<Map>()
              .map(
                (value) => HarnessThreadOperationalSnapshot.fromJson(
                  value.map((key, value) => MapEntry(key.toString(), value)),
                ),
              )
              .toList(growable: false)
        : const <HarnessThreadOperationalSnapshot>[];
    final lifecycleName = json['lifecycle'] as String?;
    return HarnessOperationalSnapshot(
      capturedAt:
          DateTime.tryParse(json['capturedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      lifecycle: HarnessEngineLifecycleState.values.firstWhere(
        (value) => value.name == lifecycleName,
        orElse: () => HarnessEngineLifecycleState.disposed,
      ),
      threadCount: _nonNegativeInt(json['threadCount']),
      activeRunCount: _nonNegativeInt(json['activeRunCount']),
      pausedRunCount: _nonNegativeInt(json['pausedRunCount']),
      waitingForAdmissionCount: _nonNegativeInt(
        json['waitingForAdmissionCount'],
      ),
      waitingForApprovalCount: _nonNegativeInt(json['waitingForApprovalCount']),
      waitingForHumanInputCount: _nonNegativeInt(
        json['waitingForHumanInputCount'],
      ),
      pendingCommandCount: _nonNegativeInt(json['pendingCommandCount']),
      unresolvedToolReceiptCount: _nullableNonNegativeInt(
        json['unresolvedToolReceiptCount'],
      ),
      unresolvedModelReceiptCount: _nullableNonNegativeInt(
        json['unresolvedModelReceiptCount'],
      ),
      threads: List.unmodifiable(threads),
    );
  }
}

int _nonNegativeInt(Object? value) {
  final parsed = (value as num?)?.toInt() ?? 0;
  return parsed < 0 ? 0 : parsed;
}

int? _nullableNonNegativeInt(Object? value) {
  if (value == null) return null;
  return _nonNegativeInt(value);
}

/// Public control boundary for the Harness runtime.
///
/// Command execution, queueing, lifecycle control, and event persistence are
/// coordinated at this boundary. The default process-local implementation is
/// [InMemoryHarnessEngine].
abstract interface class HarnessEngine {
  Future<HarnessRunHandle> start(HarnessRequest request);

  Future<CommandReceipt> submit(HarnessCommand command);

  Stream<HarnessEvent> subscribe(String threadId, {int afterSequence = 0});
}

/// Durable conversation data exposed to reconnecting clients.
///
/// This is deliberately separate from [HarnessThreadOperationalSnapshot]: the
/// latter is safe for dashboards, while this snapshot contains the canonical
/// user/assistant transcript needed to rebuild a chat view after a browser
/// cache or a Harness process has been restarted.
final class HarnessThreadSnapshot {
  final String? modelId;
  final String? preview;

  /// Recency for the chat list, independent of background checkpoint writes.
  final DateTime? chatActivityAt;
  static const currentSchemaVersion = 1;

  final String threadId;
  final List<AgentMessage> messages;
  final DateTime updatedAt;
  final String? activeRunId;
  final int queuedCommandCount;
  final int runCount;
  final bool hasPausedRun;
  final List<HarnessRunSummary> runSummaries;
  final Set<String> supersededTurnIds;
  final WorkspaceExecutionContext? workspaceContext;
  final int workspaceBindingVersion;

  HarnessThreadSnapshot({
    required this.threadId,
    this.modelId,
    this.preview,
    this.chatActivityAt,
    List<AgentMessage> messages = const [],
    required this.updatedAt,
    this.activeRunId,
    this.queuedCommandCount = 0,
    this.runCount = 0,
    this.hasPausedRun = false,
    List<HarnessRunSummary> runSummaries = const [],
    Set<String> supersededTurnIds = const {},
    this.workspaceContext,
    this.workspaceBindingVersion = 0,
  }) : messages = List.unmodifiable(messages),
       runSummaries = List.unmodifiable(runSummaries),
       supersededTurnIds = Set.unmodifiable(supersededTurnIds);

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': currentSchemaVersion,
    'threadId': threadId,
    'modelId': modelId,
    if (preview != null) 'preview': preview,
    if (chatActivityAt != null)
      'chatActivityAt': chatActivityAt!.toUtc().toIso8601String(),
    'messages': messages.map((message) => message.toJson()).toList(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'activeRunId': activeRunId,
    'queuedCommandCount': queuedCommandCount,
    'runCount': runCount,
    'hasPausedRun': hasPausedRun,
    'runSummaries': runSummaries.map((summary) => summary.toJson()).toList(),
    if (supersededTurnIds.isNotEmpty)
      'supersededTurnIds': supersededTurnIds.toList(),
    'workspaceContext': workspaceContext?.toJson(),
    'workspaceBindingVersion': workspaceBindingVersion,
  };
}

/// Optional durable read boundary for Thread history and reconnecting UIs.
abstract interface class HarnessThreadReader {
  Future<List<HarnessThreadSnapshot>> listThreads();

  Future<HarnessThreadSnapshot?> readThread(String threadId);
}

/// Lightweight Thread listing without loading conversation messages.
abstract interface class HarnessThreadSummaryReader {
  Future<List<HarnessThreadSnapshot>> listThreadSummaries();

  String? threadIdForRun(String runId);
}

/// Optional replay boundary for loading one Run's persisted activity without
/// reading every event belonging to its Thread.
abstract interface class HarnessRunEventReader {
  Stream<HarnessEvent> subscribeRun(
    String threadId,
    String runId, {
    int afterSequence = 0,
  });
}

/// Optional lifecycle operations for engines that own mutable thread state.
abstract interface class HarnessThreadManager {
  Future<HarnessThreadSnapshot> forkThread({
    required String sourceThreadId,
    required String threadId,
    required String throughTurnId,
  });

  Future<void> deleteThread(String threadId);
}

/// Optional lifecycle boundary for graceful deployment and worker shutdown.
abstract interface class HarnessEngineLifecycle {
  HarnessEngineLifecycleState get lifecycleState;

  Future<HarnessDrainResult> drain({Duration timeout, bool cancelOnTimeout});

  Future<HarnessDrainResult> shutdown({Duration timeout, bool cancelOnTimeout});
}

/// Optional operator query boundary. Implementations must not include prompts,
/// credentials, or tool arguments in this snapshot.
abstract interface class HarnessOperationalReader {
  Future<HarnessOperationalSnapshot> readOperationalSnapshot();
}

/// Optional durable read boundary for reconnecting clients. Hosts may expose
/// this through an API after a process restart without keeping the original
/// in-memory [HarnessRunHandle].
abstract interface class HarnessResultReader {
  Future<HarnessResult?> readRunResult(String runId);
}

/// Optional lightweight query boundary for dashboards and recovery workers.
/// The summary is persisted with the Run checkpoint and does not require
/// replaying the full event journal.
abstract interface class HarnessRunSummaryReader {
  Future<HarnessRunSummary?> readRunSummary(String runId);
}

/// Optional operator boundary for exporting deterministic replay material for
/// one Run. The bundle contains completed receipts and the available event
/// slice; it never falls back to a live model or tool adapter during playback.
abstract interface class HarnessReplayBundleReader {
  Future<HarnessReplayBundle?> captureReplayBundle(
    String runId, {
    required String bundleId,
    Map<String, Object?> metadata,
  });
}

/// Structured read boundary for unresolved model/tool receipts. Hosts can
/// build recovery screens and workers without scraping event or error text.
abstract interface class HarnessReceiptReader {
  Future<ToolCallReceipt?> readToolReceipt(String idempotencyKey);

  Future<ModelCallReceipt?> readModelReceipt(String idempotencyKey);

  Future<List<ToolCallReceipt>> listToolReceipts({
    String? runId,
    Set<ToolReceiptStatus> statuses,
  });

  Future<List<ModelCallReceipt>> listModelReceipts({
    String? runId,
    Set<ModelReceiptStatus> statuses,
  });
}

/// Engine-level reconciliation boundary. Provider inspection and business
/// compensation remain host responsibilities; the Harness only persists the
/// explicit final state and makes it available for a later ResumeRun.
abstract interface class HarnessReceiptReconciler {
  Future<ToolCallReceipt> reconcileToolReceipt(
    String idempotencyKey, {
    required ToolReceiptStatus status,
    required ToolSideEffectStatus sideEffectStatus,
    Map<String, dynamic>? result,
    HarnessError? error,
    String? compensationKey,
  });

  Future<ModelCallReceipt> reconcileModelReceipt(
    String idempotencyKey, {
    required ModelReceiptStatus status,
    ModelResponse? response,
    HarnessError? error,
  });
}

/// Optional explicit retention boundary. A caller must choose the cutoff;
/// the Harness never silently deletes recovery evidence.
abstract interface class HarnessReceiptMaintenance {
  Future<int> purgeToolReceipts({required DateTime before, String? runId});

  Future<int> purgeModelReceipts({required DateTime before, String? runId});
}

/// Optional operator boundary for replaying a command retained in a durable
/// dead-letter queue. The replay gets a new command id and is emitted as a
/// distinct lifecycle event so the original failed delivery remains auditable.
abstract interface class HarnessDeadLetterReplayer {
  Future<CommandReceipt> replayDeadLetter(
    String threadId,
    String commandId, {
    String? newCommandId,
  });
}

import '../core/status.dart';
import '../events/event_bus.dart';
import '../events/harness_event.dart';
import '../agent/model_receipts.dart';
import '../agent/model_executor.dart';
import '../api/harness_result.dart';
import '../tools/tool_receipts.dart';
import 'harness_checkpoint.dart';
import '../workspace/workspace.dart';
import 'run_lease.dart';
import '../control/harness_clock.dart';

/// Persistence boundary for Harness state and its ordered event journal.
///
/// Implementations can map these operations to SQLite, Postgres, a document
/// store, or a remote service. The Engine only relies on per-thread sequence
/// ordering and an atomic-enough latest checkpoint. Implementations that also
/// expose [RunLeaseStore] should fence checkpoint writes with the Run lease
/// token so a stale worker cannot overwrite a newer owner.
abstract interface class HarnessPersistence {
  Future<void> saveCheckpoint(HarnessCheckpoint checkpoint);

  Future<HarnessCheckpoint?> loadCheckpoint(String threadId);

  Future<List<HarnessCheckpoint>> loadCheckpoints();

  Future<void> appendEvent(HarnessEvent event);

  Future<List<HarnessEvent>> readEvents(
    String threadId, {
    int afterSequence = 0,
  });
}

/// Lightweight catalogue for Web hosts that restore conversations on demand.
abstract interface class HarnessThreadCatalog {
  Future<List<HarnessThreadEntry>> listThreadEntries();
}

/// Sidebar metadata shared by the journal index and live thread snapshots.
({String? preview, DateTime activityAt}) chatListMetadata({
  required Iterable<AgentMessage> transcript,
  required Iterable<String> turnInputs,
  required Iterable<({DateTime createdAt, Iterable<AgentMessage> messages})>
  runs,
  required DateTime fallback,
}) {
  String? prompt;
  DateTime? latest;
  void consider(DateTime? time) {
    if (time != null && (latest == null || time.isAfter(latest!))) {
      latest = time;
    }
  }

  void considerSteer(AgentMessage message) {
    final at = message.metadata['harnessSteeredAt'];
    if (message.role == AgentMessageRole.user && at is String) {
      consider(DateTime.tryParse(at));
    }
  }

  for (final message in transcript) {
    if (message.role != AgentMessageRole.user ||
        message.metadata['harnessWorkspaceInstructions'] == true) {
      continue;
    }
    if (prompt == null && message.content.trim().isNotEmpty) {
      prompt = message.content;
    }
    considerSteer(message);
  }
  prompt ??= turnInputs.where((text) => text.trim().isNotEmpty).firstOrNull;
  for (final run in runs) {
    consider(run.createdAt);
    for (final message in run.messages) {
      considerSteer(message);
    }
  }
  return (
    preview: prompt == null
        ? null
        : String.fromCharCodes(prompt.trim().runes.take(34)),
    activityAt: latest ?? fallback,
  );
}

final class HarnessThreadEntry {
  final String threadId;
  final DateTime updatedAt;
  final DateTime chatActivityAt;
  final int sequence;
  final String modelId;
  final String? preview;
  final WorkspaceExecutionContext? workspaceContext;
  final int workspaceBindingVersion;
  final Set<String> actorIds;
  final Set<String> workspaceIds;
  final Set<String> runIds;
  final bool needsRecovery;

  HarnessThreadEntry({
    required this.threadId,
    required this.updatedAt,
    DateTime? chatActivityAt,
    required this.sequence,
    required this.modelId,
    this.preview,
    this.workspaceContext,
    required this.workspaceBindingVersion,
    required this.actorIds,
    required this.workspaceIds,
    required this.runIds,
    required this.needsRecovery,
  }) : chatActivityAt = chatActivityAt ?? updatedAt;

  factory HarnessThreadEntry.fromCheckpoint(HarnessCheckpoint checkpoint) {
    final metadata = chatListMetadata(
      transcript: checkpoint.transcript,
      turnInputs: checkpoint.turns
          .where(
            (turn) =>
                turn.status != TurnStatus.superseded &&
                !checkpoint.supersededTurnIds.contains(turn.turnId),
          )
          .map((turn) => turn.inputMessage?.content ?? turn.input),
      runs: checkpoint.runs.map(
        (run) => (
          createdAt:
              run.summary?.createdAt ??
              run.summary?.startedAt ??
              checkpoint.savedAt,
          messages: run.messages,
        ),
      ),
      fallback: checkpoint.savedAt,
    );
    return HarnessThreadEntry(
      threadId: checkpoint.threadId,
      updatedAt: checkpoint.savedAt,
      chatActivityAt: metadata.activityAt,
      sequence: checkpoint.sequence,
      modelId:
          checkpoint.runs.lastOrNull?.config.model ??
          checkpoint.defaultConfig.model,
      preview: metadata.preview,
      workspaceContext: checkpoint.workspaceContext,
      workspaceBindingVersion: checkpoint.workspaceBindingVersion,
      actorIds: checkpoint.turns
          .map((turn) => turn.actorId)
          .whereType<String>()
          .toSet(),
      workspaceIds: {
        if (checkpoint.workspaceContext case final context?)
          context.workspaceId,
        for (final turn in checkpoint.turns)
          if (turn.workspaceContext case final context?) context.workspaceId,
      },
      runIds: checkpoint.runs.map((run) => run.runId).toSet(),
      needsRecovery:
          checkpoint.queuedTurns.isNotEmpty ||
          checkpoint.runs.any(
            (run) => !const {
              RunStatus.completed,
              RunStatus.failed,
              RunStatus.cancelled,
            }.contains(run.status),
          ),
    );
  }

  factory HarnessThreadEntry.fromJson(Map<String, Object?> json) =>
      HarnessThreadEntry(
        threadId: json['threadId'] as String,
        updatedAt: DateTime.parse(json['updatedAt'] as String),
        chatActivityAt: DateTime.parse(json['chatActivityAt'] as String),
        sequence: json['sequence'] as int,
        modelId: json['modelId'] as String,
        preview: json['preview'] as String?,
        workspaceContext: json['workspaceContext'] is Map<String, Object?>
            ? WorkspaceExecutionContext.fromJson(
                json['workspaceContext'] as Map<String, Object?>,
              )
            : null,
        workspaceBindingVersion: json['workspaceBindingVersion'] as int,
        actorIds: (json['actorIds'] as List).cast<String>().toSet(),
        workspaceIds: (json['workspaceIds'] as List).cast<String>().toSet(),
        runIds: (json['runIds'] as List).cast<String>().toSet(),
        needsRecovery: json['needsRecovery'] as bool,
      );

  Map<String, Object?> toJson() => {
    'threadId': threadId,
    'updatedAt': updatedAt.toIso8601String(),
    'chatActivityAt': chatActivityAt.toIso8601String(),
    'sequence': sequence,
    'modelId': modelId,
    'preview': preview,
    'workspaceContext': workspaceContext?.toJson(),
    'workspaceBindingVersion': workspaceBindingVersion,
    'actorIds': actorIds.toList(),
    'workspaceIds': workspaceIds.toList(),
    'runIds': runIds.toList(),
    'needsRecovery': needsRecovery,
  };
}

/// Durable deletion of conversation state owned by a persistence adapter.
///
/// Deletion is idempotent and must remove the checkpoint and event journal so
/// restore cannot resurrect the Thread. An adapter also removes its own
/// receipts and leases. Separately supplied stores and external provider
/// sessions remain host-owned and must be cleaned up by the host composition.
/// Call only after the Engine has excluded active Runs and queued commands.
abstract interface class HarnessThreadPersistenceLifecycle {
  Future<void> deleteThread(String threadId);
}

/// Explicit event-journal compaction boundary. Implementations must retain
/// sequence ordering and expose a replay gap when an old cursor is used.
abstract interface class EventCompactionStore {
  Future<int> compactEvents(String threadId, {required int throughSequence});
}

/// Raised when an atomic event/checkpoint commit was rejected because the
/// snapshot was stale or fenced by another owner.
final class HarnessPersistenceConflict implements Exception {
  final String message;

  const HarnessPersistenceConflict([
    this.message = 'Harness event/checkpoint commit was rejected',
  ]);

  @override
  String toString() => message;
}

/// Optional recovery hook for adapters that need to upgrade a checkpoint
/// before the Engine restores it. A migrator must return a complete, valid
/// checkpoint and should be idempotent because recovery may be retried.
abstract interface class HarnessCheckpointMigrator {
  Future<HarnessCheckpoint> migrateCheckpoint(HarnessCheckpoint checkpoint);
}

typedef HarnessCheckpointMigrationCallback =
    Future<HarnessCheckpoint> Function(HarnessCheckpoint checkpoint);

/// One explicit, monotonic checkpoint schema migration.
final class HarnessCheckpointMigration {
  final int fromVersion;
  final int toVersion;
  final HarnessCheckpointMigrationCallback migrate;

  const HarnessCheckpointMigration({
    required this.fromVersion,
    required this.toVersion,
    required this.migrate,
  });
}

/// Validates and applies a contiguous chain of checkpoint migrations.
///
/// A migration must advance exactly from its declared [fromVersion] to
/// [toVersion]. The chain never guesses how to upgrade a missing version and
/// therefore fails closed when a deployment skips a required migration.
final class HarnessCheckpointMigrationChain
    implements HarnessCheckpointMigrator {
  final int targetVersion;
  final List<HarnessCheckpointMigration> migrations;

  HarnessCheckpointMigrationChain({
    required this.targetVersion,
    Iterable<HarnessCheckpointMigration> migrations = const [],
  }) : migrations = List.unmodifiable(migrations) {
    final errors = validate();
    if (errors.isNotEmpty) throw ArgumentError(errors.join('; '));
  }

  List<String> validate() {
    final errors = <String>[];
    if (targetVersion <= 0) {
      errors.add('targetVersion must be greater than zero');
    }
    final byFrom = <int, HarnessCheckpointMigration>{};
    for (final migration in migrations) {
      if (migration.fromVersion < 0) {
        errors.add('migration fromVersion must not be negative');
      }
      if (migration.toVersion <= migration.fromVersion) {
        errors.add(
          'migration ${migration.fromVersion}->${migration.toVersion} '
          'must advance the schema version',
        );
      }
      if (byFrom.containsKey(migration.fromVersion)) {
        errors.add('duplicate migration from version ${migration.fromVersion}');
      } else {
        byFrom[migration.fromVersion] = migration;
      }
    }
    for (final migration in migrations) {
      if (migration.toVersion > targetVersion) {
        errors.add(
          'migration target ${migration.toVersion} exceeds chain target '
          '$targetVersion',
        );
      }
    }
    return List.unmodifiable(errors);
  }

  @override
  Future<HarnessCheckpoint> migrateCheckpoint(
    HarnessCheckpoint checkpoint,
  ) async {
    var current = checkpoint;
    if (current.schemaVersion > targetVersion) {
      throw FormatException(
        'Checkpoint schema ${current.schemaVersion} is newer than '
        'migration target $targetVersion',
      );
    }
    final seen = <int>{};
    while (current.schemaVersion < targetVersion) {
      if (!seen.add(current.schemaVersion)) {
        throw FormatException(
          'Checkpoint migration cycle at version ${current.schemaVersion}',
        );
      }
      HarnessCheckpointMigration? migration;
      for (final candidate in migrations) {
        if (candidate.fromVersion == current.schemaVersion) {
          migration = candidate;
          break;
        }
      }
      if (migration == null) {
        throw FormatException(
          'No checkpoint migration from schema ${current.schemaVersion} '
          'to $targetVersion',
        );
      }
      final migrated = await migration.migrate(current);
      if (migrated.schemaVersion != migration.toVersion) {
        throw FormatException(
          'Checkpoint migration ${migration.fromVersion}->${migration.toVersion} '
          'returned schema ${migrated.schemaVersion}',
        );
      }
      final invariantErrors = migrated.validateInvariants();
      if (invariantErrors.isNotEmpty) {
        throw FormatException(
          'Checkpoint migration produced invalid state: '
          '${invariantErrors.join('; ')}',
        );
      }
      current = migrated;
    }
    return current;
  }
}

/// Optional declaration that a persistence adapter decodes recovery payloads
/// in fail-closed mode rather than silently substituting enum/default values.
abstract interface class StrictRecoveryPersistence {
  bool get strictRecoveryEnabled;
}

/// Optional append port that rejects duplicate event IDs and stale sequence
/// numbers atomically. It is useful when more than one worker can publish to
/// the same journal; a real multi-host adapter should combine this with its
/// transaction and fencing primitives.
abstract interface class StrictEventPersistence {
  Future<bool> appendEventIfNext(HarnessEvent event);
}

/// Optional transaction boundary for the Engine's event/state commit.
/// Returning `false` means the event was stale or fenced by a newer owner and
/// the checkpoint must not be published as if the commit succeeded.
abstract interface class AtomicHarnessPersistence {
  Future<bool> commitEventAndCheckpoint(
    HarnessEvent event,
    HarnessCheckpoint checkpoint,
  );
}

/// Deterministic store used by tests and as a process-local reference.
final class InMemoryHarnessPersistence
    implements
        HarnessPersistence,
        HarnessThreadPersistenceLifecycle,
        EventReplayMetadata,
        RunScopedEventJournal,
        EventCompactionStore,
        StrictRecoveryPersistence,
        StrictEventPersistence,
        AtomicHarnessPersistence,
        RunLeaseStore,
        RunLeaseVerifier,
        ToolReceiptStore,
        ToolReceiptReconciliationStore,
        ToolReceiptMaintenanceStore,
        ModelCallReceiptStore,
        ModelCallReceiptReconciliationStore,
        ModelCallReceiptMaintenanceStore,
        HarnessCheckpointMigrator {
  final HarnessCheckpointMigrator? checkpointMigrator;
  final HarnessClock clock;
  final Map<String, HarnessCheckpoint> _checkpoints = {};
  final Map<String, List<HarnessEvent>> _events = {};
  final Map<String, int> _eventCompactionThrough = {};
  final Map<String, RunLease> _runLeases = {};
  final Map<String, ToolCallReceipt> _toolReceipts = {};
  final Map<String, ModelCallReceipt> _modelReceipts = {};
  var _leaseCounter = 0;

  InMemoryHarnessPersistence({
    this.clock = const SystemHarnessClock(),
    this.checkpointMigrator,
  });

  @override
  Future<HarnessCheckpoint> migrateCheckpoint(
    HarnessCheckpoint checkpoint,
  ) async => checkpointMigrator == null
      ? checkpoint
      : checkpointMigrator!.migrateCheckpoint(checkpoint);

  @override
  bool get strictRecoveryEnabled => true;

  bool _checkpointMayBeSaved(HarnessCheckpoint checkpoint) {
    // This process-local implementation has no asynchronous gap between the
    // ownership check and the map write. A stale worker's snapshot is ignored
    // when a newer non-expired lease is present for any Run in the snapshot.
    for (final run in checkpoint.runs) {
      final current = _runLeases[run.runId];
      if (current == null) continue;
      if (current.isExpiredAt(clock.now) || run.runLeaseId != current.leaseId) {
        return false;
      }
    }
    return true;
  }

  @override
  Future<void> saveCheckpoint(HarnessCheckpoint checkpoint) async {
    if (!_checkpointMayBeSaved(checkpoint)) return;
    _checkpoints[checkpoint.threadId] = checkpoint;
  }

  @override
  Future<HarnessCheckpoint?> loadCheckpoint(String threadId) async {
    return _checkpoints[threadId];
  }

  @override
  Future<List<HarnessCheckpoint>> loadCheckpoints() async {
    return List.unmodifiable(_checkpoints.values);
  }

  @override
  Future<void> deleteThread(String threadId) async {
    final checkpoint = _checkpoints.remove(threadId);
    final runIds = {
      for (final run in checkpoint?.runs ?? <HarnessRunCheckpoint>[]) run.runId,
    };
    _events.remove(threadId);
    _eventCompactionThrough.remove(threadId);
    _runLeases.removeWhere((runId, _) => runIds.contains(runId));
    _toolReceipts.removeWhere(
      (_, receipt) =>
          receipt.threadId == threadId || runIds.contains(receipt.runId),
    );
    _modelReceipts.removeWhere(
      (_, receipt) =>
          receipt.threadId == threadId || runIds.contains(receipt.runId),
    );
  }

  @override
  Future<void> appendEvent(HarnessEvent event) async {
    final compactedThrough = _eventCompactionThrough[event.threadId];
    if (compactedThrough != null && event.sequence <= compactedThrough) {
      return;
    }
    final events = _events.putIfAbsent(event.threadId, () => <HarnessEvent>[]);
    final existingIndex = events.indexWhere(
      (candidate) => candidate.eventId == event.eventId,
    );
    if (existingIndex == -1) {
      events.add(event);
    } else {
      events[existingIndex] = event;
    }
    events.sort((left, right) => left.sequence.compareTo(right.sequence));
  }

  @override
  Future<bool> appendEventIfNext(HarnessEvent event) async {
    final compactedThrough = _eventCompactionThrough[event.threadId];
    if (compactedThrough != null && event.sequence <= compactedThrough) {
      return false;
    }
    final events = _events.putIfAbsent(event.threadId, () => <HarnessEvent>[]);
    if (events.any((candidate) => candidate.eventId == event.eventId)) {
      return false;
    }
    final highest = events.isEmpty ? null : events.last.sequence;
    if (highest != null && event.sequence <= highest) return false;
    events.add(event);
    return true;
  }

  @override
  Future<bool> commitEventAndCheckpoint(
    HarnessEvent event,
    HarnessCheckpoint checkpoint,
  ) async {
    if (event.threadId != checkpoint.threadId) return false;
    if (!_checkpointMayBeSaved(checkpoint)) return false;
    final appended = await appendEventIfNext(event);
    if (!appended) return false;
    _checkpoints[checkpoint.threadId] = checkpoint;
    return true;
  }

  @override
  Future<List<HarnessEvent>> readEvents(
    String threadId, {
    int afterSequence = 0,
  }) async {
    return List.unmodifiable(
      (_events[threadId] ?? const <HarnessEvent>[]).where(
        (event) => event.sequence > afterSequence,
      ),
    );
  }

  @override
  Future<EventReplayWindow> eventWindow(String threadId) async {
    final events = _events[threadId];
    if (events == null || events.isEmpty) {
      final compactedThrough = _eventCompactionThrough[threadId];
      return compactedThrough == null
          ? const EventReplayWindow()
          : EventReplayWindow(earliestSequence: compactedThrough + 1);
    }
    return EventReplayWindow(
      earliestSequence: events.first.sequence,
      latestSequence: events.last.sequence,
    );
  }

  @override
  Future<List<HarnessEvent>> readRunEvents(
    String threadId,
    String runId, {
    int afterSequence = 0,
  }) async {
    final matching = (_events[threadId] ?? const <HarnessEvent>[])
        .where(
          (event) =>
              event.sequence > afterSequence &&
              (event.runId == runId || event.payload['runId'] == runId),
        )
        .toList(growable: false);
    return List.unmodifiable(matching);
  }

  @override
  Future<EventReplayWindow> runEventWindow(
    String threadId,
    String runId,
  ) async {
    final matching = (_events[threadId] ?? const <HarnessEvent>[])
        .where(
          (event) => event.runId == runId || event.payload['runId'] == runId,
        )
        .toList(growable: false);
    if (matching.isEmpty) return const EventReplayWindow();
    return EventReplayWindow(
      earliestSequence: matching.first.sequence,
      latestSequence: matching.last.sequence,
    );
  }

  List<HarnessEvent> eventHistory(String threadId) {
    return List.unmodifiable(_events[threadId] ?? const <HarnessEvent>[]);
  }

  @override
  Future<int> compactEvents(
    String threadId, {
    required int throughSequence,
  }) async {
    if (throughSequence < 0) {
      throw ArgumentError.value(
        throughSequence,
        'throughSequence',
        'must not be negative',
      );
    }
    final events = _events[threadId];
    final previous = _eventCompactionThrough[threadId];
    if (previous == null || throughSequence > previous) {
      _eventCompactionThrough[threadId] = throughSequence;
    }
    if (events == null) return 0;
    final before = events.length;
    events.removeWhere((event) => event.sequence <= throughSequence);
    return before - events.length;
  }

  @override
  Future<RunLease?> acquireRunLease(
    String runId, {
    required String workerId,
    required Duration leaseDuration,
  }) async {
    if (runId.trim().isEmpty || workerId.trim().isEmpty) {
      throw ArgumentError('runId and workerId must not be empty');
    }
    if (leaseDuration <= Duration.zero) {
      throw ArgumentError.value(
        leaseDuration,
        'leaseDuration',
        'must be greater than zero',
      );
    }
    final existing = _runLeases[runId];
    if (existing != null && !existing.isExpiredAt(clock.now)) return null;
    _leaseCounter++;
    final lease = RunLease(
      runId: runId,
      workerId: workerId,
      leaseId: 'lease-$_leaseCounter',
      expiresAt: clock.now.add(leaseDuration),
    );
    _runLeases[runId] = lease;
    return lease;
  }

  @override
  Future<bool> renewRunLease(
    RunLease lease, {
    required Duration leaseDuration,
  }) async {
    final existing = _runLeases[lease.runId];
    if (existing == null ||
        existing.leaseId != lease.leaseId ||
        existing.workerId != lease.workerId ||
        existing.isExpiredAt(clock.now)) {
      return false;
    }
    _runLeases[lease.runId] = RunLease(
      runId: lease.runId,
      workerId: lease.workerId,
      leaseId: lease.leaseId,
      expiresAt: clock.now.add(leaseDuration),
    );
    return true;
  }

  @override
  Future<void> releaseRunLease(RunLease lease) async {
    final existing = _runLeases[lease.runId];
    if (existing?.leaseId == lease.leaseId &&
        existing?.workerId == lease.workerId) {
      _runLeases.remove(lease.runId);
    }
  }

  @override
  Future<bool> isCurrentRunLease(RunLease lease) async {
    final current = _runLeases[lease.runId];
    return current != null &&
        !current.isExpiredAt(clock.now) &&
        current.leaseId == lease.leaseId &&
        current.workerId == lease.workerId;
  }

  @override
  Future<ToolReceiptClaim> claim(ToolCallReceipt pending) async {
    final existing = _toolReceipts[pending.idempotencyKey];
    if (existing == null) {
      _toolReceipts[pending.idempotencyKey] = pending;
      return ToolReceiptClaim(
        status: ToolReceiptClaimStatus.claimed,
        receipt: pending,
      );
    }
    if (!_sameInvocation(existing, pending)) {
      return ToolReceiptClaim(
        status: ToolReceiptClaimStatus.conflict,
        receipt: existing,
      );
    }
    if (existing.status == ToolReceiptStatus.completed &&
        existing.result != null) {
      return ToolReceiptClaim(
        status: ToolReceiptClaimStatus.replay,
        receipt: existing,
      );
    }
    if (existing.status == ToolReceiptStatus.retryable) {
      _toolReceipts[pending.idempotencyKey] = pending;
      return ToolReceiptClaim(
        status: ToolReceiptClaimStatus.claimed,
        receipt: pending,
      );
    }
    return ToolReceiptClaim(
      status: ToolReceiptClaimStatus.reconciliationRequired,
      receipt: existing,
    );
  }

  @override
  Future<ToolCallReceipt?> loadReceipt(String idempotencyKey) async {
    return _toolReceipts[idempotencyKey];
  }

  @override
  Future<List<ToolCallReceipt>> listReceipts({
    String? runId,
    Set<ToolReceiptStatus> statuses = const {},
  }) async {
    final values =
        _toolReceipts.values
            .where((receipt) => runId == null || receipt.runId == runId)
            .where(
              (receipt) =>
                  statuses.isEmpty || statuses.contains(receipt.status),
            )
            .toList()
          ..sort((left, right) => left.startedAt.compareTo(right.startedAt));
    return List.unmodifiable(values);
  }

  @override
  Future<int> purgeReceipts({required DateTime before, String? runId}) async {
    final cutoff = before.toUtc();
    final keys = _toolReceipts.entries
        .where(
          (entry) =>
              entry.value.startedAt.isBefore(cutoff) &&
              (runId == null || entry.value.runId == runId),
        )
        .map((entry) => entry.key)
        .toList(growable: false);
    for (final key in keys) {
      _toolReceipts.remove(key);
    }
    return keys.length;
  }

  @override
  Future<void> saveReceipt(ToolCallReceipt receipt) async {
    final existing = _toolReceipts[receipt.idempotencyKey];
    if (existing?.status == ToolReceiptStatus.completed &&
        receipt.status != ToolReceiptStatus.compensated) {
      return;
    }
    _toolReceipts[receipt.idempotencyKey] = receipt;
  }

  @override
  Future<ToolCallReceipt> reconcileReceipt(
    String idempotencyKey, {
    required ToolReceiptStatus status,
    required ToolSideEffectStatus sideEffectStatus,
    Map<String, dynamic>? result,
    HarnessError? error,
    String? compensationKey,
  }) async {
    final existing = _toolReceipts[idempotencyKey];
    if (existing == null) {
      throw ToolReceiptReconciliationException(
        'Unknown tool receipt: $idempotencyKey',
      );
    }
    final reconciled = reconcileToolReceiptState(
      existing,
      status: status,
      sideEffectStatus: sideEffectStatus,
      result: result,
      error: error,
      compensationKey: compensationKey,
    );
    _toolReceipts[idempotencyKey] = reconciled;
    return reconciled;
  }

  @override
  Future<ModelReceiptClaim> claimModelCall(ModelCallReceipt pending) async {
    final existing = _modelReceipts[pending.idempotencyKey];
    if (existing == null) {
      _modelReceipts[pending.idempotencyKey] = pending;
      return ModelReceiptClaim(
        status: ModelReceiptClaimStatus.claimed,
        receipt: pending,
      );
    }
    if (existing.requestHash != pending.requestHash) {
      return ModelReceiptClaim(
        status: ModelReceiptClaimStatus.conflict,
        receipt: existing,
      );
    }
    if (existing.status == ModelReceiptStatus.completed &&
        existing.response != null) {
      return ModelReceiptClaim(
        status: ModelReceiptClaimStatus.replay,
        receipt: existing,
      );
    }
    if (existing.status == ModelReceiptStatus.retryable) {
      _modelReceipts[pending.idempotencyKey] = pending;
      return ModelReceiptClaim(
        status: ModelReceiptClaimStatus.claimed,
        receipt: pending,
      );
    }
    return ModelReceiptClaim(
      status: ModelReceiptClaimStatus.reconciliationRequired,
      receipt: existing,
    );
  }

  @override
  Future<ModelCallReceipt?> loadModelReceipt(String idempotencyKey) async {
    return _modelReceipts[idempotencyKey];
  }

  @override
  Future<List<ModelCallReceipt>> listModelReceipts({
    String? runId,
    Set<ModelReceiptStatus> statuses = const {},
  }) async {
    final values =
        _modelReceipts.values
            .where((receipt) => runId == null || receipt.runId == runId)
            .where(
              (receipt) =>
                  statuses.isEmpty || statuses.contains(receipt.status),
            )
            .toList()
          ..sort((left, right) => left.startedAt.compareTo(right.startedAt));
    return List.unmodifiable(values);
  }

  @override
  Future<int> purgeModelReceipts({
    required DateTime before,
    String? runId,
  }) async {
    final cutoff = before.toUtc();
    final keys = _modelReceipts.entries
        .where(
          (entry) =>
              entry.value.startedAt.isBefore(cutoff) &&
              (runId == null || entry.value.runId == runId),
        )
        .map((entry) => entry.key)
        .toList(growable: false);
    for (final key in keys) {
      _modelReceipts.remove(key);
    }
    return keys.length;
  }

  @override
  Future<void> saveModelReceipt(ModelCallReceipt receipt) async {
    final existing = _modelReceipts[receipt.idempotencyKey];
    if (existing?.status == ModelReceiptStatus.completed) {
      return;
    }
    _modelReceipts[receipt.idempotencyKey] = receipt;
  }

  @override
  Future<ModelCallReceipt> reconcileModelCall(
    String idempotencyKey, {
    required ModelReceiptStatus status,
    ModelResponse? response,
    HarnessError? error,
  }) async {
    final existing = _modelReceipts[idempotencyKey];
    if (existing == null) {
      throw ModelReceiptReconciliationException(
        'Unknown model call receipt: $idempotencyKey',
      );
    }
    final reconciled = reconcileModelCallState(
      existing,
      status: status,
      response: response,
      error: error,
    );
    _modelReceipts[idempotencyKey] = reconciled;
    return reconciled;
  }
}

bool _sameInvocation(ToolCallReceipt left, ToolCallReceipt right) =>
    left.callId == right.callId &&
    left.toolId == right.toolId &&
    left.functionName == right.functionName;

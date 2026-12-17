import 'dart:convert';
import 'dart:io';

import '../events/event_bus.dart';
import '../events/harness_event.dart';
import '../agent/model_executor.dart';
import '../agent/model_receipts.dart';
import '../api/harness_result.dart';
import '../tools/tool_receipts.dart';
import 'harness_checkpoint.dart';
import 'harness_file_storage.dart';
import 'harness_persistence.dart';
import 'json_file_lock.dart';
import 'run_lease.dart';
import '../control/harness_clock.dart';

/// A small local-disk implementation of [HarnessPersistence].
///
/// It is intended for local-disk recovery on one host. Its lease, receipt,
/// and queue adapters use atomic files plus host-local locks; a multi-host
/// deployment should provide the same interfaces with transactional storage
/// and distributed leases.
final class JsonFileHarnessPersistence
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
  final String directoryPath;
  final bool includeSecrets;
  final bool strictDecoding;
  final HarnessClock clock;
  final HarnessFileStorage _fileStorage;
  final HarnessCheckpointMigrator? checkpointMigrator;

  const JsonFileHarnessPersistence(
    this.directoryPath, {
    this.includeSecrets = false,
    this.strictDecoding = false,
    this.clock = const SystemHarnessClock(),
    this.checkpointMigrator,
    this._fileStorage = const LocalHarnessFileStorage(),
  });

  @override
  bool get strictRecoveryEnabled => strictDecoding;

  @override
  Future<HarnessCheckpoint> migrateCheckpoint(
    HarnessCheckpoint checkpoint,
  ) async => checkpointMigrator == null
      ? checkpoint
      : checkpointMigrator!.migrateCheckpoint(checkpoint);

  @override
  Future<void> saveCheckpoint(HarnessCheckpoint checkpoint) async {
    await _withLeaseLock(() async {
      final leases = await _readLeases();
      if (!_checkpointMayBeSaved(checkpoint, leases)) return;
      await _writeCheckpoint(checkpoint);
    });
  }

  /// Holds the same lease fence used by this store while [action] commits a
  /// checkpoint to another local persistence implementation.
  Future<bool> withCheckpointLeaseFence(
    HarnessCheckpoint checkpoint,
    Future<bool> Function() action,
  ) async => _withLeaseLock(() async {
    final leases = await _readLeases();
    if (!_checkpointMayBeSaved(checkpoint, leases)) return false;
    return action();
  });

  bool _checkpointMayBeSaved(
    HarnessCheckpoint checkpoint,
    Map<String, RunLease> leases,
  ) {
    for (final run in checkpoint.runs) {
      final current = leases[run.runId];
      if (current == null) continue;
      if (current.isExpiredAt(clock.now) || run.runLeaseId != current.leaseId) {
        return false;
      }
    }
    return true;
  }

  Future<void> _writeCheckpoint(HarnessCheckpoint checkpoint) async {
    await _ensureDirectory();
    final file = _checkpointFile(checkpoint.threadId);
    final temporary = _fileStorage.file(
      '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await temporary.writeAsString(
      jsonEncode(checkpoint.toJson(includeSecrets: includeSecrets)),
      flush: true,
    );
    await temporary.rename(file.path);
  }

  @override
  Future<HarnessCheckpoint?> loadCheckpoint(String threadId) async {
    final file = _checkpointFile(threadId);
    if (!await file.exists()) return null;
    final value = jsonDecode(await file.readAsString());
    if (value is! Map) {
      throw const FormatException('Invalid Harness checkpoint');
    }
    return HarnessCheckpoint.fromJson(
      value.map((key, value) => MapEntry(key.toString(), value)),
      strict: strictDecoding && checkpointMigrator == null,
    );
  }

  @override
  Future<List<HarnessCheckpoint>> loadCheckpoints() async {
    final files = await _fileStorage
        .listFiles(directoryPath, followLinks: true)
        .where((entity) => entity.path.endsWith('.checkpoint.json'))
        .toList();
    files.sort((left, right) => left.path.compareTo(right.path));
    final checkpoints = <HarnessCheckpoint>[];
    for (final file in files) {
      final value = jsonDecode(await file.readAsString());
      if (value is! Map) continue;
      checkpoints.add(
        HarnessCheckpoint.fromJson(
          value.map((key, value) => MapEntry(key.toString(), value)),
          strict: strictDecoding && checkpointMigrator == null,
        ),
      );
    }
    return List.unmodifiable(checkpoints);
  }

  @override
  Future<void> deleteThread(
    String threadId, {
    Set<String> additionalRunIds = const {},
  }) async {
    await _ensureDirectory();
    await _fileStorage.withLock(
      _transactionLockPath(threadId),
      () => _withLeaseLock(() async {
        final checkpoint = await loadCheckpoint(threadId);
        final runIds = {
          ...additionalRunIds,
          for (final run in checkpoint?.runs ?? <HarnessRunCheckpoint>[])
            run.runId,
        };
        await _withReceiptLock(() async {
          final receipts = await _readReceipts();
          receipts.removeWhere(
            (_, receipt) =>
                receipt.threadId == threadId || runIds.contains(receipt.runId),
          );
          await _writeReceipts(receipts);
        });
        await _withModelReceiptLock(() async {
          final receipts = await _readModelReceipts();
          receipts.removeWhere(
            (_, receipt) =>
                receipt.threadId == threadId || runIds.contains(receipt.runId),
          );
          await _writeModelReceipts(receipts);
        });
        final leases = await _readLeases();
        leases.removeWhere((runId, _) => runIds.contains(runId));
        await _writeLeases(leases);
        await _fileStorage.withLock(_eventLockPath(threadId), () async {
          for (final file in [
            _eventFile(threadId),
            _eventCompactionFile(threadId),
            _checkpointFile(threadId),
          ]) {
            if (await file.exists()) await file.delete();
          }
        });
      }),
    );
  }

  @override
  Future<void> appendEvent(HarnessEvent event) async {
    await _ensureDirectory();
    final file = _eventFile(event.threadId);
    await _fileStorage.withLock(_eventLockPath(event.threadId), () async {
      final compactedThrough = await _readEventCompactionThrough(
        event.threadId,
      );
      if (compactedThrough != null && event.sequence <= compactedThrough) {
        return;
      }
      await file.writeAsString(
        '${jsonEncode(event.toJson())}\n',
        append: true,
        flush: true,
      );
    });
  }

  @override
  Future<bool> appendEventIfNext(HarnessEvent event) async {
    await _ensureDirectory();
    return _fileStorage.withLock(
      _eventLockPath(event.threadId),
      () => _appendEventIfNextUnlocked(event),
    );
  }

  @override
  Future<bool> commitEventAndCheckpoint(
    HarnessEvent event,
    HarnessCheckpoint checkpoint,
  ) async {
    if (event.threadId != checkpoint.threadId) return false;
    await _ensureDirectory();
    return _fileStorage.withLock(
      _transactionLockPath(event.threadId),
      () => _withLeaseLock(() async {
        final leases = await _readLeases();
        if (!_checkpointMayBeSaved(checkpoint, leases)) return false;
        final appended = await _fileStorage.withLock(
          _eventLockPath(event.threadId),
          () => _appendEventIfNextUnlocked(event),
        );
        if (!appended) return false;
        await _writeCheckpoint(checkpoint);
        return true;
      }),
    );
  }

  Future<bool> _appendEventIfNextUnlocked(HarnessEvent event) async {
    final file = _eventFile(event.threadId);
    final compactedThrough = await _readEventCompactionThrough(event.threadId);
    if (compactedThrough != null && event.sequence <= compactedThrough) {
      return false;
    }
    final existingIds = <String>{};
    int? highestSequence;
    if (await file.exists()) {
      for (final line in await file.readAsLines()) {
        if (line.trim().isEmpty) continue;
        final value = jsonDecode(line);
        if (value is! Map) continue;
        final candidate = HarnessEvent.fromJson(
          value.map((key, value) => MapEntry(key.toString(), value)),
          strict: strictDecoding,
        );
        existingIds.add(candidate.eventId);
        if (highestSequence == null || candidate.sequence > highestSequence) {
          highestSequence = candidate.sequence;
        }
      }
    }
    if (existingIds.contains(event.eventId)) return false;
    if (highestSequence != null && event.sequence <= highestSequence) {
      return false;
    }
    await file.writeAsString(
      '${jsonEncode(event.toJson())}\n',
      append: true,
      flush: true,
    );
    return true;
  }

  @override
  Future<List<HarnessEvent>> readEvents(
    String threadId, {
    int afterSequence = 0,
  }) async {
    final file = _eventFile(threadId);
    await _ensureDirectory();
    return _fileStorage.withLock(_eventLockPath(threadId), () async {
      if (!await file.exists()) return const [];
      final byId = <String, HarnessEvent>{};
      for (final line in await file.readAsLines()) {
        if (line.trim().isEmpty) continue;
        final value = jsonDecode(line);
        if (value is! Map) continue;
        final event = HarnessEvent.fromJson(
          value.map((key, value) => MapEntry(key.toString(), value)),
          strict: strictDecoding,
        );
        byId[event.eventId] = event;
      }
      final events =
          byId.values.where((event) => event.sequence > afterSequence).toList()
            ..sort((left, right) => left.sequence.compareTo(right.sequence));
      return List.unmodifiable(events);
    });
  }

  @override
  Future<List<HarnessEvent>> readRunEvents(
    String threadId,
    String runId, {
    int afterSequence = 0,
  }) async => (await readEvents(threadId, afterSequence: afterSequence))
      .where((event) => event.runId == runId || event.payload['runId'] == runId)
      .toList(growable: false);

  @override
  Future<EventReplayWindow> runEventWindow(
    String threadId,
    String runId,
  ) async {
    final matching = (await readEvents(threadId))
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

  @override
  Future<EventReplayWindow> eventWindow(String threadId) async {
    final events = await readEvents(threadId);
    if (events.isEmpty) {
      final compactedThrough = await _fileStorage.withLock(
        _eventLockPath(threadId),
        () => _readEventCompactionThrough(threadId),
      );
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
    await _ensureDirectory();
    return _fileStorage.withLock(_eventLockPath(threadId), () async {
      final file = _eventFile(threadId);
      final previous = await _readEventCompactionThrough(threadId);
      final compactedThrough = previous == null || throughSequence > previous
          ? throughSequence
          : previous;
      if (!await file.exists()) {
        await _writeEventCompactionThrough(threadId, compactedThrough);
        return 0;
      }
      final retained = <String>[];
      var removed = 0;
      for (final line in await file.readAsLines()) {
        if (line.trim().isEmpty) continue;
        final value = jsonDecode(line);
        if (value is! Map) continue;
        final event = HarnessEvent.fromJson(
          value.map((key, value) => MapEntry(key.toString(), value)),
          strict: strictDecoding,
        );
        if (event.sequence <= throughSequence) {
          removed++;
        } else {
          retained.add(jsonEncode(event.toJson()));
        }
      }
      await file.writeAsString(
        retained.isEmpty ? '' : '${retained.join('\n')}\n',
        flush: true,
      );
      await _writeEventCompactionThrough(threadId, compactedThrough);
      return removed;
    });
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
    return _withLeaseLock(() async {
      final leases = await _readLeases();
      final existing = leases[runId];
      if (existing != null && !existing.isExpiredAt(clock.now)) return null;
      final lease = RunLease(
        runId: runId,
        workerId: workerId,
        leaseId:
            'lease-${clock.now.microsecondsSinceEpoch}-'
            '${_safeSegment(workerId)}',
        expiresAt: clock.now.add(leaseDuration),
      );
      leases[runId] = lease;
      await _writeLeases(leases);
      return lease;
    });
  }

  @override
  Future<bool> renewRunLease(
    RunLease lease, {
    required Duration leaseDuration,
  }) async {
    if (leaseDuration <= Duration.zero) {
      throw ArgumentError.value(
        leaseDuration,
        'leaseDuration',
        'must be greater than zero',
      );
    }
    return _withLeaseLock(() async {
      final leases = await _readLeases();
      final existing = leases[lease.runId];
      if (existing == null ||
          existing.leaseId != lease.leaseId ||
          existing.workerId != lease.workerId ||
          existing.isExpiredAt(clock.now)) {
        return false;
      }
      leases[lease.runId] = RunLease(
        runId: lease.runId,
        workerId: lease.workerId,
        leaseId: lease.leaseId,
        expiresAt: clock.now.add(leaseDuration),
      );
      await _writeLeases(leases);
      return true;
    });
  }

  @override
  Future<void> releaseRunLease(RunLease lease) async {
    await _withLeaseLock(() async {
      final leases = await _readLeases();
      final existing = leases[lease.runId];
      if (existing?.leaseId == lease.leaseId &&
          existing?.workerId == lease.workerId) {
        leases.remove(lease.runId);
        await _writeLeases(leases);
      }
    });
  }

  @override
  Future<bool> isCurrentRunLease(RunLease lease) async {
    return _withLeaseLock(() async {
      final current = (await _readLeases())[lease.runId];
      return current != null &&
          !current.isExpiredAt(clock.now) &&
          current.leaseId == lease.leaseId &&
          current.workerId == lease.workerId;
    });
  }

  @override
  Future<ToolReceiptClaim> claim(ToolCallReceipt pending) async {
    return _withReceiptLock(() async {
      final receipts = await _readReceipts();
      final existing = receipts[pending.idempotencyKey];
      if (existing == null) {
        receipts[pending.idempotencyKey] = pending;
        await _writeReceipts(receipts);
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
        receipts[pending.idempotencyKey] = pending;
        await _writeReceipts(receipts);
        return ToolReceiptClaim(
          status: ToolReceiptClaimStatus.claimed,
          receipt: pending,
        );
      }
      return ToolReceiptClaim(
        status: ToolReceiptClaimStatus.reconciliationRequired,
        receipt: existing,
      );
    });
  }

  @override
  Future<ToolCallReceipt?> loadReceipt(String idempotencyKey) async {
    return _withReceiptLock(() async {
      final receipts = await _readReceipts();
      return receipts[idempotencyKey];
    });
  }

  @override
  Future<List<ToolCallReceipt>> listReceipts({
    String? runId,
    Set<ToolReceiptStatus> statuses = const {},
  }) async {
    return _withReceiptLock(() async {
      final values =
          (await _readReceipts()).values
              .where((receipt) => runId == null || receipt.runId == runId)
              .where(
                (receipt) =>
                    statuses.isEmpty || statuses.contains(receipt.status),
              )
              .toList()
            ..sort((left, right) => left.startedAt.compareTo(right.startedAt));
      return List.unmodifiable(values);
    });
  }

  @override
  Future<int> purgeReceipts({required DateTime before, String? runId}) async {
    return _withReceiptLock(() async {
      final receipts = await _readReceipts();
      final cutoff = before.toUtc();
      final keys = receipts.entries
          .where(
            (entry) =>
                entry.value.startedAt.isBefore(cutoff) &&
                (runId == null || entry.value.runId == runId),
          )
          .map((entry) => entry.key)
          .toList(growable: false);
      for (final key in keys) {
        receipts.remove(key);
      }
      if (keys.isNotEmpty) await _writeReceipts(receipts);
      return keys.length;
    });
  }

  @override
  Future<void> saveReceipt(ToolCallReceipt receipt) async {
    await _withReceiptLock(() async {
      final receipts = await _readReceipts();
      final existing = receipts[receipt.idempotencyKey];
      if (existing?.status == ToolReceiptStatus.completed &&
          receipt.status != ToolReceiptStatus.compensated) {
        return;
      }
      receipts[receipt.idempotencyKey] = receipt;
      await _writeReceipts(receipts);
    });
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
    return _withReceiptLock(() async {
      final receipts = await _readReceipts();
      final existing = receipts[idempotencyKey];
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
      receipts[idempotencyKey] = reconciled;
      await _writeReceipts(receipts);
      return reconciled;
    });
  }

  @override
  Future<ModelReceiptClaim> claimModelCall(ModelCallReceipt pending) async {
    return _withModelReceiptLock(() async {
      final receipts = await _readModelReceipts();
      final existing = receipts[pending.idempotencyKey];
      if (existing == null) {
        receipts[pending.idempotencyKey] = pending;
        await _writeModelReceipts(receipts);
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
        receipts[pending.idempotencyKey] = pending;
        await _writeModelReceipts(receipts);
        return ModelReceiptClaim(
          status: ModelReceiptClaimStatus.claimed,
          receipt: pending,
        );
      }
      return ModelReceiptClaim(
        status: ModelReceiptClaimStatus.reconciliationRequired,
        receipt: existing,
      );
    });
  }

  @override
  Future<ModelCallReceipt?> loadModelReceipt(String idempotencyKey) async {
    return _withModelReceiptLock(() async {
      final receipts = await _readModelReceipts();
      return receipts[idempotencyKey];
    });
  }

  @override
  Future<List<ModelCallReceipt>> listModelReceipts({
    String? runId,
    Set<ModelReceiptStatus> statuses = const {},
  }) async {
    return _withModelReceiptLock(() async {
      final values =
          (await _readModelReceipts()).values
              .where((receipt) => runId == null || receipt.runId == runId)
              .where(
                (receipt) =>
                    statuses.isEmpty || statuses.contains(receipt.status),
              )
              .toList()
            ..sort((left, right) => left.startedAt.compareTo(right.startedAt));
      return List.unmodifiable(values);
    });
  }

  @override
  Future<int> purgeModelReceipts({
    required DateTime before,
    String? runId,
  }) async {
    return _withModelReceiptLock(() async {
      final receipts = await _readModelReceipts();
      final cutoff = before.toUtc();
      final keys = receipts.entries
          .where(
            (entry) =>
                entry.value.startedAt.isBefore(cutoff) &&
                (runId == null || entry.value.runId == runId),
          )
          .map((entry) => entry.key)
          .toList(growable: false);
      for (final key in keys) {
        receipts.remove(key);
      }
      if (keys.isNotEmpty) await _writeModelReceipts(receipts);
      return keys.length;
    });
  }

  @override
  Future<void> saveModelReceipt(ModelCallReceipt receipt) async {
    await _withModelReceiptLock(() async {
      final receipts = await _readModelReceipts();
      final existing = receipts[receipt.idempotencyKey];
      if (existing?.status == ModelReceiptStatus.completed) {
        return;
      }
      receipts[receipt.idempotencyKey] = receipt;
      await _writeModelReceipts(receipts);
    });
  }

  @override
  Future<ModelCallReceipt> reconcileModelCall(
    String idempotencyKey, {
    required ModelReceiptStatus status,
    ModelResponse? response,
    HarnessError? error,
  }) async {
    return _withModelReceiptLock(() async {
      final receipts = await _readModelReceipts();
      final existing = receipts[idempotencyKey];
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
      receipts[idempotencyKey] = reconciled;
      await _writeModelReceipts(receipts);
      return reconciled;
    });
  }

  Future<void> _ensureDirectory() =>
      _fileStorage.createDirectory(directoryPath);

  HarnessStorageFile get _leaseFile =>
      _fileStorage.file('$_pathPrefix/run-leases.json');

  String get _leaseLockPath => '$_pathPrefix/run-leases.lock';

  Future<Map<String, RunLease>> _readLeases() async {
    if (!await _leaseFile.exists()) return <String, RunLease>{};
    final value = jsonDecode(await _leaseFile.readAsString());
    if (value is! Map) return <String, RunLease>{};
    final leases = <String, RunLease>{};
    for (final entry in value.entries) {
      if (entry.value is! Map) continue;
      final lease = RunLease.fromJson(runLeaseObjectMap(entry.value));
      if (lease.runId.isNotEmpty) leases[entry.key.toString()] = lease;
    }
    return leases;
  }

  Future<void> _writeLeases(Map<String, RunLease> leases) async {
    await _ensureDirectory();
    final temporary = _fileStorage.file(
      '${_leaseFile.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await temporary.writeAsString(
      jsonEncode(leases.map((key, lease) => MapEntry(key, lease.toJson()))),
      flush: true,
    );
    await temporary.rename(_leaseFile.path);
  }

  File get _receiptFile => File('$_pathPrefix/tool-receipts.json');

  File get _receiptLockFile => File('$_pathPrefix/tool-receipts.lock');

  File get _modelReceiptFile => File('$_pathPrefix/model-receipts.json');

  File get _modelReceiptLockFile => File('$_pathPrefix/model-receipts.lock');

  String _eventLockPath(String threadId) =>
      '$_pathPrefix/${_safeSegment(threadId)}.events.lock';

  String _transactionLockPath(String threadId) =>
      '$_pathPrefix/${_safeSegment(threadId)}.transaction.lock';

  Future<Map<String, ToolCallReceipt>> _readReceipts() async {
    if (!await _receiptFile.exists()) return <String, ToolCallReceipt>{};
    final value = jsonDecode(await _receiptFile.readAsString());
    if (value is! Map) return <String, ToolCallReceipt>{};
    final receipts = <String, ToolCallReceipt>{};
    for (final entry in value.entries) {
      if (entry.value is! Map) continue;
      try {
        final receipt = ToolCallReceipt.fromJson(
          runLeaseObjectMap(entry.value),
        );
        if (receipt.idempotencyKey.isNotEmpty) {
          receipts[receipt.idempotencyKey] = receipt;
        }
      } on FormatException {
        // Ignore one malformed receipt while preserving the rest of the file.
      }
    }
    return receipts;
  }

  Future<void> _writeReceipts(Map<String, ToolCallReceipt> receipts) async {
    await Directory(directoryPath).create(recursive: true);
    final temporary = File(
      '${_receiptFile.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await temporary.writeAsString(
      jsonEncode(
        receipts.map((key, receipt) => MapEntry(key, receipt.toJson())),
      ),
      flush: true,
    );
    await temporary.rename(_receiptFile.path);
  }

  Future<Map<String, ModelCallReceipt>> _readModelReceipts() async {
    if (!await _modelReceiptFile.exists()) {
      return <String, ModelCallReceipt>{};
    }
    final value = jsonDecode(await _modelReceiptFile.readAsString());
    if (value is! Map) return <String, ModelCallReceipt>{};
    final receipts = <String, ModelCallReceipt>{};
    for (final entry in value.entries) {
      if (entry.value is! Map) continue;
      try {
        final receipt = ModelCallReceipt.fromJson(
          runLeaseObjectMap(entry.value),
        );
        if (receipt.idempotencyKey.isNotEmpty) {
          receipts[entry.key.toString()] = receipt;
        }
      } on FormatException {
        // Keep the store usable if one historical receipt is malformed.
      }
    }
    return receipts;
  }

  Future<void> _writeModelReceipts(
    Map<String, ModelCallReceipt> receipts,
  ) async {
    await Directory(directoryPath).create(recursive: true);
    final temporary = File(
      '${_modelReceiptFile.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await temporary.writeAsString(
      jsonEncode(
        receipts.map((key, receipt) => MapEntry(key, receipt.toJson())),
      ),
      flush: true,
    );
    await temporary.rename(_modelReceiptFile.path);
  }

  Future<T> _withReceiptLock<T>(Future<T> Function() action) async {
    await Directory(directoryPath).create(recursive: true);
    return withJsonFileLock(_receiptLockFile, action);
  }

  Future<T> _withModelReceiptLock<T>(Future<T> Function() action) async {
    await Directory(directoryPath).create(recursive: true);
    return withJsonFileLock(_modelReceiptLockFile, action);
  }

  Future<T> _withLeaseLock<T>(Future<T> Function() action) async {
    await _ensureDirectory();
    return _fileStorage.withLock(_leaseLockPath, action);
  }

  HarnessStorageFile _checkpointFile(String threadId) => _fileStorage.file(
    '$_pathPrefix/${_safeSegment(threadId)}.checkpoint.json',
  );

  HarnessStorageFile _eventFile(String threadId) =>
      _fileStorage.file('$_pathPrefix/${_safeSegment(threadId)}.events.jsonl');

  HarnessStorageFile _eventCompactionFile(String threadId) => _fileStorage.file(
    '$_pathPrefix/${_safeSegment(threadId)}.events.compaction.json',
  );

  Future<int?> _readEventCompactionThrough(String threadId) async {
    final file = _eventCompactionFile(threadId);
    if (!await file.exists()) return null;
    final value = jsonDecode(await file.readAsString());
    if (value is! Map) return null;
    return (value['throughSequence'] as num?)?.toInt();
  }

  Future<void> _writeEventCompactionThrough(
    String threadId,
    int throughSequence,
  ) async {
    final file = _eventCompactionFile(threadId);
    await file.writeAsString(
      jsonEncode(<String, Object?>{'throughSequence': throughSequence}),
      flush: true,
    );
  }

  String get _pathPrefix => directoryPath;

  String _safeSegment(String value) {
    final segment = value.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_.-]+'), '_');
    return segment.isEmpty ? 'thread' : segment;
  }
}

bool _sameInvocation(ToolCallReceipt left, ToolCallReceipt right) =>
    left.callId == right.callId &&
    left.toolId == right.toolId &&
    left.functionName == right.functionName;

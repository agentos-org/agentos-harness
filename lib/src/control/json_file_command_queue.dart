import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../api/harness_command_codec.dart';
import '../api/harness_command.dart';
import '../api/harness_result.dart';
import '../persistence/json_file_lock.dart';
import 'command_queue.dart';
import 'harness_clock.dart';

/// A durable local-host command queue.
///
/// Use [open] so the queue is hydrated before it is handed to an Engine.
/// `takeNext` is synchronous to preserve the Engine's queue contract; it
/// schedules the updated snapshot and [flush] can be awaited during shutdown.
final class JsonFileCommandQueue
    implements
        LeasedCommandQueue,
        RetryableCommandQueue,
        DeadLetterCommandQueue,
        DeadLetterReplayQueue,
        BackoffCommandQueue,
        DraftCommandQueue {
  static const currentSchemaVersion = 1;

  final File file;
  final bool includeSecrets;
  final HarnessClock clock;
  final Map<String, List<HarnessCommand>> _queues = {};
  final Map<String, CommandReceipt> _receipts = {};
  final Map<String, CommandClaim> _claims = {};
  final Map<String, int> _deliveryAttempts = {};
  final Map<String, DateTime> _availableAt = {};
  final Map<String, List<DeadLetterRecord>> _deadLetters = {};
  Future<void> _lastWrite = Future<void>.value();

  JsonFileCommandQueue._(
    this.file, {
    required this.includeSecrets,
    required this.clock,
  });

  static Future<JsonFileCommandQueue> open(
    String filePath, {
    bool includeSecrets = false,
    HarnessClock clock = const SystemHarnessClock(),
  }) async {
    final queue = JsonFileCommandQueue._(
      File(filePath),
      includeSecrets: includeSecrets,
      clock: clock,
    );
    await queue._load();
    return queue;
  }

  @override
  Future<CommandReceipt> enqueue(HarnessCommand command) async {
    await _lastWrite;
    return _withQueueLock(() async {
      await _load();
      final previous = _receipts[command.commandId];
      if (previous != null) {
        return CommandReceipt(
          commandId: command.commandId,
          status: CommandStatus.duplicate,
          threadId: previous.threadId,
          turnId: previous.turnId,
          runId: previous.runId,
        );
      }
      if (command.commandId.trim().isEmpty || command.threadId.trim().isEmpty) {
        final receipt = CommandReceipt(
          commandId: command.commandId,
          status: CommandStatus.rejected,
          threadId: command.threadId,
          reason: 'commandId and threadId are required',
        );
        _receipts[command.commandId] = receipt;
        await _persistUnlocked();
        return receipt;
      }
      _queues
          .putIfAbsent(command.threadId, () => <HarnessCommand>[])
          .add(command);
      _deliveryAttempts[command.commandId] = 0;
      _availableAt.remove(command.commandId);
      final receipt = CommandReceipt(
        commandId: command.commandId,
        status: CommandStatus.queued,
        threadId: command.threadId,
      );
      _receipts[command.commandId] = receipt;
      await _persistUnlocked();
      return receipt;
    });
  }

  @override
  HarnessCommand? takeNext(String threadId) {
    final queue = _queues[threadId];
    if (queue == null || queue.isEmpty) return null;
    final now = clock.now;
    bool ready(HarnessCommand command) =>
        command.dispatchable &&
        (!_availableAt.containsKey(command.commandId) ||
            !_availableAt[command.commandId]!.isAfter(now));
    final index = selectNextCommandIndex(queue, eligible: ready);
    if (index == -1) return null;
    final command = queue.removeAt(index);
    _claims.remove(command.commandId);
    _deliveryAttempts.remove(command.commandId);
    _availableAt.remove(command.commandId);
    unawaited(_persist());
    return command;
  }

  @override
  List<HarnessCommand> pending(String threadId) {
    return List.unmodifiable(_queues[threadId] ?? const []);
  }

  @override
  Future<CommandClaim?> claimNext(
    String threadId, {
    required String workerId,
    required Duration leaseDuration,
    bool controlsOnly = false,
  }) async {
    if (workerId.trim().isEmpty) {
      throw ArgumentError.value(workerId, 'workerId', 'must not be empty');
    }
    if (leaseDuration <= Duration.zero) {
      throw ArgumentError.value(
        leaseDuration,
        'leaseDuration',
        'must be greater than zero',
      );
    }
    await _lastWrite;
    return _withQueueLock(() async {
      await _load();
      final queue = _queues[threadId];
      if (queue == null || queue.isEmpty) return null;
      final now = clock.now;
      for (final command in queue) {
        final existing = _claims[command.commandId];
        if (existing != null) {
          if (existing.isExpiredAt(now)) {
            _claims.remove(command.commandId);
          } else {
            continue;
          }
        }
      }
      final index = selectNextCommandIndex(
        queue,
        controlsOnly: controlsOnly,
        eligible: (command) {
          final availableAt = _availableAt[command.commandId];
          return _claims[command.commandId] == null &&
              (availableAt == null || !availableAt.isAfter(now));
        },
      );
      if (index == -1) return null;
      final command = queue[index];
      final deliveryAttempt = (_deliveryAttempts[command.commandId] ?? 0) + 1;
      _deliveryAttempts[command.commandId] = deliveryAttempt;
      final claim = CommandClaim(
        command: command,
        threadId: threadId,
        commandId: command.commandId,
        workerId: workerId,
        leaseId:
            'command-lease-${now.microsecondsSinceEpoch}-'
            '${_safeWorkerId(workerId)}',
        expiresAt: now.add(leaseDuration),
        deliveryAttempt: deliveryAttempt,
      );
      _claims[command.commandId] = claim;
      await _persistUnlocked();
      return claim;
    });
  }

  @override
  Future<bool> renewClaim(
    CommandClaim claim, {
    required Duration leaseDuration,
  }) async {
    if (leaseDuration <= Duration.zero) return false;
    await _lastWrite;
    return _withQueueLock(() async {
      await _load();
      final current = _claims[claim.commandId];
      if (current == null ||
          current.leaseId != claim.leaseId ||
          current.workerId != claim.workerId ||
          current.isExpiredAt(clock.now)) {
        return false;
      }
      _claims[claim.commandId] = CommandClaim(
        command: current.command,
        threadId: current.threadId,
        commandId: current.commandId,
        workerId: current.workerId,
        leaseId: current.leaseId,
        expiresAt: clock.now.add(leaseDuration),
        deliveryAttempt: current.deliveryAttempt,
      );
      await _persistUnlocked();
      return true;
    });
  }

  @override
  Future<void> ackClaim(CommandClaim claim) async {
    await _lastWrite;
    await _withQueueLock(() async {
      await _load();
      final current = _claims[claim.commandId];
      if (current == null ||
          current.leaseId != claim.leaseId ||
          current.workerId != claim.workerId) {
        return;
      }
      _claims.remove(claim.commandId);
      _deliveryAttempts.remove(claim.commandId);
      _availableAt.remove(claim.commandId);
      final queue = _queues[claim.threadId];
      queue?.removeWhere((command) => command.commandId == claim.commandId);
      if (queue != null && queue.isEmpty) _queues.remove(claim.threadId);
      await _persistUnlocked();
    });
  }

  @override
  Future<void> releaseClaim(CommandClaim claim, {bool requeue = true}) async {
    await _lastWrite;
    await _withQueueLock(() async {
      await _load();
      final current = _claims[claim.commandId];
      if (current?.leaseId != claim.leaseId ||
          current?.workerId != claim.workerId) {
        return;
      }
      _claims.remove(claim.commandId);
      if (!requeue) {
        final queue = _queues[claim.threadId];
        queue?.removeWhere((command) => command.commandId == claim.commandId);
        if (queue != null && queue.isEmpty) _queues.remove(claim.threadId);
        _deliveryAttempts.remove(claim.commandId);
        _availableAt.remove(claim.commandId);
      }
      await _persistUnlocked();
    });
  }

  @override
  DateTime? nextClaimExpiry(String threadId) {
    final expiries = (_queues[threadId] ?? const <HarnessCommand>[])
        .map((command) => _claims[command.commandId]?.expiresAt)
        .whereType<DateTime>()
        .toList();
    if (expiries.isEmpty) return null;
    expiries.sort();
    return expiries.first;
  }

  @override
  Future<void> retryClaim(CommandClaim claim, {required Duration delay}) async {
    await _lastWrite;
    await _withQueueLock(() async {
      await _load();
      final current = _claims[claim.commandId];
      if (current?.leaseId != claim.leaseId ||
          current?.workerId != claim.workerId) {
        return;
      }
      _claims.remove(claim.commandId);
      _availableAt[claim.commandId] = clock.now.add(delay);
      await _persistUnlocked();
    });
  }

  @override
  Future<void> deadLetter(CommandClaim claim, {required String reason}) async {
    await _lastWrite;
    await _withQueueLock(() async {
      await _load();
      final current = _claims[claim.commandId];
      if (current?.leaseId != claim.leaseId ||
          current?.workerId != claim.workerId) {
        return;
      }
      _claims.remove(claim.commandId);
      _queues[claim.threadId]?.removeWhere(
        (command) => command.commandId == claim.commandId,
      );
      _deliveryAttempts.remove(claim.commandId);
      _availableAt.remove(claim.commandId);
      _deadLetters
          .putIfAbsent(claim.threadId, () => <DeadLetterRecord>[])
          .add(
            DeadLetterRecord(
              command: claim.command,
              threadId: claim.threadId,
              commandId: claim.commandId,
              deliveryAttempt: claim.deliveryAttempt,
              reason: reason,
              failedAt: clock.now,
            ),
          );
      await _persistUnlocked();
    });
  }

  @override
  List<DeadLetterRecord> deadLetters(String threadId) =>
      List.unmodifiable(_deadLetters[threadId] ?? const []);

  @override
  Future<CommandReceipt> requeueDeadLetter(
    String threadId,
    String commandId, {
    String? newCommandId,
  }) async {
    await _lastWrite;
    return _withQueueLock(() async {
      await _load();
      final records = _deadLetters[threadId];
      final index = records?.indexWhere(
        (record) => record.commandId == commandId,
      );
      if (records == null || index == null || index < 0) {
        throw DeadLetterCommandException(
          'Unknown dead-letter command $commandId for thread $threadId',
        );
      }
      final replayId = replayCommandId(commandId, newCommandId);
      if (_receipts.containsKey(replayId)) {
        throw DeadLetterCommandException(
          'Replay command id already exists: $replayId',
        );
      }
      final command = copyHarnessCommandWithId(
        records[index].command,
        replayId,
      );
      _queues.putIfAbsent(threadId, () => <HarnessCommand>[]).add(command);
      _deliveryAttempts[replayId] = 0;
      _availableAt.remove(replayId);
      final receipt = CommandReceipt(
        commandId: replayId,
        status: CommandStatus.queued,
        threadId: threadId,
      );
      _receipts[replayId] = receipt;
      records.removeAt(index);
      if (records.isEmpty) _deadLetters.remove(threadId);
      await _persistUnlocked();
      return receipt;
    });
  }

  @override
  DateTime? nextAvailableAt(String threadId) {
    final values = (_queues[threadId] ?? const <HarnessCommand>[])
        .map((command) => _availableAt[command.commandId])
        .whereType<DateTime>()
        .toList();
    if (values.isEmpty) return null;
    values.sort();
    return values.first;
  }

  @override
  Future<bool> promoteDraft(String threadId, String turnId) async {
    await _lastWrite;
    return _withQueueLock(() async {
      await _load();
      final queue = _queues[threadId];
      if (queue == null) return false;
      final index = queue.indexWhere(
        (command) =>
            command is SubmitTurn &&
            command.turnId == turnId &&
            command.queueMode == TurnQueueMode.draft,
      );
      if (index < 0) return false;
      final command = queue[index] as SubmitTurn;
      queue[index] = command.copyWithQueueMode(TurnQueueMode.insertNext);
      await _persistUnlocked();
      return true;
    });
  }

  @override
  Future<CommandReceipt?> discardDraft(String threadId, String turnId) async {
    await _lastWrite;
    return _withQueueLock(() async {
      await _load();
      final queue = _queues[threadId];
      if (queue == null) return null;
      final index = queue.indexWhere(
        (command) =>
            command is SubmitTurn &&
            command.turnId == turnId &&
            command.queueMode == TurnQueueMode.draft,
      );
      if (index < 0) return null;
      final command = queue.removeAt(index);
      final turn = command as SubmitTurn;
      _claims.remove(command.commandId);
      _deliveryAttempts.remove(command.commandId);
      _availableAt.remove(command.commandId);
      if (queue.isEmpty) _queues.remove(threadId);
      final receipt = CommandReceipt(
        commandId: command.commandId,
        status: CommandStatus.discarded,
        threadId: threadId,
        turnId: turn.turnId,
        runId: turn.runId,
        reason: 'draft discarded',
      );
      _receipts[command.commandId] = receipt;
      await _persistUnlocked();
      return receipt;
    });
  }

  @override
  Future<bool> reorderDraft(
    String threadId,
    String turnId, {
    String? beforeTurnId,
  }) async {
    await _lastWrite;
    return _withQueueLock(() async {
      await _load();
      final queue = _queues[threadId];
      if (queue == null) return false;
      final targetIndex = queue.indexWhere(
        (command) =>
            command is SubmitTurn &&
            command.turnId == turnId &&
            command.queueMode == TurnQueueMode.draft,
      );
      if (targetIndex < 0) return false;
      final target = queue.removeAt(targetIndex);
      if (beforeTurnId == null) {
        queue.add(target);
        await _persistUnlocked();
        return true;
      }
      final beforeIndex = queue.indexWhere(
        (command) =>
            command is SubmitTurn &&
            command.turnId == beforeTurnId &&
            command.queueMode == TurnQueueMode.draft,
      );
      if (beforeIndex < 0) {
        queue.insert(
          targetIndex > queue.length ? queue.length : targetIndex,
          target,
        );
        return false;
      }
      queue.insert(beforeIndex, target);
      await _persistUnlocked();
      return true;
    });
  }

  Future<void> flush() => _lastWrite;

  Future<void> _load() async {
    _queues.clear();
    _receipts.clear();
    _claims.clear();
    _deliveryAttempts.clear();
    _availableAt.clear();
    _deadLetters.clear();
    if (!await file.exists()) return;
    final value = jsonDecode(await file.readAsString());
    if (value is! Map) throw const FormatException('Invalid command queue');
    final schemaVersion =
        (value['schemaVersion'] as num?)?.toInt() ?? currentSchemaVersion;
    if (schemaVersion > currentSchemaVersion) {
      throw FormatException(
        'Unsupported command queue schema version: $schemaVersion',
      );
    }
    final commandsValue = value['commands'];
    if (commandsValue is List) {
      for (final item in commandsValue.whereType<Map>()) {
        final command = harnessCommandFromJson(_asObjectMap(item));
        _queues
            .putIfAbsent(command.threadId, () => <HarnessCommand>[])
            .add(command);
      }
    }
    final receiptsValue = value['receipts'];
    if (receiptsValue is Map) {
      for (final entry in receiptsValue.entries) {
        if (entry.value is Map) {
          _receipts[entry.key.toString()] = CommandReceipt.fromJson(
            _asObjectMap(entry.value),
          );
        }
      }
    }
    final claimsValue = value['claims'];
    if (claimsValue is Map) {
      final byId = <String, HarnessCommand>{
        for (final command in _queues.values.expand((value) => value))
          command.commandId: command,
      };
      for (final entry in claimsValue.entries) {
        if (entry.value is! Map) continue;
        final command = byId[entry.key.toString()];
        if (command == null) continue;
        final claimJson = _asObjectMap(entry.value);
        _claims[command.commandId] = CommandClaim(
          command: command,
          threadId: command.threadId,
          commandId: command.commandId,
          workerId: claimJson['workerId'] as String? ?? '',
          leaseId: claimJson['leaseId'] as String? ?? '',
          expiresAt:
              DateTime.tryParse(claimJson['expiresAt'] as String? ?? '') ??
              DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          deliveryAttempt: (claimJson['deliveryAttempt'] as num?)?.toInt() ?? 1,
        );
      }
    }
    final attemptsValue = value['deliveryAttempts'];
    if (attemptsValue is Map) {
      for (final entry in attemptsValue.entries) {
        if (entry.value is num) {
          _deliveryAttempts[entry.key.toString()] = (entry.value as num)
              .toInt();
        }
      }
    }
    final availableValue = value['availableAt'];
    if (availableValue is Map) {
      for (final entry in availableValue.entries) {
        final parsed = DateTime.tryParse(entry.value as String? ?? '');
        if (parsed != null) _availableAt[entry.key.toString()] = parsed;
      }
    }
    final deadLettersValue = value['deadLetters'];
    if (deadLettersValue is Map) {
      for (final entry in deadLettersValue.entries) {
        if (entry.value is! List) continue;
        final records = <DeadLetterRecord>[];
        for (final item in (entry.value as List).whereType<Map>()) {
          try {
            records.add(DeadLetterRecord.fromJson(_asObjectMap(item)));
          } on FormatException {
            // Keep the queue usable if one historical DLQ entry is malformed.
          }
        }
        if (records.isNotEmpty) {
          _deadLetters[entry.key.toString()] = records;
        }
      }
    }
  }

  Map<String, Object?> _asObjectMap(Object? value) {
    if (value is Map<String, Object?>) return value;
    if (value is Map) {
      return value.map((key, value) => MapEntry(key.toString(), value));
    }
    return const {};
  }

  Future<void> _persist() {
    final operation = _lastWrite.then((_) async {
      await _withQueueLock(_persistUnlocked);
    });
    _lastWrite = operation.catchError((_) {});
    return operation;
  }

  Future<void> _persistUnlocked() async {
    await file.parent.create(recursive: true);
    final commands = _queues.values
        .expand((commands) => commands)
        .map(
          (command) =>
              harnessCommandToJson(command, includeSecrets: includeSecrets),
        )
        .toList();
    final value = <String, Object?>{
      'schemaVersion': currentSchemaVersion,
      'commands': commands,
      'receipts': _receipts.map(
        (key, receipt) => MapEntry(key, receipt.toJson()),
      ),
      'claims': _claims.map((key, claim) => MapEntry(key, claim.toJson())),
      'deliveryAttempts': _deliveryAttempts,
      'availableAt': _availableAt.map(
        (key, value) => MapEntry(key, value.toUtc().toIso8601String()),
      ),
      'deadLetters': _deadLetters.map(
        (key, value) => MapEntry(
          key,
          value
              .map((record) => record.toJson(includeSecrets: includeSecrets))
              .toList(),
        ),
      ),
    };
    final temporary = File(
      '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await temporary.writeAsString(jsonEncode(value), flush: true);
    await temporary.rename(file.path);
  }

  Future<T> _withQueueLock<T>(Future<T> Function() action) async {
    await file.parent.create(recursive: true);
    final lockFile = File('${file.path}.lock');
    return withJsonFileLock(lockFile, action);
  }

  String _safeWorkerId(String value) =>
      value.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_.-]+'), '_');
}

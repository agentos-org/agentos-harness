import '../api/harness_command.dart';
import '../api/harness_command_codec.dart';
import '../api/harness_result.dart';
import 'harness_clock.dart';

/// Delivery policy for failures that happen before a command is acknowledged.
/// The command remains durable while waiting for the next attempt.
final class CommandDeliveryPolicy {
  final int maxAttempts;
  final Duration initialBackoff;
  final Duration maxBackoff;

  const CommandDeliveryPolicy({
    this.maxAttempts = 3,
    this.initialBackoff = Duration.zero,
    this.maxBackoff = const Duration(minutes: 1),
  });

  List<String> validate() {
    final errors = <String>[];
    if (maxAttempts <= 0) errors.add('maxAttempts must be greater than zero');
    if (initialBackoff < Duration.zero) {
      errors.add('initialBackoff must not be negative');
    }
    if (maxBackoff < Duration.zero) {
      errors.add('maxBackoff must not be negative');
    }
    if (maxBackoff < initialBackoff) {
      errors.add('maxBackoff must not be less than initialBackoff');
    }
    return errors;
  }

  Duration backoffFor(int attempt) {
    if (initialBackoff <= Duration.zero || attempt <= 0) {
      return Duration.zero;
    }
    var delay = initialBackoff;
    for (var index = 1; index < attempt; index++) {
      final next = delay.inMicroseconds > maxBackoff.inMicroseconds ~/ 2
          ? maxBackoff
          : Duration(microseconds: delay.inMicroseconds * 2);
      delay = next > maxBackoff ? maxBackoff : next;
    }
    return delay > maxBackoff ? maxBackoff : delay;
  }
}

abstract interface class CommandQueue {
  Future<CommandReceipt> enqueue(HarnessCommand command);

  HarnessCommand? takeNext(String threadId);

  List<HarnessCommand> pending(String threadId);
}

/// Optional recovery index for durable queues spanning multiple Threads.
abstract interface class PendingCommandThreads {
  Set<String> pendingThreadIds();
}

/// A command claimed by one worker for a bounded period. The command remains
/// durable until [LeasedCommandQueue.ackClaim] succeeds, so a crashed worker does
/// not silently lose work.
final class CommandClaim {
  final HarnessCommand command;
  final String threadId;
  final String commandId;
  final String workerId;
  final String leaseId;
  final DateTime expiresAt;
  final int deliveryAttempt;

  const CommandClaim({
    required this.command,
    required this.threadId,
    required this.commandId,
    required this.workerId,
    required this.leaseId,
    required this.expiresAt,
    this.deliveryAttempt = 1,
  });

  bool get isExpired => isExpiredAt(DateTime.now().toUtc());

  bool isExpiredAt(DateTime now) => !expiresAt.isAfter(now.toUtc());

  Map<String, Object?> toJson() => <String, Object?>{
    'threadId': threadId,
    'commandId': commandId,
    'workerId': workerId,
    'leaseId': leaseId,
    'expiresAt': expiresAt.toUtc().toIso8601String(),
    'deliveryAttempt': deliveryAttempt,
  };
}

/// Optional queue port used by the Engine to persist a delayed retry.
abstract interface class RetryableCommandQueue {
  Future<void> retryClaim(CommandClaim claim, {required Duration delay});
}

/// Optional queue port used to retain poison commands for operator review.
abstract interface class DeadLetterCommandQueue {
  Future<void> deadLetter(CommandClaim claim, {required String reason});

  List<DeadLetterRecord> deadLetters(String threadId);
}

/// Optional operator-safe replay port for a retained dead-letter command.
/// Replays always receive a new command id so the original failed delivery
/// remains auditable and cannot be confused with the new attempt.
abstract interface class DeadLetterReplayQueue {
  Future<CommandReceipt> requeueDeadLetter(
    String threadId,
    String commandId, {
    String? newCommandId,
  });
}

final class DeadLetterCommandException implements Exception {
  final String message;

  const DeadLetterCommandException(this.message);

  @override
  String toString() => message;
}

/// Optional queue port exposing the next delayed delivery time to the Engine.
abstract interface class BackoffCommandQueue {
  DateTime? nextAvailableAt(String threadId);
}

/// Optional queue port for user-facing draft management.
///
/// A queue that does not implement this port can still accept ordinary
/// commands, but the Harness cannot safely promote, discard, or reorder its
/// durable drafts.
abstract interface class DraftCommandQueue {
  Future<bool> promoteDraft(String threadId, String turnId);

  Future<CommandReceipt?> discardDraft(String threadId, String turnId);

  Future<bool> reorderDraft(
    String threadId,
    String turnId, {
    String? beforeTurnId,
  });
}

final class DeadLetterRecord {
  final HarnessCommand command;
  final String threadId;
  final String commandId;
  final int deliveryAttempt;
  final String reason;
  final DateTime failedAt;

  const DeadLetterRecord({
    required this.command,
    required this.threadId,
    required this.commandId,
    required this.deliveryAttempt,
    required this.reason,
    required this.failedAt,
  });

  Map<String, Object?> toJson({
    bool includeSecrets = false,
  }) => <String, Object?>{
    'threadId': threadId,
    'commandId': commandId,
    'deliveryAttempt': deliveryAttempt,
    'reason': reason,
    'failedAt': failedAt.toUtc().toIso8601String(),
    'command': harnessCommandToJson(command, includeSecrets: includeSecrets),
  };

  factory DeadLetterRecord.fromJson(Map<String, Object?> json) {
    final commandValue = json['command'];
    if (commandValue is! Map) {
      throw const FormatException('Invalid dead-letter command');
    }
    return DeadLetterRecord(
      command: harnessCommandFromJson(
        commandValue.map((key, value) => MapEntry(key.toString(), value)),
      ),
      threadId: json['threadId'] as String? ?? '',
      commandId: json['commandId'] as String? ?? '',
      deliveryAttempt: (json['deliveryAttempt'] as num?)?.toInt() ?? 1,
      reason: json['reason'] as String? ?? 'unknown',
      failedAt:
          DateTime.tryParse(json['failedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }
}

abstract interface class LeasedCommandQueue implements CommandQueue {
  Future<CommandClaim?> claimNext(
    String threadId, {
    required String workerId,
    required Duration leaseDuration,
    bool controlsOnly = false,
  });

  Future<bool> renewClaim(
    CommandClaim claim, {
    required Duration leaseDuration,
  });

  Future<void> ackClaim(CommandClaim claim);

  Future<void> releaseClaim(CommandClaim claim, {bool requeue = true});

  /// Earliest time at which a currently claimed command may be reclaimed.
  DateTime? nextClaimExpiry(String threadId);
}

/// A deterministic process-local queue for embedding and tests.
/// Use [JsonFileCommandQueue] when queued work must survive a restart.
final class InMemoryCommandQueue
    implements
        LeasedCommandQueue,
        RetryableCommandQueue,
        DeadLetterCommandQueue,
        DeadLetterReplayQueue,
        BackoffCommandQueue,
        DraftCommandQueue {
  final HarnessClock clock;
  final Map<String, List<HarnessCommand>> _queues = {};
  final Map<String, CommandReceipt> _receipts = {};
  final Map<String, CommandClaim> _claims = {};
  final Map<String, int> _deliveryAttempts = {};
  final Map<String, DateTime> _availableAt = {};
  final Map<String, List<DeadLetterRecord>> _deadLetters = {};
  var _claimCounter = 0;

  InMemoryCommandQueue({this.clock = const SystemHarnessClock()});

  @override
  Future<CommandReceipt> enqueue(HarnessCommand command) async {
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
      return receipt;
    }

    final queue = _queues.putIfAbsent(command.threadId, () => []);
    queue.add(command);
    _deliveryAttempts[command.commandId] = 0;
    _availableAt.remove(command.commandId);
    final receipt = CommandReceipt(
      commandId: command.commandId,
      status: CommandStatus.queued,
      threadId: command.threadId,
    );
    _receipts[command.commandId] = receipt;
    return receipt;
  }

  @override
  HarnessCommand? takeNext(String threadId) {
    final queue = _queues[threadId];
    if (queue == null || queue.isEmpty) {
      return null;
    }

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
    _claimCounter++;
    final claim = CommandClaim(
      command: command,
      threadId: threadId,
      commandId: command.commandId,
      workerId: workerId,
      leaseId: 'command-lease-$_claimCounter',
      expiresAt: now.add(leaseDuration),
      deliveryAttempt: deliveryAttempt,
    );
    _claims[command.commandId] = claim;
    return claim;
  }

  @override
  Future<bool> renewClaim(
    CommandClaim claim, {
    required Duration leaseDuration,
  }) async {
    final current = _claims[claim.commandId];
    if (leaseDuration <= Duration.zero ||
        current == null ||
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
    return true;
  }

  @override
  Future<void> ackClaim(CommandClaim claim) async {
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
  }

  @override
  Future<void> releaseClaim(CommandClaim claim, {bool requeue = true}) async {
    final current = _claims[claim.commandId];
    if (current?.leaseId == claim.leaseId &&
        current?.workerId == claim.workerId) {
      _claims.remove(claim.commandId);
      if (!requeue) {
        final queue = _queues[claim.threadId];
        queue?.removeWhere((command) => command.commandId == claim.commandId);
        _deliveryAttempts.remove(claim.commandId);
        _availableAt.remove(claim.commandId);
      }
    }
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
    final current = _claims[claim.commandId];
    if (current?.leaseId != claim.leaseId ||
        current?.workerId != claim.workerId) {
      return;
    }
    _claims.remove(claim.commandId);
    _availableAt[claim.commandId] = clock.now.add(delay);
  }

  @override
  Future<void> deadLetter(CommandClaim claim, {required String reason}) async {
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
    final command = copyHarnessCommandWithId(records[index].command, replayId);
    final receipt = await enqueue(command);
    if (receipt.status == CommandStatus.duplicate) {
      throw DeadLetterCommandException(
        'Replay command id already exists: $replayId',
      );
    }
    records.removeAt(index);
    if (records.isEmpty) _deadLetters.remove(threadId);
    return receipt;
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
    return true;
  }

  @override
  Future<CommandReceipt?> discardDraft(String threadId, String turnId) async {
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
    return receipt;
  }

  @override
  Future<bool> reorderDraft(
    String threadId,
    String turnId, {
    String? beforeTurnId,
  }) async {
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
    return true;
  }
}

int selectNextCommandIndex(
  List<HarnessCommand> queue, {
  required bool Function(HarnessCommand) eligible,
  bool controlsOnly = false,
}) {
  var selectedIndex = -1;
  var selectedPriority = -1 << 30;
  for (var index = 0; index < queue.length; index++) {
    final command = queue[index];
    if (!command.dispatchable ||
        (controlsOnly && command.priority != CommandPriority.control) ||
        !eligible(command)) {
      continue;
    }
    if (selectedIndex == -1 || command.dispatchPriority > selectedPriority) {
      selectedIndex = index;
      selectedPriority = command.dispatchPriority;
    }
  }
  return selectedIndex;
}

String replayCommandId(String commandId, String? requested) {
  final value = requested?.trim();
  if (value != null && value.isNotEmpty) return value;
  return '$commandId:replay:${DateTime.now().microsecondsSinceEpoch}';
}

HarnessCommand copyHarnessCommandWithId(
  HarnessCommand command,
  String commandId,
) {
  final json = harnessCommandToJson(command, includeSecrets: true);
  json['commandId'] = commandId;
  return harnessCommandFromJson(json);
}

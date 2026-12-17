import 'dart:async';

import '../events/harness_event.dart';
import '../tools/tool_policy.dart';

final class HarnessAuditRecord {
  final DateTime timestamp;
  final String action;
  final String? threadId;
  final String? turnId;
  final String? runId;
  final String? commandId;
  final String? actorId;
  final HarnessEventType? eventType;
  final String? decision;
  final ToolRiskLevel? riskLevel;
  final ToolApprovalMode? approvalMode;
  final Map<String, Object?> metadata;

  HarnessAuditRecord({
    required this.action,
    DateTime? timestamp,
    this.threadId,
    this.turnId,
    this.runId,
    this.commandId,
    this.actorId,
    this.eventType,
    this.decision,
    this.riskLevel,
    this.approvalMode,
    Map<String, Object?> metadata = const {},
  }) : timestamp = timestamp ?? DateTime.now().toUtc(),
       metadata = Map.unmodifiable(metadata);

  Map<String, Object?> toJson() => <String, Object?>{
    'timestamp': timestamp.toUtc().toIso8601String(),
    'action': action,
    'threadId': threadId,
    'turnId': turnId,
    'runId': runId,
    'commandId': commandId,
    'actorId': actorId,
    'eventType': eventType?.wireName,
    'decision': decision,
    'riskLevel': riskLevel?.wireName,
    'approvalMode': approvalMode?.wireName,
    'metadata': metadata,
  };
}

abstract interface class HarnessAuditSink {
  FutureOr<void> record(HarnessAuditRecord record);
}

final class NoopHarnessAuditSink implements HarnessAuditSink {
  const NoopHarnessAuditSink();

  @override
  void record(HarnessAuditRecord record) {}
}

final class InMemoryHarnessAuditSink implements HarnessAuditSink {
  final List<HarnessAuditRecord> records = [];

  @override
  void record(HarnessAuditRecord record) => records.add(record);
}

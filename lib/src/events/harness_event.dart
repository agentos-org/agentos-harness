enum EventLifecycle { started, delta, completed, failed, info }

enum HarnessEventType {
  commandAccepted,
  commandQueued,
  commandRejected,
  commandDeadLettered,
  commandReplayed,
  runStarted,
  runPaused,
  runResumed,
  runCancelled,
  runCompleted,
  runVerification,
  decisionRecorded,
  runFailed,
  planStarted,
  planUpdated,
  planCompleted,
  planRevised,
  planCritiqueStarted,
  planCritiqued,
  planReplanning,
  turnStarted,
  turnPaused,
  turnResumed,
  turnCancelled,
  turnSuperseded,
  turnForked,
  turnDrafted,
  turnPromoted,
  turnSteered,
  turnDiscarded,
  turnReordered,
  stepStarted,
  stepAttempt,
  stepCompleted,
  stepFailed,
  agentMessage,
  agentChunk,
  agentFunctionCall,
  agentDone,
  agentError,
  modelRetry,
  modelRequestTiming,
  modelFailure,
  modelFailover,
  modelActionRequired,
  toolStarted,
  toolData,
  toolCompleted,
  toolFailed,
  toolCancelled,
  toolAuthorizationDecided,
  toolNoProgress,
  modelReceiptReconciliationRequired,
  toolReceiptReconciliationRequired,
  modelReceiptReconciled,
  toolReceiptReconciled,
  contextSelected,
  contextCompacted,
  contextExternalized,
  contextRetrieved,
  contextBudgetExceeded,
  skillResolutionStarted,
  skillSelected,
  skillLoaded,
  skillActivated,
  skillResolutionFailed,
  approvalRequired,
  approvalResolved,
  humanInputRequired,
  humanInputResolved,
  configUpdated,
  toolPolicyUpdated,
  configResolved,
  configBound,
  modelSelected,
  modelRebound,
  complexityClassified,
  runAdmissionWaiting,
  runAdmissionAcquired,
  runContractDriftDetected,
  runOwnershipAcquired,
  runOwnershipLost,
}

extension HarnessEventTypeWireName on HarnessEventType {
  String get wireName => switch (this) {
    HarnessEventType.commandAccepted => 'command.accepted',
    HarnessEventType.commandQueued => 'command.queued',
    HarnessEventType.commandRejected => 'command.rejected',
    HarnessEventType.commandDeadLettered => 'command.dead_lettered',
    HarnessEventType.commandReplayed => 'command.replayed',
    HarnessEventType.runStarted => 'run.started',
    HarnessEventType.runPaused => 'run.paused',
    HarnessEventType.runResumed => 'run.resumed',
    HarnessEventType.runCancelled => 'run.cancelled',
    HarnessEventType.runCompleted => 'run.completed',
    HarnessEventType.runVerification => 'run.verification',
    HarnessEventType.decisionRecorded => 'decision.recorded',
    HarnessEventType.runFailed => 'run.failed',
    HarnessEventType.planStarted => 'plan.started',
    HarnessEventType.planUpdated => 'plan.updated',
    HarnessEventType.planCompleted => 'plan.completed',
    HarnessEventType.planRevised => 'plan.revised',
    HarnessEventType.planCritiqueStarted => 'plan.critique_started',
    HarnessEventType.planCritiqued => 'plan.critiqued',
    HarnessEventType.planReplanning => 'plan.replanning',
    HarnessEventType.turnStarted => 'turn.started',
    HarnessEventType.turnPaused => 'turn.paused',
    HarnessEventType.turnResumed => 'turn.resumed',
    HarnessEventType.turnCancelled => 'turn.cancelled',
    HarnessEventType.turnSuperseded => 'turn.superseded',
    HarnessEventType.turnForked => 'turn.forked',
    HarnessEventType.turnDrafted => 'turn.drafted',
    HarnessEventType.turnPromoted => 'turn.promoted',
    HarnessEventType.turnSteered => 'turn.steered',
    HarnessEventType.turnDiscarded => 'turn.discarded',
    HarnessEventType.turnReordered => 'turn.reordered',
    HarnessEventType.stepStarted => 'step.started',
    HarnessEventType.stepAttempt => 'step.attempt',
    HarnessEventType.stepCompleted => 'step.completed',
    HarnessEventType.stepFailed => 'step.failed',
    HarnessEventType.agentMessage => 'agent.message',
    HarnessEventType.agentChunk => 'agent.chunk',
    HarnessEventType.agentFunctionCall => 'agent.function_call',
    HarnessEventType.agentDone => 'agent.done',
    HarnessEventType.agentError => 'agent.error',
    HarnessEventType.modelRetry => 'model.retry',
    HarnessEventType.modelRequestTiming => 'model.request_timing',
    HarnessEventType.modelFailure => 'model.failure',
    HarnessEventType.modelFailover => 'model.failover',
    HarnessEventType.modelActionRequired => 'model.action_required',
    HarnessEventType.toolStarted => 'tool.started',
    HarnessEventType.toolData => 'tool.data',
    HarnessEventType.toolCompleted => 'tool.completed',
    HarnessEventType.toolFailed => 'tool.failed',
    HarnessEventType.toolCancelled => 'tool.cancelled',
    HarnessEventType.toolAuthorizationDecided => 'tool.authorization_decided',
    HarnessEventType.toolNoProgress => 'tool.no_progress',
    HarnessEventType.modelReceiptReconciliationRequired =>
      'model.receipt_reconciliation_required',
    HarnessEventType.toolReceiptReconciliationRequired =>
      'tool.receipt_reconciliation_required',
    HarnessEventType.modelReceiptReconciled => 'model.receipt_reconciled',
    HarnessEventType.toolReceiptReconciled => 'tool.receipt_reconciled',
    HarnessEventType.contextSelected => 'context.selected',
    HarnessEventType.contextCompacted => 'context.compacted',
    HarnessEventType.contextExternalized => 'context.externalized',
    HarnessEventType.contextRetrieved => 'context.retrieved',
    HarnessEventType.contextBudgetExceeded => 'context.budget_exceeded',
    HarnessEventType.skillResolutionStarted => 'skill.resolution_started',
    HarnessEventType.skillSelected => 'skill.selected',
    HarnessEventType.skillLoaded => 'skill.loaded',
    HarnessEventType.skillActivated => 'skill.activated',
    HarnessEventType.skillResolutionFailed => 'skill.resolution_failed',
    HarnessEventType.approvalRequired => 'approval.required',
    HarnessEventType.approvalResolved => 'approval.resolved',
    HarnessEventType.humanInputRequired => 'human_input.required',
    HarnessEventType.humanInputResolved => 'human_input.resolved',
    HarnessEventType.configUpdated => 'config.updated',
    HarnessEventType.toolPolicyUpdated => 'tool_policy.updated',
    HarnessEventType.configResolved => 'config.resolved',
    HarnessEventType.configBound => 'config.bound',
    HarnessEventType.modelSelected => 'model.selected',
    HarnessEventType.modelRebound => 'run.model_rebound',
    HarnessEventType.complexityClassified => 'run.complexity_classified',
    HarnessEventType.runAdmissionWaiting => 'run.admission_waiting',
    HarnessEventType.runAdmissionAcquired => 'run.admission_acquired',
    HarnessEventType.runContractDriftDetected => 'run.contract_drift_detected',
    HarnessEventType.runOwnershipAcquired => 'run.ownership_acquired',
    HarnessEventType.runOwnershipLost => 'run.ownership_lost',
  };
}

final class HarnessEvent {
  static const currentSchemaVersion = 1;

  final String eventId;
  final int schemaVersion;
  final String threadId;
  final String? turnId;
  final String? runId;
  final String? stepId;
  final String? callId;
  final int sequence;
  final DateTime timestamp;
  final HarnessEventType type;
  final EventLifecycle lifecycle;
  final Map<String, Object?> payload;

  HarnessEvent({
    required this.eventId,
    this.schemaVersion = currentSchemaVersion,
    required this.threadId,
    required this.sequence,
    required this.timestamp,
    required this.type,
    required this.lifecycle,
    Map<String, Object?> payload = const {},
    this.turnId,
    this.runId,
    this.stepId,
    this.callId,
  }) : payload = Map.unmodifiable(payload);

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'schemaVersion': schemaVersion,
      'eventId': eventId,
      'threadId': threadId,
      'turnId': turnId,
      'runId': runId,
      'stepId': stepId,
      'callId': callId,
      'sequence': sequence,
      'timestamp': timestamp.toUtc().toIso8601String(),
      'type': type.wireName,
      'lifecycle': lifecycle.name,
      'payload': payload,
    };
  }

  factory HarnessEvent.fromJson(
    Map<String, Object?> json, {
    bool strict = false,
  }) {
    final schemaVersion =
        (json['schemaVersion'] as num?)?.toInt() ?? currentSchemaVersion;
    if (schemaVersion > currentSchemaVersion) {
      throw FormatException(
        'Unsupported Harness event schema version: $schemaVersion',
      );
    }
    final typeName = json['type'];
    final lifecycleName = json['lifecycle'];
    final type = _eventType(typeName);
    final lifecycle = _eventLifecycle(lifecycleName);
    final eventId = json['eventId'] as String?;
    final threadId = json['threadId'] as String?;
    final timestamp = DateTime.tryParse(json['timestamp'] as String? ?? '');
    final sequence = (json['sequence'] as num?)?.toInt();
    if (strict) {
      if (json['schemaVersion'] is! num) {
        throw const FormatException('Harness event requires schemaVersion');
      }
      if (eventId == null || eventId.trim().isEmpty) {
        throw const FormatException('Harness event requires eventId');
      }
      if (threadId == null || threadId.trim().isEmpty) {
        throw const FormatException('Harness event requires threadId');
      }
      if (sequence == null || sequence < 0) {
        throw const FormatException('Harness event requires a valid sequence');
      }
      if (timestamp == null) {
        throw const FormatException('Harness event requires a valid timestamp');
      }
      if (type == null) {
        throw FormatException('Unknown Harness event type: $typeName');
      }
      if (lifecycle == null) {
        throw FormatException(
          'Unknown Harness event lifecycle: $lifecycleName',
        );
      }
      if (json['payload'] == null && json['data'] == null) {
        throw const FormatException('Harness event requires a payload object');
      }
      if (json['payload'] != null &&
          json['payload'] is! Map &&
          json['data'] is! Map) {
        throw const FormatException('Harness event payload must be an object');
      }
    }
    return HarnessEvent(
      eventId: eventId ?? 'restored-event',
      schemaVersion: currentSchemaVersion,
      threadId: threadId ?? 'restored-thread',
      turnId: json['turnId'] as String?,
      runId: json['runId'] as String?,
      stepId: json['stepId'] as String?,
      callId: json['callId'] as String?,
      sequence: sequence ?? 0,
      timestamp:
          timestamp ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      type: type ?? HarnessEventType.agentError,
      lifecycle: lifecycle ?? EventLifecycle.info,
      payload: _asObjectMap(json['payload'] ?? json['data']),
    );
  }
}

HarnessEventType? _eventType(Object? name) {
  for (final value in HarnessEventType.values) {
    if (value.wireName == name || value.name == name) return value;
  }
  return null;
}

EventLifecycle? _eventLifecycle(Object? name) {
  for (final value in EventLifecycle.values) {
    if (value.name == name) return value;
  }
  return null;
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

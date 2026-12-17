import '../control/approval.dart';
import '../control/verification.dart';
import '../core/status.dart';
import '../agent/model_capabilities.dart';
import '../agent/model_selection.dart';
import '../events/harness_event.dart';
import '../skills/skill_coordinator.dart';

enum CommandStatus { accepted, queued, rejected, duplicate, discarded }

final class CommandReceipt {
  final String commandId;
  final CommandStatus status;
  final String? threadId;
  final String? turnId;
  final String? runId;
  final String? reason;

  const CommandReceipt({
    required this.commandId,
    required this.status,
    this.threadId,
    this.turnId,
    this.runId,
    this.reason,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'commandId': commandId,
    'status': status.name,
    'threadId': threadId,
    'turnId': turnId,
    'runId': runId,
    'reason': reason,
  };

  factory CommandReceipt.fromJson(Map<String, Object?> json) {
    final statusName = json['status'] as String?;
    return CommandReceipt(
      commandId: json['commandId'] as String? ?? '',
      status: CommandStatus.values.firstWhere(
        (value) => value.name == statusName,
        orElse: () => CommandStatus.rejected,
      ),
      threadId: json['threadId'] as String?,
      turnId: json['turnId'] as String?,
      runId: json['runId'] as String?,
      reason: json['reason'] as String?,
    );
  }
}

/// Durable, provider-neutral operational summary for one Run.
///
/// This is intentionally a summary rather than a second event journal. It is
/// safe to persist in a checkpoint and cheap to query after a process restart;
/// detailed diagnostics remain in Harness events, receipts, and host metrics.
final class HarnessRunSummary {
  static const currentSchemaVersion = 1;

  final String runId;
  final String? threadId;
  final String? turnId;
  final String? modelId;
  final RunStatus status;
  final DateTime? createdAt;
  final DateTime? startedAt;
  final DateTime? completedAt;
  final DateTime? lastActivityAt;

  /// Completed execution segments. Add time since [executionActiveSince] while active.
  final int? executionDurationMs;
  final DateTime? executionActiveSince;
  final int turnCount;
  final int planRevisionCount;
  final int stepCount;
  final int completedStepCount;
  final int failedStepCount;
  final int skippedStepCount;
  final int modelCalls;
  final int? modelInputTokens;
  final int? modelOutputTokens;
  final int? modelTotalTokens;
  final int toolCalls;
  final int toolCompleted;
  final int toolFailed;
  final int toolCancelled;
  final bool hasDesktopPanelActions;
  final int admissionWaitAttempts;
  final Duration admissionWaitDuration;
  final String? contractFingerprint;
  final String? errorCode;
  final bool autoResumePending;
  final int segmentIndex;
  final String? continuationReason;
  final HarnessApprovalRequest? pendingApproval;
  final Map<String, Object?>? pendingHumanInput;

  const HarnessRunSummary({
    required this.runId,
    this.threadId,
    this.turnId,
    this.modelId,
    required this.status,
    this.createdAt,
    this.startedAt,
    this.completedAt,
    this.lastActivityAt,
    this.executionDurationMs,
    this.executionActiveSince,
    this.turnCount = 0,
    this.planRevisionCount = 0,
    this.stepCount = 0,
    this.completedStepCount = 0,
    this.failedStepCount = 0,
    this.skippedStepCount = 0,
    this.modelCalls = 0,
    this.modelInputTokens,
    this.modelOutputTokens,
    this.modelTotalTokens,
    this.toolCalls = 0,
    this.toolCompleted = 0,
    this.toolFailed = 0,
    this.toolCancelled = 0,
    this.hasDesktopPanelActions = false,
    this.admissionWaitAttempts = 0,
    this.admissionWaitDuration = Duration.zero,
    this.contractFingerprint,
    this.errorCode,
    this.autoResumePending = false,
    this.segmentIndex = 1,
    this.continuationReason,
    this.pendingApproval,
    this.pendingHumanInput,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': currentSchemaVersion,
    'runId': runId,
    'threadId': threadId,
    'turnId': turnId,
    if (modelId != null) 'modelId': modelId,
    'status': status.name,
    'createdAt': createdAt?.toUtc().toIso8601String(),
    'startedAt': startedAt?.toUtc().toIso8601String(),
    'completedAt': completedAt?.toUtc().toIso8601String(),
    'lastActivityAt': lastActivityAt?.toUtc().toIso8601String(),
    'executionDurationMs': executionDurationMs,
    'executionActiveSince': executionActiveSince?.toUtc().toIso8601String(),
    'turnCount': turnCount,
    'planRevisionCount': planRevisionCount,
    'stepCount': stepCount,
    'completedStepCount': completedStepCount,
    'failedStepCount': failedStepCount,
    'skippedStepCount': skippedStepCount,
    'modelCalls': modelCalls,
    'modelInputTokens': modelInputTokens,
    'modelOutputTokens': modelOutputTokens,
    'modelTotalTokens': modelTotalTokens,
    'toolCalls': toolCalls,
    'toolCompleted': toolCompleted,
    'toolFailed': toolFailed,
    'toolCancelled': toolCancelled,
    if (hasDesktopPanelActions) 'hasDesktopPanelActions': true,
    'admissionWaitAttempts': admissionWaitAttempts,
    'admissionWaitDurationMs': admissionWaitDuration.inMilliseconds,
    'contractFingerprint': contractFingerprint,
    'errorCode': errorCode,
    'autoResumePending': autoResumePending,
    'segmentIndex': segmentIndex,
    'continuationReason': continuationReason,
    'pendingApproval': pendingApproval?.toJson(),
    'pendingHumanInput': pendingHumanInput,
  };

  factory HarnessRunSummary.fromJson(Map<String, Object?> json) {
    final version = (json['schemaVersion'] as num?)?.toInt() ?? 1;
    if (version > currentSchemaVersion) {
      throw FormatException(
        'Unsupported Harness run summary version: $version',
      );
    }
    RunStatus parseStatus() => RunStatus.values.firstWhere(
      (value) => value.name == json['status'],
      orElse: () => RunStatus.failed,
    );
    DateTime? date(String key) => DateTime.tryParse(json[key] as String? ?? '');
    int nonNegativeInt(String key) {
      final value = (json[key] as num?)?.toInt() ?? 0;
      return value < 0 ? 0 : value;
    }

    return HarnessRunSummary(
      runId: json['runId'] as String? ?? 'restored-run',
      threadId: json['threadId'] as String?,
      turnId: json['turnId'] as String?,
      modelId: json['modelId'] as String?,
      status: parseStatus(),
      createdAt: date('createdAt'),
      startedAt: date('startedAt'),
      completedAt: date('completedAt'),
      lastActivityAt: date('lastActivityAt'),
      executionDurationMs: json['executionDurationMs'] == null
          ? null
          : nonNegativeInt('executionDurationMs'),
      executionActiveSince: date('executionActiveSince'),
      turnCount: nonNegativeInt('turnCount'),
      planRevisionCount: nonNegativeInt('planRevisionCount'),
      stepCount: nonNegativeInt('stepCount'),
      completedStepCount: nonNegativeInt('completedStepCount'),
      failedStepCount: nonNegativeInt('failedStepCount'),
      skippedStepCount: nonNegativeInt('skippedStepCount'),
      modelCalls: nonNegativeInt('modelCalls'),
      modelInputTokens: (json['modelInputTokens'] as num?)?.toInt(),
      modelOutputTokens: (json['modelOutputTokens'] as num?)?.toInt(),
      modelTotalTokens: (json['modelTotalTokens'] as num?)?.toInt(),
      toolCalls: nonNegativeInt('toolCalls'),
      toolCompleted: nonNegativeInt('toolCompleted'),
      toolFailed: nonNegativeInt('toolFailed'),
      toolCancelled: nonNegativeInt('toolCancelled'),
      hasDesktopPanelActions: json['hasDesktopPanelActions'] == true,
      admissionWaitAttempts: nonNegativeInt('admissionWaitAttempts'),
      admissionWaitDuration: Duration(
        milliseconds: nonNegativeInt('admissionWaitDurationMs'),
      ),
      contractFingerprint: json['contractFingerprint'] as String?,
      errorCode: json['errorCode'] as String?,
      autoResumePending: json['autoResumePending'] as bool? ?? false,
      segmentIndex: nonNegativeInt('segmentIndex'),
      continuationReason: json['continuationReason'] as String?,
      pendingHumanInput: json['pendingHumanInput'] is Map
          ? Map<String, Object?>.from(json['pendingHumanInput'] as Map)
          : null,
      pendingApproval: json['pendingApproval'] is Map
          ? HarnessApprovalRequest.fromJson(
              (json['pendingApproval'] as Map).map(
                (key, value) => MapEntry(key.toString(), value),
              ),
            )
          : null,
    );
  }
}

final class HarnessError {
  final String code;
  final String message;
  final String? source;
  final bool retryable;
  final Map<String, Object?> details;

  HarnessError({
    required this.code,
    required this.message,
    this.source,
    this.retryable = false,
    Map<String, Object?> details = const {},
  }) : details = Map.unmodifiable(details);

  Map<String, Object?> toJson() => <String, Object?>{
    'code': code,
    'message': message,
    'source': source,
    'retryable': retryable,
    'details': details,
  };

  factory HarnessError.fromJson(Map<String, Object?> json) {
    final detailsValue = json['details'];
    return HarnessError(
      code: json['code'] as String? ?? 'unknown_error',
      message: json['message'] as String? ?? 'Unknown Harness error',
      source: json['source'] as String?,
      retryable: json['retryable'] as bool? ?? false,
      details: detailsValue is Map
          ? detailsValue.map((key, value) => MapEntry(key.toString(), value))
          : const {},
    );
  }
}

final class StepResult {
  final String stepId;
  final StepStatus status;
  final String? output;

  /// Structured JSON data produced by a tool or verification step.
  final Object? data;
  final HarnessError? error;

  const StepResult({
    required this.stepId,
    required this.status,
    this.output,
    this.data,
    this.error,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'stepId': stepId,
    'status': status.name,
    'output': output,
    'data': data,
    'error': error?.toJson(),
  };

  factory StepResult.fromJson(Map<String, Object?> json) {
    final errorValue = json['error'];
    return StepResult(
      stepId: json['stepId'] as String? ?? 'restored-step',
      status: StepStatus.values.firstWhere(
        (value) => value.name == json['status'],
        orElse: () => StepStatus.pending,
      ),
      output: json['output'] as String?,
      data: json['data'],
      error: errorValue is Map
          ? HarnessError.fromJson(
              errorValue.map((key, value) => MapEntry(key.toString(), value)),
            )
          : null,
    );
  }
}

final class ToolCallRecord {
  final String callId;
  final String toolId;
  final String functionName;
  final String status;
  final DateTime startedAt;
  final DateTime? completedAt;

  /// Stable key used to fence retries and recovery replays.
  final String? idempotencyKey;

  /// Durable receipt state when the configured tool boundary provides one.
  final String? receiptStatus;

  /// `unknown` means the remote call may have been accepted and cannot be
  /// generically rolled back by the Harness.
  final String? sideEffectStatus;
  final HarnessError? error;

  const ToolCallRecord({
    required this.callId,
    required this.toolId,
    required this.functionName,
    required this.status,
    required this.startedAt,
    this.completedAt,
    this.idempotencyKey,
    this.receiptStatus,
    this.sideEffectStatus,
    this.error,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'callId': callId,
    'toolId': toolId,
    'functionName': functionName,
    'status': status,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'completedAt': completedAt?.toUtc().toIso8601String(),
    if (idempotencyKey != null) 'idempotencyKey': idempotencyKey,
    if (receiptStatus != null) 'receiptStatus': receiptStatus,
    if (sideEffectStatus != null) 'sideEffectStatus': sideEffectStatus,
    'error': error?.toJson(),
  };

  factory ToolCallRecord.fromJson(Map<String, Object?> json) {
    final errorValue = json['error'];
    return ToolCallRecord(
      callId: json['callId'] as String? ?? 'unknown-call',
      toolId: json['toolId'] as String? ?? 'unknown-tool',
      functionName: json['functionName'] as String? ?? 'unknown-function',
      status: json['status'] as String? ?? 'unknown',
      startedAt:
          DateTime.tryParse(json['startedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      completedAt: DateTime.tryParse(json['completedAt'] as String? ?? ''),
      idempotencyKey: json['idempotencyKey'] as String?,
      receiptStatus: json['receiptStatus'] as String?,
      sideEffectStatus: json['sideEffectStatus'] as String?,
      error: errorValue is Map
          ? HarnessError.fromJson(
              errorValue.map((key, value) => MapEntry(key.toString(), value)),
            )
          : null,
    );
  }
}

final class ArtifactRef {
  final String artifactId;
  final String? mediaType;
  final int? sizeBytes;
  final Map<String, Object?> metadata;

  ArtifactRef({
    required this.artifactId,
    this.mediaType,
    this.sizeBytes,
    Map<String, Object?> metadata = const {},
  }) : metadata = Map.unmodifiable(metadata);

  Map<String, Object?> toJson() => <String, Object?>{
    'artifactId': artifactId,
    'mediaType': mediaType,
    'sizeBytes': sizeBytes,
    'metadata': metadata,
  };

  factory ArtifactRef.fromJson(Map<String, Object?> json) {
    final metadataValue = json['metadata'];
    return ArtifactRef(
      artifactId: json['artifactId'] as String? ?? 'restored-artifact',
      mediaType: json['mediaType'] as String?,
      sizeBytes: (json['sizeBytes'] as num?)?.toInt(),
      metadata: metadataValue is Map
          ? metadataValue.map((key, value) => MapEntry(key.toString(), value))
          : const {},
    );
  }
}

final class HarnessResult {
  final String runId;
  final RunStatus status;
  final String? output;
  final List<StepResult> steps;
  final List<ToolCallRecord> toolCalls;
  final List<ArtifactRef> artifacts;
  final SkillActivation? skillActivation;
  final ModelCapabilities? modelCapabilities;
  final Map<String, ModelSelectionResult> modelSelections;
  final HarnessRunSummary? summary;
  final HarnessError? error;
  final VerificationResult? verification;

  HarnessResult({
    required this.runId,
    required this.status,
    this.output,
    List<StepResult> steps = const [],
    List<ToolCallRecord> toolCalls = const [],
    List<ArtifactRef> artifacts = const [],
    this.skillActivation,
    this.modelCapabilities,
    Map<String, ModelSelectionResult> modelSelections = const {},
    this.summary,
    this.error,
    this.verification,
  }) : steps = List.unmodifiable(steps),
       toolCalls = List.unmodifiable(toolCalls),
       artifacts = List.unmodifiable(artifacts),
       modelSelections = Map.unmodifiable(modelSelections);

  Map<String, Object?> toJson() => <String, Object?>{
    'runId': runId,
    'status': status.name,
    'output': output,
    'steps': steps.map((step) => step.toJson()).toList(),
    'toolCalls': toolCalls.map((call) => call.toJson()).toList(),
    'artifacts': artifacts.map((artifact) => artifact.toJson()).toList(),
    'skillActivation': skillActivation?.toJson(),
    'modelCapabilities': modelCapabilities?.toJson(),
    'modelSelections': modelSelections.map(
      (key, value) => MapEntry(key, value.toJson()),
    ),
    'summary': summary?.toJson(),
    'error': error?.toJson(),
    if (verification != null) 'verification': verification!.toJson(),
  };

  factory HarnessResult.fromJson(Map<String, Object?> json) {
    final stepsValue = json['steps'];
    final callsValue = json['toolCalls'];
    final artifactsValue = json['artifacts'];
    final skillActivationValue = json['skillActivation'];
    final modelCapabilitiesValue = json['modelCapabilities'];
    final modelSelectionsValue = json['modelSelections'];
    final summaryValue = json['summary'];
    final errorValue = json['error'];
    return HarnessResult(
      runId: json['runId'] as String? ?? 'restored-run',
      status: RunStatus.values.firstWhere(
        (value) => value.name == json['status'],
        orElse: () => RunStatus.failed,
      ),
      output: json['output'] as String?,
      verification: json['verification'] is Map
          ? VerificationResult.fromJson(_asObjectMap(json['verification']))
          : null,
      steps: stepsValue is List
          ? stepsValue
                .whereType<Map>()
                .map(
                  (value) => StepResult.fromJson(
                    value.map((key, value) => MapEntry(key.toString(), value)),
                  ),
                )
                .toList()
          : const [],
      toolCalls: callsValue is List
          ? callsValue
                .whereType<Map>()
                .map(
                  (value) => ToolCallRecord.fromJson(
                    value.map((key, value) => MapEntry(key.toString(), value)),
                  ),
                )
                .toList()
          : const [],
      artifacts: artifactsValue is List
          ? artifactsValue
                .whereType<Map>()
                .map(
                  (value) => ArtifactRef.fromJson(
                    value.map((key, value) => MapEntry(key.toString(), value)),
                  ),
                )
                .toList()
          : const [],
      skillActivation: skillActivationValue is Map
          ? SkillActivation.fromJson(_asObjectMap(skillActivationValue))
          : null,
      modelCapabilities: modelCapabilitiesValue is Map
          ? ModelCapabilities.fromJson(_asObjectMap(modelCapabilitiesValue))
          : null,
      modelSelections: modelSelectionsValue is Map
          ? modelSelectionsValue.map(
              (key, value) => MapEntry(
                key.toString(),
                ModelSelectionResult.fromJson(_asObjectMap(value)),
              ),
            )
          : const {},
      summary: summaryValue is Map
          ? HarnessRunSummary.fromJson(_asObjectMap(summaryValue))
          : null,
      error: errorValue is Map
          ? HarnessError.fromJson(
              errorValue.map((key, value) => MapEntry(key.toString(), value)),
            )
          : null,
    );
  }
}

final class HarnessRunHandle {
  final String runId;
  final Stream<HarnessEvent> events;
  final Future<HarnessResult> result;
  final Future<void> Function() _cancel;

  HarnessRunHandle({
    required this.runId,
    required this.events,
    required this.result,
    required Future<void> Function() cancel,
  }) : _cancel = cancel;

  Future<void> cancel() => _cancel();
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

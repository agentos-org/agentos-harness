import 'package:opentool_dart/opentool_client.dart';

import '../agent/agent_message.dart';
import '../agent/content_part.dart';
import '../agent/model_executor.dart';
import '../agent/model_capabilities.dart';
import '../agent/model_selection.dart';
import '../api/harness_command.dart';
import '../api/harness_result.dart';
import '../context/llm_config.dart';
import '../context/decision_model_config.dart';
import '../core/limits.dart';
import '../core/plan.dart';
import '../core/status.dart';
import '../control/approval.dart';
import '../control/authorization_grant.dart';
import '../control/human_input.dart';
import '../skills/skill_coordinator.dart';
import '../skills/skill_definition.dart';
import '../skills/skill_policy.dart';
import '../tools/tool_policy.dart';
import '../planning/complexity.dart';
import '../planning/step_attempt.dart';
import '../workspace/workspace.dart';

/// Serializable process state for one Harness Thread.
///
/// A store may keep this object directly or use [toJson] as its wire format.
/// `toJson` redacts credentials by default; a trusted recovery store can opt
/// into `includeSecrets` when the model adapter needs the original API key.
final class HarnessCheckpoint {
  static const currentSchemaVersion = 2;

  final String threadId;
  final int schemaVersion;
  final LLMConfig defaultConfig;
  final ToolPolicy defaultToolPolicy;
  final int configVersion;
  final int sequence;
  final Map<String, LLMConfig> turnConfigOverrides;
  final Map<String, ToolPolicy> turnToolPolicyOverrides;
  final Set<String> cancelledTurnIds;

  /// Turns removed from the effective conversation by an edited resend.
  final Set<String> supersededTurnIds;
  final List<SubmitTurn> queuedTurns;
  final List<HarnessTurnCheckpoint> turns;
  final List<HarnessRunCheckpoint> runs;

  /// The durable, provider-neutral conversation transcript for this Thread.
  ///
  /// Run checkpoints intentionally keep the richer model/tool working state,
  /// while this transcript is the canonical context for a later user turn.
  final List<AgentMessage> transcript;
  final WorkspaceExecutionContext? workspaceContext;
  final int workspaceBindingVersion;
  final List<AuthorizationGrant> authorizationGrants;
  final DateTime savedAt;

  HarnessCheckpoint({
    required this.threadId,
    this.schemaVersion = currentSchemaVersion,
    required this.defaultConfig,
    ToolPolicy? defaultToolPolicy,
    required this.configVersion,
    required this.sequence,
    Map<String, LLMConfig> turnConfigOverrides = const {},
    Map<String, ToolPolicy> turnToolPolicyOverrides = const {},
    Set<String> cancelledTurnIds = const {},
    Set<String> supersededTurnIds = const {},
    List<SubmitTurn> queuedTurns = const [],
    List<HarnessTurnCheckpoint> turns = const [],
    List<HarnessRunCheckpoint> runs = const [],
    List<AgentMessage> transcript = const [],
    this.workspaceContext,
    this.workspaceBindingVersion = 0,
    List<AuthorizationGrant> authorizationGrants = const [],
    DateTime? savedAt,
  }) : defaultToolPolicy = defaultToolPolicy ?? ToolPolicy(),
       turnConfigOverrides = Map.unmodifiable(turnConfigOverrides),
       turnToolPolicyOverrides = Map.unmodifiable(turnToolPolicyOverrides),
       cancelledTurnIds = Set.unmodifiable(cancelledTurnIds),
       supersededTurnIds = Set.unmodifiable(supersededTurnIds),
       queuedTurns = List.unmodifiable(queuedTurns),
       turns = List.unmodifiable(turns),
       runs = List.unmodifiable(runs),
       transcript = List.unmodifiable(transcript),
       authorizationGrants = List.unmodifiable(authorizationGrants),
       savedAt = savedAt ?? DateTime.now().toUtc();

  Map<String, Object?> toJson({bool includeSecrets = false}) =>
      <String, Object?>{
        'schemaVersion': schemaVersion,
        'threadId': threadId,
        'defaultConfig': defaultConfig.toJson(includeSecrets: includeSecrets),
        'defaultToolPolicy': defaultToolPolicy.toJson(),
        'configVersion': configVersion,
        'sequence': sequence,
        'turnConfigOverrides': turnConfigOverrides.map(
          (key, value) =>
              MapEntry(key, value.toJson(includeSecrets: includeSecrets)),
        ),
        'turnToolPolicyOverrides': turnToolPolicyOverrides.map(
          (key, value) => MapEntry(key, value.toJson()),
        ),
        'cancelledTurnIds': cancelledTurnIds.toList(),
        if (supersededTurnIds.isNotEmpty)
          'supersededTurnIds': supersededTurnIds.toList(),
        'queuedTurns': queuedTurns
            .map(
              (command) =>
                  _submitTurnToJson(command, includeSecrets: includeSecrets),
            )
            .toList(),
        'turns': turns
            .map((turn) => turn.toJson(includeSecrets: includeSecrets))
            .toList(),
        'runs': runs
            .map((run) => run.toJson(includeSecrets: includeSecrets))
            .toList(),
        'transcript': transcript.map((message) => message.toJson()).toList(),
        'workspaceContext': workspaceContext?.toJson(),
        'workspaceBindingVersion': workspaceBindingVersion,
        'authorizationGrants': authorizationGrants
            .map((grant) => grant.toJson())
            .toList(),
        'savedAt': savedAt.toUtc().toIso8601String(),
      };

  factory HarnessCheckpoint.fromJson(
    Map<String, Object?> json, {
    bool strict = false,
  }) {
    final schemaVersion =
        (json['schemaVersion'] as num?)?.toInt() ?? currentSchemaVersion;
    if (schemaVersion > currentSchemaVersion) {
      throw FormatException(
        'Unsupported Harness checkpoint schema version: $schemaVersion',
      );
    }
    if (strict) {
      if (json['schemaVersion'] is! num || schemaVersion < 0) {
        throw const FormatException(
          'Harness checkpoint requires a valid schemaVersion',
        );
      }
      final threadId = json['threadId'];
      if (threadId is! String || threadId.trim().isEmpty) {
        throw const FormatException(
          'Harness checkpoint requires a non-empty threadId',
        );
      }
      for (final field in const [
        'defaultConfig',
        'defaultToolPolicy',
        'turnConfigOverrides',
        'turnToolPolicyOverrides',
        'cancelledTurnIds',
        'queuedTurns',
        'turns',
        'runs',
      ]) {
        final value = json[field];
        if (value == null ||
            (field.endsWith('Overrides') && value is! Map) ||
            (!field.endsWith('Overrides') &&
                value is! List &&
                field != 'defaultConfig' &&
                field != 'defaultToolPolicy')) {
          if (field == 'defaultConfig' || field == 'defaultToolPolicy') {
            if (value is! Map) {
              throw FormatException(
                'Harness checkpoint $field must be an object',
              );
            }
          } else {
            throw FormatException(
              'Harness checkpoint $field has an invalid type',
            );
          }
        }
      }
    }
    final overridesValue = json['turnConfigOverrides'];
    final overrides = <String, LLMConfig>{};
    if (overridesValue is Map) {
      for (final entry in overridesValue.entries) {
        if (entry.value is Map) {
          overrides[entry.key.toString()] = LLMConfig.fromJson(
            _asObjectMap(entry.value),
          );
        }
      }
    }
    final toolPolicyOverridesValue = json['turnToolPolicyOverrides'];
    final toolPolicyOverrides = <String, ToolPolicy>{};
    if (toolPolicyOverridesValue is Map) {
      for (final entry in toolPolicyOverridesValue.entries) {
        if (entry.value is Map) {
          toolPolicyOverrides[entry.key.toString()] = ToolPolicy.fromJson(
            _asObjectMap(entry.value),
          );
        }
      }
    }
    final queuedValue = json['queuedTurns'];
    final turnsValue = json['turns'];
    final runsValue = json['runs'];
    final transcriptValue = json['transcript'];
    final workspaceContextValue = json['workspaceContext'];
    return HarnessCheckpoint(
      threadId: json['threadId'] as String? ?? 'restored-thread',
      schemaVersion: schemaVersion,
      defaultConfig: LLMConfig.fromJson(_asObjectMap(json['defaultConfig'])),
      defaultToolPolicy: ToolPolicy.fromJson(
        _asObjectMap(json['defaultToolPolicy']),
      ),
      configVersion: (json['configVersion'] as num?)?.toInt() ?? 1,
      sequence: (json['sequence'] as num?)?.toInt() ?? 0,
      turnConfigOverrides: overrides,
      turnToolPolicyOverrides: toolPolicyOverrides,
      cancelledTurnIds: json['cancelledTurnIds'] is List
          ? (json['cancelledTurnIds'] as List).whereType<String>().toSet()
          : const {},
      supersededTurnIds: json['supersededTurnIds'] is List
          ? (json['supersededTurnIds'] as List).whereType<String>().toSet()
          : const {},
      queuedTurns: queuedValue is List
          ? queuedValue
                .whereType<Map>()
                .map(
                  (value) =>
                      _submitTurnFromJson(_asObjectMap(value), strict: strict),
                )
                .toList()
          : const [],
      turns: turnsValue is List
          ? turnsValue
                .whereType<Map>()
                .map(
                  (value) => HarnessTurnCheckpoint.fromJson(
                    _asObjectMap(value),
                    strict: strict,
                  ),
                )
                .toList()
          : const [],
      runs: runsValue is List
          ? runsValue
                .whereType<Map>()
                .map(
                  (value) => HarnessRunCheckpoint.fromJson(
                    _asObjectMap(value),
                    strict: strict,
                  ),
                )
                .toList()
          : const [],
      transcript: transcriptValue is List
          ? transcriptValue
                .whereType<Map>()
                .map((value) => AgentMessage.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      workspaceContext: workspaceContextValue is Map
          ? WorkspaceExecutionContext.fromJson(
              _asObjectMap(workspaceContextValue),
            )
          : null,
      workspaceBindingVersion:
          (json['workspaceBindingVersion'] as num?)?.toInt() ?? 0,
      authorizationGrants:
          (json['authorizationGrants'] as List?)
              ?.whereType<Map>()
              .map((value) => AuthorizationGrant.fromJson(_asObjectMap(value)))
              .toList() ??
          const [],
      savedAt: DateTime.tryParse(json['savedAt'] as String? ?? ''),
    );
  }

  /// Returns invariant violations without mutating the checkpoint.
  /// Persistence adapters and recovery code should fail closed when this is
  /// non-empty instead of attempting to execute an ambiguous snapshot.
  List<String> validateInvariants({bool strict = false}) {
    final errors = <String>[];
    if (schemaVersion <= 0 || schemaVersion > currentSchemaVersion) {
      errors.add('unsupported schemaVersion: $schemaVersion');
    }
    if (threadId.trim().isEmpty) errors.add('threadId must not be empty');
    if (configVersion <= 0) errors.add('configVersion must be positive');
    if (sequence < 0) errors.add('sequence must not be negative');
    if (workspaceBindingVersion < 0) {
      errors.add('workspaceBindingVersion must not be negative');
    }

    final turnIds = <String>{};
    for (final turn in turns) {
      if (!turnIds.add(turn.turnId)) {
        errors.add('duplicate turnId: ${turn.turnId}');
      }
      if (turn.threadId != threadId) {
        errors.add('turn ${turn.turnId} belongs to another thread');
      }
      if (strict && turn.plan != null) {
        _validatePlan(turn.plan!, errors, owner: 'turn ${turn.turnId}');
      }
    }
    final runIds = <String>{};
    for (final run in runs) {
      if (!runIds.add(run.runId)) {
        errors.add('duplicate runId: ${run.runId}');
      }
      if (!turnIds.contains(run.turnId)) {
        errors.add('run ${run.runId} references missing turn ${run.turnId}');
      }
      if (run.modelInputTokens != null && run.modelInputTokens! < 0) {
        errors.add('run ${run.runId} has negative modelInputTokens');
      }
      if (run.modelOutputTokens != null && run.modelOutputTokens! < 0) {
        errors.add('run ${run.runId} has negative modelOutputTokens');
      }
      if (run.modelTotalTokens != null && run.modelTotalTokens! < 0) {
        errors.add('run ${run.runId} has negative modelTotalTokens');
      }
      if (run.admissionWaitAttempts < 0) {
        errors.add('run ${run.runId} has negative admissionWaitAttempts');
      }
      if (run.contractFingerprint != null &&
          run.contractFingerprint!.trim().isEmpty) {
        errors.add('run ${run.runId} has an empty contractFingerprint');
      }
      final attemptKeys = <String>{};
      for (final attempt in run.stepAttempts) {
        if (attempt.stepId.trim().isEmpty) {
          errors.add('run ${run.runId} has an attempt with an empty stepId');
        }
        if (attempt.attempt <= 0) {
          errors.add(
            'run ${run.runId} has an invalid attempt number for ${attempt.stepId}',
          );
        }
        if (!attemptKeys.add(attempt.key)) {
          errors.add(
            'run ${run.runId} has duplicate step attempt ${attempt.key}',
          );
        }
      }
      final stepIds = <String>{};
      for (final step in run.steps) {
        if (!stepIds.add(step.stepId)) {
          errors.add('run ${run.runId} has duplicate step ${step.stepId}');
        }
      }
      if (strict && run.pendingHumanInput != null) {
        final request = run.pendingHumanInput!;
        if (request.threadId != threadId ||
            request.turnId != run.turnId ||
            request.runId != run.runId) {
          errors.add(
            'run ${run.runId} has a human input request with mismatched scope',
          );
        }
        if (request.stepId.isEmpty) {
          errors.add(
            'run ${run.runId} has a human input request without stepId',
          );
        }
      }
      if (strict && run.pendingApproval != null) {
        final approval = run.pendingApproval!;
        if (approval.threadId != threadId ||
            approval.turnId != run.turnId ||
            approval.runId != run.runId) {
          errors.add(
            'run ${run.runId} has an approval request with mismatched scope',
          );
        }
      }
    }
    for (final command in queuedTurns) {
      if (command.threadId != threadId) {
        errors.add(
          'queued command ${command.commandId} belongs to another thread',
        );
      }
    }
    return List.unmodifiable(errors);
  }

  void _validatePlan(
    HarnessPlan plan,
    List<String> errors, {
    required String owner,
  }) {
    if (plan.planId.trim().isEmpty) errors.add('$owner has an empty planId');
    if (plan.version <= 0) errors.add('$owner has an invalid plan version');
    final ids = <String>{};
    for (final step in plan.steps) {
      if (step.stepId.trim().isEmpty) {
        errors.add('$owner has a plan step with an empty stepId');
      }
      if (!ids.add(step.stepId)) {
        errors.add('$owner has duplicate plan step ${step.stepId}');
      }
    }
    for (final step in plan.steps) {
      final outputContract = step.outputContract;
      if (outputContract != null) {
        final contractErrors = outputContract.validateDefinition();
        if (contractErrors.isNotEmpty) {
          errors.add(
            '$owner has an invalid output contract for ${step.stepId}: '
            '${contractErrors.join('; ')}',
          );
        }
      }
      for (final dependency in step.dependsOn) {
        if (dependency == step.stepId || !ids.contains(dependency)) {
          errors.add(
            '$owner has invalid dependency $dependency for ${step.stepId}',
          );
        }
      }
      for (final reference in <String?>[
        step.inputBinding,
        ...step.argumentBindings.values,
      ]) {
        if (reference == null) continue;
        if (!reference.startsWith(r'$steps.')) {
          errors.add('$owner has invalid data binding for ${step.stepId}');
          continue;
        }
        final source = reference.substring(r'$steps.'.length).split('.').first;
        if (source.isEmpty || !step.dependsOn.contains(source)) {
          errors.add(
            '$owner data binding for ${step.stepId} has no dependency on $source',
          );
        }
      }
    }
  }
}

final class HarnessTurnCheckpoint {
  final String turnId;
  final String threadId;
  final String input;
  final AgentMessage? inputMessage;
  final TurnStatus status;
  final String? parentTurnId;
  final String? actorId;
  final List<AgentMessage> initialMessages;
  final Map<String, Object?> state;
  final ToolPolicy toolPolicy;
  final SkillSelectionSpec skillSelection;
  final SkillPolicy skillPolicy;
  final RunLimits limits;
  final HarnessPlan? plan;
  final ModelRoutingPolicy? routingPolicy;
  final LLMConfig config;
  final DecisionModelConfig? decisionModelConfig;
  final int configVersion;
  final WorkspaceExecutionContext? workspaceContext;
  final int workspaceBindingVersion;

  HarnessTurnCheckpoint({
    required this.turnId,
    required this.threadId,
    required this.input,
    this.inputMessage,
    required this.status,
    required this.config,
    this.decisionModelConfig,
    required this.configVersion,
    this.workspaceContext,
    this.workspaceBindingVersion = 0,
    this.parentTurnId,
    this.actorId,
    List<AgentMessage> initialMessages = const [],
    Map<String, Object?> state = const {},
    ToolPolicy? toolPolicy,
    SkillSelectionSpec? skillSelection,
    SkillPolicy? skillPolicy,
    RunLimits? limits,
    this.plan,
    this.routingPolicy,
  }) : initialMessages = List.unmodifiable(initialMessages),
       state = Map.unmodifiable(state),
       toolPolicy = toolPolicy ?? ToolPolicy(),
       skillSelection = skillSelection ?? const SkillSelectionSpec(),
       skillPolicy = skillPolicy ?? SkillPolicy(),
       limits = limits ?? const RunLimits();

  Map<String, Object?> toJson({bool includeSecrets = false}) =>
      <String, Object?>{
        'turnId': turnId,
        'threadId': threadId,
        'input': input,
        'inputMessage': inputMessage?.toJson(),
        'status': status.name,
        'parentTurnId': parentTurnId,
        'actorId': actorId,
        'initialMessages': initialMessages
            .map((message) => message.toJson())
            .toList(),
        'state': state,
        'toolPolicy': toolPolicy.toJson(),
        'skillSelection': skillSelection.toJson(),
        'skillPolicy': skillPolicy.toJson(),
        'limits': limits.toJson(),
        'plan': plan?.toJson(),
        'routingPolicy': routingPolicy?.toJson(),
        'config': config.toJson(includeSecrets: includeSecrets),
        'decisionModelConfig': decisionModelConfig?.toJson(),
        'configVersion': configVersion,
        'workspaceContext': workspaceContext?.toJson(),
        'workspaceBindingVersion': workspaceBindingVersion,
      };

  factory HarnessTurnCheckpoint.fromJson(
    Map<String, Object?> json, {
    bool strict = false,
  }) {
    final messagesValue = json['initialMessages'];
    final inputMessageValue = json['inputMessage'];
    final planValue = json['plan'];
    final routingPolicyValue = json['routingPolicy'];
    if (strict) {
      for (final field in const [
        'turnId',
        'threadId',
        'input',
        'status',
        'config',
      ]) {
        if (json[field] == null) {
          throw FormatException('Harness turn requires $field');
        }
      }
    }
    return HarnessTurnCheckpoint(
      turnId: json['turnId'] as String? ?? 'restored-turn',
      threadId: json['threadId'] as String? ?? 'restored-thread',
      input: json['input'] as String? ?? '',
      inputMessage: inputMessageValue is Map
          ? AgentMessage.fromJson(_asObjectMap(inputMessageValue))
          : null,
      status: _turnStatus(json['status'] as String?, strict: strict),
      parentTurnId: json['parentTurnId'] as String?,
      actorId: json['actorId'] as String?,
      initialMessages: messagesValue is List
          ? messagesValue
                .whereType<Map>()
                .map((value) => AgentMessage.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      state: _asObjectMap(json['state']),
      toolPolicy: ToolPolicy.fromJson(_asObjectMap(json['toolPolicy'])),
      skillSelection: json['skillSelection'] is Map
          ? SkillSelectionSpec.fromJson(_asObjectMap(json['skillSelection']))
          : const SkillSelectionSpec(),
      skillPolicy: json['skillPolicy'] is Map
          ? SkillPolicy.fromJson(_asObjectMap(json['skillPolicy']))
          : SkillPolicy(),
      limits: RunLimits.fromJson(_asObjectMap(json['limits'])),
      plan: planValue is Map
          ? HarnessPlan.fromJson(_asObjectMap(planValue), strict: strict)
          : null,
      routingPolicy: routingPolicyValue is Map
          ? ModelRoutingPolicy.fromJson(_asObjectMap(routingPolicyValue))
          : null,
      config: LLMConfig.fromJson(_asObjectMap(json['config'])),
      decisionModelConfig: json['decisionModelConfig'] is Map
          ? DecisionModelConfig.fromJson(
              _asObjectMap(json['decisionModelConfig']),
            )
          : null,
      configVersion: (json['configVersion'] as num?)?.toInt() ?? 1,
      workspaceContext: json['workspaceContext'] is Map
          ? WorkspaceExecutionContext.fromJson(
              _asObjectMap(json['workspaceContext']),
            )
          : null,
      workspaceBindingVersion:
          (json['workspaceBindingVersion'] as num?)?.toInt() ?? 0,
    );
  }
}

final class HarnessRunCheckpoint {
  final String runId;
  final String turnId;
  final RunStatus status;
  final LLMConfig config;
  final int configVersion;
  final List<AgentMessage> messages;
  final List<ToolCallRecord> toolCalls;
  final List<StepResult> steps;
  final List<StepAttempt> stepAttempts;
  final List<String> contextArtifactIds;
  final AgentMessage? finalMessage;
  final HarnessError? error;
  final int turnCount;
  final bool resuming;
  final HarnessApprovalRequest? pendingApproval;
  final bool? pendingApprovalDecision;
  // Retain the original call for the model's tool result, never for execution.
  final bool pendingApprovalExpired;
  final HarnessHumanInputRequest? pendingHumanInput;
  final Object? pendingHumanInputValue;
  final bool pendingHumanInputHasValue;
  final bool pendingHumanInputExpired;
  final SubmitTurn? replacement;
  final SkillActivation? skillActivation;
  final ModelCapabilities? modelCapabilities;
  final Map<String, ModelSelectionResult> modelSelections;
  final Map<String, Set<String>> failedModelIds;
  final Map<String, int> modelFailoverAttempts;
  final Map<String, String> modelRecoveryKeys;
  final int planRevisionCount;
  final ComplexityDecision? complexityDecision;
  final int? modelInputTokens;
  final int? modelOutputTokens;
  final int? modelTotalTokens;
  final HarnessRunSummary? summary;
  final Map<String, Object?> decisionState;

  /// When the Run is waiting for Harness admission capacity, this records
  /// when that wait began and how many admission attempts have been made.
  final DateTime? admissionWaitingSince;
  final int admissionWaitAttempts;

  /// The lease that was allowed to write this snapshot, when the Run was
  /// active. It is a fencing token, not a lease to restore after restart.
  final String? runLeaseId;

  /// Fingerprint of the environment bound to the Run before it was paused.
  /// Older checkpoints omit this field and are bound on their next resume.
  final String? contractFingerprint;
  final DateTime? segmentStartedAt;
  final int segmentIndex;
  final int segmentTurnCount;
  final bool autoResumePending;
  final String? continuationReason;

  HarnessRunCheckpoint({
    required this.runId,
    required this.turnId,
    required this.status,
    required this.config,
    required this.configVersion,
    List<AgentMessage> messages = const [],
    List<ToolCallRecord> toolCalls = const [],
    List<StepResult> steps = const [],
    List<StepAttempt> stepAttempts = const [],
    List<String> contextArtifactIds = const [],
    this.finalMessage,
    this.error,
    this.turnCount = 0,
    this.resuming = false,
    this.pendingApproval,
    this.pendingApprovalDecision,
    this.pendingApprovalExpired = false,
    this.pendingHumanInput,
    this.pendingHumanInputValue,
    this.pendingHumanInputHasValue = false,
    this.pendingHumanInputExpired = false,
    this.replacement,
    this.skillActivation,
    this.modelCapabilities,
    Map<String, ModelSelectionResult> modelSelections = const {},
    Map<String, Set<String>> failedModelIds = const {},
    Map<String, int> modelFailoverAttempts = const {},
    Map<String, String> modelRecoveryKeys = const {},
    this.planRevisionCount = 0,
    this.complexityDecision,
    this.modelInputTokens,
    this.modelOutputTokens,
    this.modelTotalTokens,
    this.summary,
    this.decisionState = const {},
    this.admissionWaitingSince,
    this.admissionWaitAttempts = 0,
    this.runLeaseId,
    this.contractFingerprint,
    this.segmentStartedAt,
    this.segmentIndex = 1,
    this.segmentTurnCount = 0,
    this.autoResumePending = false,
    this.continuationReason,
  }) : messages = List.unmodifiable(messages),
       toolCalls = List.unmodifiable(toolCalls),
       steps = List.unmodifiable(steps),
       stepAttempts = List.unmodifiable(stepAttempts),
       contextArtifactIds = List.unmodifiable(contextArtifactIds),
       modelSelections = Map.unmodifiable(modelSelections),
       failedModelIds = Map.unmodifiable({
         for (final entry in failedModelIds.entries)
           entry.key: Set.unmodifiable(entry.value),
       }),
       modelFailoverAttempts = Map.unmodifiable(modelFailoverAttempts),
       modelRecoveryKeys = Map.unmodifiable(modelRecoveryKeys);

  Map<String, Object?> toJson({
    bool includeSecrets = false,
  }) => <String, Object?>{
    'runId': runId,
    'turnId': turnId,
    'status': status.name,
    'config': config.toJson(includeSecrets: includeSecrets),
    'configVersion': configVersion,
    'messages': messages.map((message) => message.toJson()).toList(),
    'toolCalls': toolCalls.map((call) => call.toJson()).toList(),
    'steps': steps.map((step) => step.toJson()).toList(),
    'stepAttempts': stepAttempts.map((attempt) => attempt.toJson()).toList(),
    'contextArtifactIds': contextArtifactIds,
    'finalMessage': finalMessage?.toJson(),
    'error': error?.toJson(),
    'turnCount': turnCount,
    'resuming': resuming,
    'pendingApproval': pendingApproval?.toJson(),
    'pendingApprovalDecision': pendingApprovalDecision,
    if (pendingApprovalExpired) 'pendingApprovalExpired': true,
    'pendingHumanInput': pendingHumanInput?.toJson(),
    'pendingHumanInputValue': pendingHumanInputValue,
    'pendingHumanInputHasValue': pendingHumanInputHasValue,
    'pendingHumanInputExpired': pendingHumanInputExpired,
    'replacement': replacement == null
        ? null
        : _submitTurnToJson(replacement!, includeSecrets: includeSecrets),
    'skillActivation': skillActivation?.toJson(),
    'modelCapabilities': modelCapabilities?.toJson(),
    'modelSelections': modelSelections.map(
      (key, value) =>
          MapEntry(key, value.toJson(includeSecrets: includeSecrets)),
    ),
    'failedModelIds': failedModelIds.map(
      (key, value) => MapEntry(key, value.toList()),
    ),
    'modelFailoverAttempts': modelFailoverAttempts,
    'modelRecoveryKeys': modelRecoveryKeys,
    'planRevisionCount': planRevisionCount,
    'complexityDecision': complexityDecision?.toJson(),
    'modelInputTokens': modelInputTokens,
    'modelOutputTokens': modelOutputTokens,
    'modelTotalTokens': modelTotalTokens,
    'summary': summary?.toJson(),
    'decisionState': decisionState,
    'admissionWaitingSince': admissionWaitingSince?.toUtc().toIso8601String(),
    'admissionWaitAttempts': admissionWaitAttempts,
    'runLeaseId': runLeaseId,
    'contractFingerprint': contractFingerprint,
    'segmentStartedAt': segmentStartedAt?.toUtc().toIso8601String(),
    'segmentIndex': segmentIndex,
    'segmentTurnCount': segmentTurnCount,
    'autoResumePending': autoResumePending,
    'continuationReason': continuationReason,
  };

  factory HarnessRunCheckpoint.fromJson(
    Map<String, Object?> json, {
    bool strict = false,
  }) {
    final messagesValue = json['messages'];
    final toolCallsValue = json['toolCalls'];
    final stepsValue = json['steps'];
    final stepAttemptsValue = json['stepAttempts'];
    final contextArtifactIdsValue = json['contextArtifactIds'];
    final finalMessageValue = json['finalMessage'];
    final errorValue = json['error'];
    final approvalValue = json['pendingApproval'];
    final humanInputValue = json['pendingHumanInput'];
    final replacementValue = json['replacement'];
    final skillActivationValue = json['skillActivation'];
    final modelCapabilitiesValue = json['modelCapabilities'];
    final modelSelectionsValue = json['modelSelections'];
    final failedModelIdsValue = json['failedModelIds'];
    final modelFailoverAttemptsValue = json['modelFailoverAttempts'];
    final complexityDecisionValue = json['complexityDecision'];
    final summaryValue = json['summary'];
    if (strict) {
      for (final field in const ['runId', 'turnId', 'status', 'config']) {
        if (json[field] == null) {
          throw FormatException('Harness run requires $field');
        }
      }
    }
    return HarnessRunCheckpoint(
      runId: json['runId'] as String? ?? 'restored-run',
      turnId: json['turnId'] as String? ?? 'restored-turn',
      status: _runStatus(json['status'] as String?, strict: strict),
      config: LLMConfig.fromJson(_asObjectMap(json['config'])),
      configVersion: (json['configVersion'] as num?)?.toInt() ?? 1,
      messages: messagesValue is List
          ? messagesValue
                .whereType<Map>()
                .map((value) => AgentMessage.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      toolCalls: toolCallsValue is List
          ? toolCallsValue
                .whereType<Map>()
                .map((value) => ToolCallRecord.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      steps: stepsValue is List
          ? stepsValue
                .whereType<Map>()
                .map((value) => StepResult.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      stepAttempts: stepAttemptsValue is List
          ? stepAttemptsValue
                .whereType<Map>()
                .map(
                  (value) =>
                      StepAttempt.fromJson(_asObjectMap(value), strict: strict),
                )
                .toList()
          : const [],
      contextArtifactIds: contextArtifactIdsValue is List
          ? contextArtifactIdsValue.whereType<String>().toList()
          : const [],
      finalMessage: finalMessageValue is Map
          ? AgentMessage.fromJson(_asObjectMap(finalMessageValue))
          : null,
      error: errorValue is Map
          ? HarnessError.fromJson(_asObjectMap(errorValue))
          : null,
      turnCount: (json['turnCount'] as num?)?.toInt() ?? 0,
      resuming: json['resuming'] as bool? ?? false,
      pendingApproval: approvalValue is Map
          ? _approvalFromJson(_asObjectMap(approvalValue))
          : null,
      pendingApprovalDecision: json['pendingApprovalDecision'] as bool?,
      pendingApprovalExpired: json['pendingApprovalExpired'] as bool? ?? false,
      pendingHumanInput: humanInputValue is Map
          ? HarnessHumanInputRequest.fromJson(_asObjectMap(humanInputValue))
          : null,
      pendingHumanInputValue: json['pendingHumanInputValue'],
      pendingHumanInputHasValue:
          json['pendingHumanInputHasValue'] as bool? ??
          (json.containsKey('pendingHumanInputValue') &&
              json['pendingHumanInputValue'] != null),
      pendingHumanInputExpired:
          json['pendingHumanInputExpired'] as bool? ?? false,
      replacement: replacementValue is Map
          ? _submitTurnFromJson(_asObjectMap(replacementValue), strict: strict)
          : null,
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
      failedModelIds: failedModelIdsValue is Map
          ? failedModelIdsValue.map(
              (key, value) => MapEntry(
                key.toString(),
                value is Iterable
                    ? value.whereType<String>().toSet()
                    : <String>{},
              ),
            )
          : const {},
      modelFailoverAttempts: modelFailoverAttemptsValue is Map
          ? modelFailoverAttemptsValue.map(
              (key, value) =>
                  MapEntry(key.toString(), value is num ? value.toInt() : 0),
            )
          : const {},
      planRevisionCount: (json['planRevisionCount'] as num?)?.toInt() ?? 0,
      complexityDecision: complexityDecisionValue is Map
          ? ComplexityDecision.fromJson(_asObjectMap(complexityDecisionValue))
          : null,
      modelInputTokens: (json['modelInputTokens'] as num?)?.toInt(),
      modelOutputTokens: (json['modelOutputTokens'] as num?)?.toInt(),
      modelTotalTokens: (json['modelTotalTokens'] as num?)?.toInt(),
      summary: summaryValue is Map
          ? HarnessRunSummary.fromJson(_asObjectMap(summaryValue))
          : null,
      admissionWaitingSince: DateTime.tryParse(
        json['admissionWaitingSince'] as String? ?? '',
      ),
      admissionWaitAttempts:
          (json['admissionWaitAttempts'] as num?)?.toInt() ?? 0,
      runLeaseId: json['runLeaseId'] as String?,
      contractFingerprint: json['contractFingerprint'] as String?,
      decisionState: _decisionStateFromJson(json['decisionState']),
      segmentStartedAt: DateTime.tryParse(
        json['segmentStartedAt'] as String? ?? '',
      ),
      modelRecoveryKeys: json['modelRecoveryKeys'] is Map
          ? (json['modelRecoveryKeys'] as Map).map(
              (key, value) => MapEntry(key.toString(), value.toString()),
            )
          : const {},
      segmentIndex: (json['segmentIndex'] as num?)?.toInt() ?? 1,
      segmentTurnCount: (json['segmentTurnCount'] as num?)?.toInt() ?? 0,
      autoResumePending: json['autoResumePending'] as bool? ?? false,
      continuationReason: json['continuationReason'] as String?,
    );
  }
}

Map<String, Object?> _decisionStateFromJson(Object? value) {
  if (value == null) return const {};
  if (value is! Map) {
    throw const FormatException('Decision state must be an object');
  }
  final state = Map<String, Object?>.from(value);
  for (final key in const [
    'calls',
    'inputBytes',
    'elapsedMs',
    'inputTokens',
    'outputTokens',
  ]) {
    final counter = state[key];
    if (counter != null && (counter is! int || counter < 0)) {
      throw FormatException(
        'Decision state $key must be a non-negative integer',
      );
    }
  }
  return state;
}

Map<String, Object?> _submitTurnToJson(
  SubmitTurn command, {
  required bool includeSecrets,
}) => <String, Object?>{
  'commandId': command.commandId,
  'threadId': command.threadId,
  'input': command.input,
  'inputContentParts': command.inputContentParts
      .map((part) => part.toJson())
      .toList(),
  'llmConfigOverride': command.llmConfigOverride?.toJson(
    includeSecrets: includeSecrets,
  ),
  'decisionModelConfigOverride': command.decisionModelConfigOverride?.toJson(),
  'messages': command.messages.map((message) => message.toJson()).toList(),
  'state': command.state,
  'toolPolicy': command.toolPolicy?.toJson(),
  'skillSelection': command.skillSelection?.toJson(),
  'skillPolicy': command.skillPolicy?.toJson(),
  'limits': command.limits?.toJson(),
  'plan': command.plan?.toJson(),
  'turnId': command.turnId,
  'runId': command.runId,
  'parentTurnId': command.parentTurnId,
  'routingPolicy': command.routingPolicy?.toJson(),
  'workspaceContext': command.workspaceContext?.toJson(),
  'queueMode': command.queueMode.name,
  'actorId': command.actorId,
};

SubmitTurn _submitTurnFromJson(
  Map<String, Object?> json, {
  bool strict = false,
}) {
  final configValue = json['llmConfigOverride'];
  final messagesValue = json['messages'];
  final inputContentPartsValue = json['inputContentParts'];
  final policyValue = json['toolPolicy'];
  final skillSelectionValue = json['skillSelection'];
  final skillPolicyValue = json['skillPolicy'];
  final limitsValue = json['limits'];
  final planValue = json['plan'];
  final routingPolicyValue = json['routingPolicy'];
  final workspaceContextValue = json['workspaceContext'];
  return SubmitTurn(
    commandId: json['commandId'] as String? ?? 'restored-command',
    threadId: json['threadId'] as String? ?? 'restored-thread',
    input: json['input'] as String? ?? '',
    inputContentParts: inputContentPartsValue is List
        ? inputContentPartsValue
              .whereType<Map>()
              .map((value) => AgentContentPart.fromJson(_asObjectMap(value)))
              .toList()
        : const [],
    llmConfigOverride: configValue is Map
        ? LLMConfig.fromJson(_asObjectMap(configValue))
        : null,
    decisionModelConfigOverride: json['decisionModelConfigOverride'] is Map
        ? DecisionModelConfig.fromJson(
            _asObjectMap(json['decisionModelConfigOverride']),
          )
        : null,
    messages: messagesValue is List
        ? messagesValue
              .whereType<Map>()
              .map((value) => AgentMessage.fromJson(_asObjectMap(value)))
              .toList()
        : const [],
    state: _asObjectMap(json['state']),
    toolPolicy: policyValue is Map
        ? ToolPolicy.fromJson(_asObjectMap(policyValue))
        : null,
    skillSelection: skillSelectionValue is Map
        ? SkillSelectionSpec.fromJson(_asObjectMap(skillSelectionValue))
        : null,
    skillPolicy: skillPolicyValue is Map
        ? SkillPolicy.fromJson(_asObjectMap(skillPolicyValue))
        : null,
    limits: limitsValue is Map
        ? RunLimits.fromJson(_asObjectMap(limitsValue))
        : null,
    plan: planValue is Map
        ? HarnessPlan.fromJson(_asObjectMap(planValue), strict: strict)
        : null,
    turnId: json['turnId'] as String?,
    runId: json['runId'] as String?,
    parentTurnId: json['parentTurnId'] as String?,
    routingPolicy: routingPolicyValue is Map
        ? ModelRoutingPolicy.fromJson(_asObjectMap(routingPolicyValue))
        : null,
    workspaceContext: workspaceContextValue is Map
        ? WorkspaceExecutionContext.fromJson(
            _asObjectMap(workspaceContextValue),
          )
        : null,
    actorId: json['actorId'] as String?,
    queueMode: _turnQueueModeFromJson(json['queueMode']),
  );
}

TurnQueueMode _turnQueueModeFromJson(Object? value) {
  final name = value as String?;
  return TurnQueueMode.values.firstWhere(
    (mode) => mode.name == name,
    orElse: () => TurnQueueMode.append,
  );
}

HarnessApprovalRequest _approvalFromJson(Map<String, Object?> json) {
  if (json['functionCall'] is Map) {
    return HarnessApprovalRequest.fromJson(json);
  }
  final callValue = json['functionCall'];
  final call = callValue is Map
      ? _functionCallFromJson(_asObjectMap(callValue))
      : FunctionCall(
          id: json['callId'] as String? ?? 'restored-call',
          name: json['functionName'] as String? ?? 'restored-function',
          arguments: const {},
        );
  return HarnessApprovalRequest(
    threadId: json['threadId'] as String? ?? 'restored-thread',
    turnId: json['turnId'] as String? ?? 'restored-turn',
    runId: json['runId'] as String? ?? 'restored-run',
    callId: json['callId'] as String? ?? call.id,
    toolId: json['toolId'] as String? ?? 'restored-tool',
    functionName: json['functionName'] as String? ?? call.name,
    functionCall: call,
    inputSchema: json['inputSchema'] is Map
        ? _asObjectMap(json['inputSchema'])
        : const <String, Object?>{},
    expiresAt: DateTime.tryParse(json['expiresAt'] as String? ?? ''),
    riskLevel:
        ToolRiskLevelWireName.tryParse(json['riskLevel']) ??
        ToolRiskLevel.potentiallyUnsafe,
    approvalMode:
        ToolApprovalModeWireName.tryParse(json['approvalMode']) ??
        ToolApprovalMode.onRisk,
    actorId: json['actorId'] as String?,
    parentCallId: json['parentCallId'] as String?,
    authorizationScopeHash: json['authorizationScopeHash'] as String?,
    operationPreview: json['operationPreview'] is Map
        ? ToolOperationPreview.fromJson(_asObjectMap(json['operationPreview']))
        : null,
  );
}

FunctionCall _functionCallFromJson(Map<String, Object?> json) => FunctionCall(
  id: json['id'] as String? ?? 'restored-call',
  name: json['name'] as String? ?? 'restored-function',
  arguments: _asDynamicMap(json['arguments']),
);

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

Map<String, dynamic> _asDynamicMap(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return <String, dynamic>{};
}

TurnStatus _turnStatus(String? name, {bool strict = false}) =>
    TurnStatus.values.firstWhere(
      (value) => value.name == name,
      orElse: () {
        if (strict) throw FormatException('Unknown turn status: $name');
        return TurnStatus.queued;
      },
    );

RunStatus _runStatus(String? name, {bool strict = false}) =>
    RunStatus.values.firstWhere(
      (value) => value.name == name,
      orElse: () {
        if (strict) throw FormatException('Unknown run status: $name');
        return RunStatus.created;
      },
    );

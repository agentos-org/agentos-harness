import '../agent/model_executor.dart';
import '../agent/model_selection.dart';
import '../agent/content_part.dart';
import '../context/llm_config.dart';
import '../context/decision_model_config.dart';
import '../core/limits.dart';
import '../core/plan.dart';
import '../skills/skill_definition.dart';
import '../skills/skill_policy.dart';
import '../tools/tool_policy.dart';
import '../workspace/workspace.dart';
import 'harness_command.dart';

/// Encodes commands for durable queues and the HTTP boundary.
Map<String, Object?> harnessCommandToJson(
  HarnessCommand command, {
  bool includeSecrets = false,
}) {
  final base = <String, Object?>{
    'type': command.type,
    'commandId': command.commandId,
    'threadId': command.threadId,
    if (command.actorId != null) 'actorId': command.actorId,
  };
  switch (command) {
    case SubmitTurn():
      return <String, Object?>{
        ...base,
        'input': command.input,
        'inputContentParts': command.inputContentParts
            .map((part) => part.toJson())
            .toList(),
        'llmConfigOverride': command.llmConfigOverride?.toJson(
          includeSecrets: includeSecrets,
        ),
        'decisionModelConfigOverride': command.decisionModelConfigOverride
            ?.toJson(),
        'messages': command.messages
            .map((message) => message.toJson())
            .toList(),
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
        'queueMode': command.queueMode.name,
        'workspaceContext': command.workspaceContext?.toJson(),
      };
    case SetThreadWorkspace():
      return <String, Object?>{
        ...base,
        'workspaceContext': command.workspaceContext?.toJson(),
        'expectedBindingVersion': command.expectedBindingVersion,
      };
    case StopTurn():
      return <String, Object?>{...base, 'targetTurnId': command.targetTurnId};
    case PauseRun():
      return <String, Object?>{...base, 'targetRunId': command.targetRunId};
    case ResumeRun():
      return <String, Object?>{
        ...base,
        'targetRunId': command.targetRunId,
        if (command.modelKitOutputBudget case final budget?)
          'modelKitOutputBudget': {
            'model': budget.model,
            'maxTokens': budget.maxTokens,
          },
      };
    case EditAndResend():
      return <String, Object?>{
        ...base,
        'targetTurnId': command.targetTurnId,
        'newInput': command.newInput,
        'llmConfigOverride': command.llmConfigOverride?.toJson(
          includeSecrets: includeSecrets,
        ),
        'decisionModelConfigOverride': command.decisionModelConfigOverride
            ?.toJson(),
        'toolPolicy': command.toolPolicy?.toJson(),
        'skillSelection': command.skillSelection?.toJson(),
        'skillPolicy': command.skillPolicy?.toJson(),
        'routingPolicy': command.routingPolicy?.toJson(),
      };
    case EditLatestAndResend():
      return <String, Object?>{
        ...base,
        'newInput': command.newInput,
        'inputContentParts': command.inputContentParts
            .map((part) => part.toJson())
            .toList(),
        'expectedTurnId': command.expectedTurnId,
        'llmConfigOverride': command.llmConfigOverride?.toJson(
          includeSecrets: includeSecrets,
        ),
        'decisionModelConfigOverride': command.decisionModelConfigOverride
            ?.toJson(),
        'toolPolicy': command.toolPolicy?.toJson(),
        'skillSelection': command.skillSelection?.toJson(),
        'skillPolicy': command.skillPolicy?.toJson(),
        'routingPolicy': command.routingPolicy?.toJson(),
      };
    case PromoteDraft():
      return <String, Object?>{...base, 'targetTurnId': command.targetTurnId};
    case DiscardDraft():
      return <String, Object?>{...base, 'targetTurnId': command.targetTurnId};
    case ReorderDraft():
      return <String, Object?>{
        ...base,
        'targetTurnId': command.targetTurnId,
        'beforeTurnId': command.beforeTurnId,
      };
    case UpdateDefaultLLMConfig():
      return <String, Object?>{
        ...base,
        'llmConfig': command.llmConfig.toJson(includeSecrets: includeSecrets),
        'scope': command.scope.name,
        'targetTurnId': command.targetTurnId,
      };
    case UpdateDefaultToolPolicy():
      return <String, Object?>{
        ...base,
        'toolPolicy': command.toolPolicy.toJson(),
        'scope': command.scope.name,
        'targetTurnId': command.targetTurnId,
      };
    case RebindPausedRun():
      return <String, Object?>{
        ...base,
        'targetRunId': command.targetRunId,
        'llmConfig': command.llmConfig.toJson(includeSecrets: includeSecrets),
      };
    case ResolveApproval():
      return <String, Object?>{
        ...base,
        'targetRunId': command.targetRunId,
        'callId': command.callId,
        'approved': command.approved,
        'rememberForThread': command.rememberForThread,
        'reason': command.reason,
        'bindingHash': command.bindingHash,
      };
    case RevokeAuthorizationGrants():
      return {...base, if (command.grantId != null) 'grantId': command.grantId};
    case ResolveHumanInput():
      return <String, Object?>{
        ...base,
        'targetRunId': command.targetRunId,
        'stepId': command.stepId,
        'value': command.value,
        'bindingHash': command.bindingHash,
      };
  }
}

/// Decodes a command previously produced by [harnessCommandToJson].
HarnessCommand harnessCommandFromJson(Map<String, Object?> json) {
  final type = json['type'] as String? ?? '';
  final commandId = json['commandId'] as String? ?? '';
  final threadId = json['threadId'] as String? ?? '';
  final actorId = json['actorId'] as String?;
  final configValue = json['llmConfigOverride'];
  final messagesValue = json['messages'];
  final inputContentPartsValue = json['inputContentParts'];
  final planValue = json['plan'];
  final toolPolicyValue = json['toolPolicy'];
  final skillSelectionValue = json['skillSelection'];
  final skillPolicyValue = json['skillPolicy'];
  final limitsValue = json['limits'];
  final routingPolicyValue = json['routingPolicy'];
  final workspaceContextValue = json['workspaceContext'];

  switch (type) {
    case 'submit_turn':
      return SubmitTurn(
        commandId: commandId,
        threadId: threadId,
        actorId: actorId,
        input: json['input'] as String? ?? '',
        inputContentParts: inputContentPartsValue is List
            ? inputContentPartsValue
                  .whereType<Map>()
                  .map(
                    (value) => AgentContentPart.fromJson(_asObjectMap(value)),
                  )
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
        toolPolicy: toolPolicyValue is Map
            ? ToolPolicy.fromJson(_asObjectMap(toolPolicyValue))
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
            ? HarnessPlan.fromJson(_asObjectMap(planValue))
            : null,
        turnId: json['turnId'] as String?,
        runId: json['runId'] as String?,
        parentTurnId: json['parentTurnId'] as String?,
        routingPolicy: routingPolicyValue is Map
            ? ModelRoutingPolicy.fromJson(_asObjectMap(routingPolicyValue))
            : null,
        queueMode: _turnQueueModeFromJson(json['queueMode']),
        workspaceContext: workspaceContextValue is Map
            ? WorkspaceExecutionContext.fromJson(
                _asObjectMap(workspaceContextValue),
              )
            : null,
      );
    case 'set_thread_workspace':
      final context = workspaceContextValue is Map
          ? WorkspaceExecutionContext.fromJson(
              _asObjectMap(workspaceContextValue),
            )
          : null;
      return SetThreadWorkspace(
        commandId: commandId,
        threadId: threadId,
        actorId: actorId,
        workspaceContext: context,
        expectedBindingVersion: (json['expectedBindingVersion'] as num?)
            ?.toInt(),
      );
    case 'stop_turn':
      return StopTurn(
        commandId: commandId,
        threadId: threadId,
        targetTurnId: json['targetTurnId'] as String? ?? '',
        actorId: actorId,
      );
    case 'pause_run':
      return PauseRun(
        commandId: commandId,
        threadId: threadId,
        targetRunId: json['targetRunId'] as String? ?? '',
        actorId: actorId,
      );
    case 'resume_run':
      final budget = json['modelKitOutputBudget'];
      return ResumeRun(
        modelKitOutputBudget: switch (budget) {
          {'model': final String model, 'maxTokens': final int cap}
              when cap > 0 =>
            (model: model, maxTokens: cap),
          null => null,
          _ => throw const FormatException('Invalid modelKitOutputBudget'),
        },
        commandId: commandId,
        threadId: threadId,
        targetRunId: json['targetRunId'] as String? ?? '',
        actorId: actorId,
      );
    case 'edit_and_resend':
      return EditAndResend(
        commandId: commandId,
        threadId: threadId,
        targetTurnId: json['targetTurnId'] as String? ?? '',
        newInput: json['newInput'] as String? ?? '',
        actorId: actorId,
        llmConfigOverride: configValue is Map
            ? LLMConfig.fromJson(_asObjectMap(configValue))
            : null,
        decisionModelConfigOverride: json['decisionModelConfigOverride'] is Map
            ? DecisionModelConfig.fromJson(
                _asObjectMap(json['decisionModelConfigOverride']),
              )
            : null,
        toolPolicy: toolPolicyValue is Map
            ? ToolPolicy.fromJson(_asObjectMap(toolPolicyValue))
            : null,
        skillSelection: skillSelectionValue is Map
            ? SkillSelectionSpec.fromJson(_asObjectMap(skillSelectionValue))
            : null,
        skillPolicy: skillPolicyValue is Map
            ? SkillPolicy.fromJson(_asObjectMap(skillPolicyValue))
            : null,
        routingPolicy: routingPolicyValue is Map
            ? ModelRoutingPolicy.fromJson(_asObjectMap(routingPolicyValue))
            : null,
      );
    case 'edit_latest_and_resend':
      return EditLatestAndResend(
        commandId: commandId,
        threadId: threadId,
        newInput: json['newInput'] as String? ?? '',
        inputContentParts: inputContentPartsValue is List
            ? inputContentPartsValue
                  .whereType<Map>()
                  .map(
                    (value) => AgentContentPart.fromJson(_asObjectMap(value)),
                  )
                  .toList()
            : const [],
        actorId: actorId,
        expectedTurnId: json['expectedTurnId'] as String?,
        llmConfigOverride: configValue is Map
            ? LLMConfig.fromJson(_asObjectMap(configValue))
            : null,
        decisionModelConfigOverride: json['decisionModelConfigOverride'] is Map
            ? DecisionModelConfig.fromJson(
                _asObjectMap(json['decisionModelConfigOverride']),
              )
            : null,
        toolPolicy: toolPolicyValue is Map
            ? ToolPolicy.fromJson(_asObjectMap(toolPolicyValue))
            : null,
        skillSelection: skillSelectionValue is Map
            ? SkillSelectionSpec.fromJson(_asObjectMap(skillSelectionValue))
            : null,
        skillPolicy: skillPolicyValue is Map
            ? SkillPolicy.fromJson(_asObjectMap(skillPolicyValue))
            : null,
        routingPolicy: routingPolicyValue is Map
            ? ModelRoutingPolicy.fromJson(_asObjectMap(routingPolicyValue))
            : null,
      );
    case 'promote_draft':
      return PromoteDraft(
        commandId: commandId,
        threadId: threadId,
        targetTurnId: json['targetTurnId'] as String? ?? '',
        actorId: actorId,
      );
    case 'discard_draft':
      return DiscardDraft(
        commandId: commandId,
        threadId: threadId,
        targetTurnId: json['targetTurnId'] as String? ?? '',
        actorId: actorId,
      );
    case 'reorder_draft':
      return ReorderDraft(
        commandId: commandId,
        threadId: threadId,
        targetTurnId: json['targetTurnId'] as String? ?? '',
        beforeTurnId: json['beforeTurnId'] as String?,
        actorId: actorId,
      );
    case 'update_default_llm_config':
      final scopeName = json['scope'] as String?;
      final scope = ConfigApplyScope.values.firstWhere(
        (value) => value.name == scopeName,
        orElse: () => ConfigApplyScope.pendingTurns,
      );
      return UpdateDefaultLLMConfig(
        commandId: commandId,
        threadId: threadId,
        actorId: actorId,
        llmConfig: LLMConfig.fromJson(_asObjectMap(json['llmConfig'])),
        scope: scope,
        targetTurnId: json['targetTurnId'] as String?,
      );
    case 'rebind_paused_run':
      return RebindPausedRun(
        commandId: commandId,
        threadId: threadId,
        targetRunId: json['targetRunId'] as String? ?? '',
        actorId: actorId,
        llmConfig: LLMConfig.fromJson(_asObjectMap(json['llmConfig'])),
      );
    case 'update_default_tool_policy':
      final scopeName = json['scope'] as String?;
      final scope = ToolPolicyApplyScope.values.firstWhere(
        (value) => value.name == scopeName,
        orElse: () => ToolPolicyApplyScope.pendingTurns,
      );
      return UpdateDefaultToolPolicy(
        commandId: commandId,
        threadId: threadId,
        actorId: actorId,
        toolPolicy: ToolPolicy.fromJson(_asObjectMap(json['toolPolicy'])),
        scope: scope,
        targetTurnId: json['targetTurnId'] as String?,
      );
    case 'resolve_approval':
      return ResolveApproval(
        commandId: commandId,
        threadId: threadId,
        targetRunId: json['targetRunId'] as String? ?? '',
        callId: json['callId'] as String? ?? '',
        approved: json['approved'] as bool? ?? false,
        rememberForThread: json['rememberForThread'] as bool? ?? false,
        actorId: actorId,
        reason: json['reason'] as String?,
        bindingHash: json['bindingHash'] as String?,
      );
    case 'revoke_authorization_grants':
      return RevokeAuthorizationGrants(
        commandId: commandId,
        threadId: threadId,
        actorId: actorId,
        grantId: json['grantId'] as String?,
      );
    case 'resolve_human_input':
      return ResolveHumanInput(
        commandId: commandId,
        threadId: threadId,
        targetRunId: json['targetRunId'] as String? ?? '',
        stepId: json['stepId'] as String? ?? '',
        value: json['value'],
        actorId: actorId,
        bindingHash: json['bindingHash'] as String?,
      );
    default:
      throw FormatException('Unknown Harness command type: $type');
  }
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

TurnQueueMode _turnQueueModeFromJson(Object? value) {
  final name = value as String?;
  return TurnQueueMode.values.firstWhere(
    (mode) => mode.name == name,
    orElse: () => TurnQueueMode.append,
  );
}

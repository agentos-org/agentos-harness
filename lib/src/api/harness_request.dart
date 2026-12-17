import '../agent/model_executor.dart';
import '../agent/model_selection.dart';
import '../context/decision_model_config.dart';
import '../context/llm_config.dart';
import '../core/limits.dart';
import '../core/plan.dart';
import '../skills/skill_definition.dart';
import '../skills/skill_policy.dart';
import '../tools/tool_policy.dart';
import '../workspace/workspace.dart';

final class HarnessRequest {
  final String requestId;
  final String? actorId;
  final String? threadId;
  final String goal;
  final LLMConfig llmConfig;
  final DecisionModelConfig? decisionModelConfig;
  final List<AgentMessage> messages;
  final Map<String, Object?> context;
  final HarnessPlan? plan;
  final ToolPolicy toolPolicy;
  final SkillSelectionSpec skillSelection;
  final SkillPolicy skillPolicy;
  final RunLimits limits;
  final ModelRoutingPolicy? routingPolicy;
  final WorkspaceExecutionContext? workspaceContext;

  HarnessRequest({
    required this.requestId,
    required this.goal,
    required this.llmConfig,
    this.decisionModelConfig,
    this.actorId,
    this.threadId,
    List<AgentMessage> messages = const [],
    Map<String, Object?> context = const {},
    this.plan,
    ToolPolicy? toolPolicy,
    SkillSelectionSpec? skillSelection,
    SkillPolicy? skillPolicy,
    this.limits = const RunLimits(),
    this.routingPolicy,
    this.workspaceContext,
  }) : messages = List.unmodifiable(messages),
       context = Map.unmodifiable(context),
       toolPolicy = toolPolicy ?? ToolPolicy(),
       skillSelection = skillSelection ?? const SkillSelectionSpec(),
       skillPolicy = skillPolicy ?? SkillPolicy() {
    if (goal.trim().isEmpty) {
      throw ArgumentError.value(goal, 'goal', 'must not be empty');
    }
    final limitErrors = limits.validate();
    if (limitErrors.isNotEmpty) {
      throw ArgumentError(limitErrors.join('; '));
    }
    final routingErrors = routingPolicy?.validate() ?? const <String>[];
    if (routingErrors.isNotEmpty) {
      throw ArgumentError(routingErrors.join('; '));
    }
    final skillErrors = this.skillSelection.validate();
    if (skillErrors.isNotEmpty) {
      throw ArgumentError(skillErrors.join('; '));
    }
  }

  Map<String, Object?> toJson({bool includeSecrets = false}) =>
      <String, Object?>{
        'requestId': requestId,
        'actorId': actorId,
        'threadId': threadId,
        'goal': goal,
        'llmConfig': llmConfig.toJson(includeSecrets: includeSecrets),
        'decisionModelConfig': decisionModelConfig?.toJson(),
        'messages': messages.map((message) => message.toJson()).toList(),
        'context': context,
        'plan': plan?.toJson(),
        'toolPolicy': toolPolicy.toJson(),
        'skillSelection': skillSelection.toJson(),
        'skillPolicy': skillPolicy.toJson(),
        'limits': limits.toJson(),
        'routingPolicy': routingPolicy?.toJson(),
        'workspaceContext': workspaceContext?.toJson(),
      };

  factory HarnessRequest.fromJson(Map<String, Object?> json) {
    final messagesValue = json['messages'];
    final planValue = json['plan'];
    final skillSelectionValue = json['skillSelection'];
    final skillPolicyValue = json['skillPolicy'];
    final routingPolicyValue = json['routingPolicy'];
    final workspaceContextValue = json['workspaceContext'];
    return HarnessRequest(
      requestId: json['requestId'] as String? ?? '',
      actorId: json['actorId'] as String?,
      threadId: json['threadId'] as String?,
      goal: json['goal'] as String? ?? '',
      llmConfig: LLMConfig.fromJson(_asObjectMap(json['llmConfig'])),
      decisionModelConfig: json['decisionModelConfig'] is Map
          ? DecisionModelConfig.fromJson(
              _asObjectMap(json['decisionModelConfig']),
            )
          : null,
      messages: messagesValue is List
          ? messagesValue
                .whereType<Map>()
                .map((value) => AgentMessage.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      context: _asObjectMap(json['context']),
      plan: planValue is Map
          ? HarnessPlan.fromJson(_asObjectMap(planValue))
          : null,
      toolPolicy: ToolPolicy.fromJson(_asObjectMap(json['toolPolicy'])),
      skillSelection: skillSelectionValue is Map
          ? SkillSelectionSpec.fromJson(_asObjectMap(skillSelectionValue))
          : const SkillSelectionSpec(),
      skillPolicy: skillPolicyValue is Map
          ? SkillPolicy.fromJson(_asObjectMap(skillPolicyValue))
          : SkillPolicy(),
      limits: RunLimits.fromJson(_asObjectMap(json['limits'])),
      routingPolicy: routingPolicyValue is Map
          ? ModelRoutingPolicy.fromJson(_asObjectMap(routingPolicyValue))
          : null,
      workspaceContext: workspaceContextValue is Map
          ? WorkspaceExecutionContext.fromJson(
              _asObjectMap(workspaceContextValue),
            )
          : null,
    );
  }
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

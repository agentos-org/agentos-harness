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

enum CommandPriority { control, work }

/// Determines how a submitted turn is placed relative to other work.
///
/// Drafts are durable user intent, but are not dispatchable until promoted.
/// Steering interrupts the active model request and redirects its current Run.
enum TurnQueueMode { append, insertNext, draft, steer }

enum ConfigApplyScope { futureTurns, pendingTurns, specificTurn }

enum ToolPolicyApplyScope {
  futureTurns,
  pendingTurns,
  specificTurn,
  currentAndFutureTurns,
}

sealed class HarnessCommand {
  final String commandId;
  final String threadId;
  final String? actorId;

  const HarnessCommand({
    required this.commandId,
    required this.threadId,
    this.actorId,
  });

  CommandPriority get priority;

  /// Higher values are selected first when a queue has more than one ready
  /// command. Control commands retain precedence over turn work.
  int get dispatchPriority => priority == CommandPriority.control ? 2 : 0;

  /// Draft commands remain visible in the queue but must not be dispatched.
  bool get dispatchable => true;

  String get type;
}

final class SubmitTurn extends HarnessCommand {
  final String input;
  final List<AgentContentPart> inputContentParts;
  final LLMConfig? llmConfigOverride;
  final DecisionModelConfig? decisionModelConfigOverride;
  final List<AgentMessage> messages;
  final Map<String, Object?> state;
  final ToolPolicy? toolPolicy;
  final SkillSelectionSpec? skillSelection;
  final SkillPolicy? skillPolicy;
  final RunLimits? limits;
  final HarnessPlan? plan;
  final String? turnId;
  final String? runId;
  final String? parentTurnId;
  final ModelRoutingPolicy? routingPolicy;
  final TurnQueueMode queueMode;
  final WorkspaceExecutionContext? workspaceContext;

  const SubmitTurn({
    required super.commandId,
    required super.threadId,
    required this.input,
    this.inputContentParts = const [],
    super.actorId,
    this.llmConfigOverride,
    this.decisionModelConfigOverride,
    this.messages = const [],
    this.state = const {},
    this.toolPolicy,
    this.skillSelection,
    this.skillPolicy,
    this.limits,
    this.plan,
    this.turnId,
    this.runId,
    this.parentTurnId,
    this.routingPolicy,
    this.queueMode = TurnQueueMode.append,
    this.workspaceContext,
  });

  @override
  CommandPriority get priority => queueMode == TurnQueueMode.steer
      ? CommandPriority.control
      : CommandPriority.work;

  @override
  int get dispatchPriority => switch (queueMode) {
    TurnQueueMode.append => 0,
    TurnQueueMode.insertNext => 1,
    TurnQueueMode.draft => -1,
    TurnQueueMode.steer => 2,
  };

  @override
  bool get dispatchable => queueMode != TurnQueueMode.draft;

  SubmitTurn copyWithQueueMode(TurnQueueMode value) => SubmitTurn(
    commandId: commandId,
    threadId: threadId,
    input: input,
    inputContentParts: inputContentParts,
    actorId: actorId,
    llmConfigOverride: llmConfigOverride,
    decisionModelConfigOverride: decisionModelConfigOverride,
    messages: messages,
    state: state,
    toolPolicy: toolPolicy,
    skillSelection: skillSelection,
    skillPolicy: skillPolicy,
    limits: limits,
    plan: plan,
    turnId: turnId,
    runId: runId,
    parentTurnId: parentTurnId,
    routingPolicy: routingPolicy,
    queueMode: value,
    workspaceContext: workspaceContext,
  );

  @override
  String get type => 'submit_turn';
}

/// Changes the workspace bound to an idle Thread.
///
/// The host resolves [workspaceContext] from its registered workspace store;
/// callers must not use this command to register arbitrary paths.
final class SetThreadWorkspace extends HarnessCommand {
  final WorkspaceExecutionContext? workspaceContext;
  final int? expectedBindingVersion;

  const SetThreadWorkspace({
    required super.commandId,
    required super.threadId,
    super.actorId,
    required this.workspaceContext,
    this.expectedBindingVersion,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'set_thread_workspace';
}

final class StopTurn extends HarnessCommand {
  final String targetTurnId;

  const StopTurn({
    required super.commandId,
    required super.threadId,
    required this.targetTurnId,
    super.actorId,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'stop_turn';
}

final class PauseRun extends HarnessCommand {
  final String targetRunId;

  const PauseRun({
    required super.commandId,
    required super.threadId,
    required this.targetRunId,
    super.actorId,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'pause_run';
}

final class ResumeRun extends HarnessCommand {
  final String targetRunId;

  /// Current local ModelKit budget for upgrading an old output-limit pause.
  final ({String model, int maxTokens})? modelKitOutputBudget;

  const ResumeRun({
    this.modelKitOutputBudget,
    required super.commandId,
    required super.threadId,
    required this.targetRunId,
    super.actorId,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'resume_run';
}

final class EditAndResend extends HarnessCommand {
  final String targetTurnId;
  final String newInput;
  final LLMConfig? llmConfigOverride;
  final DecisionModelConfig? decisionModelConfigOverride;
  final SkillSelectionSpec? skillSelection;
  final SkillPolicy? skillPolicy;
  final ModelRoutingPolicy? routingPolicy;

  const EditAndResend({
    required super.commandId,
    required super.threadId,
    required this.targetTurnId,
    required this.newInput,
    super.actorId,
    this.llmConfigOverride,
    this.decisionModelConfigOverride,
    this.toolPolicy,
    this.skillSelection,
    this.skillPolicy,
    this.routingPolicy,
  });

  final ToolPolicy? toolPolicy;
  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'edit_and_resend';
}

/// Edits the latest still-relevant instruction without requiring the caller
/// to race another request to discover its turn id.
///
/// [expectedTurnId] is an optional optimistic-concurrency guard. When set,
/// the command is applied only if it still resolves to that latest turn.
final class EditLatestAndResend extends HarnessCommand {
  final String newInput;
  final List<AgentContentPart> inputContentParts;
  final String? expectedTurnId;
  final LLMConfig? llmConfigOverride;
  final DecisionModelConfig? decisionModelConfigOverride;
  final ToolPolicy? toolPolicy;
  final SkillSelectionSpec? skillSelection;
  final SkillPolicy? skillPolicy;
  final ModelRoutingPolicy? routingPolicy;

  const EditLatestAndResend({
    required super.commandId,
    required super.threadId,
    required this.newInput,
    this.inputContentParts = const [],
    super.actorId,
    this.expectedTurnId,
    this.llmConfigOverride,
    this.decisionModelConfigOverride,
    this.toolPolicy,
    this.skillSelection,
    this.skillPolicy,
    this.routingPolicy,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'edit_latest_and_resend';
}

/// Moves a durable draft into the dispatchable “next” position.
final class PromoteDraft extends HarnessCommand {
  final String targetTurnId;

  const PromoteDraft({
    required super.commandId,
    required super.threadId,
    required this.targetTurnId,
    super.actorId,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'promote_draft';
}

/// Removes a draft before it creates a run or external side effect.
final class DiscardDraft extends HarnessCommand {
  final String targetTurnId;

  const DiscardDraft({
    required super.commandId,
    required super.threadId,
    required this.targetTurnId,
    super.actorId,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'discard_draft';
}

/// Reorders a draft before [beforeTurnId], or to the end when it is null.
final class ReorderDraft extends HarnessCommand {
  final String targetTurnId;
  final String? beforeTurnId;

  const ReorderDraft({
    required super.commandId,
    required super.threadId,
    required this.targetTurnId,
    this.beforeTurnId,
    super.actorId,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'reorder_draft';
}

final class UpdateDefaultLLMConfig extends HarnessCommand {
  final LLMConfig llmConfig;
  final ConfigApplyScope scope;
  final String? targetTurnId;

  const UpdateDefaultLLMConfig({
    required super.commandId,
    required super.threadId,
    required this.llmConfig,
    super.actorId,
    this.scope = ConfigApplyScope.pendingTurns,
    this.targetTurnId,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'update_default_llm_config';
}

final class UpdateDefaultToolPolicy extends HarnessCommand {
  final ToolPolicy toolPolicy;
  final ToolPolicyApplyScope scope;
  final String? targetTurnId;

  const UpdateDefaultToolPolicy({
    required super.commandId,
    required super.threadId,
    required this.toolPolicy,
    super.actorId,
    this.scope = ToolPolicyApplyScope.pendingTurns,
    this.targetTurnId,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'update_default_tool_policy';
}

final class RebindPausedRun extends HarnessCommand {
  final String targetRunId;
  final LLMConfig llmConfig;

  const RebindPausedRun({
    required super.commandId,
    required super.threadId,
    required this.targetRunId,
    required this.llmConfig,
    super.actorId,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'rebind_paused_run';
}

final class ResolveApproval extends HarnessCommand {
  final String targetRunId;
  final String callId;
  final bool approved;
  final String? reason;
  final String? bindingHash;
  final bool rememberForThread;

  const ResolveApproval({
    required super.commandId,
    required super.threadId,
    required this.targetRunId,
    required this.callId,
    required this.approved,
    super.actorId,
    this.reason,
    this.bindingHash,
    this.rememberForThread = false,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'resolve_approval';
}

/// Revokes remembered permissions belonging to this actor in the thread.
final class RevokeAuthorizationGrants extends HarnessCommand {
  final String? grantId;
  const RevokeAuthorizationGrants({
    required super.commandId,
    required super.threadId,
    super.actorId,
    this.grantId,
  });
  @override
  CommandPriority get priority => CommandPriority.control;
  @override
  String get type => 'revoke_authorization_grants';
}

/// Supplies a value for a plan step that is waiting at a human-input gate.
final class ResolveHumanInput extends HarnessCommand {
  final String targetRunId;
  final String stepId;
  final Object? value;
  final String? bindingHash;

  const ResolveHumanInput({
    required super.commandId,
    required super.threadId,
    required this.targetRunId,
    required this.stepId,
    required this.value,
    super.actorId,
    this.bindingHash,
  });

  @override
  CommandPriority get priority => CommandPriority.control;

  @override
  String get type => 'resolve_human_input';
}

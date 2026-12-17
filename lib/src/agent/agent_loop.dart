import 'package:opentool_dart/opentool_client.dart';

import '../api/harness_result.dart';
import '../context/context_manager.dart';
import '../context/llm_config.dart';
import '../context/decision_model_config.dart';
import '../control/execution_control.dart';
import '../control/harness_clock.dart';
import '../control/tool_authorization.dart';
import '../core/limits.dart';
import '../observability/trace.dart';
import '../observability/usage_hook.dart';
import '../skills/skill_coordinator.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_discovery.dart';
import '../tools/tool_policy.dart';
import '../tools/tool_router.dart';
import '../workspace/workspace.dart';
import 'model_capabilities.dart';
import 'model_executor.dart';
import 'model_selection.dart';
import 'no_progress.dart';
export 'no_progress.dart';

final class AgentLoopRequest {
  final String threadId;
  final String? actorId;
  final String? turnId;
  final String? runId;

  /// Fencing token for the active Run owner, forwarded to model/tool adapters.
  final String? runLeaseId;
  final String? stepId;
  final String? modelProfileId;
  final ModelSelectionRole? routingRole;
  final String? routingBindingKey;
  final ModelRoutingPolicy? routingPolicy;
  final ModelRateLimits? rateLimits;
  final String goal;

  /// Original user instruction used when authorizing workspace access.
  final String? userWorkspaceInput;

  /// A delegated loop cannot itself create further subagents.
  final bool allowSubagents;
  final Future<bool> Function(
    String parentCallId,
    ToolDefinition tool,
    FunctionCall call,
  )?
  approveSubagentToolCall;
  final Future<void> Function(String parentCallId)? abandonSubagentApproval;
  final LLMConfig llmConfig;
  final List<AgentMessage> messages;
  final Map<String, Object?> state;
  final String? domain;
  final ToolPolicy toolPolicy;
  final ToolPolicy Function()? currentToolPolicy;

  /// Changes when authorization is revoked or its instruction/scope changes.
  final int Function()? authorizationRevisionProvider;

  /// Rejects a prepared workspace call if the live binding has changed.
  final void Function()? validateWorkspaceBinding;
  final bool Function(String callId)? usesRememberedApproval;
  final bool Function(String callId)? hasPendingApproval;

  /// Host emits the bound request once it has prepared a trusted preview.
  final bool approvalEventsOwnedByHost;

  /// Re-read operator-managed tool preferences before each model request.
  final Future<Set<String>> Function()? disabledToolIdsProvider;
  final ToolDiscoveryPolicy toolDiscoveryPolicy;
  final RunLimits limits;
  final HarnessClock clock;

  /// The Run's absolute deadline, retained across loop resumes and plan steps.
  final DateTime? deadline;
  final int initialSequence;
  final bool appendGoal;
  final int initialTurnCount;

  /// Model requests already used in the current execution segment.
  final int initialSegmentTurnCount;

  /// Tool calls already used in the current continuous execution segment.
  final int initialSegmentToolCallCount;
  final List<ToolCallRecord> initialToolCalls;
  final List<FunctionCall> initialFunctionCalls;
  final SkillActivation? skillActivation;
  final Future<void> Function(List<AgentMessage>, String, Map<String, Object?>)?
  refreshSkills;
  final ModelCapabilities? modelCapabilities;
  final HarnessTraceSink? traceSink;
  final HarnessTraceOptions traceOptions;
  final Future<void> Function()? assertOwnership;

  /// Called after each completed model response so the Engine can enforce
  /// cumulative Run-level usage limits.
  final Future<void> Function(ModelUsage usage)? onModelUsage;

  /// Persist a completed exchange before starting the next model request.
  final Future<void> Function(AgentLoopResult progress)? onCheckpoint;

  /// Gives the Engine a chance to apply remaining Run-level budget before the
  /// Provider call. The callback may reject the request before any external
  /// model work occurs.
  final Future<ModelRequest> Function(ModelRequest request)?
  prepareModelRequest;
  final bool requireProviderFencing;
  final DecisionModelConfig? decisionModel;
  final WorkspaceExecutionContext? workspaceContext;
  final int workspaceBindingVersion;

  /// Null disables repeated-outcome detection for an explicitly managed loop.
  final NoProgressPolicy? noProgressPolicy;
  final Future<ToolAuthorizationResult> Function(
    ToolDefinition tool,
    FunctionCall functionCall,
  )?
  classifyToolAuthorization;
  final Future<ToolAuthorizationResult> Function(
    ToolDefinition tool,
    FunctionCall call,
    Map<String, Object?> context,
  )?
  classifyToolAuthorizationWithContext;

  /// Legacy compatibility field. Decision models no longer dispatch tools.
  @Deprecated(
    'System One selects tools; the inference model supplies arguments.',
  )
  final bool decisionModelDirectCallEnabled;

  AgentLoopRequest({
    this.threadId = 'local-thread',
    this.actorId,
    this.turnId,
    this.runId,
    this.runLeaseId,
    this.stepId,
    this.modelProfileId,
    this.routingRole,
    this.routingBindingKey,
    this.routingPolicy,
    this.rateLimits,
    required this.goal,
    this.userWorkspaceInput,
    this.allowSubagents = true,
    this.approveSubagentToolCall,
    this.abandonSubagentApproval,
    required this.llmConfig,
    List<AgentMessage> messages = const [],
    Map<String, Object?> state = const {},
    this.domain,
    ToolPolicy? toolPolicy,
    this.currentToolPolicy,
    this.authorizationRevisionProvider,
    this.validateWorkspaceBinding,
    this.usesRememberedApproval,
    this.hasPendingApproval,
    this.approvalEventsOwnedByHost = false,
    this.disabledToolIdsProvider,
    this.toolDiscoveryPolicy = const ToolDiscoveryPolicy(),
    this.limits = const RunLimits(),
    this.clock = const SystemHarnessClock(),
    this.deadline,
    this.initialSequence = 0,
    this.appendGoal = true,
    this.initialTurnCount = 0,
    this.initialSegmentTurnCount = 0,
    this.initialSegmentToolCallCount = 0,
    List<ToolCallRecord> initialToolCalls = const [],
    List<FunctionCall> initialFunctionCalls = const [],
    this.skillActivation,
    this.refreshSkills,
    this.modelCapabilities,
    this.traceSink,
    this.traceOptions = const HarnessTraceOptions(),
    this.assertOwnership,
    this.onModelUsage,
    this.onCheckpoint,
    this.prepareModelRequest,
    this.requireProviderFencing = false,
    this.decisionModel,
    this.workspaceContext,
    this.workspaceBindingVersion = 0,
    this.noProgressPolicy = const BoundedNoProgressPolicy(),
    this.classifyToolAuthorization,
    this.classifyToolAuthorizationWithContext,
    @Deprecated('System One no longer dispatches tool calls.')
    this.decisionModelDirectCallEnabled = true,
  }) : messages = List.unmodifiable(messages),
       state = Map.unmodifiable(state),
       toolPolicy = toolPolicy ?? ToolPolicy(),
       initialToolCalls = List.unmodifiable(initialToolCalls),
       initialFunctionCalls = List.unmodifiable(initialFunctionCalls) {
    if (threadId.trim().isEmpty) {
      throw ArgumentError.value(threadId, 'threadId', 'must not be empty');
    }
    if (goal.trim().isEmpty) {
      throw ArgumentError.value(goal, 'goal', 'must not be empty');
    }
    final decisionModelErrors = decisionModel?.validate() ?? const <String>[];
    if (decisionModelErrors.isNotEmpty) {
      throw ArgumentError(decisionModelErrors.join('; '));
    }
    if (initialSequence < 0) {
      throw ArgumentError.value(
        initialSequence,
        'initialSequence',
        'must not be negative',
      );
    }
    if (initialTurnCount < 0) {
      throw ArgumentError.value(
        initialTurnCount,
        'initialTurnCount',
        'must not be negative',
      );
    }
    if (initialSegmentToolCallCount < 0) {
      throw ArgumentError.value(
        initialSegmentToolCallCount,
        'initialSegmentToolCallCount',
        'must not be negative',
      );
    }
    if (initialSegmentTurnCount < 0) {
      throw ArgumentError.value(
        initialSegmentTurnCount,
        'initialSegmentTurnCount',
        'must not be negative',
      );
    }
  }
}

enum AgentLoopExitReason { completed, yielded, paused, cancelled, failed }

final class AgentLoopResult {
  final AgentMessage? finalMessage;
  final List<AgentMessage> messages;
  final int turns;
  final List<ToolCallRecord> toolCalls;
  final HarnessError? error;
  final int lastSequence;
  final AgentLoopExitReason exitReason;
  final String? yieldReason;
  final List<String> contextArtifactIds;
  final SkillActivation? skillActivation;

  AgentLoopResult({
    this.finalMessage,
    List<AgentMessage> messages = const [],
    required this.turns,
    List<ToolCallRecord> toolCalls = const [],
    this.error,
    this.lastSequence = 0,
    this.exitReason = AgentLoopExitReason.completed,
    this.yieldReason,
    List<String> contextArtifactIds = const [],
    this.skillActivation,
  }) : messages = List.unmodifiable(messages),
       toolCalls = List.unmodifiable(toolCalls),
       contextArtifactIds = List.unmodifiable(contextArtifactIds);
}

/// The Harness-owned inner agent loop.
///
typedef ToolApprovalHandler = Future<bool> Function(
  ToolDefinition tool,
  FunctionCall functionCall,
);

abstract interface class AgentLoop {
  Future<AgentLoopResult> run(
    AgentLoopRequest request, {
    required ContextManager contextManager,
    required ModelExecutor modelExecutor,
    required ToolCatalog toolCatalog,
    required ToolSelector toolSelector,
    required ToolRouter toolRouter,
    required AgentEventSink events,
    ExecutionControl? control,
    ToolApprovalHandler? approveToolCall,
    HarnessUsageHook? usageHook,
  });
}

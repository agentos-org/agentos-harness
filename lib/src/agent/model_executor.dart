import 'dart:convert';

import 'package:opentool_dart/opentool_client.dart';

import '../api/harness_result.dart';
import '../context/llm_config.dart';
import '../control/execution_control.dart';
import '../core/limits.dart';
import '../events/harness_event.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_policy.dart';
import '../workspace/workspace.dart';
import 'agent_message.dart';
import 'model_attempt_timing.dart';
import 'model_capabilities.dart';
import 'model_selection.dart';

export 'agent_message.dart';

final class ModelRequest {
  /// Correlation fields are carried here so a provider adapter can attach
  /// diagnostics to the same Harness scope when it emits model chunks.
  final String? threadId;
  final String? turnId;
  final String? runId;

  /// Stable Harness idempotency key for this model invocation.
  final String? idempotencyKey;

  /// Fencing token for the worker that owns this Run, when lease ownership is
  /// enabled. Provider adapters may reject a request carrying an old token.
  final String? runLeaseId;
  final String? stepId;
  final String? modelProfileId;
  final ModelSelectionRole? routingRole;
  final String? routingBindingKey;
  final ModelRoutingPolicy? routingPolicy;
  final ModelRateLimits? rateLimits;
  final List<AgentMessage> messages;
  final LLMConfig llmConfig;
  final List<ToolDefinition> tools;

  /// The policy that governs provider-side dynamic tool calls.
  ///
  /// Most model adapters only return function calls to [HarnessAgentLoop],
  /// which applies this policy itself. Adapters that let a provider execute a
  /// tool during [ModelExecutor.complete] (for example Codex `dynamicTools`) use these
  /// fields to preserve the same authorization boundary.
  final ToolPolicy toolPolicy;
  final Future<bool> Function(ToolDefinition tool, FunctionCall functionCall)?
  approveToolCall;

  /// Number of tool calls already accounted for in the active Harness Run.
  /// Provider-owned loops use this to enforce the Run-wide limit before
  /// invoking another dynamic tool.
  final int toolCallCount;
  final RunLimits limits;
  final ExecutionControl? control;

  /// Per-call telemetry only. Excluded from wire requests and receipt keys.
  final ModelAttemptTiming? timing;

  /// Live transport-only signal. This never enters events, receipts, model
  /// input, or the tool accumulator.
  final void Function(int units, int upstreamMs, int stagedMs)?
  onStagedProgress;
  final ModelCapabilities? modelCapabilities;
  final WorkspaceExecutionContext? workspaceContext;
  final int workspaceBindingVersion;

  ModelRequest({
    this.threadId,
    this.turnId,
    this.runId,
    this.idempotencyKey,
    this.runLeaseId,
    this.stepId,
    this.modelProfileId,
    this.routingRole,
    this.routingBindingKey,
    this.routingPolicy,
    this.rateLimits,
    required List<AgentMessage> messages,
    required this.llmConfig,
    List<ToolDefinition> tools = const [],
    ToolPolicy? toolPolicy,
    this.approveToolCall,
    this.toolCallCount = 0,
    this.limits = const RunLimits(),
    this.control,
    this.timing,
    this.onStagedProgress,
    this.modelCapabilities,
    this.workspaceContext,
    this.workspaceBindingVersion = 0,
  }) : messages = List.unmodifiable(messages),
       tools = List.unmodifiable(tools),
       toolPolicy = toolPolicy ?? ToolPolicy();

  /// Resolve per attempt. A model that supports reasoning may have it
  /// disabled for this request, including during truncation recovery.
  Duration get effectiveFirstProgressTimeout {
    final explicit = limits.explicitModelFirstProgressTimeout;
    if (explicit != null) return explicit;
    final options = llmConfig.providerOptions ?? const <String, Object?>{};
    if (modelCapabilities?.supportsStreaming == false ||
        options['stream'] == false) {
      return limits.modelFirstProgressTimeout;
    }
    // Match the OpenAI transport's option aliases and effort precedence.
    final effort = options['reasoningEffort'] ?? options['reasoning_effort'];
    final thinking =
        options['enableThinking'] ??
        options['enable_thinking'] ??
        options['enableReasoning'] ??
        options['enable_reasoning'];
    const off = {'none', 'off', 'disabled'};
    final enabled = effort is String && effort.trim().isNotEmpty
        ? !off.contains(effort.trim().toLowerCase())
        : thinking == true;
    return enabled
        ? const Duration(minutes: 5)
        : limits.modelFirstProgressTimeout;
  }

  ModelRequest copyWith({
    String? threadId,
    String? turnId,
    String? runId,
    String? idempotencyKey,
    String? runLeaseId,
    String? stepId,
    String? modelProfileId,
    ModelSelectionRole? routingRole,
    String? routingBindingKey,
    ModelRoutingPolicy? routingPolicy,
    ModelRateLimits? rateLimits,
    List<AgentMessage>? messages,
    LLMConfig? llmConfig,
    List<ToolDefinition>? tools,
    ToolPolicy? toolPolicy,
    Future<bool> Function(ToolDefinition tool, FunctionCall functionCall)?
    approveToolCall,
    int? toolCallCount,
    RunLimits? limits,
    ExecutionControl? control,
    ModelAttemptTiming? timing,
    void Function(int units, int upstreamMs, int stagedMs)? onStagedProgress,
    ModelCapabilities? modelCapabilities,
    WorkspaceExecutionContext? workspaceContext,
    int? workspaceBindingVersion,
  }) {
    return ModelRequest(
      threadId: threadId ?? this.threadId,
      turnId: turnId ?? this.turnId,
      runId: runId ?? this.runId,
      idempotencyKey: idempotencyKey ?? this.idempotencyKey,
      runLeaseId: runLeaseId ?? this.runLeaseId,
      stepId: stepId ?? this.stepId,
      modelProfileId: modelProfileId ?? this.modelProfileId,
      routingRole: routingRole ?? this.routingRole,
      routingBindingKey: routingBindingKey ?? this.routingBindingKey,
      routingPolicy: routingPolicy ?? this.routingPolicy,
      rateLimits: rateLimits ?? this.rateLimits,
      messages: messages ?? this.messages,
      llmConfig: llmConfig ?? this.llmConfig,
      tools: tools ?? this.tools,
      toolPolicy: toolPolicy ?? this.toolPolicy,
      approveToolCall: approveToolCall ?? this.approveToolCall,
      toolCallCount: toolCallCount ?? this.toolCallCount,
      limits: limits ?? this.limits,
      control: control ?? this.control,
      timing: timing ?? this.timing,
      onStagedProgress: onStagedProgress ?? this.onStagedProgress,
      modelCapabilities: modelCapabilities ?? this.modelCapabilities,
      workspaceContext: workspaceContext ?? this.workspaceContext,
      workspaceBindingVersion:
          workspaceBindingVersion ?? this.workspaceBindingVersion,
    );
  }
}

/// Optional tokenizer boundary used for pre-call cumulative input budgeting.
/// Provider adapters may supply an exact tokenizer, or use
/// [ConservativeUtf8ModelInputTokenEstimator] when a conservative estimate is
/// preferable. The Engine does not assume a tokenizer by default because
/// tokenization is provider/model specific.
abstract interface class ModelInputTokenEstimator {
  int estimateInputTokens(ModelRequest request);
}

final class ConservativeUtf8ModelInputTokenEstimator
    implements ModelInputTokenEstimator {
  const ConservativeUtf8ModelInputTokenEstimator();

  @override
  int estimateInputTokens(ModelRequest request) {
    final payload = <String, Object?>{
      'messages': request.messages.map((message) => message.toJson()).toList(),
      'tools': request.tools.map((tool) => tool.toModelSchema()).toList(),
    };
    final bytes = utf8.encode(jsonEncode(payload)).length;
    return bytes + request.messages.length * 8 + request.tools.length * 16;
  }
}

enum ModelFinishReason { stop, toolCall, length, contentFilter, error, unknown }

final class ModelUsage {
  final int? inputTokens;
  final int? outputTokens;
  final int? totalTokens;

  /// Input tokens served from the provider's prompt cache, when reported.
  final int? cachedInputTokens;

  const ModelUsage({
    this.inputTokens,
    this.outputTokens,
    this.totalTokens,
    this.cachedInputTokens,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'totalTokens': totalTokens,
    if (cachedInputTokens != null) 'cachedInputTokens': cachedInputTokens,
  };

  factory ModelUsage.fromJson(Map<String, Object?> json) => ModelUsage(
    inputTokens: (json['inputTokens'] as num?)?.toInt(),
    outputTokens: (json['outputTokens'] as num?)?.toInt(),
    totalTokens: (json['totalTokens'] as num?)?.toInt(),
    cachedInputTokens: (json['cachedInputTokens'] as num?)?.toInt(),
  );
}

final class ModelUsageValidationException implements Exception {
  final List<String> errors;
  final bool incomplete;

  const ModelUsageValidationException(this.errors, {this.incomplete = false});

  @override
  String toString() => 'Invalid model usage: ${errors.join('; ')}';
}

/// Validates provider-reported usage before it is persisted or added to a
/// Run's cumulative budget. Unknown fields remain allowed, but known counts
/// must be non-negative and internally consistent.
List<String> validateModelUsage(ModelUsage usage) {
  final errors = <String>[];
  if (usage.inputTokens != null && usage.inputTokens! < 0) {
    errors.add('inputTokens must not be negative');
  }
  if (usage.outputTokens != null && usage.outputTokens! < 0) {
    errors.add('outputTokens must not be negative');
  }
  if (usage.totalTokens != null && usage.totalTokens! < 0) {
    errors.add('totalTokens must not be negative');
  }
  final cached = usage.cachedInputTokens;
  if (cached != null &&
      (cached < 0 ||
          (usage.inputTokens != null && cached > usage.inputTokens!))) {
    errors.add(
      'cachedInputTokens must be a non-negative subset of inputTokens',
    );
  }
  if (usage.inputTokens != null &&
      usage.outputTokens != null &&
      usage.totalTokens != null &&
      usage.totalTokens != usage.inputTokens! + usage.outputTokens!) {
    errors.add('totalTokens must equal inputTokens + outputTokens');
  }
  return List.unmodifiable(errors);
}

void validateModelUsageOrThrow(ModelUsage usage) {
  final errors = validateModelUsage(usage);
  if (errors.isNotEmpty) throw ModelUsageValidationException(errors);
}

const upstreamFormatErrorCode = 'upstream_format_error';

final class ModelResponse {
  final AgentMessage? message;
  final List<FunctionCall> functionCalls;

  /// Tool calls completed inside a provider-owned agent turn.
  ///
  /// The ordinary Harness loop receives [functionCalls] and executes them
  /// itself. Provider protocols that execute registered tools internally can
  /// return their audited records here so the outer Run result still exposes
  /// the same provider-neutral tool-call summary.
  final List<ToolCallRecord> toolCalls;
  final ModelFinishReason finishReason;
  final ModelUsage usage;

  /// A definitive but unusable provider reply. Its usage is still billed and
  /// the error survives model receipt replay.
  final HarnessError? responseError;

  /// True when the response came from a completed Harness model receipt.
  final bool replayed;

  ModelResponse({
    this.message,
    List<FunctionCall> functionCalls = const [],
    List<ToolCallRecord> toolCalls = const [],
    this.finishReason = ModelFinishReason.unknown,
    this.usage = const ModelUsage(),
    this.responseError,
    this.replayed = false,
  }) : functionCalls = List.unmodifiable(functionCalls),
       toolCalls = List.unmodifiable(toolCalls);

  ModelResponse copyWith({bool? replayed}) => ModelResponse(
    message: message,
    functionCalls: functionCalls,
    toolCalls: toolCalls,
    finishReason: finishReason,
    usage: usage,
    responseError: responseError,
    replayed: replayed ?? this.replayed,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'message': message?.toJson(),
    'functionCalls': functionCalls.map((call) => call.toJson()).toList(),
    'toolCalls': toolCalls.map((call) => call.toJson()).toList(),
    'finishReason': finishReason.name,
    'usage': usage.toJson(),
    if (responseError != null) 'responseError': responseError!.toJson(),
  };

  factory ModelResponse.fromJson(Map<String, Object?> json) {
    final finishName = json['finishReason'] as String?;
    final finishReason = ModelFinishReason.values.firstWhere(
      (value) => value.name == finishName,
      orElse: () => ModelFinishReason.unknown,
    );
    final messageValue = json['message'];
    final callsValue = json['functionCalls'];
    final toolCallsValue = json['toolCalls'];
    final usageValue = json['usage'];
    final errorValue = json['responseError'];
    return ModelResponse(
      message: messageValue is Map
          ? AgentMessage.fromJson(
              messageValue.map((key, value) => MapEntry(key.toString(), value)),
            )
          : null,
      functionCalls: callsValue is List
          ? callsValue
                .whereType<Map>()
                .map(
                  (value) => FunctionCall.fromJson(
                    value.map((key, value) => MapEntry(key.toString(), value)),
                  ),
                )
                .toList()
          : const [],
      toolCalls: toolCallsValue is List
          ? toolCallsValue
                .whereType<Map>()
                .map(
                  (value) => ToolCallRecord.fromJson(
                    value.map((key, value) => MapEntry(key.toString(), value)),
                  ),
                )
                .toList()
          : const [],
      finishReason: finishReason,
      usage: usageValue is Map
          ? ModelUsage.fromJson(
              usageValue.map((key, value) => MapEntry(key.toString(), value)),
            )
          : const ModelUsage(),
      responseError: errorValue is Map
          ? HarnessError.fromJson(
              errorValue.map((key, value) => MapEntry(key.toString(), value)),
            )
          : null,
    );
  }
}

typedef AgentEventSink = Future<void> Function(HarnessEvent event);

/// Provider-specific model calls are implemented behind this boundary.
abstract interface class ModelExecutor {
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  });
}

/// Optional model boundary that rejects a request unless the supplied Run
/// lease token is still current at the provider edge.
abstract interface class FencedModelExecutor {
  Future<ModelResponse> completeFenced(
    ModelRequest request, {
    required AgentEventSink events,
    required String runLeaseId,
  });
}

final class ModelProviderCapabilityException implements Exception {
  final String message;

  const ModelProviderCapabilityException(this.message);

  @override
  String toString() => message;
}

/// Optional provider hook for transports that can abort an in-flight request.
/// Cooperative adapters should still observe [ModelRequest.control].
abstract interface class CancellableModelExecutor {
  Future<void> cancel(ModelRequest request);
}

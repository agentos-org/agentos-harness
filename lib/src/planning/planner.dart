import 'dart:convert';

import '../api/harness_result.dart';
import '../agent/model_capabilities.dart';
import '../agent/model_executor.dart';
import '../agent/model_selection.dart';
import '../context/llm_config.dart';
import '../control/execution_control.dart';
import '../control/harness_clock.dart';
import '../core/limits.dart';
import '../core/plan.dart';
import '../core/plan_output_contract.dart';
import '../events/harness_event.dart';
import '../observability/usage_hook.dart';
import 'complexity.dart';
import '../skills/skill_catalog.dart';
import '../skills/skill_coordinator.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_arguments.dart';
import '../tools/tool_policy.dart';

final class PlanningRequest {
  final String threadId;
  final String? turnId;
  final String? runId;

  /// Fencing token for the worker that owns this Run, when available.
  final String? runLeaseId;
  final String? modelProfileId;
  final ModelSelectionRole? routingRole;
  final String? routingBindingKey;
  final ModelRoutingPolicy? routingPolicy;
  final ModelRateLimits? rateLimits;
  final String goal;
  final LLMConfig llmConfig;
  final Map<String, Object?> context;
  final HarnessPlan? existingPlan;
  final ToolCatalogSnapshot catalog;
  final SkillCatalogSnapshot? skillCatalog;
  final SkillActivation? skillActivation;
  final ToolPolicy toolPolicy;
  final ModelCapabilities? modelCapabilities;
  final ExecutionControl? control;
  final HarnessClock clock;
  final AgentEventSink? events;
  final HarnessUsageHook? usageHook;

  /// Optional Engine-owned model boundary for receipts, fencing and budgets.
  final ModelExecutor? executionModelExecutor;
  final RunLimits limits;
  final TaskComplexity? complexity;
  final ComplexityBudgetProfile? complexityBudget;
  final Future<void> Function()? assertOwnership;

  /// Called after each planner model response so the Engine can enforce
  /// cumulative Run-level usage limits across planning and AgentLoop calls.
  final Future<void> Function(ModelUsage usage)? onModelUsage;

  /// Gives the Engine a chance to apply remaining Run-level budget before the
  /// planner Provider call.
  final Future<ModelRequest> Function(ModelRequest request)?
  prepareModelRequest;
  final bool requireProviderFencing;

  PlanningRequest({
    required this.threadId,
    this.turnId,
    this.runId,
    this.runLeaseId,
    this.modelProfileId,
    this.routingRole,
    this.routingBindingKey,
    this.routingPolicy,
    this.rateLimits,
    required this.goal,
    required this.llmConfig,
    Map<String, Object?> context = const {},
    this.existingPlan,
    required this.catalog,
    this.skillCatalog,
    this.skillActivation,
    ToolPolicy? toolPolicy,
    this.modelCapabilities,
    this.control,
    this.clock = const SystemHarnessClock(),
    this.events,
    this.usageHook,
    this.executionModelExecutor,
    this.limits = const RunLimits(),
    this.complexity,
    this.complexityBudget,
    this.assertOwnership,
    this.onModelUsage,
    this.prepareModelRequest,
    this.requireProviderFencing = false,
  }) : context = Map.unmodifiable(context),
       toolPolicy = toolPolicy ?? ToolPolicy();
}

/// Produces a structured plan independently from AgentLoop execution.
abstract interface class HarnessPlanner {
  Future<HarnessPlan?> plan(PlanningRequest request);
}

/// The result of reviewing a freshly generated plan before execution starts.
enum PlannerCritiqueAction { accept, replace, reject }

extension PlannerCritiqueActionWireName on PlannerCritiqueAction {
  String get wireName => switch (this) {
    PlannerCritiqueAction.accept => 'accept',
    PlannerCritiqueAction.replace => 'replace',
    PlannerCritiqueAction.reject => 'reject',
  };
}

final class PlannerCritique {
  final PlannerCritiqueAction action;
  final String? rationale;
  final HarnessPlan? plan;

  const PlannerCritique({required this.action, this.rationale, this.plan});

  Map<String, Object?> toJson() => <String, Object?>{
    'action': action.wireName,
    'rationale': rationale,
    'plan': plan?.toJson(),
  };
}

/// The decision returned after a plan step gives the planner new evidence.
enum PlannerReplanAction { continueExecution, replace, complete, fail }

extension PlannerReplanActionWireName on PlannerReplanAction {
  String get wireName => switch (this) {
    PlannerReplanAction.continueExecution => 'continue',
    PlannerReplanAction.replace => 'replace',
    PlannerReplanAction.complete => 'complete',
    PlannerReplanAction.fail => 'fail',
  };
}

final class PlannerReplanDecision {
  final PlannerReplanAction action;
  final String? rationale;
  final HarnessPlan? plan;

  const PlannerReplanDecision({
    required this.action,
    this.rationale,
    this.plan,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'action': action.wireName,
    'rationale': rationale,
    'plan': plan?.toJson(),
  };
}

/// A bounded observation passed to an adaptive planner after a step result.
final class PlanExecutionObservation {
  final HarnessPlan plan;
  final StepResult latestStep;
  final List<StepResult> stepResults;
  final List<ToolCallRecord> toolCalls;
  final int replanCount;

  PlanExecutionObservation({
    required this.plan,
    required this.latestStep,
    required List<StepResult> stepResults,
    List<ToolCallRecord> toolCalls = const [],
    this.replanCount = 0,
  }) : stepResults = List.unmodifiable(stepResults),
       toolCalls = List.unmodifiable(toolCalls) {
    if (replanCount < 0) {
      throw ArgumentError.value(
        replanCount,
        'replanCount',
        'must not be negative',
      );
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'plan': plan.toJson(),
    'latestStep': latestStep.toJson(),
    'stepResults': stepResults.map((step) => step.toJson()).toList(),
    'toolCalls': toolCalls.map((call) => call.toJson()).toList(),
    'replanCount': replanCount,
  };
}

/// Optional extension of [HarnessPlanner] for critic/re-plan execution.
///
/// The Engine owns the loop and its revision budget. Implementations only
/// decide whether a plan is acceptable and how to react to bounded runtime
/// observations; they cannot bypass the Engine's plan validation boundary.
abstract interface class AdaptiveHarnessPlanner implements HarnessPlanner {
  /// Enables the Engine-owned critic/re-plan loop for this planner.
  ///
  /// Keeping this opt-in preserves the one-request [LLMPlanner] behavior for
  /// existing integrations; callers that want adaptive planning can enable it
  /// explicitly without changing the [HarnessPlanner] contract.
  bool get adaptivePlanningEnabled;

  /// When true, successful steps also trigger a re-plan check. The default
  /// LLM planner leaves this false and re-plans on failed/skipped steps only.
  bool get replanAfterSuccessfulStep;

  Future<PlannerCritique> critique(PlanningRequest request, HarnessPlan plan);

  Future<PlannerReplanDecision> replan(
    PlanningRequest request,
    PlanExecutionObservation observation,
  );
}

final class PassThroughPlanner implements HarnessPlanner {
  const PassThroughPlanner();

  @override
  Future<HarnessPlan?> plan(PlanningRequest request) async =>
      request.existingPlan;
}

/// Raised when an LLM returns a plan that is not safe or structurally valid.
///
/// Planner output is treated as untrusted input. The engine must fail closed
/// instead of silently turning malformed JSON into an executable plan.
final class PlannerOutputException implements Exception {
  final String message;

  const PlannerOutputException(this.message);

  @override
  String toString() => message;
}

final class PlannerCritiqueException implements Exception {
  final String message;

  const PlannerCritiqueException(this.message);

  @override
  String toString() => message;
}

final class PlannerReplanException implements Exception {
  final String message;

  const PlannerReplanException(this.message);

  @override
  String toString() => message;
}

/// Uses the configured [ModelExecutor] to produce a structured Harness plan.
///
/// The initial plan request is always tool-free. Set
/// [adaptivePlanningEnabled] to enable the optional critic/re-plan callbacks;
/// the Engine then invokes them at bounded lifecycle points. When this is an
/// [LLMPlanner], the default complexity policy may also enable the same loop
/// automatically for a `complex` decision; callers that need a strict
/// one-request contract can provide a custom [ComplexityPolicy]. Every
/// returned plan is validated against the current tool catalog, policy, Skill
/// scope, DAG, and configured limits before it can execute. A model can opt
/// out of planning by returning `{"plan":null}`.
final class LLMPlanner implements AdaptiveHarnessPlanner {
  final ModelExecutor modelExecutor;
  final int maxSteps;
  final int maxStepAttempts;
  final int maxCatalogTools;
  final int maxPromptCharacters;
  final int maxOutputTokens;
  final bool forceJsonResponse;
  @override
  final bool adaptivePlanningEnabled;
  @override
  final bool replanAfterSuccessfulStep;

  LLMPlanner({
    required this.modelExecutor,
    this.maxSteps = 12,
    this.maxStepAttempts = 3,
    this.maxCatalogTools = 128,
    this.maxPromptCharacters = 32000,
    this.maxOutputTokens = 2048,
    this.forceJsonResponse = true,
    this.adaptivePlanningEnabled = false,
    this.replanAfterSuccessfulStep = false,
  }) {
    if (maxSteps <= 0) throw ArgumentError.value(maxSteps, 'maxSteps');
    if (maxStepAttempts <= 0) {
      throw ArgumentError.value(maxStepAttempts, 'maxStepAttempts');
    }
    if (maxCatalogTools <= 0) {
      throw ArgumentError.value(maxCatalogTools, 'maxCatalogTools');
    }
    if (maxPromptCharacters <= 0) {
      throw ArgumentError.value(maxPromptCharacters, 'maxPromptCharacters');
    }
    if (maxOutputTokens <= 0) {
      throw ArgumentError.value(maxOutputTokens, 'maxOutputTokens');
    }
  }

  @override
  Future<HarnessPlan?> plan(PlanningRequest request) async {
    final existingPlan = request.existingPlan;
    if (existingPlan != null) return existingPlan;

    final decoded = await _completeJsonRequest(
      request,
      prompt: _buildPrompt(request),
      operation: 'planner',
    );
    return _planFromJson(decoded, request);
  }

  @override
  Future<PlannerCritique> critique(
    PlanningRequest request,
    HarnessPlan plan,
  ) async {
    final decoded = await _completeJsonRequest(
      request,
      prompt: _buildCritiquePrompt(request, plan),
      operation: 'planner critic',
    );
    return _critiqueFromJson(decoded, request);
  }

  @override
  Future<PlannerReplanDecision> replan(
    PlanningRequest request,
    PlanExecutionObservation observation,
  ) async {
    final decoded = await _completeJsonRequest(
      request,
      prompt: _buildReplanPrompt(request, observation),
      operation: 'planner replan',
    );
    return _replanFromJson(decoded, request);
  }

  Future<Object?> _completeJsonRequest(
    PlanningRequest request, {
    required String prompt,
    required String operation,
  }) async {
    request.control?.throwIfInterrupted();
    await request.assertOwnership?.call();
    final rawModelRequest = _modelRequest(request, prompt);
    final modelRequest =
        await request.prepareModelRequest?.call(rawModelRequest) ??
        rawModelRequest;
    final startedAt = DateTime.now().toUtc();
    final response = await _completeModel(
      request,
      modelRequest,
      operation: operation,
    );
    request.control?.throwIfInterrupted();
    if (!response.replayed) {
      await request.onModelUsage?.call(response.usage);
      await _notifyUsage(
        request.usageHook,
        ModelUsageSample(
          threadId: request.threadId,
          turnId: request.turnId,
          runId: request.runId,
          model: request.llmConfig.model,
          usage: response.usage,
          startedAt: startedAt,
          completedAt: DateTime.now().toUtc(),
        ),
      );
    }

    if (response.finishReason == ModelFinishReason.error) {
      throw PlannerOutputException('$operation model returned an error');
    }
    return _decodeResponse(response);
  }

  ModelRequest _modelRequest(PlanningRequest request, String prompt) {
    final plannerLimits = _plannerLimits(request.limits);
    final providerOptions = <String, Object?>{
      ...?request.llmConfig.providerOptions,
      'stream': false,
      if (forceJsonResponse)
        'responseFormat': <String, Object?>{'type': 'json_object'},
    };
    final plannerConfig = request.llmConfig.copyWith(
      providerOptions: providerOptions,
      maxTokens: _min(request.llmConfig.maxTokens, maxOutputTokens),
    );
    return ModelRequest(
      threadId: request.threadId,
      turnId: request.turnId,
      runId: request.runId,
      runLeaseId: request.runLeaseId,
      modelProfileId: request.modelProfileId,
      routingRole: request.routingRole,
      routingBindingKey: request.routingBindingKey,
      routingPolicy: request.routingPolicy,
      rateLimits: request.rateLimits,
      messages: <AgentMessage>[
        AgentMessage(role: AgentMessageRole.system, content: _systemPrompt),
        AgentMessage(role: AgentMessageRole.user, content: prompt),
      ],
      llmConfig: plannerConfig,
      tools: const [],
      limits: plannerLimits,
      control: request.control,
      modelCapabilities: request.modelCapabilities,
    );
  }

  Future<ModelResponse> _completeModel(
    PlanningRequest planningRequest,
    ModelRequest modelRequest, {
    String operation = 'planner',
  }) async {
    final control = planningRequest.control;
    final executor = planningRequest.executionModelExecutor ?? modelExecutor;
    try {
      final events = planningRequest.events ?? _ignoreModelEvent;
      final modelOperation = planningRequest.requireProviderFencing
          ? _completeFencedModel(executor, modelRequest, events)
          : executor.complete(modelRequest, events: events);
      final raced = control == null
          ? modelOperation
          : Future.any<ModelResponse>(<Future<ModelResponse>>[
              modelOperation,
              control.whenCancelled.then<ModelResponse>((_) {
                throw const ExecutionCancelled();
              }),
            ]);
      final deadline = planningRequest.clock
          .delay(modelRequest.limits.modelTimeout)
          .then<ModelResponse>((_) {
            control?.requestCancel();
            throw ExecutionTimedOut(operation);
          });
      return await Future.any<ModelResponse>(<Future<ModelResponse>>[
        raced,
        deadline,
      ]);
    } on ExecutionCancelled {
      await _cancelModel(executor, modelRequest);
      rethrow;
    } on ExecutionTimedOut {
      await _cancelModel(executor, modelRequest);
      rethrow;
    } catch (error, stackTrace) {
      if (control?.cancelRequested == true) {
        await _cancelModel(executor, modelRequest);
        throw const ExecutionCancelled();
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<ModelResponse> _completeFencedModel(
    ModelExecutor executor,
    ModelRequest request,
    AgentEventSink events,
  ) {
    final leaseId = request.runLeaseId;
    final fenced = executor;
    if (leaseId == null || fenced is! FencedModelExecutor) {
      throw const ModelProviderCapabilityException(
        'Provider fencing is required but the planner model adapter does not '
        'expose FencedModelExecutor with a Run lease token',
      );
    }
    return (fenced as FencedModelExecutor).completeFenced(
      request,
      events: events,
      runLeaseId: leaseId,
    );
  }

  Future<void> _cancelModel(
    ModelExecutor executor,
    ModelRequest request,
  ) async {
    final cancellable = executor;
    if (cancellable is CancellableModelExecutor) {
      try {
        await (cancellable as CancellableModelExecutor)
            .cancel(request)
            .timeout(const Duration(seconds: 2), onTimeout: () {});
      } catch (_) {
        // Cancellation is best effort; the primary interruption remains.
      }
    }
  }

  RunLimits _plannerLimits(RunLimits limits) {
    return RunLimits(
      maxDuration: limits.maxDuration,
      modelTimeout: limits.modelTimeout,
      toolTimeout: limits.toolTimeout,
      maxAgentTurns: 1,
      maxToolCalls: 0,
      maxContextTokens: limits.maxContextTokens,
      maxOutputTokens: _min(limits.maxOutputTokens, maxOutputTokens),
      maxToolSchemaTokens: 0,
      maxToolResultTokens: limits.maxToolResultTokens,
      maxExposedTools: 1,
      maxParallelism: 1,
      maxPlanRevisions: limits.maxPlanRevisions,
      maxTotalInputTokens: limits.maxTotalInputTokens,
      maxTotalOutputTokens: limits.maxTotalOutputTokens,
      maxTotalTokens: limits.maxTotalTokens,
    );
  }

  String _buildPrompt(PlanningRequest request) {
    final payload = <String, Object?>{
      ..._planningPayload(request),
      'output':
          'Return {"plan":null} for a simple goal, otherwise return a plan object.',
    };
    return _bound(jsonEncode(payload));
  }

  String _buildCritiquePrompt(PlanningRequest request, HarnessPlan plan) {
    final payload = <String, Object?>{
      ..._planningPayload(request),
      'candidatePlan': plan.toJson(),
      'instruction':
          'Review candidatePlan before execution. Return exactly one JSON object '
          'with action accept, replace, or reject. Use replace only when a '
          'different validated plan is necessary. A replacement must include '
          'plan with the same schema as the candidate plan.',
    };
    return _bound(jsonEncode(payload));
  }

  String _buildReplanPrompt(
    PlanningRequest request,
    PlanExecutionObservation observation,
  ) {
    final payload = <String, Object?>{
      ..._planningPayload(request),
      'observation': observation.toJson(),
      'instruction':
          'Use the observation to decide the next safe action. Return exactly '
          'one JSON object with action continue, replace, complete, or fail. '
          'Use replace only when a different validated plan is needed, and '
          'include the replacement plan. Use complete only when the goal is '
          'already satisfied. Use fail when recovery is not safe.',
    };
    return _bound(jsonEncode(payload));
  }

  Map<String, Object?> _planningPayload(PlanningRequest request) {
    final tools = request.catalog.tools
        .where(
          (tool) => tool.available && request.toolPolicy.canExpose(tool.toolId),
        )
        .where(
          (tool) => request.skillActivation?.allowsTool(tool.toolId) ?? true,
        )
        .take(maxCatalogTools)
        .map(
          (tool) => <String, Object?>{
            'toolId': tool.toolId,
            'functionName': tool.functionName,
            'description': tool.description,
            'riskLevel': tool.riskLevel.wireName,
            'inputSchema': tool.inputSchema,
          },
        )
        .toList(growable: false);
    final activeSkills = request.skillActivation?.selectedReferences
        .map((reference) => reference.toJson())
        .toList(growable: false);
    return <String, Object?>{
      'goal': request.goal,
      'context': request.context,
      'activeSkills': activeSkills ?? const [],
      'allowedTools': tools,
      'limits': <String, Object?>{
        'maxSteps': maxSteps,
        'maxStepAttempts': maxStepAttempts,
      },
      if (request.complexity != null)
        'complexity': request.complexity!.wireName,
      if (request.complexityBudget != null)
        'complexityBudget': request.complexityBudget!.toJson(),
    };
  }

  PlannerCritique _critiqueFromJson(Object? value, PlanningRequest request) {
    if (value is! Map) {
      throw const PlannerOutputException(
        'Planner critic output must be a JSON object',
      );
    }
    final root = _asObjectMap(value);
    final rawAction = root['action'] ?? root['decision'];
    final action = _critiqueAction(rawAction);
    if (action == null) {
      throw const PlannerOutputException(
        'Planner critic must return action accept, replace, or reject',
      );
    }
    final plan = root.containsKey('plan') && root['plan'] != null
        ? _planFromJson(root['plan'], request)
        : null;
    if (action == PlannerCritiqueAction.replace && plan == null) {
      throw const PlannerOutputException(
        'Planner critic replacement must include a plan',
      );
    }
    if (action != PlannerCritiqueAction.replace && plan != null) {
      throw const PlannerOutputException(
        'Planner critic may include a plan only for replace',
      );
    }
    return PlannerCritique(
      action: action,
      rationale: _nonEmptyString(root['rationale'] ?? root['reason']),
      plan: plan,
    );
  }

  PlannerReplanDecision _replanFromJson(
    Object? value,
    PlanningRequest request,
  ) {
    if (value is! Map) {
      throw const PlannerOutputException(
        'Planner replan output must be a JSON object',
      );
    }
    final root = _asObjectMap(value);
    final rawAction = root['action'] ?? root['decision'];
    final action = rawAction == null && root.containsKey('steps')
        ? PlannerReplanAction.replace
        : _replanAction(rawAction);
    if (action == null) {
      throw const PlannerOutputException(
        'Planner replan must return action continue, replace, complete, or fail',
      );
    }
    final plan = root.containsKey('plan') && root['plan'] != null
        ? _planFromJson(root['plan'], request)
        : rawAction == null && root.containsKey('steps')
        ? _planFromJson(root, request)
        : null;
    if (action == PlannerReplanAction.replace && plan == null) {
      throw const PlannerOutputException(
        'Planner replan replacement must include a plan',
      );
    }
    if (action != PlannerReplanAction.replace && plan != null) {
      throw const PlannerOutputException(
        'Planner replan may include a plan only for replace',
      );
    }
    return PlannerReplanDecision(
      action: action,
      rationale: _nonEmptyString(root['rationale'] ?? root['reason']),
      plan: plan,
    );
  }

  PlannerCritiqueAction? _critiqueAction(Object? value) {
    final normalized = _wireValue(value);
    return switch (normalized) {
      'accept' => PlannerCritiqueAction.accept,
      'replace' => PlannerCritiqueAction.replace,
      'reject' => PlannerCritiqueAction.reject,
      _ => null,
    };
  }

  PlannerReplanAction? _replanAction(Object? value) {
    final normalized = _wireValue(value);
    return switch (normalized) {
      'continue' ||
      'continueexecution' ||
      'continue_execution' => PlannerReplanAction.continueExecution,
      'replace' => PlannerReplanAction.replace,
      'complete' => PlannerReplanAction.complete,
      'fail' => PlannerReplanAction.fail,
      _ => null,
    };
  }

  String? _wireValue(Object? value) {
    if (value is! String) return null;
    return value.trim().toLowerCase().replaceAll('-', '_');
  }

  Object? _decodeResponse(ModelResponse response) {
    final content = response.message?.content.trim() ?? '';
    if (content.isNotEmpty) return _decodeJsonText(content);
    if (response.functionCalls.isNotEmpty) {
      final arguments = response.functionCalls.first.arguments;
      return arguments;
    }
    throw const PlannerOutputException(
      'The planner model returned neither JSON content nor a function call',
    );
  }

  Object _decodeJsonText(String content) {
    final normalized = _stripCodeFence(content);
    try {
      return jsonDecode(normalized);
    } on FormatException catch (error) {
      // Some compatible endpoints prepend a short explanation even when they
      // were asked for JSON. Recover only an object-shaped suffix/payload.
      final start = normalized.indexOf('{');
      final end = normalized.lastIndexOf('}');
      if (start >= 0 && end > start) {
        try {
          return jsonDecode(normalized.substring(start, end + 1));
        } on FormatException {
          // Report the original parsing failure below.
        }
      }
      throw PlannerOutputException('Planner output is not valid JSON: $error');
    }
  }

  HarnessPlan? _planFromJson(Object? value, PlanningRequest request) {
    if (value is! Map) {
      throw const PlannerOutputException(
        'Planner output must be a JSON object',
      );
    }
    final root = _asObjectMap(value);
    if (root.containsKey('plan') && root['plan'] == null) return null;
    final planValue = root['plan'] ?? root;
    if (planValue is! Map) {
      throw const PlannerOutputException(
        'Planner field `plan` must be an object',
      );
    }
    final planJson = _asObjectMap(planValue);
    final stepsValue = planJson['steps'];
    if (stepsValue is! List || stepsValue.isEmpty) {
      throw const PlannerOutputException(
        'A non-null planner result must contain at least one step',
      );
    }
    if (stepsValue.length > maxSteps) {
      throw PlannerOutputException(
        'Planner returned ${stepsValue.length} steps; maxSteps is $maxSteps',
      );
    }

    final rawPlanId = planJson['planId'];
    if (rawPlanId != null && _nonEmptyString(rawPlanId) == null) {
      throw const PlannerOutputException(
        'Planner field `planId` must be a string',
      );
    }
    final planId =
        _nonEmptyString(rawPlanId) ??
        '${request.runId ?? request.turnId ?? request.threadId}-llm-plan';
    final rawVersion = planJson['version'];
    final version = rawVersion == null ? 1 : _positiveInt(rawVersion);
    if (version == null) {
      throw const PlannerOutputException(
        'Planner field `version` must be a positive integer',
      );
    }
    final steps = <PlanStepSpec>[];
    for (var index = 0; index < stepsValue.length; index++) {
      final raw = stepsValue[index];
      if (raw is! Map) {
        throw PlannerOutputException('Planner step $index must be an object');
      }
      steps.add(_stepFromJson(_asObjectMap(raw), index, request));
    }
    _validateDag(steps);
    return HarnessPlan(planId: planId, version: version, steps: steps);
  }

  PlanStepSpec _stepFromJson(
    Map<String, Object?> json,
    int index,
    PlanningRequest request,
  ) {
    final stepId = _nonEmptyString(json['stepId']) ?? 'step-${index + 1}';
    final title =
        _nonEmptyString(json['title']) ??
        _nonEmptyString(json['input']) ??
        'Step ${index + 1}';
    final kindName = _nonEmptyString(json['kind']) ?? PlanStepKind.agent.name;
    final kind = PlanStepKind.values.where((value) => value.name == kindName);
    if (kind.isEmpty) {
      throw PlannerOutputException('Unknown plan step kind: $kindName');
    }
    final dependsOn = _stringList(json['dependsOn']);
    if (json['dependsOn'] != null && json['dependsOn'] is! List) {
      throw PlannerOutputException('Step $stepId dependsOn must be an array');
    }
    final input = _nonEmptyString(json['input']);
    final toolId = _nonEmptyString(json['toolId']);
    final functionName = _nonEmptyString(json['functionName']);
    final rawArguments = json['arguments'];
    if (rawArguments != null && rawArguments is! Map) {
      throw PlannerOutputException('Step $stepId arguments must be an object');
    }
    final arguments = _asObjectMap(json['arguments']);
    final rawArgumentBindings = json['argumentBindings'];
    if (rawArgumentBindings != null && rawArgumentBindings is! Map) {
      throw PlannerOutputException(
        'Step $stepId argumentBindings must be an object',
      );
    }
    final argumentBindings = _asStringMap(
      rawArgumentBindings,
      subject: 'Step $stepId argumentBindings',
    );
    final rawInputBinding = json['inputBinding'];
    if (rawInputBinding != null && rawInputBinding is! String) {
      throw PlannerOutputException(
        'Step $stepId inputBinding must be a string',
      );
    }
    final inputBinding = _nonEmptyString(rawInputBinding);
    final rawMaxAttempts = json['maxAttempts'];
    final maxAttempts = rawMaxAttempts == null
        ? 1
        : _positiveInt(rawMaxAttempts);
    if (maxAttempts == null) {
      throw PlannerOutputException(
        'Step $stepId maxAttempts must be a positive integer',
      );
    }
    if (maxAttempts > maxStepAttempts) {
      throw PlannerOutputException(
        'Step $stepId requests $maxAttempts attempts; '
        'maxStepAttempts is $maxStepAttempts',
      );
    }

    var normalizedToolId = toolId;
    var normalizedFunctionName = functionName;
    if (kind.first == PlanStepKind.tool) {
      final match = _resolveTool(
        request,
        stepId: stepId,
        toolId: toolId,
        functionName: functionName,
      );
      final validationError = const ToolArgumentValidator().validate(
        match,
        arguments,
        subject: 'Tool step $stepId',
      );
      if (validationError != null) {
        throw PlannerOutputException(validationError);
      }
      normalizedToolId ??= match.toolId;
      normalizedFunctionName ??= match.functionName;
    }

    final rawContinueOnFailure = json['continueOnFailure'];
    if (rawContinueOnFailure != null && rawContinueOnFailure is! bool) {
      throw PlannerOutputException(
        'Step $stepId continueOnFailure must be a boolean',
      );
    }
    final rawMetadata = json['metadata'];
    if (rawMetadata != null && rawMetadata is! Map) {
      throw PlannerOutputException('Step $stepId metadata must be an object');
    }
    final rawOutputContract = json['outputContract'];
    if (rawOutputContract != null && rawOutputContract is! Map) {
      throw PlannerOutputException(
        'Step $stepId outputContract must be an object',
      );
    }
    PlanStepOutputContract? outputContract;
    if (rawOutputContract is Map) {
      try {
        outputContract = PlanStepOutputContract.fromJson(
          _asObjectMap(rawOutputContract),
        );
      } on FormatException catch (error) {
        throw PlannerOutputException(
          'Step $stepId outputContract is invalid: $error',
        );
      }
      final contractErrors = outputContract.validateDefinition();
      if (contractErrors.isNotEmpty) {
        throw PlannerOutputException(
          'Step $stepId outputContract is invalid: '
          '${contractErrors.join('; ')}',
        );
      }
    }

    return PlanStepSpec(
      stepId: stepId,
      title: title,
      kind: kind.first,
      dependsOn: dependsOn,
      input: input,
      toolId: normalizedToolId,
      functionName: normalizedFunctionName,
      arguments: arguments,
      argumentBindings: argumentBindings,
      inputBinding: inputBinding,
      maxAttempts: maxAttempts,
      continueOnFailure: rawContinueOnFailure as bool? ?? false,
      metadata: _asObjectMap(json['metadata']),
      outputContract: outputContract,
    );
  }

  ToolDefinition _resolveTool(
    PlanningRequest request, {
    required String stepId,
    required String? toolId,
    required String? functionName,
  }) {
    if (toolId == null && functionName == null) {
      throw PlannerOutputException(
        'Tool step $stepId must specify toolId or functionName',
      );
    }
    final matches = request.catalog.tools
        .where((tool) {
          if (!tool.available || !request.toolPolicy.canExpose(tool.toolId)) {
            return false;
          }
          if (!(request.skillActivation?.allowsTool(tool.toolId) ?? true)) {
            return false;
          }
          if (toolId != null && tool.toolId != toolId) return false;
          if (functionName != null &&
              tool.functionName != functionName &&
              tool.targetFunctionName != functionName) {
            return false;
          }
          return true;
        })
        .toList(growable: false);
    if (matches.isEmpty) {
      throw PlannerOutputException(
        'Tool step $stepId references an unavailable or denied tool',
      );
    }
    if (matches.length > 1 && functionName == null) {
      throw PlannerOutputException(
        'Tool step $stepId must specify functionName when toolId has multiple functions',
      );
    }
    return matches.first;
  }

  void _validateDag(List<PlanStepSpec> steps) {
    final ids = <String>{};
    for (final step in steps) {
      if (!ids.add(step.stepId)) {
        throw PlannerOutputException('Duplicate plan step: ${step.stepId}');
      }
    }
    for (final step in steps) {
      for (final dependency in step.dependsOn) {
        if (dependency == step.stepId || !ids.contains(dependency)) {
          throw PlannerOutputException(
            'Step ${step.stepId} has an invalid dependency: $dependency',
          );
        }
      }
      final references = <String?>[
        step.inputBinding,
        ...step.argumentBindings.values,
      ];
      for (final reference in references) {
        if (reference == null) continue;
        final referencedStep = _referencedStepId(reference);
        if (referencedStep == null) {
          throw PlannerOutputException(
            'Step ${step.stepId} has an invalid data binding: $reference',
          );
        }
        if (!step.dependsOn.contains(referencedStep)) {
          throw PlannerOutputException(
            'Step ${step.stepId} must depend on data source $referencedStep',
          );
        }
      }
    }

    final visiting = <String>{};
    final visited = <String>{};
    final byId = {for (final step in steps) step.stepId: step};
    void visit(String id) {
      if (visiting.contains(id)) {
        throw PlannerOutputException(
          'Planner returned a cyclic dependency graph',
        );
      }
      if (!visited.add(id)) return;
      visiting.add(id);
      for (final dependency in byId[id]!.dependsOn) {
        visit(dependency);
      }
      visiting.remove(id);
    }

    for (final step in steps) {
      visit(step.stepId);
    }
  }

  String _stripCodeFence(String value) {
    final trimmed = value.trim();
    if (!trimmed.startsWith('```')) return trimmed;
    final lines = trimmed.split('\n');
    if (lines.length >= 2 && lines.first.trim().startsWith('```')) {
      lines.removeAt(0);
      if (lines.isNotEmpty && lines.last.trim() == '```') lines.removeLast();
    }
    return lines.join('\n').trim();
  }

  String _bound(String value) {
    if (value.length <= maxPromptCharacters) return value;
    return '${value.substring(0, maxPromptCharacters)}\n[planner input truncated]';
  }

  int _min(int left, int right) => left < right ? left : right;

  String? _nonEmptyString(Object? value) {
    if (value is! String || value.trim().isEmpty) return null;
    return value.trim();
  }

  int? _positiveInt(Object? value) {
    final integer = switch (value) {
      int value => value,
      num value when value.isFinite && value == value.truncate() =>
        value.toInt(),
      String value => int.tryParse(value),
      _ => null,
    };
    return integer == null || integer <= 0 ? null : integer;
  }

  List<String> _stringList(Object? value) {
    if (value is! List) return const [];
    return value
        .whereType<String>()
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
  }

  Map<String, Object?> _asObjectMap(Object? value) {
    if (value is Map<String, Object?>) return value;
    if (value is Map) {
      return value.map((key, value) => MapEntry(key.toString(), value));
    }
    return const {};
  }

  Map<String, String> _asStringMap(Object? value, {required String subject}) {
    if (value == null) return const {};
    if (value is! Map) {
      throw PlannerOutputException('$subject must be an object');
    }
    final bindings = <String, String>{};
    for (final entry in value.entries) {
      if (entry.key is! String || entry.key.trim().isEmpty) {
        throw PlannerOutputException('$subject keys must be non-empty strings');
      }
      if (entry.value is! String || (entry.value as String).trim().isEmpty) {
        throw PlannerOutputException(
          '$subject values must be non-empty strings',
        );
      }
      bindings[entry.key as String] = (entry.value as String).trim();
    }
    return Map.unmodifiable(bindings);
  }

  String? _referencedStepId(String? expression) {
    if (expression == null || !expression.startsWith(r'$steps.')) return null;
    final stepId = expression.substring(r'$steps.'.length).split('.').first;
    return stepId.isEmpty ? null : stepId;
  }

  Future<void> _notifyUsage(
    HarnessUsageHook? hook,
    ModelUsageSample sample,
  ) async {
    if (hook == null) return;
    try {
      await hook.onSample(sample);
    } catch (_) {
      // Usage is observational and must not change planner behavior.
    }
  }

  static Future<void> _ignoreModelEvent(HarnessEvent event) async {}

  static const _systemPrompt = '''
You are the planning component of an Agent Harness. Return ONLY one JSON object
matching the schema requested by the user message. Do not call tools and do
not put markdown around the JSON.

For a simple goal that does not benefit from a plan, return {"plan":null}.
Otherwise return:
{
  "plan": {
    "planId": "optional-stable-name",
    "version": 1,
    "steps": [
      {
        "stepId": "unique-id",
        "title": "short human-readable title",
        "kind": "agent|tool|approval|verification|parallel|retry|humanInput",
        "dependsOn": [],
        "input": "agent instruction when applicable",
        "toolId": "catalog tool id when kind is tool",
        "functionName": "catalog function name when kind is tool",
        "arguments": {},
        "argumentBindings": {},
        "inputBinding": null,
        "maxAttempts": 1,
        "continueOnFailure": false,
        "metadata": {},
        "outputContract": null
      }
    ]
  }
}

Use only tools from the supplied allowedTools list. Never invent a tool id or
function name. Keep the plan minimal, ordered by dependencies, and within the
provided step limits. Tool arguments must be JSON objects.
When a step's result must satisfy a structured contract, `outputContract` may
specify `source` (`data` or `output`) and a JSON-schema subset using `type`,
`required`, `properties`, `items`, `enum`, and bounded length/number fields.

When the user message requests a critic decision, return
{"action":"accept|replace|reject","rationale":"..."} and include "plan"
only for replace. When it requests a re-plan decision, return
{"action":"continue|replace|complete|fail","rationale":"..."} and include
"plan" only for replace. Never invent tools in a replacement plan.
''';
}

/// Deterministic baseline planner for explicit multi-step language. A domain
/// planner or an LLM planner can replace it without changing the engine.
final class RuleBasedPlanner implements HarnessPlanner {
  final int maxSteps;

  const RuleBasedPlanner({this.maxSteps = 8}) : assert(maxSteps > 0);

  @override
  Future<HarnessPlan?> plan(PlanningRequest request) async {
    if (request.existingPlan != null) return request.existingPlan;
    final segments = _split(request.goal);
    if (segments.length < 2) return null;

    final bounded = segments.take(maxSteps).toList(growable: false);
    final steps = <PlanStepSpec>[];
    for (var index = 0; index < bounded.length; index++) {
      steps.add(
        PlanStepSpec(
          stepId: 'step-${index + 1}',
          title: bounded[index],
          input: bounded[index],
          kind: PlanStepKind.agent,
          dependsOn: index == 0 ? const [] : ['step-$index'],
        ),
      );
    }
    return HarnessPlan(
      planId: '${request.runId ?? request.turnId ?? request.threadId}-plan',
      version: 1,
      steps: steps,
    );
  }

  List<String> _split(String goal) {
    final normalized = goal.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normalized.isEmpty) return const [];
    return normalized
        .split(
          RegExp(
            r'\s+(?:then|and then|after that|followed by)\s+|然后|接着|之后|并且|；|;|\n+',
            caseSensitive: false,
          ),
        )
        .map((value) => value.trim().replaceFirst(RegExp(r'^[，,。.]\s*'), ''))
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
  }
}

import '../core/limits.dart';
import '../core/plan.dart';
import '../context/decision_model_config.dart';
import '../skills/skill_coordinator.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_policy.dart';

/// Coarse execution tiers used to route a request to an appropriate budget.
///
/// This is intentionally a policy signal, not a claim about how difficult a
/// task is in the abstract. Hosts can replace [HeuristicComplexityPolicy] with
/// a domain-specific classifier without changing the Engine contract.
enum TaskComplexity { simple, standard, complex }

/// Identifies which classifier produced the persisted complexity decision.
enum ComplexityClassifierSource { heuristic, systemOne }

extension ComplexityClassifierSourceWireName on ComplexityClassifierSource {
  String get wireName => switch (this) {
    ComplexityClassifierSource.heuristic => 'heuristic',
    ComplexityClassifierSource.systemOne => 'system_one',
  };

  static ComplexityClassifierSource? tryParse(Object? value) {
    if (value is! String) return null;
    for (final source in ComplexityClassifierSource.values) {
      if (source.wireName == value || source.name == value) return source;
    }
    return null;
  }
}

/// Why a System One classification was not used and the heuristic was used
/// instead. These stable wire values are also consumed by the trace UI.
enum ComplexityFallbackReason {
  modelNotSelected,
  timeout,
  requestFailed,
  invalidAnswer,
  unknownComplexity,
  lowConfidence,
  heuristicFastPath,
}

extension ComplexityFallbackReasonWireName on ComplexityFallbackReason {
  String get wireName => switch (this) {
    ComplexityFallbackReason.modelNotSelected => 'model_not_selected',
    ComplexityFallbackReason.timeout => 'timeout',
    ComplexityFallbackReason.requestFailed => 'request_failed',
    ComplexityFallbackReason.invalidAnswer => 'invalid_answer',
    ComplexityFallbackReason.unknownComplexity => 'unknown_complexity',
    ComplexityFallbackReason.lowConfidence => 'low_confidence',
    ComplexityFallbackReason.heuristicFastPath => 'heuristic_fast_path',
  };

  static ComplexityFallbackReason? tryParse(Object? value) {
    if (value is! String) return null;
    for (final reason in ComplexityFallbackReason.values) {
      if (reason.wireName == value || reason.name == value) return reason;
    }
    return null;
  }
}

extension TaskComplexityWireName on TaskComplexity {
  String get wireName => name;

  static TaskComplexity? tryParse(Object? value) {
    if (value is! String) return null;
    for (final complexity in TaskComplexity.values) {
      if (complexity.name == value || complexity.wireName == value) {
        return complexity;
      }
    }
    return null;
  }
}

/// Optional caps applied to the caller's [RunLimits]. A cap never increases
/// a caller-supplied limit; the caller remains the hard upper bound.
final class ComplexityBudgetProfile {
  final Duration? maxDurationCap;
  final Duration? modelTimeoutCap;
  final Duration? toolTimeoutCap;
  final int? maxAgentTurnsCap;
  final int? maxToolCallsCap;
  final int? maxOutputTokensCap;
  final int? maxToolSchemaTokensCap;
  final int? maxToolResultTokensCap;
  final int? maxExposedToolsCap;
  final int? maxParallelismCap;
  final int? maxPlanRevisionsCap;
  final bool enableAdaptivePlanning;
  final bool replanAfterSuccessfulStep;

  const ComplexityBudgetProfile({
    this.maxDurationCap,
    this.modelTimeoutCap,
    this.toolTimeoutCap,
    this.maxAgentTurnsCap,
    this.maxToolCallsCap,
    this.maxOutputTokensCap,
    this.maxToolSchemaTokensCap,
    this.maxToolResultTokensCap,
    this.maxExposedToolsCap,
    this.maxParallelismCap,
    this.maxPlanRevisionsCap,
    this.enableAdaptivePlanning = false,
    this.replanAfterSuccessfulStep = false,
  });

  RunLimits applyTo(RunLimits base) => base.copyWith(
    maxDuration: base.continuous
        ? base.maxDuration
        : _minDuration(base.maxDuration, maxDurationCap),
    maxTotalDuration: base.maxTotalDuration,
    continuous: base.continuous,
    modelTimeout: base.continuous || modelTimeoutCap == null
        ? null
        : _minDuration(base.modelTimeout, modelTimeoutCap),
    toolTimeout: base.continuous
        ? base.toolTimeout
        : _minDuration(base.toolTimeout, toolTimeoutCap),
    maxAgentTurns: base.continuous
        ? base.maxAgentTurns
        : _minInt(base.maxAgentTurns, maxAgentTurnsCap),
    maxToolCalls: base.continuous
        ? base.maxToolCalls
        : _minInt(base.maxToolCalls, maxToolCallsCap),
    maxContextTokens: base.maxContextTokens,
    maxOutputTokens: _minInt(base.maxOutputTokens, maxOutputTokensCap),
    maxToolSchemaTokens: _minInt(
      base.maxToolSchemaTokens,
      maxToolSchemaTokensCap,
    ),
    maxToolResultTokens: _minInt(
      base.maxToolResultTokens,
      maxToolResultTokensCap,
    ),
    maxExposedTools: _minInt(base.maxExposedTools, maxExposedToolsCap),
    maxParallelism: _minInt(base.maxParallelism, maxParallelismCap),
    maxPlanRevisions: _minInt(base.maxPlanRevisions, maxPlanRevisionsCap),
    maxTotalInputTokens: base.maxTotalInputTokens,
    maxTotalOutputTokens: base.maxTotalOutputTokens,
    maxTotalTokens: base.maxTotalTokens,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'maxDurationCapMs': maxDurationCap?.inMilliseconds,
    'modelTimeoutCapMs': modelTimeoutCap?.inMilliseconds,
    'toolTimeoutCapMs': toolTimeoutCap?.inMilliseconds,
    'maxAgentTurnsCap': maxAgentTurnsCap,
    'maxToolCallsCap': maxToolCallsCap,
    'maxOutputTokensCap': maxOutputTokensCap,
    'maxToolSchemaTokensCap': maxToolSchemaTokensCap,
    'maxToolResultTokensCap': maxToolResultTokensCap,
    'maxExposedToolsCap': maxExposedToolsCap,
    'maxParallelismCap': maxParallelismCap,
    'maxPlanRevisionsCap': maxPlanRevisionsCap,
    'enableAdaptivePlanning': enableAdaptivePlanning,
    'replanAfterSuccessfulStep': replanAfterSuccessfulStep,
  };

  factory ComplexityBudgetProfile.fromJson(Map<String, Object?> json) {
    int? readInt(String key) => (json[key] as num?)?.toInt();
    Duration? readDuration(String key) {
      final value = (json[key] as num?)?.toInt();
      return value == null ? null : Duration(milliseconds: value);
    }

    return ComplexityBudgetProfile(
      maxDurationCap: readDuration('maxDurationCapMs'),
      modelTimeoutCap: readDuration('modelTimeoutCapMs'),
      toolTimeoutCap: readDuration('toolTimeoutCapMs'),
      maxAgentTurnsCap: readInt('maxAgentTurnsCap'),
      maxToolCallsCap: readInt('maxToolCallsCap'),
      maxOutputTokensCap: readInt('maxOutputTokensCap'),
      maxToolSchemaTokensCap: readInt('maxToolSchemaTokensCap'),
      maxToolResultTokensCap: readInt('maxToolResultTokensCap'),
      maxExposedToolsCap: readInt('maxExposedToolsCap'),
      maxParallelismCap: readInt('maxParallelismCap'),
      maxPlanRevisionsCap: readInt('maxPlanRevisionsCap'),
      enableAdaptivePlanning: json['enableAdaptivePlanning'] as bool? ?? false,
      replanAfterSuccessfulStep:
          json['replanAfterSuccessfulStep'] as bool? ?? false,
    );
  }
}

final class ComplexityRequest {
  final String goal;
  final Map<String, Object?> context;
  final ToolCatalogSnapshot catalog;
  final HarnessPlan? existingPlan;
  final ToolPolicy toolPolicy;
  final SkillActivation? skillActivation;
  final RunLimits limits;

  /// Model selected by the caller for this turn. A missing value selects the
  /// heuristic classification path.
  final DecisionModelConfig? decisionModel;

  ComplexityRequest({
    required this.goal,
    Map<String, Object?> context = const {},
    required this.catalog,
    this.existingPlan,
    ToolPolicy? toolPolicy,
    this.skillActivation,
    this.limits = const RunLimits(),
    this.decisionModel,
  }) : context = Map.unmodifiable(context),
       toolPolicy = toolPolicy ?? ToolPolicy();
}

/// The persisted result of complexity classification and budget routing.
final class ComplexityDecision {
  final TaskComplexity complexity;
  final int score;
  final double confidence;
  final String rationale;
  final ComplexityBudgetProfile budget;
  final RunLimits effectiveLimits;
  final ComplexityClassifierSource classifier;
  final ComplexityFallbackReason? fallbackReason;
  final double? systemOneConfidence;

  ComplexityDecision({
    required this.complexity,
    required this.score,
    required this.confidence,
    required this.rationale,
    required this.budget,
    required this.effectiveLimits,
    this.classifier = ComplexityClassifierSource.heuristic,
    this.fallbackReason,
    this.systemOneConfidence,
  }) {
    if (score < 0) throw ArgumentError.value(score, 'score');
    if (confidence < 0 || confidence > 1) {
      throw ArgumentError.value(confidence, 'confidence');
    }
    if (systemOneConfidence != null &&
        (systemOneConfidence! < 0 || systemOneConfidence! > 1)) {
      throw ArgumentError.value(systemOneConfidence, 'systemOneConfidence');
    }
    final errors = effectiveLimits.validate();
    if (errors.isNotEmpty) {
      throw ArgumentError.value(effectiveLimits, 'effectiveLimits', errors);
    }
  }

  bool get adaptivePlanningEnabled => budget.enableAdaptivePlanning;

  Map<String, Object?> toJson() => <String, Object?>{
    'complexity': complexity.wireName,
    'score': score,
    'confidence': confidence,
    'rationale': rationale,
    'classifier': classifier.wireName,
    'fallbackReason': fallbackReason?.wireName,
    'systemOneConfidence': systemOneConfidence,
    'budget': budget.toJson(),
    'effectiveLimits': effectiveLimits.toJson(),
  };

  factory ComplexityDecision.fromJson(Map<String, Object?> json) {
    final complexity = TaskComplexityWireName.tryParse(json['complexity']);
    if (complexity == null) {
      throw const FormatException('Invalid complexity decision');
    }
    final budgetValue = json['budget'];
    final limitsValue = json['effectiveLimits'];
    return ComplexityDecision(
      complexity: complexity,
      score: (json['score'] as num?)?.toInt() ?? 0,
      confidence: (json['confidence'] as num?)?.toDouble() ?? 0,
      rationale: json['rationale'] as String? ?? '',
      classifier:
          ComplexityClassifierSourceWireName.tryParse(json['classifier']) ??
          ComplexityClassifierSource.heuristic,
      fallbackReason: ComplexityFallbackReasonWireName.tryParse(
        json['fallbackReason'],
      ),
      systemOneConfidence: (json['systemOneConfidence'] as num?)?.toDouble(),
      budget: budgetValue is Map
          ? ComplexityBudgetProfile.fromJson(_asObjectMap(budgetValue))
          : const ComplexityBudgetProfile(),
      effectiveLimits: limitsValue is Map
          ? RunLimits.fromJson(_asObjectMap(limitsValue))
          : const RunLimits(),
    );
  }
}

abstract interface class ComplexityPolicy {
  Future<ComplexityDecision> classify(ComplexityRequest request);
}

/// A deterministic, zero-LLM-cost complexity classifier.
///
/// Profiles cap non-continuous runs while continuous runs retain the caller's
/// execution segment limits. Complex work can also use the Engine's bounded
/// adaptive planner loop when the configured planner supports it.
final class HeuristicComplexityPolicy implements ComplexityPolicy {
  final Map<TaskComplexity, ComplexityBudgetProfile> profiles;

  HeuristicComplexityPolicy({
    Map<TaskComplexity, ComplexityBudgetProfile>? profiles,
  }) : profiles = Map.unmodifiable(
         profiles ??
             const <TaskComplexity, ComplexityBudgetProfile>{
               TaskComplexity.simple: ComplexityBudgetProfile(
                 maxDurationCap: Duration(minutes: 2),
                 modelTimeoutCap: Duration(minutes: 2),
                 toolTimeoutCap: Duration(minutes: 2),
                 maxAgentTurnsCap: 8,
                 maxToolCallsCap: 12,
                 maxOutputTokensCap: 2048,
                 maxToolSchemaTokensCap: 4096,
                 maxToolResultTokensCap: 8192,
                 maxExposedToolsCap: 16,
                 maxParallelismCap: 1,
               ),
               TaskComplexity.standard: ComplexityBudgetProfile(
                 maxDurationCap: Duration(minutes: 10),
                 maxAgentTurnsCap: 24,
                 maxToolCallsCap: 48,
                 maxPlanRevisionsCap: 1,
               ),
               TaskComplexity.complex: ComplexityBudgetProfile(
                 enableAdaptivePlanning: true,
                 maxPlanRevisionsCap: 3,
               ),
             },
       );

  @override
  Future<ComplexityDecision> classify(ComplexityRequest request) async {
    var score = 0;
    final evidence = <String>[];
    final goal = request.goal.trim();
    final lowerGoal = goal.toLowerCase();

    if (goal.length > 180) {
      score++;
      evidence.add('long goal');
    }
    if (goal.length > 600) {
      score++;
      evidence.add('very long goal');
    }

    final connectorMatches = RegExp(
      r'\b(and then|then|after|before|first|next|finally|compare|versus|vs|step[- ]by[- ]step|multi[- ]step)\b',
      caseSensitive: false,
    ).allMatches(lowerGoal).length;
    final chineseConnectors = RegExp(r'(然后|接着|之后|之前|最后|比较|对比|分别|并且|同时|多步骤)')
        .allMatches(goal)
        .length;
    final connectors = connectorMatches + chineseConnectors;
    if (connectors > 0) {
      score += connectors.clamp(1, 3);
      evidence.add('multi-step language');
    }

    final taskMarkers = RegExp(
      r'\b(research|analy[sz]e|design|implement|migrate|audit|reconcile|summarize|investigate|report|deploy|integrate|workflow)\b',
      caseSensitive: false,
    ).allMatches(lowerGoal).length;
    final chineseTaskMarkers = RegExp(
      r'(研究|分析|设计|实现|迁移|审计|核对|总结|调查|报告|部署|集成|流程)',
    ).allMatches(goal).length;
    final taskSignals = taskMarkers + chineseTaskMarkers;
    if (taskSignals > 0) {
      // One verb is not enough to call a task complex, but several distinct
      // orchestration verbs should move a request out of the standard tier.
      score += taskSignals.clamp(1, 4);
      evidence.add('task orchestration language');
    }

    final planSteps = request.existingPlan?.steps.length ?? 0;
    if (planSteps > 1) {
      score += planSteps >= 5 ? 4 : 2;
      evidence.add('$planSteps explicit plan steps');
    }

    final contextSize = request.context.length;
    if (contextSize >= 8 || jsonSize(request.context) > 4000) {
      score++;
      evidence.add('large context');
    }

    final availableTools = request.catalog.tools
        .where(
          (tool) => tool.available && request.toolPolicy.canExpose(tool.toolId),
        )
        .length;
    if (availableTools >= 12) {
      score++;
      evidence.add('large tool surface');
    }
    if (request.skillActivation?.selectedReferences.isNotEmpty == true) {
      score++;
      evidence.add('active Skill scope');
    }

    final complexity = score <= 2
        ? TaskComplexity.simple
        : score <= 5
        ? TaskComplexity.standard
        : TaskComplexity.complex;
    final budget = profiles[complexity] ?? const ComplexityBudgetProfile();
    final rationale = evidence.isEmpty
        ? 'No multi-step or orchestration signals detected'
        : evidence.join(', ');
    final confidence = score == 0
        ? 0.72
        : (0.58 + (score.clamp(1, 8) / 20)).clamp(0.0, 0.98);
    return ComplexityDecision(
      complexity: complexity,
      score: score,
      confidence: confidence,
      rationale: rationale,
      budget: budget,
      effectiveLimits: budget.applyTo(request.limits),
    );
  }
}

int jsonSize(Map<String, Object?> value) => value.toString().length;

Duration _minDuration(Duration base, Duration? cap) {
  if (cap == null) return base;
  return base <= cap ? base : cap;
}

int _minInt(int base, int? cap) {
  if (cap == null) return base;
  return base <= cap ? base : cap;
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

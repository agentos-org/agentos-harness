import 'dart:async';

import 'package:system_one/system_one.dart' as system_one;

import '../decision/decision.dart';
import '../planning/complexity.dart';

/// Uses a cheap heuristic cascade before asking System One to classify a task.
/// High-confidence, single-operation tasks skip the decision call; ambiguous
/// or orchestrated tasks use System One, with the heuristic retained as a safe
/// fallback.
///
/// The policy is deliberately a native adapter. Core users can continue to
/// use [HeuristicComplexityPolicy], while hosts that have a System One
/// endpoint can opt into this policy without making the chat [ModelExecutor]
/// depend on the decision model's wire contract.
final class SystemOneComplexityPolicy implements ComplexityPolicy {
  static const _questionName = 'complexity';

  final DecisionModel decisionModel;
  final DecisionCoordinator coordinator;
  final HeuristicComplexityPolicy fallback;
  final Duration timeout;
  final SystemOneRetryPolicy retry;
  final double minimumConfidence;

  SystemOneComplexityPolicy({
    required this.decisionModel,
    this.coordinator = const DecisionCoordinator(),
    HeuristicComplexityPolicy? fallback,
    this.timeout = const Duration(milliseconds: 600),
    SystemOneRetryPolicy? retry,
    this.minimumConfidence = 0.45,
  }) : fallback = fallback ?? HeuristicComplexityPolicy(),
       retry =
           retry ??
           SystemOneRetryPolicy(
             // Complexity classification sits on the critical path. A
             // transient failure should immediately use the deterministic
             // classifier instead of adding normal retry backoff.
             maxRetries: 0,
             retryConnectionErrors: false,
             retryTimeouts: false,
           ) {
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout');
    }
    if (minimumConfidence < 0 || minimumConfidence > 1) {
      throw ArgumentError.value(minimumConfidence, 'minimumConfidence');
    }
  }

  @override
  Future<ComplexityDecision> classify(ComplexityRequest request) async {
    final heuristicDecision = await fallback.classify(request);
    final decisionModelConfig = request.decisionModel;
    if (decisionModelConfig == null) {
      return heuristicDecision;
    }
    if (_canUseHeuristicFastPath(request, heuristicDecision)) {
      return _fallback(
        heuristicDecision,
        ComplexityFallbackReason.heuristicFastPath,
      );
    }

    try {
      final result = await coordinatedSystemOne(
        coordinator: coordinator,
        model: decisionModel,
        purpose: DecisionPurpose.complexity,
        policy: DecisionPolicy(version: 'complexity-v1', timeout: timeout),
        assess: (result) => assessChoice(
          result,
          _questionName,
          choices: const {'simple', 'standard', 'complex'},
          minimumConfidence: minimumConfidence,
        ),
        state: _stateFor(request),
        questions: <String, system_one.SystemOneQuestion>{
          _questionName: system_one.SystemOneQuestion.choice(
            instructions: 'Classify the task execution complexity. Choose exactly one tier.',
            criteria: <String, Object?>{
              'simple': 'One short operation with little or no orchestration and a small execution budget.',
              'standard': 'A normal multi-step task that needs bounded planning or a few tool calls.',
              'complex': 'A large, multi-stage, research, implementation, or coordination task.',
            },
          ),
        },
        modelId: decisionModelConfig.modelId,
        modelVersion: decisionModelConfig.modelVersion,
        retry: retry,
      );
      final answer = result.answers[_questionName];
      if (answer is! system_one.SystemOneChoiceAnswer) {
        return _fallback(
          heuristicDecision,
          ComplexityFallbackReason.invalidAnswer,
        );
      }
      final complexity = TaskComplexityWireName.tryParse(
        answer.choice.trim().toLowerCase(),
      );
      if (!answer.confidence.isFinite ||
          answer.confidence < 0 ||
          answer.confidence > 1) {
        return _fallback(
          heuristicDecision,
          ComplexityFallbackReason.invalidAnswer,
        );
      }
      if (complexity == null) {
        return _fallback(
          heuristicDecision,
          ComplexityFallbackReason.unknownComplexity,
          systemOneConfidence: answer.confidence,
        );
      }
      if (answer.confidence < minimumConfidence) {
        return _fallback(
          heuristicDecision,
          ComplexityFallbackReason.lowConfidence,
          systemOneConfidence: answer.confidence,
        );
      }

      final budget =
          fallback.profiles[complexity] ?? const ComplexityBudgetProfile();
      return ComplexityDecision(
        complexity: complexity,
        score: _scoreFor(complexity),
        confidence: answer.confidence.clamp(0.0, 1.0).toDouble(),
        rationale:
            'System One classified the task as ${complexity.wireName} '
            'with ${(answer.confidence * 100).round()}% confidence',
        budget: budget,
        effectiveLimits: budget.applyTo(request.limits),
        classifier: ComplexityClassifierSource.systemOne,
        systemOneConfidence: answer.confidence,
      );
    } on DecisionUnavailable catch (error) {
      return _fallback(
        heuristicDecision,
        error.reason == 'timeout'
            ? ComplexityFallbackReason.timeout
            : ComplexityFallbackReason.requestFailed,
      );
    } on system_one.SystemOneTimeoutException {
      return _fallback(heuristicDecision, ComplexityFallbackReason.timeout);
    } on TimeoutException {
      return _fallback(heuristicDecision, ComplexityFallbackReason.timeout);
    } catch (_) {
      return _fallback(
        heuristicDecision,
        ComplexityFallbackReason.requestFailed,
      );
    }
  }

  ComplexityDecision _fallback(
    ComplexityDecision decision,
    ComplexityFallbackReason reason, {
    double? systemOneConfidence,
  }) {
    return ComplexityDecision(
      complexity: decision.complexity,
      score: decision.score,
      confidence: decision.confidence,
      rationale: decision.rationale,
      budget: decision.budget,
      effectiveLimits: decision.effectiveLimits,
      classifier: ComplexityClassifierSource.heuristic,
      fallbackReason: reason,
      systemOneConfidence: systemOneConfidence,
    );
  }
}

bool _canUseHeuristicFastPath(
  ComplexityRequest request,
  ComplexityDecision decision,
) {
  if (decision.complexity != TaskComplexity.simple || decision.score > 1) {
    return false;
  }
  if (request.existingPlan?.steps.isNotEmpty == true) return false;
  if (request.skillActivation?.selectedReferences.isNotEmpty == true) {
    return false;
  }
  // A single orchestration verb can still score as "simple" in the
  // heuristic policy. Keep System One for those borderline cases instead of
  // turning the fast path into an optimistic classifier.
  final goal = request.goal.toLowerCase();
  final orchestrationMarker = RegExp(
    r'\b(research|analy[sz]e|design|implement|migrate|audit|reconcile|investigate|deploy|integrate|workflow)\b',
    caseSensitive: false,
  ).hasMatch(goal);
  final chineseOrchestrationMarker = RegExp(
    r'(研究|分析|设计|实现|迁移|审计|核对|调查|部署|集成|流程)',
  ).hasMatch(request.goal);
  if (orchestrationMarker || chineseOrchestrationMarker) return false;
  return true;
}

int _scoreFor(TaskComplexity complexity) => switch (complexity) {
  TaskComplexity.simple => 1,
  TaskComplexity.standard => 2,
  TaskComplexity.complex => 3,
};

Map<String, Object?> _stateFor(ComplexityRequest request) {
  final availableTools = request.catalog.tools
      .where(
        (tool) => tool.available && request.toolPolicy.canExpose(tool.toolId),
      )
      .toList(growable: false);
  return <String, Object?>{
    'goal': request.goal,
    'contextFieldCount': request.context.length,
    'planStepCount': request.existingPlan?.steps.length ?? 0,
    'availableToolCount': availableTools.length,
    'sideEffectToolCount': availableTools
        .where((tool) => tool.sideEffect)
        .length,
    'activeSkillReferenceCount':
        request.skillActivation?.selectedReferences.length ?? 0,
  };
}

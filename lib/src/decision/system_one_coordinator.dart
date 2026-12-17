import 'package:system_one/system_one.dart' as system_one;

import 'decision_coordinator.dart';
import 'system_one_decision_model_client.dart';

/// Purpose-aware adapter around the provider-neutral coordinator.
Future<system_one.SystemOneResult> coordinatedSystemOne({
  required DecisionCoordinator coordinator,
  required DecisionModel model,
  required DecisionPurpose purpose,
  required DecisionPolicy policy,
  required String modelId,
  String? modelVersion,
  required Object? state,
  required Map<String, system_one.SystemOneQuestion> questions,
  required DecisionAssessment Function(system_one.SystemOneResult) assess,
  Future<void>? cancellation,
  SystemOneRetryPolicy? retry,
}) => coordinator.execute(
  purpose: purpose,
  policy: policy,
  modelId: modelId,
  modelVersion: modelVersion,
  state: {
    'state': state,
    'questions': questions.map((key, value) => MapEntry(key, value.toJson())),
  },
  cancellation: cancellation,
  invoke: (cancel, timeout) async {
    try {
      return await model.systemOne(
        state: state,
        questions: questions,
        model: modelId,
        timeout: timeout,
        retry: retry,
        cancellation: cancel,
      );
    } on system_one.SystemOneTimeoutException {
      throw const DecisionUnavailable('timeout');
    }
  },
  assess: assess,
  usage: (result) => (
    inputTokens: result.usage.inputTokens,
    outputTokens: result.usage.outputTokens,
  ),
);

DecisionAssessment assessChoice(
  system_one.SystemOneResult result,
  String name, {
  required Set<String> choices,
  double minimumConfidence = 0,
  String fallbackOutcome = 'fallback',
}) {
  final answer = result.answers[name];
  if (answer is! system_one.SystemOneChoiceAnswer ||
      !answer.confidence.isFinite ||
      answer.confidence < 0 ||
      answer.confidence > 1 ||
      !choices.contains(answer.choice.trim().toLowerCase())) {
    return DecisionAssessment(
      fallbackOutcome,
      fallbackReason: 'invalid_answer',
    );
  }
  if (answer.confidence < minimumConfidence) {
    return DecisionAssessment(
      fallbackOutcome,
      fallbackReason: 'low_confidence',
      confidence: answer.confidence,
    );
  }
  return DecisionAssessment(
    answer.choice.trim().toLowerCase(),
    confidence: answer.confidence,
  );
}

DecisionAssessment assessScores(
  system_one.SystemOneResult result,
  String prefix,
  int count, {
  double threshold = 1,
  double confidence = 0,
}) {
  final selected = <int>[];
  for (var i = 0; i < count; i++) {
    final answer = result.answers['$prefix$i'];
    if (answer is! system_one.SystemOneScoreAnswer ||
        !answer.score.isFinite ||
        answer.score < 0 ||
        answer.score > 2 ||
        !answer.confidence.isFinite ||
        answer.confidence < 0 ||
        answer.confidence > 1) {
      return const DecisionAssessment(
        'fallback',
        fallbackReason: 'invalid_answer',
      );
    }
    if (answer.score >= threshold && answer.confidence >= confidence) {
      selected.add(i);
    }
  }
  return DecisionAssessment(
    prefix == 'skill_' ? (selected.isEmpty ? 'none' : 'selected') : 'ranked',
    details: {'selectedIndices': selected},
  );
}

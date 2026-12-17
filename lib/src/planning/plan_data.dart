import 'dart:convert';

import '../api/harness_result.dart';
import '../core/plan.dart';

/// Raised when a plan references data that is not available yet or is
/// malformed. The Engine should fail closed rather than substitute a value.
final class PlanDataBindingException implements Exception {
  final String message;

  const PlanDataBindingException(this.message);

  @override
  String toString() => message;
}

/// Resolves explicit step-output references such as
/// `$steps.lookup.data.city` or `$steps.lookup.output`.
final class PlanDataBindingResolver {
  const PlanDataBindingResolver();

  PlanStepSpec resolve(
    PlanStepSpec step,
    Map<String, StepResult> completedSteps,
  ) {
    final arguments = <String, Object?>{...step.arguments};
    for (final entry in step.argumentBindings.entries) {
      arguments[entry.key] = resolveExpression(
        entry.value,
        completedSteps,
        subject: 'Plan step ${step.stepId} argument ${entry.key}',
      );
    }
    final input = step.inputBinding == null
        ? step.input
        : _asText(
            resolveExpression(
              step.inputBinding!,
              completedSteps,
              subject: 'Plan step ${step.stepId} input',
            ),
          );
    return PlanStepSpec(
      stepId: step.stepId,
      title: step.title,
      kind: step.kind,
      dependsOn: step.dependsOn,
      input: input,
      toolId: step.toolId,
      functionName: step.functionName,
      arguments: arguments,
      maxAttempts: step.maxAttempts,
      continueOnFailure: step.continueOnFailure,
      metadata: step.metadata,
      outputContract: step.outputContract,
      argumentBindings: const {},
      inputBinding: null,
    );
  }

  Object? resolveExpression(
    String expression,
    Map<String, StepResult> completedSteps, {
    required String subject,
  }) {
    if (!expression.startsWith(r'$steps.')) {
      throw PlanDataBindingException(
        '$subject must use a \$steps.<stepId> reference',
      );
    }
    final segments = expression.substring(r'$steps.'.length).split('.');
    if (segments.length < 2 || segments.first.isEmpty) {
      throw PlanDataBindingException(
        'Invalid plan data reference: $expression',
      );
    }
    final stepId = segments.first;
    final result = completedSteps[stepId];
    if (result == null) {
      throw PlanDataBindingException(
        '$subject references incomplete step $stepId',
      );
    }
    Object? value = switch (segments[1]) {
      'output' => result.output,
      'data' => result.data,
      'status' => result.status.name,
      'error' => result.error?.toJson(),
      _ => throw PlanDataBindingException(
        'Unknown plan data field ${segments[1]} in $expression',
      ),
    };
    for (final segment in segments.skip(2)) {
      if (value is Map) {
        value = value[segment];
      } else if (value is List && int.tryParse(segment) != null) {
        final index = int.parse(segment);
        if (index < 0 || index >= value.length) {
          throw PlanDataBindingException(
            '$subject references missing list index $segment',
          );
        }
        value = value[index];
      } else {
        throw PlanDataBindingException(
          '$subject cannot traverse $segment in $expression',
        );
      }
    }
    if (value == null) {
      throw PlanDataBindingException('$subject resolved to null: $expression');
    }
    return value;
  }

  String? referencedStepId(String? expression) {
    if (expression == null || !expression.startsWith(r'$steps.')) return null;
    final value = expression.substring(r'$steps.'.length).split('.').first;
    return value.isEmpty ? null : value;
  }

  String _asText(Object? value) {
    if (value is String) return value;
    return jsonEncode(value);
  }
}

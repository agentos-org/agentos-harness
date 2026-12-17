import 'dart:async';

import '../api/harness_result.dart';
import '../control/execution_control.dart';
import '../core/plan.dart';
import '../core/plan_output_contract.dart';
import '../core/status.dart';
import '../control/harness_clock.dart';
import 'plan_data.dart';
import 'retry_policy.dart';
import 'step_attempt.dart';

final class PlanStepExecution {
  final StepStatus status;
  final String? output;
  final Object? data;
  final HarnessError? error;

  const PlanStepExecution({
    required this.status,
    this.output,
    this.data,
    this.error,
  });
}

typedef PlanStepHandler =
    Future<PlanStepExecution> Function(
      PlanStepSpec step, {
      required int attempt,
    });

typedef PlanStepResultHandler = FutureOr<void> Function(StepResult result);
typedef PlanStepStopHandler = FutureOr<bool> Function(StepResult result);
typedef PlanStepAttemptHandler = FutureOr<void> Function(StepAttempt attempt);
typedef PlanStepResolver =
    PlanStepSpec Function(
      PlanStepSpec step,
      Map<String, StepResult> completedSteps,
    );

final class PlanExecutionRequest {
  final HarnessPlan plan;
  final int maxParallelism;
  final ExecutionControl? control;
  final PlanStepHandler handler;
  final List<StepResult> initialSteps;
  final List<StepAttempt> initialAttempts;
  final PlanStepResultHandler? onStepResult;
  final PlanStepAttemptHandler? onStepAttempt;
  final PlanStepResolver? resolveStep;
  final PlanStepStopHandler? stopAfterStep;
  final RetryPolicy retryPolicy;
  final HarnessClock? clock;

  const PlanExecutionRequest({
    required this.plan,
    required this.handler,
    this.maxParallelism = 1,
    this.control,
    this.initialSteps = const [],
    this.initialAttempts = const [],
    this.onStepResult,
    this.onStepAttempt,
    this.resolveStep,
    this.stopAfterStep,
    this.retryPolicy = const RetryPolicy(),
    this.clock,
  }) : assert(maxParallelism > 0);
}

final class PlanExecutionResult {
  final List<StepResult> steps;
  final HarnessError? error;
  final bool stopped;

  PlanExecutionResult({
    List<StepResult> steps = const [],
    this.error,
    this.stopped = false,
  }) : steps = List.unmodifiable(steps);

  bool get completed =>
      !stopped &&
      error == null &&
      steps.every((step) => step.status == StepStatus.completed);
}

abstract interface class HarnessPlanExecutor {
  Future<PlanExecutionResult> execute(PlanExecutionRequest request);
}

final class PlanValidationException implements Exception {
  final String message;

  const PlanValidationException(this.message);

  @override
  String toString() => message;
}

/// Executes a dependency-aware DAG with bounded concurrency and step retries.
final class DependencyPlanExecutor implements HarnessPlanExecutor {
  const DependencyPlanExecutor();

  @override
  Future<PlanExecutionResult> execute(PlanExecutionRequest request) async {
    if (request.maxParallelism <= 0) {
      throw ArgumentError.value(
        request.maxParallelism,
        'maxParallelism',
        'must be greater than zero',
      );
    }
    _validate(request.plan);
    final results = <String, StepResult>{};
    final byId = {for (final step in request.plan.steps) step.stepId: step};
    PlanExecutionResult stoppedResult() {
      return PlanExecutionResult(
        steps: request.plan.steps
            .where((step) => results.containsKey(step.stepId))
            .map((step) => results[step.stepId]!)
            .toList(growable: false),
        stopped: true,
      );
    }

    Future<bool> notifyStepResult(StepResult result) async {
      await request.onStepResult?.call(result);
      return await request.stopAfterStep?.call(result) ?? false;
    }

    for (final result in request.initialSteps) {
      if (byId.containsKey(result.stepId) &&
          result.status != StepStatus.pending &&
          result.status != StepStatus.running &&
          result.status != StepStatus.waiting) {
        results[result.stepId] = result;
      }
    }
    final pending = byId.keys.where((id) => !results.containsKey(id)).toSet();

    while (pending.isNotEmpty) {
      request.control?.throwIfInterrupted();
      final ready = pending
          .where(
            (id) => byId[id]!.dependsOn.every(
              (dependency) => results.containsKey(dependency),
            ),
          )
          .map((id) => byId[id]!)
          .toList();
      if (ready.isEmpty) {
        throw const PlanValidationException(
          'Plan contains a cycle or an unresolved dependency',
        );
      }

      final runnable = <PlanStepSpec>[];
      var stopRequested = false;
      for (final step in ready) {
        final blocked = step.dependsOn.any((dependency) {
          final dependencyResult = results[dependency]!;
          final dependencySpec = byId[dependency]!;
          return dependencyResult.status != StepStatus.completed &&
              !dependencySpec.continueOnFailure;
        });
        pending.remove(step.stepId);
        if (blocked) {
          final stepResult = StepResult(
            stepId: step.stepId,
            status: StepStatus.skipped,
            error: HarnessError(
              code: 'plan_dependency_failed',
              message: 'A dependency of ${step.stepId} did not complete',
              source: 'plan_executor',
            ),
          );
          results[step.stepId] = stepResult;
          stopRequested = await notifyStepResult(stepResult) || stopRequested;
        } else {
          runnable.add(step);
        }
      }
      if (stopRequested) return stoppedResult();

      for (var offset = 0; offset < runnable.length;) {
        request.control?.throwIfInterrupted();
        final batch = runnable
            .skip(offset)
            .take(request.maxParallelism)
            .toList(growable: false);
        offset += batch.length;
        final batchResults = await Future.wait(
          batch.map((step) => _executeWithRetry(step, request, results)),
        );
        for (var index = 0; index < batch.length; index++) {
          final step = batch[index];
          final execution = batchResults[index];
          final stepResult = StepResult(
            stepId: step.stepId,
            status: execution.status,
            output: execution.output,
            data: execution.data,
            error: execution.error,
          );
          results[step.stepId] = stepResult;
          stopRequested = await notifyStepResult(stepResult) || stopRequested;
        }
        if (stopRequested) return stoppedResult();
      }
    }

    final ordered = request.plan.steps
        .map((step) => results[step.stepId]!)
        .toList(growable: false);
    final firstFailure = ordered.where(
      (step) => step.status == StepStatus.failed,
    );
    return PlanExecutionResult(
      steps: ordered,
      error: firstFailure.isEmpty ? null : firstFailure.first.error,
    );
  }

  Future<PlanStepExecution> _executeWithRetry(
    PlanStepSpec step,
    PlanExecutionRequest request,
    Map<String, StepResult> completedSteps,
  ) async {
    Object? lastError;
    var attempt = _startingAttempt(step, request.initialAttempts);
    for (; attempt <= step.maxAttempts; attempt++) {
      request.control?.throwIfInterrupted();
      final effectiveStep =
          request.resolveStep?.call(
            step,
            Map<String, StepResult>.unmodifiable(completedSteps),
          ) ??
          step;
      final clock = request.clock ?? request.retryPolicy.clock;
      final startedAt = clock.now;
      await request.onStepAttempt?.call(
        StepAttempt(
          stepId: step.stepId,
          attempt: attempt,
          status: StepAttemptStatus.running,
          startedAt: startedAt,
        ),
      );
      try {
        var result = await request.handler(effectiveStep, attempt: attempt);
        final outputContract = step.outputContract;
        if (result.status == StepStatus.completed && outputContract != null) {
          final value = outputContract.source == PlanOutputSource.data
              ? result.data
              : result.output;
          final violations = outputContract.validateValue(value);
          if (violations.isNotEmpty) {
            result = PlanStepExecution(
              status: StepStatus.failed,
              output: result.output,
              data: result.data,
              error: HarnessError(
                code: 'plan_step_output_invalid',
                message:
                    'Plan step ${step.stepId} did not satisfy its output contract',
                source: 'plan_executor',
                retryable: false,
                details: <String, Object?>{
                  'stepId': step.stepId,
                  'source': outputContract.source.wireName,
                  'violations': violations,
                },
              ),
            );
          }
        }
        await request.onStepAttempt?.call(
          _attemptFromExecution(
            stepId: step.stepId,
            attempt: attempt,
            startedAt: startedAt,
            execution: result,
          ),
        );
        if (!request.retryPolicy.shouldRetry(
          step: step,
          attempt: attempt,
          status: result.status,
          error: result.error,
        )) {
          return result;
        }
        lastError = result.error;
        await request.retryPolicy.waitBeforeRetry(
          attempt,
          control: request.control,
          clock: request.clock,
        );
      } catch (error) {
        if (error is ExecutionCancelled || error is ExecutionPaused) {
          await request.onStepAttempt?.call(
            StepAttempt(
              stepId: step.stepId,
              attempt: attempt,
              status: error is ExecutionPaused
                  ? StepAttemptStatus.paused
                  : StepAttemptStatus.cancelled,
              startedAt: startedAt,
              completedAt: clock.now,
              error: HarnessError(
                code: error is ExecutionPaused
                    ? 'step_paused'
                    : 'step_cancelled',
                message: error.toString(),
                source: 'plan_executor',
              ),
            ),
          );
          rethrow;
        }
        lastError = error;
        await request.onStepAttempt?.call(
          StepAttempt(
            stepId: step.stepId,
            attempt: attempt,
            status: StepAttemptStatus.failed,
            startedAt: startedAt,
            completedAt: clock.now,
            error: HarnessError(
              code: 'step_attempt_failed',
              message: error.toString(),
              source: 'plan_executor',
              retryable: request.retryPolicy.retryUnmarkedErrors,
            ),
          ),
        );
        if (attempt >= step.maxAttempts) break;
        await request.retryPolicy.waitBeforeRetry(
          attempt,
          control: request.control,
          clock: request.clock,
        );
      }
    }
    return PlanStepExecution(
      status: StepStatus.failed,
      error: HarnessError(
        code: 'plan_step_failed',
        message: lastError?.toString() ?? 'Plan step failed',
        source: 'plan_executor',
        retryable: step.maxAttempts > 1,
        details: <String, Object?>{'stepId': step.stepId},
      ),
    );
  }

  int _startingAttempt(PlanStepSpec step, List<StepAttempt> attempts) {
    final previous = attempts
        .where((attempt) => attempt.stepId == step.stepId)
        .fold<StepAttempt?>(
          null,
          (latest, attempt) =>
              latest == null || attempt.attempt > latest.attempt
              ? attempt
              : latest,
        );
    // A pause or an interrupted in-flight operation is not a consumed
    // attempt. Re-enter the same idempotency boundary after resume; tool
    // receipts can then reconcile the original call instead of creating a
    // second side effect. Unknown terminal state remains fail-closed.
    if (previous?.status == StepAttemptStatus.paused ||
        previous?.status == StepAttemptStatus.running) {
      return previous!.attempt;
    }
    return (previous?.attempt ?? 0) + 1;
  }

  StepAttempt _attemptFromExecution({
    required String stepId,
    required int attempt,
    required DateTime startedAt,
    required PlanStepExecution execution,
  }) {
    final status = switch (execution.status) {
      StepStatus.completed => StepAttemptStatus.completed,
      StepStatus.failed => StepAttemptStatus.failed,
      StepStatus.skipped => StepAttemptStatus.cancelled,
      StepStatus.pending ||
      StepStatus.running ||
      StepStatus.waiting => StepAttemptStatus.unknown,
      StepStatus.cancelled => StepAttemptStatus.cancelled,
    };
    return StepAttempt(
      stepId: stepId,
      attempt: attempt,
      status: status,
      startedAt: startedAt,
      completedAt: DateTime.now().toUtc(),
      output: execution.output,
      data: execution.data,
      error: execution.error,
    );
  }

  void _validate(HarnessPlan plan) {
    final ids = <String>{};
    for (final step in plan.steps) {
      if (!ids.add(step.stepId)) {
        throw PlanValidationException('Duplicate plan step: ${step.stepId}');
      }
    }
    for (final step in plan.steps) {
      final outputContract = step.outputContract;
      if (outputContract != null) {
        final contractErrors = outputContract.validateDefinition();
        if (contractErrors.isNotEmpty) {
          throw PlanValidationException(
            'Invalid output contract for ${step.stepId}: '
            '${contractErrors.join('; ')}',
          );
        }
      }
      for (final dependency in step.dependsOn) {
        if (!ids.contains(dependency)) {
          throw PlanValidationException(
            'Unknown dependency $dependency for ${step.stepId}',
          );
        }
      }

      final references = <String?>[
        step.inputBinding,
        ...step.argumentBindings.values,
      ];
      for (final reference in references) {
        if (reference == null) continue;
        final referencedStep = const PlanDataBindingResolver().referencedStepId(
          reference,
        );
        if (referencedStep == null) {
          throw PlanValidationException(
            'Invalid data binding for ${step.stepId}: $reference',
          );
        }
        if (!step.dependsOn.contains(referencedStep)) {
          throw PlanValidationException(
            'Data binding for ${step.stepId} must depend on $referencedStep',
          );
        }
      }
    }
  }
}

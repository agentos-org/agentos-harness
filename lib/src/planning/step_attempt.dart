import '../api/harness_result.dart';

/// Durable lifecycle for one execution attempt of a plan step.
enum StepAttemptStatus {
  running,
  completed,
  failed,
  paused,
  cancelled,
  unknown,
}

final class StepAttempt {
  final String stepId;
  final int attempt;
  final StepAttemptStatus status;
  final DateTime startedAt;
  final DateTime? completedAt;
  final String? runLeaseId;
  final String? output;
  final Object? data;
  final HarnessError? error;

  const StepAttempt({
    required this.stepId,
    required this.attempt,
    required this.status,
    required this.startedAt,
    this.completedAt,
    this.runLeaseId,
    this.output,
    this.data,
    this.error,
  });

  String get key => '$stepId:$attempt';

  Map<String, Object?> toJson() => <String, Object?>{
    'stepId': stepId,
    'attempt': attempt,
    'status': status.name,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'completedAt': completedAt?.toUtc().toIso8601String(),
    'runLeaseId': runLeaseId,
    'output': output,
    'data': data,
    'error': error?.toJson(),
  };

  factory StepAttempt.fromJson(
    Map<String, Object?> json, {
    bool strict = false,
  }) {
    final errorValue = json['error'];
    final statusName = json['status'] as String?;
    final status = StepAttemptStatus.values.where(
      (value) => value.name == statusName,
    );
    if (strict) {
      if (json['stepId'] is! String ||
          (json['stepId'] as String).trim().isEmpty) {
        throw const FormatException('Step attempt requires a non-empty stepId');
      }
      if (json['attempt'] is! num ||
          (json['attempt'] as num) <= 0 ||
          (json['attempt'] as num) != (json['attempt'] as num).truncate()) {
        throw const FormatException('Step attempt requires a positive attempt');
      }
      if (status.isEmpty) {
        throw FormatException('Unknown step attempt status: $statusName');
      }
      if (json['startedAt'] is! String ||
          DateTime.tryParse(json['startedAt'] as String) == null) {
        throw const FormatException('Step attempt requires a valid startedAt');
      }
    }
    return StepAttempt(
      stepId: json['stepId'] as String? ?? '',
      attempt: (json['attempt'] as num?)?.toInt() ?? 0,
      status: StepAttemptStatus.values.firstWhere(
        (value) => value.name == statusName,
        orElse: () => StepAttemptStatus.unknown,
      ),
      startedAt:
          DateTime.tryParse(json['startedAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      completedAt: DateTime.tryParse(json['completedAt'] as String? ?? ''),
      runLeaseId: json['runLeaseId'] as String?,
      output: json['output'] as String?,
      data: json['data'],
      error: errorValue is Map
          ? HarnessError.fromJson(
              errorValue.map((key, value) => MapEntry(key.toString(), value)),
            )
          : null,
    );
  }
}

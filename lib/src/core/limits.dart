/// Raised when a Run's cumulative model token ceiling would be exceeded.
final class RunTokenBudgetExceeded implements Exception {
  final String dimension;
  final int limit;
  final int used;
  final int? requested;

  const RunTokenBudgetExceeded({
    required this.dimension,
    required this.limit,
    required this.used,
    this.requested,
  });

  @override
  String toString() => requested == null
      ? 'Run token budget exceeded for $dimension: $used > $limit'
      : 'Run token budget admission denied for $dimension: '
            '$used + $requested > $limit';
}

final class RunLimits {
  /// Maximum duration of one execution segment. In continuous mode, a Run
  /// pauses at a safe point after this duration and resumes from its checkpoint.
  final Duration maxDuration;

  /// Hard cumulative execution-time ceiling across all segments of a
  /// continuous Run. Manual pauses and process downtime do not consume it.
  /// Zero means unlimited; positive values opt into a total execution budget.
  final Duration maxTotalDuration;

  /// Whether the Harness may automatically continue after a segment budget.
  /// Enabled by default; the Harness resumes only when work remains and stops
  /// at [maxTotalDuration] unless the user pauses or stops it sooner.
  final bool continuous;

  /// An omitted cap allows streaming calls to use the stream budget.
  /// An explicit value (even five minutes) remains a hard deadline.
  final Duration? explicitModelTimeout;
  Duration get modelTimeout =>
      explicitModelTimeout ?? const Duration(minutes: 5);

  /// Preserve even an explicit 120s across copies and checkpoints. The
  /// reasoning default is resolved only after the model has been selected.
  final Duration? explicitModelFirstProgressTimeout;
  Duration get modelFirstProgressTimeout =>
      explicitModelFirstProgressTimeout ?? const Duration(seconds: 120);
  final Duration modelIdleTimeout;
  final Duration modelStreamMaxDuration;

  final Duration toolTimeout;
  final int maxAgentTurns;
  final int maxToolCalls;
  final int maxContextTokens;
  final int maxOutputTokens;
  final int maxToolSchemaTokens;
  final int maxToolResultTokens;
  final int maxExposedTools;
  final int maxParallelism;
  final int maxPlanRevisions;

  /// Optional cumulative model input-token ceiling for one Run.
  /// Zero means unbounded for backwards compatibility.
  final int maxTotalInputTokens;

  /// Optional cumulative model output-token ceiling for one Run.
  /// Zero means unbounded for backwards compatibility.
  final int maxTotalOutputTokens;

  /// Optional cumulative model token ceiling for one Run.
  /// Zero means unbounded for backwards compatibility.
  final int maxTotalTokens;

  const RunLimits({
    this.maxDuration = const Duration(minutes: 30),
    this.maxTotalDuration = Duration.zero,
    this.continuous = true,
    Duration? modelTimeout,
    Duration? modelFirstProgressTimeout,
    this.modelIdleTimeout = const Duration(seconds: 90),
    this.modelStreamMaxDuration = const Duration(minutes: 15),
    this.toolTimeout = const Duration(minutes: 5),
    this.maxAgentTurns = 50,
    this.maxToolCalls = 100,
    this.maxContextTokens = 0,
    this.maxOutputTokens = 4096,
    this.maxToolSchemaTokens = 8192,
    this.maxToolResultTokens = 16384,
    this.maxExposedTools = 64,
    this.maxParallelism = 1,
    this.maxPlanRevisions = 3,
    this.maxTotalInputTokens = 0,
    this.maxTotalOutputTokens = 0,
    this.maxTotalTokens = 0,
  }) : explicitModelTimeout = modelTimeout,
       explicitModelFirstProgressTimeout = modelFirstProgressTimeout;

  List<String> validate() {
    final errors = <String>[];
    if (maxDuration <= Duration.zero) {
      errors.add('maxDuration must be greater than zero');
    }
    if (maxTotalDuration < Duration.zero) {
      errors.add('maxTotalDuration must not be negative');
    }
    if (modelTimeout <= Duration.zero) {
      errors.add('modelTimeout must be greater than zero');
    }
    if (modelFirstProgressTimeout <= Duration.zero) {
      errors.add('modelFirstProgressTimeout must be greater than zero');
    }
    if (modelIdleTimeout <= Duration.zero) {
      errors.add('modelIdleTimeout must be greater than zero');
    }
    if (modelStreamMaxDuration <= Duration.zero) {
      errors.add('modelStreamMaxDuration must be greater than zero');
    }
    if (toolTimeout <= Duration.zero) {
      errors.add('toolTimeout must be greater than zero');
    }
    if (maxAgentTurns <= 0) {
      errors.add('maxAgentTurns must be greater than zero');
    }
    if (maxToolCalls < 0) {
      errors.add('maxToolCalls must not be negative');
    }
    if (maxContextTokens < 0) {
      errors.add('maxContextTokens must not be negative');
    }
    if (maxOutputTokens <= 0) {
      errors.add('maxOutputTokens must be greater than zero');
    }
    if (maxToolSchemaTokens < 0) {
      errors.add('maxToolSchemaTokens must not be negative');
    }
    if (maxToolResultTokens < 0) {
      errors.add('maxToolResultTokens must not be negative');
    }
    if (maxExposedTools <= 0) {
      errors.add('maxExposedTools must be greater than zero');
    }
    if (maxParallelism <= 0) {
      errors.add('maxParallelism must be greater than zero');
    }
    if (maxPlanRevisions < 0) {
      errors.add('maxPlanRevisions must not be negative');
    }
    if (maxTotalInputTokens < 0) {
      errors.add('maxTotalInputTokens must not be negative');
    }
    if (maxTotalOutputTokens < 0) {
      errors.add('maxTotalOutputTokens must not be negative');
    }
    if (maxTotalTokens < 0) {
      errors.add('maxTotalTokens must not be negative');
    }
    return errors;
  }

  RunLimits copyWith({
    Duration? maxDuration,
    Duration? maxTotalDuration,
    bool? continuous,
    Duration? modelTimeout,
    Duration? modelFirstProgressTimeout,
    Duration? modelIdleTimeout,
    Duration? modelStreamMaxDuration,
    Duration? toolTimeout,
    int? maxAgentTurns,
    int? maxToolCalls,
    int? maxContextTokens,
    int? maxOutputTokens,
    int? maxToolSchemaTokens,
    int? maxToolResultTokens,
    int? maxExposedTools,
    int? maxParallelism,
    int? maxPlanRevisions,
    int? maxTotalInputTokens,
    int? maxTotalOutputTokens,
    int? maxTotalTokens,
  }) {
    return RunLimits(
      maxDuration: maxDuration ?? this.maxDuration,
      maxTotalDuration: maxTotalDuration ?? this.maxTotalDuration,
      continuous: continuous ?? this.continuous,
      modelTimeout: modelTimeout ?? explicitModelTimeout,
      modelFirstProgressTimeout:
          modelFirstProgressTimeout ?? explicitModelFirstProgressTimeout,
      modelIdleTimeout: modelIdleTimeout ?? this.modelIdleTimeout,
      modelStreamMaxDuration:
          modelStreamMaxDuration ?? this.modelStreamMaxDuration,
      toolTimeout: toolTimeout ?? this.toolTimeout,
      maxAgentTurns: maxAgentTurns ?? this.maxAgentTurns,
      maxToolCalls: maxToolCalls ?? this.maxToolCalls,
      maxContextTokens: maxContextTokens ?? this.maxContextTokens,
      maxOutputTokens: maxOutputTokens ?? this.maxOutputTokens,
      maxToolSchemaTokens: maxToolSchemaTokens ?? this.maxToolSchemaTokens,
      maxToolResultTokens: maxToolResultTokens ?? this.maxToolResultTokens,
      maxExposedTools: maxExposedTools ?? this.maxExposedTools,
      maxParallelism: maxParallelism ?? this.maxParallelism,
      maxPlanRevisions: maxPlanRevisions ?? this.maxPlanRevisions,
      maxTotalInputTokens: maxTotalInputTokens ?? this.maxTotalInputTokens,
      maxTotalOutputTokens: maxTotalOutputTokens ?? this.maxTotalOutputTokens,
      maxTotalTokens: maxTotalTokens ?? this.maxTotalTokens,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'maxDurationMs': maxDuration.inMilliseconds,
    'maxTotalDurationMs': maxTotalDuration.inMilliseconds,
    'continuous': continuous,
    if (explicitModelTimeout != null)
      'modelTimeoutMs': modelTimeout.inMilliseconds,
    if (explicitModelFirstProgressTimeout != null)
      'modelFirstProgressTimeoutMs': modelFirstProgressTimeout.inMilliseconds,
    if (modelIdleTimeout != const Duration(seconds: 90))
      'modelIdleTimeoutMs': modelIdleTimeout.inMilliseconds,
    if (modelStreamMaxDuration != const Duration(minutes: 15))
      'modelStreamMaxDurationMs': modelStreamMaxDuration.inMilliseconds,
    'toolTimeoutMs': toolTimeout.inMilliseconds,
    'maxAgentTurns': maxAgentTurns,
    'maxToolCalls': maxToolCalls,
    'maxContextTokens': maxContextTokens,
    'maxOutputTokens': maxOutputTokens,
    'maxToolSchemaTokens': maxToolSchemaTokens,
    'maxToolResultTokens': maxToolResultTokens,
    'maxExposedTools': maxExposedTools,
    'maxParallelism': maxParallelism,
    'maxPlanRevisions': maxPlanRevisions,
    'maxTotalInputTokens': maxTotalInputTokens,
    'maxTotalOutputTokens': maxTotalOutputTokens,
    'maxTotalTokens': maxTotalTokens,
  };

  factory RunLimits.fromJson(Map<String, Object?> json) {
    Duration? duration(String key) {
      final ms = (json[key] as num?)?.toInt();
      return ms == null ? null : Duration(milliseconds: ms);
    }

    const defaults = RunLimits();
    return RunLimits(
      maxDuration: duration('maxDurationMs') ?? defaults.maxDuration,
      maxTotalDuration:
          duration('maxTotalDurationMs') ?? defaults.maxTotalDuration,
      continuous: json['continuous'] as bool? ?? defaults.continuous,
      modelTimeout: duration('modelTimeoutMs'),
      modelFirstProgressTimeout: duration('modelFirstProgressTimeoutMs'),
      modelIdleTimeout:
          duration('modelIdleTimeoutMs') ?? defaults.modelIdleTimeout,
      modelStreamMaxDuration:
          duration('modelStreamMaxDurationMs') ??
          defaults.modelStreamMaxDuration,
      toolTimeout: duration('toolTimeoutMs') ?? defaults.toolTimeout,
      maxAgentTurns: (json['maxAgentTurns'] as num?)?.toInt() ?? 50,
      maxToolCalls: (json['maxToolCalls'] as num?)?.toInt() ?? 100,
      maxContextTokens: (json['maxContextTokens'] as num?)?.toInt() ?? 0,
      maxOutputTokens: (json['maxOutputTokens'] as num?)?.toInt() ?? 4096,
      maxToolSchemaTokens:
          (json['maxToolSchemaTokens'] as num?)?.toInt() ?? 8192,
      maxToolResultTokens:
          (json['maxToolResultTokens'] as num?)?.toInt() ?? 16384,
      maxExposedTools: (json['maxExposedTools'] as num?)?.toInt() ?? 64,
      maxParallelism: (json['maxParallelism'] as num?)?.toInt() ?? 1,
      maxPlanRevisions: (json['maxPlanRevisions'] as num?)?.toInt() ?? 3,
      maxTotalInputTokens: (json['maxTotalInputTokens'] as num?)?.toInt() ?? 0,
      maxTotalOutputTokens:
          (json['maxTotalOutputTokens'] as num?)?.toInt() ?? 0,
      maxTotalTokens: (json['maxTotalTokens'] as num?)?.toInt() ?? 0,
    );
  }
}

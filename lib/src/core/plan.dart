import 'plan_output_contract.dart';

enum PlanStepKind {
  agent,
  tool,
  approval,
  verification,
  parallel,
  retry,
  humanInput,
}

final class HarnessPlan {
  final String planId;
  final int version;
  final List<PlanStepSpec> steps;

  HarnessPlan({
    required this.planId,
    required this.version,
    required List<PlanStepSpec> steps,
  }) : steps = List.unmodifiable(steps);

  Map<String, Object?> toJson() => <String, Object?>{
    'planId': planId,
    'version': version,
    'steps': steps.map((step) => step.toJson()).toList(),
  };

  factory HarnessPlan.fromJson(
    Map<String, Object?> json, {
    bool strict = false,
  }) {
    final stepsValue = json['steps'];
    if (strict) {
      final planId = json['planId'];
      final version = json['version'];
      if (planId is! String || planId.trim().isEmpty) {
        throw const FormatException('Harness plan requires a non-empty planId');
      }
      if (version is! num ||
          !version.isFinite ||
          version <= 0 ||
          version != version.truncate()) {
        throw const FormatException(
          'Harness plan version must be a positive integer',
        );
      }
      if (stepsValue is! List || stepsValue.isEmpty) {
        throw const FormatException(
          'Harness plan requires a non-empty steps array',
        );
      }
      if (stepsValue.any((value) => value is! Map)) {
        throw const FormatException('Harness plan steps must be objects');
      }
    }
    return HarnessPlan(
      planId: json['planId'] as String? ?? 'restored-plan',
      version: (json['version'] as num?)?.toInt() ?? 1,
      steps: stepsValue is List
          ? stepsValue
                .whereType<Map>()
                .map(
                  (value) => PlanStepSpec.fromJson(
                    value.map((key, value) => MapEntry(key.toString(), value)),
                    strict: strict,
                  ),
                )
                .toList()
          : const [],
    );
  }
}

final class PlanStepSpec {
  final String stepId;
  final String title;
  final PlanStepKind kind;
  final List<String> dependsOn;
  final String? input;
  final String? toolId;
  final String? functionName;
  final Map<String, Object?> arguments;

  /// Explicit references to data produced by dependency steps. Keys are
  /// argument names and values use `$steps.<stepId>.data...` syntax.
  final Map<String, String> argumentBindings;

  /// Optional reference used to construct an agent step's input.
  final String? inputBinding;
  final int maxAttempts;
  final bool continueOnFailure;
  final Map<String, Object?> metadata;
  final PlanStepOutputContract? outputContract;

  PlanStepSpec({
    required this.stepId,
    required this.title,
    required this.kind,
    List<String> dependsOn = const [],
    this.input,
    this.toolId,
    this.functionName,
    Map<String, Object?> arguments = const {},
    Map<String, String> argumentBindings = const {},
    this.inputBinding,
    this.maxAttempts = 1,
    this.continueOnFailure = false,
    Map<String, Object?> metadata = const {},
    this.outputContract,
  }) : dependsOn = List.unmodifiable(dependsOn),
       arguments = Map.unmodifiable(arguments),
       argumentBindings = Map.unmodifiable(argumentBindings),
       metadata = Map.unmodifiable(metadata) {
    if (stepId.trim().isEmpty) {
      throw ArgumentError.value(stepId, 'stepId', 'must not be empty');
    }
    if (maxAttempts <= 0) {
      throw ArgumentError.value(
        maxAttempts,
        'maxAttempts',
        'must be greater than zero',
      );
    }
    if (argumentBindings.keys.any((key) => key.trim().isEmpty)) {
      throw ArgumentError.value(
        argumentBindings,
        'argumentBindings',
        'argument names must not be empty',
      );
    }
    if (argumentBindings.values.any((value) => value.trim().isEmpty)) {
      throw ArgumentError.value(
        argumentBindings,
        'argumentBindings',
        'references must not be empty',
      );
    }
    if (inputBinding != null && inputBinding!.trim().isEmpty) {
      throw ArgumentError.value(
        inputBinding,
        'inputBinding',
        'must not be empty when provided',
      );
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'stepId': stepId,
    'title': title,
    'kind': kind.name,
    'dependsOn': dependsOn,
    'input': input,
    'toolId': toolId,
    'functionName': functionName,
    'arguments': arguments,
    'argumentBindings': argumentBindings,
    'inputBinding': inputBinding,
    'maxAttempts': maxAttempts,
    'continueOnFailure': continueOnFailure,
    'metadata': metadata,
    'outputContract': outputContract?.toJson(),
  };

  factory PlanStepSpec.fromJson(
    Map<String, Object?> json, {
    bool strict = false,
  }) {
    final kindName = json['kind'] as String?;
    if (strict) {
      if (json['stepId'] is! String ||
          (json['stepId'] as String).trim().isEmpty) {
        throw const FormatException('Plan step requires a non-empty stepId');
      }
      if (kindName == null || kindName.trim().isEmpty) {
        throw const FormatException('Plan step requires a kind');
      }
      if (json['dependsOn'] != null && json['dependsOn'] is! List) {
        throw const FormatException('Plan step dependsOn must be an array');
      }
      if (json['dependsOn'] is List &&
          (json['dependsOn'] as List).any((value) => value is! String)) {
        throw const FormatException('Plan step dependencies must be strings');
      }
      for (final field in const ['arguments', 'metadata']) {
        if (json[field] != null && json[field] is! Map) {
          throw FormatException('Plan step $field must be an object');
        }
      }
    }
    final kind = PlanStepKind.values.firstWhere(
      (value) => value.name == kindName,
      orElse: () {
        if (strict) throw FormatException('Unknown plan step kind: $kindName');
        return PlanStepKind.agent;
      },
    );
    final outputContractValue = json['outputContract'];
    final dependsOn = json['dependsOn'] is List
        ? (json['dependsOn'] as List).whereType<String>().toList()
        : const <String>[];
    return PlanStepSpec(
      stepId: json['stepId'] as String? ?? 'restored-step',
      title: json['title'] as String? ?? '',
      kind: kind,
      dependsOn: dependsOn,
      input: json['input'] as String?,
      toolId: json['toolId'] as String?,
      functionName: json['functionName'] as String?,
      arguments: _asObjectMap(json['arguments']),
      argumentBindings: _asStringMap(json['argumentBindings'], strict: strict),
      inputBinding: json['inputBinding'] as String?,
      maxAttempts: (json['maxAttempts'] as num?)?.toInt() ?? 1,
      continueOnFailure: json['continueOnFailure'] as bool? ?? false,
      metadata: _asObjectMap(json['metadata']),
      outputContract: outputContractValue is Map
          ? PlanStepOutputContract.fromJson(_asObjectMap(outputContractValue))
          : null,
    );
  }
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

Map<String, String> _asStringMap(Object? value, {bool strict = false}) {
  if (value == null) return const {};
  if (value is! Map) {
    if (strict) {
      throw const FormatException(
        'Plan step argumentBindings must be an object',
      );
    }
    return const {};
  }
  if (strict &&
      value.entries.any(
        (entry) =>
            entry.key is! String ||
            entry.value is! String ||
            (entry.value as String).trim().isEmpty,
      )) {
    throw const FormatException(
      'Plan step argument bindings must map strings to non-empty strings',
    );
  }
  return Map.unmodifiable(
    value.map((key, value) => MapEntry(key.toString(), value.toString())),
  );
}

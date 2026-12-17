/// Decision model selected for one Harness turn.
///
/// The model ID is resolved by the host's ModelKit connection. Credentials and
/// provider endpoints remain owned by that host.
final class DecisionModelConfig {
  final String modelId;

  /// Optional immutable model/catalog revision supplied by the host.
  final String? modelVersion;
  final bool toolSelectionEnabled;

  /// Input window declared by the selected ModelKit model.
  final int? contextWindowSize;

  DecisionModelConfig({
    required this.modelId,
    this.modelVersion,
    this.toolSelectionEnabled = true,
    this.contextWindowSize,
    @Deprecated('Use toolSelectionEnabled; direct dispatch is no longer used.')
    double? directCallConfidence,
  }) {
    final errors = validate();
    if (errors.isNotEmpty) throw ArgumentError(errors.join('; '));
  }

  List<String> validate() {
    final errors = <String>[];
    if (modelId.trim().isEmpty) errors.add('modelId must not be empty');
    if (contextWindowSize != null && contextWindowSize! <= 0) {
      errors.add('contextWindowSize must be greater than zero');
    }
    return errors;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'modelId': modelId,
    if (modelVersion != null) 'modelVersion': modelVersion,
    'toolSelectionEnabled': toolSelectionEnabled,
    if (contextWindowSize != null) 'contextWindowSize': contextWindowSize,
  };

  factory DecisionModelConfig.fromJson(Map<String, Object?> json) {
    return DecisionModelConfig(
      modelId: json['modelId'] as String? ?? '',
      modelVersion: json['modelVersion'] as String?,
      contextWindowSize: (json['contextWindowSize'] as num?)?.toInt(),
      // Older settings have no tool-ranking switch; keep ranking enabled for
      // saved decision-model configurations unless the user opted out.
      toolSelectionEnabled: json['toolSelectionEnabled'] as bool? ?? true,
    );
  }
}

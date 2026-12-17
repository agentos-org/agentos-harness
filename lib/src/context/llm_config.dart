/// Model configuration used by the Harness.
final class LLMConfig {
  final String? provider;
  final String baseUrl;
  final String? apiKey;

  /// Credentials for auxiliary models. These are persisted only with the
  /// trusted configuration, never included in events or provider options.
  final Map<String, String>? auxiliaryCredentials;
  final String model;
  final String? adapter;
  final Map<String, String>? headers;
  final Map<String, Object?>? providerOptions;
  final double temperature;
  final int maxTokens;
  final int? contextWindowSize;
  final double topP;
  final bool supportsToolCall;
  final bool supportsReasoning;

  LLMConfig({
    required this.model,
    this.provider,
    this.baseUrl = '',
    this.apiKey,
    Map<String, String>? auxiliaryCredentials,
    this.adapter,
    Map<String, String>? headers,
    Map<String, Object?>? providerOptions,
    this.temperature = 0.7,
    this.maxTokens = 4096,
    this.contextWindowSize,
    this.topP = 1.0,
    this.supportsToolCall = true,
    this.supportsReasoning = false,
  }) : auxiliaryCredentials = auxiliaryCredentials == null
           ? null
           : Map.unmodifiable(auxiliaryCredentials),
       headers = headers == null ? null : Map.unmodifiable(headers),
       providerOptions = providerOptions == null
           ? null
           : Map.unmodifiable(providerOptions) {
    final errors = validate();
    if (errors.isNotEmpty) {
      throw ArgumentError(errors.join('; '));
    }
  }

  List<String> validate() {
    final errors = <String>[];
    if (model.trim().isEmpty) {
      errors.add('model must not be empty');
    }
    if (maxTokens <= 0) {
      errors.add('maxTokens must be greater than zero');
    }
    if (contextWindowSize != null && contextWindowSize! <= 0) {
      errors.add('contextWindowSize must be greater than zero');
    }
    if (temperature < 0) {
      errors.add('temperature must not be negative');
    }
    if (topP <= 0 || topP > 1) {
      errors.add('topP must be in the range (0, 1]');
    }
    return errors;
  }

  LLMConfig copyWith({
    String? provider,
    String? baseUrl,
    String? apiKey,
    Map<String, String>? auxiliaryCredentials,
    String? model,
    String? adapter,
    Map<String, String>? headers,
    Map<String, Object?>? providerOptions,
    double? temperature,
    int? maxTokens,
    int? contextWindowSize,
    double? topP,
    bool? supportsToolCall,
    bool? supportsReasoning,
  }) {
    return LLMConfig(
      provider: provider ?? this.provider,
      baseUrl: baseUrl ?? this.baseUrl,
      apiKey: apiKey ?? this.apiKey,
      auxiliaryCredentials: auxiliaryCredentials ?? this.auxiliaryCredentials,
      model: model ?? this.model,
      adapter: adapter ?? this.adapter,
      headers: headers ?? this.headers,
      providerOptions: providerOptions ?? this.providerOptions,
      temperature: temperature ?? this.temperature,
      maxTokens: maxTokens ?? this.maxTokens,
      contextWindowSize: contextWindowSize ?? this.contextWindowSize,
      topP: topP ?? this.topP,
      supportsToolCall: supportsToolCall ?? this.supportsToolCall,
      supportsReasoning: supportsReasoning ?? this.supportsReasoning,
    );
  }

  /// Returns a safe representation for events and diagnostics.
  Map<String, Object?> toRedactedMap() {
    return <String, Object?>{
      'provider': provider,
      'baseUrl': baseUrl,
      'model': model,
      'adapter': adapter,
      'headers': headers == null ? null : '<redacted>',
      'providerOptions': providerOptions,
      'temperature': temperature,
      'maxTokens': maxTokens,
      'contextWindowSize': contextWindowSize,
      'topP': topP,
      'supportsToolCall': supportsToolCall,
      'supportsReasoning': supportsReasoning,
    };
  }

  /// Serializes the configuration for a trusted checkpoint store.
  ///
  /// The default includes credentials because a recovered run must be able to
  /// call the same model. Callers writing diagnostics should use
  /// [toRedactedMap] instead, or pass `includeSecrets: false`.
  Map<String, Object?> toJson({bool includeSecrets = true}) {
    final json = <String, Object?>{...toRedactedMap()};
    if (includeSecrets) {
      json['headers'] = headers;
      json['apiKey'] = apiKey;
      if (auxiliaryCredentials != null) {
        json['auxiliaryCredentials'] = auxiliaryCredentials;
      }
    }
    return json;
  }

  factory LLMConfig.fromJson(Map<String, Object?> json) {
    final headersValue = json['headers'];
    final providerOptionsValue = json['providerOptions'];
    final auxiliaryValue = json['auxiliaryCredentials'];
    return LLMConfig(
      provider: json['provider'] as String?,
      baseUrl: json['baseUrl'] as String? ?? '',
      apiKey: json['apiKey'] as String?,
      auxiliaryCredentials: auxiliaryValue is Map
          ? auxiliaryValue.map(
              (key, value) => MapEntry(key.toString(), value.toString()),
            )
          : null,
      model: json['model'] as String? ?? '',
      adapter: json['adapter'] as String?,
      headers: headersValue is Map
          ? headersValue.map(
              (key, value) => MapEntry(key.toString(), value.toString()),
            )
          : null,
      providerOptions: providerOptionsValue is Map
          ? providerOptionsValue.map(
              (key, value) => MapEntry(key.toString(), value),
            )
          : null,
      temperature: (json['temperature'] as num?)?.toDouble() ?? 0.7,
      maxTokens: (json['maxTokens'] as num?)?.toInt() ?? 4096,
      contextWindowSize: (json['contextWindowSize'] as num?)?.toInt(),
      topP: (json['topP'] as num?)?.toDouble() ?? 1.0,
      supportsToolCall: json['supportsToolCall'] as bool? ?? true,
      supportsReasoning: json['supportsReasoning'] as bool? ?? false,
    );
  }
}

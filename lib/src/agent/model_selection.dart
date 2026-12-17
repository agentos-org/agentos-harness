import '../context/llm_config.dart';
import '../planning/complexity.dart';
import 'content_part.dart';
import 'model_capabilities.dart';

/// Execution roles that may use different model bindings within one Run.
enum ModelSelectionRole { entry, planner, worker, verifier }

extension ModelSelectionRoleWireName on ModelSelectionRole {
  String get wireName => name;

  static ModelSelectionRole? tryParse(Object? value) {
    if (value is! String) return null;
    for (final role in ModelSelectionRole.values) {
      if (role.name == value || role.wireName == value) return role;
    }
    return null;
  }
}

/// Coarse data classifications used by the routing safety boundary.
enum ModelDataSensitivity { public, internal, confidential, restricted }

extension ModelDataSensitivityWireName on ModelDataSensitivity {
  String get wireName => name;

  static ModelDataSensitivity? tryParse(Object? value) {
    if (value is! String) return null;
    for (final sensitivity in ModelDataSensitivity.values) {
      if (sensitivity.name == value || sensitivity.wireName == value) {
        return sensitivity;
      }
    }
    return null;
  }
}

/// What the Harness should do when a routing decision depends on unknown
/// safety or cost information.
enum ModelRoutingUncertaintyAction { allow, ask, deny }

extension ModelRoutingUncertaintyActionWireName
    on ModelRoutingUncertaintyAction {
  String get wireName => name;

  static ModelRoutingUncertaintyAction? tryParse(Object? value) {
    if (value is! String) return null;
    for (final action in ModelRoutingUncertaintyAction.values) {
      if (action.name == value || action.wireName == value) return action;
    }
    return null;
  }
}

/// One provider-neutral input/output cost band.
///
/// The first matching band wins. This supports both input-length pricing
/// (for example 0-128K, 128K-256K, 256K-1M) and output-length pricing. A
/// band with a null limit is unbounded in that dimension.
final class RelativeModelCostTier {
  final int? maxInputTokens;
  final int? maxOutputTokens;
  final double inputMultiplier;
  final double outputMultiplier;

  /// Provider catalog metadata only; cache-hit tokens are not estimated.
  final double? cachedInputMultiplier;
  final String? label;

  const RelativeModelCostTier({
    this.maxInputTokens,
    this.maxOutputTokens,
    required this.inputMultiplier,
    required this.outputMultiplier,
    this.cachedInputMultiplier,
    this.label,
  });

  bool matches({required int inputTokens, required int outputTokens}) {
    return (maxInputTokens == null || inputTokens <= maxInputTokens!) &&
        (maxOutputTokens == null || outputTokens <= maxOutputTokens!);
  }

  List<String> validate({String prefix = 'tier'}) {
    final errors = <String>[];
    if (maxInputTokens != null && maxInputTokens! <= 0) {
      errors.add('$prefix.maxInputTokens must be greater than zero');
    }
    if (maxOutputTokens != null && maxOutputTokens! <= 0) {
      errors.add('$prefix.maxOutputTokens must be greater than zero');
    }
    for (final entry in <String, double>{
      '$prefix.inputMultiplier': inputMultiplier,
      '$prefix.outputMultiplier': outputMultiplier,
      if (cachedInputMultiplier != null)
        '$prefix.cachedInputMultiplier': cachedInputMultiplier!,
    }.entries) {
      if (!entry.value.isFinite || entry.value < 0) {
        errors.add('${entry.key} must be finite and non-negative');
      }
    }
    return List.unmodifiable(errors);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'maxInputTokens': maxInputTokens,
    'maxOutputTokens': maxOutputTokens,
    'inputMultiplier': inputMultiplier,
    'outputMultiplier': outputMultiplier,
    'cachedInputMultiplier': cachedInputMultiplier,
    'label': label,
  };

  factory RelativeModelCostTier.fromJson(Map<String, Object?> json) {
    final value = RelativeModelCostTier(
      maxInputTokens: (json['maxInputTokens'] as num?)?.toInt(),
      maxOutputTokens: (json['maxOutputTokens'] as num?)?.toInt(),
      inputMultiplier: (json['inputMultiplier'] as num?)?.toDouble() ?? 1,
      outputMultiplier: (json['outputMultiplier'] as num?)?.toDouble() ?? 1,
      cachedInputMultiplier: (json['cachedInputMultiplier'] as num?)
          ?.toDouble(),
      label: json['label'] as String?,
    );
    final errors = value.validate();
    if (errors.isNotEmpty) throw FormatException(errors.join('; '));
    return value;
  }
}

/// A time-dependent multiplier for a cost schedule.
///
/// The window is evaluated using a fixed UTC offset. This deliberately avoids
/// silently applying the wrong daylight-saving rule; hosts can provide a new
/// offset when their provider's billing timezone changes.
final class RelativeModelCostTimeWindow {
  final int startMinute;
  final int endMinute;
  final Set<int> weekdays;
  final int utcOffsetMinutes;
  final double inputScale;
  final double outputScale;

  /// Provider catalog metadata only; cache-hit tokens are not estimated.
  final double? cachedInputScale;
  final String? label;

  const RelativeModelCostTimeWindow({
    required this.startMinute,
    required this.endMinute,
    this.weekdays = const {},
    this.utcOffsetMinutes = 0,
    this.inputScale = 1,
    this.outputScale = 1,
    this.cachedInputScale,
    this.label,
  });

  bool matches(DateTime timestamp) {
    final local = timestamp.toUtc().add(Duration(minutes: utcOffsetMinutes));
    if (weekdays.isNotEmpty && !weekdays.contains(local.weekday)) return false;
    final minute = local.hour * 60 + local.minute;
    if (startMinute == endMinute) return true;
    if (startMinute < endMinute) {
      return minute >= startMinute && minute < endMinute;
    }
    return minute >= startMinute || minute < endMinute;
  }

  List<String> validate({String prefix = 'timeWindow'}) {
    final errors = <String>[];
    if (startMinute < 0 || startMinute > 1440) {
      errors.add('$prefix.startMinute must be in the range [0, 1440]');
    }
    if (endMinute < 0 || endMinute > 1440) {
      errors.add('$prefix.endMinute must be in the range [0, 1440]');
    }
    if (weekdays.any((day) => day < 1 || day > 7)) {
      errors.add('$prefix.weekdays must contain ISO weekdays from 1 to 7');
    }
    if (utcOffsetMinutes < -14 * 60 || utcOffsetMinutes > 14 * 60) {
      errors.add('$prefix.utcOffsetMinutes must be in the range [-840, 840]');
    }
    for (final entry in <String, double>{
      '$prefix.inputScale': inputScale,
      '$prefix.outputScale': outputScale,
      if (cachedInputScale != null)
        '$prefix.cachedInputScale': cachedInputScale!,
    }.entries) {
      if (!entry.value.isFinite || entry.value < 0) {
        errors.add('${entry.key} must be finite and non-negative');
      }
    }
    return List.unmodifiable(errors);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'startMinute': startMinute,
    'endMinute': endMinute,
    'weekdays': weekdays.toList(),
    'utcOffsetMinutes': utcOffsetMinutes,
    'inputScale': inputScale,
    'outputScale': outputScale,
    'cachedInputScale': cachedInputScale,
    'label': label,
  };

  factory RelativeModelCostTimeWindow.fromJson(Map<String, Object?> json) {
    final weekdaysValue = json['weekdays'];
    final value = RelativeModelCostTimeWindow(
      startMinute: (json['startMinute'] as num?)?.toInt() ?? 0,
      endMinute: (json['endMinute'] as num?)?.toInt() ?? 1440,
      weekdays: weekdaysValue is List
          ? weekdaysValue.whereType<num>().map((day) => day.toInt()).toSet()
          : const {},
      utcOffsetMinutes: (json['utcOffsetMinutes'] as num?)?.toInt() ?? 0,
      inputScale: (json['inputScale'] as num?)?.toDouble() ?? 1,
      outputScale: (json['outputScale'] as num?)?.toDouble() ?? 1,
      cachedInputScale: (json['cachedInputScale'] as num?)?.toDouble(),
      label: json['label'] as String?,
    );
    final errors = value.validate();
    if (errors.isNotEmpty) throw FormatException(errors.join('; '));
    return value;
  }
}

/// Relative, provider-neutral cost multipliers.
///
/// These are deliberately not prices. They only make models comparable inside
/// one host-defined cost basis, such as input=1/output=2 versus
/// input=2.5/output=5. Pricing bands and time windows are optional. Cache-hit
/// multipliers are retained as metadata, but are intentionally not applied:
/// most compatible APIs do not reliably report cache-hit tokens to the
/// Harness.
final class RelativeModelCost {
  final double inputMultiplier;
  final double outputMultiplier;

  /// Provider catalog metadata only; cache-hit tokens are not estimated.
  final double? cachedInputMultiplier;
  final List<RelativeModelCostTier> tiers;
  final List<RelativeModelCostTimeWindow> timeWindows;
  final String? costBasis;

  const RelativeModelCost({
    required this.inputMultiplier,
    required this.outputMultiplier,
    this.cachedInputMultiplier,
    this.tiers = const [],
    this.timeWindows = const [],
    this.costBasis,
  });

  List<String> validate() {
    final errors = <String>[];
    for (final entry in <String, double>{
      'inputMultiplier': inputMultiplier,
      'outputMultiplier': outputMultiplier,
      if (cachedInputMultiplier != null)
        'cachedInputMultiplier': cachedInputMultiplier!,
    }.entries) {
      if (!entry.value.isFinite || entry.value < 0) {
        errors.add('${entry.key} must be finite and non-negative');
      }
    }
    if (inputMultiplier == 0 && outputMultiplier == 0) {
      errors.add('at least one cost multiplier must be greater than zero');
    }
    for (var index = 0; index < tiers.length; index++) {
      errors.addAll(tiers[index].validate(prefix: 'tiers[$index]'));
    }
    for (var index = 0; index < timeWindows.length; index++) {
      errors.addAll(timeWindows[index].validate(prefix: 'timeWindows[$index]'));
    }
    return List.unmodifiable(errors);
  }

  /// Returns the active regular input/output rates, or null if no pricing band
  /// covers the requested token lengths.
  RelativeModelCostTier? tierFor({
    required int inputTokens,
    required int outputTokens,
  }) {
    if (inputTokens < 0 || outputTokens < 0) {
      throw ArgumentError('token counts must not be negative');
    }
    for (final tier in tiers) {
      if (tier.matches(inputTokens: inputTokens, outputTokens: outputTokens)) {
        return tier;
      }
    }
    return null;
  }

  double? tryEstimate({
    required int inputTokens,
    required int outputTokens,
    DateTime? at,
  }) {
    final tier = tierFor(inputTokens: inputTokens, outputTokens: outputTokens);
    if (tiers.isNotEmpty && tier == null) return null;
    var input = tier?.inputMultiplier ?? inputMultiplier;
    var output = tier?.outputMultiplier ?? outputMultiplier;
    final timestamp = (at ?? DateTime.now()).toUtc();
    RelativeModelCostTimeWindow? window;
    for (final candidate in timeWindows) {
      if (candidate.matches(timestamp)) {
        window = candidate;
        break;
      }
    }
    if (window != null) {
      input *= window.inputScale;
      output *= window.outputScale;
    }
    return inputTokens * input + outputTokens * output;
  }

  double estimate({
    required int inputTokens,
    required int outputTokens,
    DateTime? at,
  }) {
    final value = tryEstimate(
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      at: at,
    );
    if (value == null) {
      throw StateError(
        'No relative cost band covers input=$inputTokens output=$outputTokens',
      );
    }
    return value;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'inputMultiplier': inputMultiplier,
    'outputMultiplier': outputMultiplier,
    'cachedInputMultiplier': cachedInputMultiplier,
    'tiers': tiers.map((tier) => tier.toJson()).toList(),
    'timeWindows': timeWindows.map((window) => window.toJson()).toList(),
    'costBasis': costBasis,
  };

  factory RelativeModelCost.fromJson(Map<String, Object?> json) {
    final tiersValue = json['tiers'];
    final windowsValue = json['timeWindows'];
    final value = RelativeModelCost(
      inputMultiplier: (json['inputMultiplier'] as num?)?.toDouble() ?? 1,
      outputMultiplier: (json['outputMultiplier'] as num?)?.toDouble() ?? 1,
      cachedInputMultiplier: (json['cachedInputMultiplier'] as num?)
          ?.toDouble(),
      tiers: tiersValue is List
          ? tiersValue
                .whereType<Map>()
                .map(
                  (tier) => RelativeModelCostTier.fromJson(_asObjectMap(tier)),
                )
                .toList()
          : const [],
      timeWindows: windowsValue is List
          ? windowsValue
                .whereType<Map>()
                .map(
                  (window) => RelativeModelCostTimeWindow.fromJson(
                    _asObjectMap(window),
                  ),
                )
                .toList()
          : const [],
      costBasis: json['costBasis'] as String?,
    );
    final errors = value.validate();
    if (errors.isNotEmpty) throw FormatException(errors.join('; '));
    return value;
  }
}

/// Optional provider limits. These are a host/provider snapshot, not a
/// guarantee inferred by the Harness.
final class ModelRateLimits {
  final int? requestsPerMinute;
  final int? inputTokensPerMinute;
  final int? outputTokensPerMinute;
  final int? maxConcurrency;
  final Duration? retryAfter;

  const ModelRateLimits({
    this.requestsPerMinute,
    this.inputTokensPerMinute,
    this.outputTokensPerMinute,
    this.maxConcurrency,
    this.retryAfter,
  });

  List<String> validate() {
    final errors = <String>[];
    for (final entry in <String, int?>{
      'requestsPerMinute': requestsPerMinute,
      'inputTokensPerMinute': inputTokensPerMinute,
      'outputTokensPerMinute': outputTokensPerMinute,
      'maxConcurrency': maxConcurrency,
    }.entries) {
      if (entry.value != null && entry.value! <= 0) {
        errors.add('${entry.key} must be greater than zero');
      }
    }
    if (retryAfter != null && retryAfter! < Duration.zero) {
      errors.add('retryAfter must not be negative');
    }
    return List.unmodifiable(errors);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'requestsPerMinute': requestsPerMinute,
    'inputTokensPerMinute': inputTokensPerMinute,
    'outputTokensPerMinute': outputTokensPerMinute,
    'maxConcurrency': maxConcurrency,
    'retryAfterMs': retryAfter?.inMilliseconds,
  };

  factory ModelRateLimits.fromJson(Map<String, Object?> json) {
    final value = ModelRateLimits(
      requestsPerMinute: (json['requestsPerMinute'] as num?)?.toInt(),
      inputTokensPerMinute: (json['inputTokensPerMinute'] as num?)?.toInt(),
      outputTokensPerMinute: (json['outputTokensPerMinute'] as num?)?.toInt(),
      maxConcurrency: (json['maxConcurrency'] as num?)?.toInt(),
      retryAfter: (json['retryAfterMs'] as num?) == null
          ? null
          : Duration(milliseconds: (json['retryAfterMs'] as num).toInt()),
    );
    final errors = value.validate();
    if (errors.isNotEmpty) throw FormatException(errors.join('; '));
    return value;
  }
}

/// Provider trust and data handling facts supplied by the host.
final class ModelSecurityProfile {
  final ModelDataSensitivity maxDataSensitivity;
  final bool allowsExternalProcessing;
  final bool noTraining;
  final bool trusted;
  final Set<String> regions;

  const ModelSecurityProfile({
    this.maxDataSensitivity = ModelDataSensitivity.public,
    this.allowsExternalProcessing = true,
    this.noTraining = false,
    this.trusted = false,
    this.regions = const {},
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'maxDataSensitivity': maxDataSensitivity.wireName,
    'allowsExternalProcessing': allowsExternalProcessing,
    'noTraining': noTraining,
    'trusted': trusted,
    'regions': regions.toList(),
  };

  factory ModelSecurityProfile.fromJson(Map<String, Object?> json) {
    final regionsValue = json['regions'];
    return ModelSecurityProfile(
      maxDataSensitivity:
          ModelDataSensitivityWireName.tryParse(json['maxDataSensitivity']) ??
          ModelDataSensitivity.public,
      allowsExternalProcessing:
          json['allowsExternalProcessing'] as bool? ?? true,
      noTraining: json['noTraining'] as bool? ?? false,
      trusted: json['trusted'] as bool? ?? false,
      regions: regionsValue is List
          ? regionsValue.whereType<String>().toSet()
          : const {},
    );
  }
}

/// Rolling performance facts maintained by a host or an in-process tracker.
final class ModelPerformanceStats {
  final int sampleCount;
  final Duration? p50Latency;
  final Duration? p95Latency;
  final Duration? timeToFirstToken;
  final double? outputTokensPerSecond;
  final double? successRate;
  final DateTime? updatedAt;

  const ModelPerformanceStats({
    this.sampleCount = 0,
    this.p50Latency,
    this.p95Latency,
    this.timeToFirstToken,
    this.outputTokensPerSecond,
    this.successRate,
    this.updatedAt,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'sampleCount': sampleCount,
    'p50LatencyMs': p50Latency?.inMilliseconds,
    'p95LatencyMs': p95Latency?.inMilliseconds,
    'timeToFirstTokenMs': timeToFirstToken?.inMilliseconds,
    'outputTokensPerSecond': outputTokensPerSecond,
    'successRate': successRate,
    'updatedAt': updatedAt?.toUtc().toIso8601String(),
  };

  factory ModelPerformanceStats.fromJson(Map<String, Object?> json) =>
      ModelPerformanceStats(
        sampleCount: (json['sampleCount'] as num?)?.toInt() ?? 0,
        p50Latency: _durationFromJson(json['p50LatencyMs']),
        p95Latency: _durationFromJson(json['p95LatencyMs']),
        timeToFirstToken: _durationFromJson(json['timeToFirstTokenMs']),
        outputTokensPerSecond: (json['outputTokensPerSecond'] as num?)
            ?.toDouble(),
        successRate: (json['successRate'] as num?)?.toDouble(),
        updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? ''),
      );
}

/// Optional extension for rate controllers that can expose all currently
/// observed model statistics to a selector.
abstract interface class ModelPerformanceSnapshotProvider {
  Map<String, ModelPerformanceStats> get performanceSnapshot;
}

/// Optional per-request policy. Omitting it preserves the compatible routing
/// behavior; providing it adds explicit safety, budget and fallback bounds.
final class ModelRoutingPolicy {
  final double? minQualityScore;
  final double? maxRelativeCost;
  final Duration? maxExpectedLatency;
  final Duration? deadline;
  final ModelSelectionWeights? weights;
  final ModelDataSensitivity dataSensitivity;
  final bool allowExternalProcessing;
  final bool requireNoTraining;
  final bool requireTrustedProvider;
  final Set<String> allowedProviders;
  final Set<String> allowedRegions;
  final ModelRoutingUncertaintyAction onUncertainty;
  final bool allowAutomaticFailover;
  final bool askBeforeDegrading;
  final int maxFailoverAttempts;
  final bool adaptToObservedPerformance;
  final int minObservedSamples;
  final double minObservedSuccessRate;
  final double maxObservedLatencyMultiplier;

  const ModelRoutingPolicy({
    this.minQualityScore,
    this.maxRelativeCost,
    this.maxExpectedLatency,
    this.deadline,
    this.weights,
    this.dataSensitivity = ModelDataSensitivity.public,
    this.allowExternalProcessing = true,
    this.requireNoTraining = false,
    this.requireTrustedProvider = false,
    this.allowedProviders = const {},
    this.allowedRegions = const {},
    this.onUncertainty = ModelRoutingUncertaintyAction.ask,
    this.allowAutomaticFailover = true,
    this.askBeforeDegrading = true,
    this.maxFailoverAttempts = 2,
    this.adaptToObservedPerformance = false,
    this.minObservedSamples = 3,
    this.minObservedSuccessRate = 0.5,
    this.maxObservedLatencyMultiplier = 2,
  });

  List<String> validate() {
    final errors = <String>[];
    if (minQualityScore != null &&
        (!minQualityScore!.isFinite ||
            minQualityScore! < 0 ||
            minQualityScore! > 1)) {
      errors.add('minQualityScore must be in the range [0, 1]');
    }
    if (maxRelativeCost != null &&
        (!maxRelativeCost!.isFinite || maxRelativeCost! < 0)) {
      errors.add('maxRelativeCost must be finite and non-negative');
    }
    if (maxExpectedLatency != null && maxExpectedLatency! <= Duration.zero) {
      errors.add('maxExpectedLatency must be greater than zero');
    }
    if (deadline != null && deadline! <= Duration.zero) {
      errors.add('deadline must be greater than zero');
    }
    if (maxFailoverAttempts < 0) {
      errors.add('maxFailoverAttempts must not be negative');
    }
    if (minObservedSamples <= 0) {
      errors.add('minObservedSamples must be greater than zero');
    }
    if (minObservedSuccessRate < 0 || minObservedSuccessRate > 1) {
      errors.add('minObservedSuccessRate must be in the range [0, 1]');
    }
    if (!maxObservedLatencyMultiplier.isFinite ||
        maxObservedLatencyMultiplier < 1) {
      errors.add('maxObservedLatencyMultiplier must be at least 1');
    }
    if (weights != null) errors.addAll(weights!.validate());
    return List.unmodifiable(errors);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'minQualityScore': minQualityScore,
    'maxRelativeCost': maxRelativeCost,
    'maxExpectedLatencyMs': maxExpectedLatency?.inMilliseconds,
    'deadlineMs': deadline?.inMilliseconds,
    'weights': weights?.toJson(),
    'dataSensitivity': dataSensitivity.wireName,
    'allowExternalProcessing': allowExternalProcessing,
    'requireNoTraining': requireNoTraining,
    'requireTrustedProvider': requireTrustedProvider,
    'allowedProviders': allowedProviders.toList(),
    'allowedRegions': allowedRegions.toList(),
    'onUncertainty': onUncertainty.wireName,
    'allowAutomaticFailover': allowAutomaticFailover,
    'askBeforeDegrading': askBeforeDegrading,
    'maxFailoverAttempts': maxFailoverAttempts,
    'adaptToObservedPerformance': adaptToObservedPerformance,
    'minObservedSamples': minObservedSamples,
    'minObservedSuccessRate': minObservedSuccessRate,
    'maxObservedLatencyMultiplier': maxObservedLatencyMultiplier,
  };

  factory ModelRoutingPolicy.fromJson(Map<String, Object?> json) {
    final weightsValue = json['weights'];
    final policy = ModelRoutingPolicy(
      minQualityScore: (json['minQualityScore'] as num?)?.toDouble(),
      maxRelativeCost: (json['maxRelativeCost'] as num?)?.toDouble(),
      maxExpectedLatency: _durationFromJson(json['maxExpectedLatencyMs']),
      deadline: _durationFromJson(json['deadlineMs']),
      weights: weightsValue is Map
          ? ModelSelectionWeights.fromJson(_asObjectMap(weightsValue))
          : null,
      dataSensitivity:
          ModelDataSensitivityWireName.tryParse(json['dataSensitivity']) ??
          ModelDataSensitivity.public,
      allowExternalProcessing: json['allowExternalProcessing'] as bool? ?? true,
      requireNoTraining: json['requireNoTraining'] as bool? ?? false,
      requireTrustedProvider: json['requireTrustedProvider'] as bool? ?? false,
      allowedProviders: _stringSet(json['allowedProviders']),
      allowedRegions: _stringSet(json['allowedRegions']),
      onUncertainty:
          ModelRoutingUncertaintyActionWireName.tryParse(
            json['onUncertainty'],
          ) ??
          ModelRoutingUncertaintyAction.ask,
      allowAutomaticFailover: json['allowAutomaticFailover'] as bool? ?? true,
      askBeforeDegrading: json['askBeforeDegrading'] as bool? ?? true,
      maxFailoverAttempts: (json['maxFailoverAttempts'] as num?)?.toInt() ?? 2,
      adaptToObservedPerformance:
          json['adaptToObservedPerformance'] as bool? ?? false,
      minObservedSamples: (json['minObservedSamples'] as num?)?.toInt() ?? 3,
      minObservedSuccessRate:
          (json['minObservedSuccessRate'] as num?)?.toDouble() ?? 0.5,
      maxObservedLatencyMultiplier:
          (json['maxObservedLatencyMultiplier'] as num?)?.toDouble() ?? 2,
    );
    final errors = policy.validate();
    if (errors.isNotEmpty) throw FormatException(errors.join('; '));
    return policy;
  }
}

/// A host-supplied description of one concrete model deployment.
///
/// The Harness never discovers or invents provider credentials. Hosts build
/// profiles from their own provider catalog and can update availability or
/// load information in [ModelRegistry] as those values change.
final class ModelProfile {
  final String id;
  final LLMConfig config;
  final ModelCapabilities capabilities;
  final Set<ModelSelectionRole> roles;
  final Set<String> tags;
  final bool available;
  final bool supportsStructuredOutput;
  final double qualityScore;
  final double reliabilityScore;
  final Duration expectedLatency;
  final double equivalentCost;
  final int? maxConcurrency;
  final int inFlight;
  final Map<String, Object?> metadata;
  final RelativeModelCost? relativeCost;
  final ModelRateLimits? rateLimits;
  final ModelSecurityProfile security;
  final ModelPerformanceStats? performance;

  ModelProfile({
    required this.id,
    required this.config,
    required this.capabilities,
    Set<ModelSelectionRole> roles = const {
      ModelSelectionRole.entry,
      ModelSelectionRole.planner,
      ModelSelectionRole.worker,
      ModelSelectionRole.verifier,
    },
    Set<String> tags = const {},
    this.available = true,
    this.supportsStructuredOutput = true,
    this.qualityScore = 0.5,
    this.reliabilityScore = 1.0,
    this.expectedLatency = Duration.zero,
    this.equivalentCost = 0,
    this.maxConcurrency,
    this.inFlight = 0,
    Map<String, Object?> metadata = const {},
    this.relativeCost,
    this.rateLimits,
    this.security = const ModelSecurityProfile(),
    this.performance,
  }) : roles = Set.unmodifiable(roles),
       tags = Set.unmodifiable(tags),
       metadata = Map.unmodifiable(metadata) {
    final errors = validate();
    if (errors.isNotEmpty) throw ArgumentError(errors.join('; '));
  }

  List<String> validate() {
    final errors = <String>[];
    if (id.trim().isEmpty) errors.add('id must not be empty');
    if (roles.isEmpty) errors.add('roles must not be empty');
    if (tags.any((tag) => tag.trim().isEmpty)) {
      errors.add('tags must not contain empty values');
    }
    if (!qualityScore.isFinite || qualityScore < 0 || qualityScore > 1) {
      errors.add('qualityScore must be in the range [0, 1]');
    }
    if (!reliabilityScore.isFinite ||
        reliabilityScore < 0 ||
        reliabilityScore > 1) {
      errors.add('reliabilityScore must be in the range [0, 1]');
    }
    if (expectedLatency < Duration.zero) {
      errors.add('expectedLatency must not be negative');
    }
    if (!equivalentCost.isFinite || equivalentCost < 0) {
      errors.add('equivalentCost must not be negative');
    }
    if (maxConcurrency != null && maxConcurrency! <= 0) {
      errors.add('maxConcurrency must be greater than zero');
    }
    if (inFlight < 0) errors.add('inFlight must not be negative');
    if (maxConcurrency != null && inFlight > maxConcurrency!) {
      errors.add('inFlight must not exceed maxConcurrency');
    }
    if (relativeCost != null) errors.addAll(relativeCost!.validate());
    if (rateLimits != null) errors.addAll(rateLimits!.validate());
    if (performance != null) {
      if (performance!.sampleCount < 0) {
        errors.add('performance.sampleCount must not be negative');
      }
      if (performance!.successRate != null &&
          (!performance!.successRate!.isFinite ||
              performance!.successRate! < 0 ||
              performance!.successRate! > 1)) {
        errors.add('performance.successRate must be in the range [0, 1]');
      }
      if (performance!.outputTokensPerSecond != null &&
          (!performance!.outputTokensPerSecond!.isFinite ||
              performance!.outputTokensPerSecond! < 0)) {
        errors.add('performance.outputTokensPerSecond must be non-negative');
      }
    }
    return List.unmodifiable(errors);
  }

  bool get hasCostEstimate => relativeCost != null || equivalentCost > 0;

  bool hasCostEstimateFor({
    required int inputTokens,
    required int outputTokens,
    DateTime? at,
  }) {
    return tryProjectedCost(
          inputTokens: inputTokens,
          outputTokens: outputTokens,
          at: at,
        ) !=
        null;
  }

  double? tryProjectedCost({
    required int inputTokens,
    required int outputTokens,
    DateTime? at,
  }) {
    final cost = relativeCost;
    if (cost != null) {
      return cost.tryEstimate(
        inputTokens: inputTokens,
        outputTokens: outputTokens,
        at: at,
      );
    }
    return equivalentCost > 0 ? equivalentCost : null;
  }

  double projectedCost({
    required int inputTokens,
    required int outputTokens,
    DateTime? at,
  }) {
    final value = tryProjectedCost(
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      at: at,
    );
    if (value == null) {
      throw StateError(
        'No relative cost estimate covers input=$inputTokens '
        'output=$outputTokens for model $id',
      );
    }
    return value;
  }

  Duration get effectiveLatency => performance?.p95Latency ?? expectedLatency;

  double get effectiveReliability =>
      performance?.successRate ?? reliabilityScore;

  ModelRateLimits? get effectiveRateLimits {
    final limits = rateLimits;
    if (limits == null && maxConcurrency == null) return null;
    if (limits == null) {
      return ModelRateLimits(maxConcurrency: maxConcurrency);
    }
    final concurrency = limits.maxConcurrency == null || maxConcurrency == null
        ? limits.maxConcurrency ?? maxConcurrency
        : limits.maxConcurrency! < maxConcurrency!
        ? limits.maxConcurrency
        : maxConcurrency;
    return ModelRateLimits(
      requestsPerMinute: limits.requestsPerMinute,
      inputTokensPerMinute: limits.inputTokensPerMinute,
      outputTokensPerMinute: limits.outputTokensPerMinute,
      maxConcurrency: concurrency,
      retryAfter: limits.retryAfter,
    );
  }

  ModelProfile copyWith({
    LLMConfig? config,
    ModelCapabilities? capabilities,
    Set<ModelSelectionRole>? roles,
    Set<String>? tags,
    bool? available,
    bool? supportsStructuredOutput,
    double? qualityScore,
    double? reliabilityScore,
    Duration? expectedLatency,
    double? equivalentCost,
    int? maxConcurrency,
    int? inFlight,
    Map<String, Object?>? metadata,
    RelativeModelCost? relativeCost,
    ModelRateLimits? rateLimits,
    ModelSecurityProfile? security,
    ModelPerformanceStats? performance,
  }) => ModelProfile(
    id: id,
    config: config ?? this.config,
    capabilities: capabilities ?? this.capabilities,
    roles: roles ?? this.roles,
    tags: tags ?? this.tags,
    available: available ?? this.available,
    supportsStructuredOutput:
        supportsStructuredOutput ?? this.supportsStructuredOutput,
    qualityScore: qualityScore ?? this.qualityScore,
    reliabilityScore: reliabilityScore ?? this.reliabilityScore,
    expectedLatency: expectedLatency ?? this.expectedLatency,
    equivalentCost: equivalentCost ?? this.equivalentCost,
    maxConcurrency: maxConcurrency ?? this.maxConcurrency,
    inFlight: inFlight ?? this.inFlight,
    metadata: metadata ?? this.metadata,
    relativeCost: relativeCost ?? this.relativeCost,
    rateLimits: rateLimits ?? this.rateLimits,
    security: security ?? this.security,
    performance: performance ?? this.performance,
  );

  Map<String, Object?> toJson({bool includeSecrets = false}) =>
      <String, Object?>{
        'id': id,
        'config': config.toJson(includeSecrets: includeSecrets),
        'capabilities': capabilities.toJson(),
        'roles': roles.map((role) => role.wireName).toList(),
        'tags': tags.toList(),
        'available': available,
        'supportsStructuredOutput': supportsStructuredOutput,
        'qualityScore': qualityScore,
        'reliabilityScore': reliabilityScore,
        'expectedLatencyMs': expectedLatency.inMilliseconds,
        'equivalentCost': equivalentCost,
        'maxConcurrency': maxConcurrency,
        'inFlight': inFlight,
        'metadata': metadata,
        'relativeCost': relativeCost?.toJson(),
        'rateLimits': rateLimits?.toJson(),
        'security': security.toJson(),
        'performance': performance?.toJson(),
      };

  factory ModelProfile.fromJson(Map<String, Object?> json) {
    final rolesValue = json['roles'];
    final roles = <ModelSelectionRole>{};
    if (rolesValue is List) {
      for (final value in rolesValue) {
        final role = ModelSelectionRoleWireName.tryParse(value);
        if (role != null) roles.add(role);
      }
    }
    if (roles.isEmpty) {
      roles.addAll(ModelSelectionRole.values);
    }
    final tagsValue = json['tags'];
    final tags = tagsValue is List
        ? tagsValue.whereType<String>().toSet()
        : const <String>{};
    final metadataValue = json['metadata'];
    final relativeCostValue = json['relativeCost'];
    final rateLimitsValue = json['rateLimits'];
    final securityValue = json['security'];
    final performanceValue = json['performance'];
    return ModelProfile(
      id: json['id'] as String? ?? '',
      config: LLMConfig.fromJson(_asObjectMap(json['config'])),
      capabilities: ModelCapabilities.fromJson(
        _asObjectMap(json['capabilities']),
      ),
      roles: roles,
      tags: tags,
      available: json['available'] as bool? ?? true,
      supportsStructuredOutput:
          json['supportsStructuredOutput'] as bool? ?? true,
      qualityScore: (json['qualityScore'] as num?)?.toDouble() ?? 0.5,
      reliabilityScore: (json['reliabilityScore'] as num?)?.toDouble() ?? 1.0,
      expectedLatency: Duration(
        milliseconds: (json['expectedLatencyMs'] as num?)?.toInt() ?? 0,
      ),
      equivalentCost: (json['equivalentCost'] as num?)?.toDouble() ?? 0,
      maxConcurrency: (json['maxConcurrency'] as num?)?.toInt(),
      inFlight: (json['inFlight'] as num?)?.toInt() ?? 0,
      metadata: metadataValue is Map
          ? metadataValue.map((key, value) => MapEntry(key.toString(), value))
          : const {},
      relativeCost: relativeCostValue is Map
          ? RelativeModelCost.fromJson(_asObjectMap(relativeCostValue))
          : null,
      rateLimits: rateLimitsValue is Map
          ? ModelRateLimits.fromJson(_asObjectMap(rateLimitsValue))
          : null,
      security: securityValue is Map
          ? ModelSecurityProfile.fromJson(_asObjectMap(securityValue))
          : const ModelSecurityProfile(),
      performance: performanceValue is Map
          ? ModelPerformanceStats.fromJson(_asObjectMap(performanceValue))
          : null,
    );
  }
}

/// A request to the model routing boundary.
final class ModelSelectionRequest {
  final String bindingKey;
  final ModelSelectionRole role;
  final LLMConfig fallbackConfig;
  final TaskComplexity? complexity;
  final int estimatedInputTokens;
  final int requiredOutputTokens;
  final Set<AgentInputModality> requiredModalities;
  final bool requiresReasoning;
  final bool requiresToolCall;
  final bool requiresStreaming;
  final bool requiresStructuredOutput;
  final String? preferredModelId;
  final Set<String>? allowedModelIds;
  final Set<String> requiredTags;
  final Set<String> forbiddenTags;
  final double minQualityScore;
  final Duration? maxExpectedLatency;
  final double? maxEquivalentCost;
  final ModelRoutingPolicy? routingPolicy;
  final DateTime? evaluationTime;
  final Map<String, ModelPerformanceStats> performanceOverrides;
  final Set<String> excludedModelIds;

  ModelSelectionRequest({
    required this.bindingKey,
    required this.role,
    required this.fallbackConfig,
    this.complexity,
    this.estimatedInputTokens = 0,
    this.requiredOutputTokens = 0,
    Set<AgentInputModality> requiredModalities = const {
      AgentInputModality.text,
    },
    this.requiresReasoning = false,
    this.requiresToolCall = false,
    this.requiresStreaming = false,
    this.requiresStructuredOutput = false,
    this.preferredModelId,
    Set<String>? allowedModelIds,
    Set<String> requiredTags = const {},
    Set<String> forbiddenTags = const {},
    this.minQualityScore = 0,
    this.maxExpectedLatency,
    this.maxEquivalentCost,
    this.routingPolicy,
    this.evaluationTime,
    Map<String, ModelPerformanceStats> performanceOverrides = const {},
    Set<String> excludedModelIds = const {},
  }) : requiredModalities = Set.unmodifiable(requiredModalities),
       allowedModelIds = allowedModelIds == null
           ? null
           : Set.unmodifiable(allowedModelIds),
       requiredTags = Set.unmodifiable(requiredTags),
       forbiddenTags = Set.unmodifiable(forbiddenTags),
       performanceOverrides = Map.unmodifiable(performanceOverrides),
       excludedModelIds = Set.unmodifiable(excludedModelIds) {
    final errors = <String>[];
    if (bindingKey.trim().isEmpty) errors.add('bindingKey must not be empty');
    if (estimatedInputTokens < 0) {
      errors.add('estimatedInputTokens must not be negative');
    }
    if (requiredOutputTokens < 0) {
      errors.add('requiredOutputTokens must not be negative');
    }
    if (requiredModalities.isEmpty) {
      errors.add('requiredModalities must not be empty');
    }
    if (minQualityScore < 0 || minQualityScore > 1) {
      errors.add('minQualityScore must be in the range [0, 1]');
    }
    if (maxExpectedLatency != null && maxExpectedLatency! <= Duration.zero) {
      errors.add('maxExpectedLatency must be greater than zero');
    }
    if (maxEquivalentCost != null && maxEquivalentCost! < 0) {
      errors.add('maxEquivalentCost must not be negative');
    }
    if (routingPolicy != null) errors.addAll(routingPolicy!.validate());
    if (errors.isNotEmpty) throw ArgumentError(errors.join('; '));
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'bindingKey': bindingKey,
    'role': role.wireName,
    'fallbackConfig': fallbackConfig.toRedactedMap(),
    'complexity': complexity?.wireName,
    'estimatedInputTokens': estimatedInputTokens,
    'requiredOutputTokens': requiredOutputTokens,
    'requiredModalities': requiredModalities
        .map((modality) => modality.name)
        .toList(),
    'requiresReasoning': requiresReasoning,
    'requiresToolCall': requiresToolCall,
    'requiresStreaming': requiresStreaming,
    'requiresStructuredOutput': requiresStructuredOutput,
    'preferredModelId': preferredModelId,
    'allowedModelIds': allowedModelIds?.toList(),
    'requiredTags': requiredTags.toList(),
    'forbiddenTags': forbiddenTags.toList(),
    'minQualityScore': minQualityScore,
    'maxExpectedLatencyMs': maxExpectedLatency?.inMilliseconds,
    'maxEquivalentCost': maxEquivalentCost,
    'routingPolicy': routingPolicy?.toJson(),
    'evaluationTime': evaluationTime?.toUtc().toIso8601String(),
    'performanceOverrides': performanceOverrides.map(
      (key, value) => MapEntry(key, value.toJson()),
    ),
    'excludedModelIds': excludedModelIds.toList(),
  };
}

/// Weights for the deterministic baseline selector.
final class ModelSelectionWeights {
  final double quality;
  final double latency;
  final double cost;
  final double reliability;

  const ModelSelectionWeights({
    this.quality = 0.45,
    this.latency = 0.20,
    this.cost = 0.15,
    this.reliability = 0.20,
  });

  factory ModelSelectionWeights.fromJson(Map<String, Object?> json) =>
      ModelSelectionWeights(
        quality: (json['quality'] as num?)?.toDouble() ?? 0.45,
        latency: (json['latency'] as num?)?.toDouble() ?? 0.20,
        cost: (json['cost'] as num?)?.toDouble() ?? 0.15,
        reliability: (json['reliability'] as num?)?.toDouble() ?? 0.20,
      );

  List<String> validate() {
    final errors = <String>[];
    final values = <String, double>{
      'quality': quality,
      'latency': latency,
      'cost': cost,
      'reliability': reliability,
    };
    for (final entry in values.entries) {
      if (!entry.value.isFinite || entry.value < 0) {
        errors.add('${entry.key} must not be negative or non-finite');
      }
    }
    if (values.values.every((value) => value == 0)) {
      errors.add('at least one selection weight must be greater than zero');
    }
    return List.unmodifiable(errors);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'quality': quality,
    'latency': latency,
    'cost': cost,
    'reliability': reliability,
  };
}

/// A selected model and the explainable decision that produced it.
final class ModelSelectionResult {
  final String bindingKey;
  final ModelSelectionRole role;
  final ModelProfile profile;
  final double score;
  final String rationale;
  final List<String> consideredModelIds;
  final Map<String, String> rejectedModels;
  final double? estimatedRelativeCost;
  final String? costBasis;
  final Map<String, ModelPerformanceStats> observedPerformance;
  final DateTime selectedAt;

  ModelSelectionResult({
    required this.bindingKey,
    required this.role,
    required this.profile,
    required this.score,
    required this.rationale,
    List<String> consideredModelIds = const [],
    Map<String, String> rejectedModels = const {},
    this.estimatedRelativeCost,
    this.costBasis,
    Map<String, ModelPerformanceStats> observedPerformance = const {},
    DateTime? selectedAt,
  }) : consideredModelIds = List.unmodifiable(consideredModelIds),
       rejectedModels = Map.unmodifiable(rejectedModels),
       observedPerformance = Map.unmodifiable(observedPerformance),
       selectedAt = (selectedAt ?? DateTime.now()).toUtc() {
    if (bindingKey.trim().isEmpty) {
      throw ArgumentError.value(bindingKey, 'bindingKey', 'must not be empty');
    }
    if (!score.isFinite) {
      throw ArgumentError.value(score, 'score', 'must be finite');
    }
  }

  ModelSelectionResult copyWith({
    ModelProfile? profile,
    double? score,
    String? rationale,
    List<String>? consideredModelIds,
    Map<String, String>? rejectedModels,
    double? estimatedRelativeCost,
    String? costBasis,
    Map<String, ModelPerformanceStats>? observedPerformance,
    DateTime? selectedAt,
  }) => ModelSelectionResult(
    bindingKey: bindingKey,
    role: role,
    profile: profile ?? this.profile,
    score: score ?? this.score,
    rationale: rationale ?? this.rationale,
    consideredModelIds: consideredModelIds ?? this.consideredModelIds,
    rejectedModels: rejectedModels ?? this.rejectedModels,
    estimatedRelativeCost: estimatedRelativeCost ?? this.estimatedRelativeCost,
    costBasis: costBasis ?? this.costBasis,
    observedPerformance: observedPerformance ?? this.observedPerformance,
    selectedAt: selectedAt ?? this.selectedAt,
  );

  Map<String, Object?> toJson({bool includeSecrets = false}) =>
      <String, Object?>{
        'bindingKey': bindingKey,
        'role': role.wireName,
        'profile': profile.toJson(includeSecrets: includeSecrets),
        'score': score,
        'rationale': rationale,
        'consideredModelIds': consideredModelIds,
        'rejectedModels': rejectedModels,
        'estimatedRelativeCost': estimatedRelativeCost,
        'costBasis': costBasis,
        'observedPerformance': observedPerformance.map(
          (key, value) => MapEntry(key, value.toJson()),
        ),
        'selectedAt': selectedAt.toUtc().toIso8601String(),
      };

  factory ModelSelectionResult.fromJson(Map<String, Object?> json) {
    final role = ModelSelectionRoleWireName.tryParse(json['role']);
    if (role == null) {
      throw const FormatException('Invalid model selection role');
    }
    final consideredValue = json['consideredModelIds'];
    final rejectedValue = json['rejectedModels'];
    final performanceValue = json['observedPerformance'];
    return ModelSelectionResult(
      bindingKey: json['bindingKey'] as String? ?? role.wireName,
      role: role,
      profile: ModelProfile.fromJson(_asObjectMap(json['profile'])),
      score: (json['score'] as num?)?.toDouble() ?? 0,
      rationale: json['rationale'] as String? ?? '',
      consideredModelIds: consideredValue is List
          ? consideredValue.whereType<String>().toList()
          : const [],
      rejectedModels: rejectedValue is Map
          ? rejectedValue.map(
              (key, value) => MapEntry(key.toString(), value.toString()),
            )
          : const {},
      estimatedRelativeCost: (json['estimatedRelativeCost'] as num?)
          ?.toDouble(),
      costBasis: json['costBasis'] as String?,
      observedPerformance: performanceValue is Map
          ? performanceValue.map(
              (key, value) => MapEntry(
                key.toString(),
                ModelPerformanceStats.fromJson(_asObjectMap(value)),
              ),
            )
          : const {},
      selectedAt: DateTime.tryParse(json['selectedAt'] as String? ?? ''),
    );
  }
}

final class ModelSelectionException implements Exception {
  final ModelSelectionRole role;
  final String bindingKey;
  final List<String> reasons;

  const ModelSelectionException({
    required this.role,
    required this.bindingKey,
    required this.reasons,
  });

  @override
  String toString() =>
      'No eligible model for ${role.wireName} binding `$bindingKey`: '
      '${reasons.join('; ')}';
}

/// Raised when the configured routing policy intentionally requires an
/// operator decision instead of silently choosing a weaker or less-known
/// deployment.
final class ModelRoutingActionRequired implements Exception {
  final ModelSelectionRole role;
  final String bindingKey;
  final String reason;
  final List<String> reasons;

  const ModelRoutingActionRequired({
    required this.role,
    required this.bindingKey,
    required this.reason,
    this.reasons = const [],
  });

  @override
  String toString() =>
      'Model routing action required for ${role.wireName} binding '
      '`$bindingKey`: $reason${reasons.isEmpty ? '' : ' (${reasons.join('; ')})'}';
}

/// The host-owned model inventory boundary.
abstract interface class ModelRegistry {
  Future<List<ModelProfile>> listProfiles();
}

/// Mutable process-local registry useful for tests and hosts that refresh
/// provider health without rebuilding the Harness engine.
final class InMemoryModelRegistry implements ModelRegistry {
  final Map<String, ModelProfile> _profiles = {};

  InMemoryModelRegistry(Iterable<ModelProfile> profiles) {
    replace(profiles);
  }

  @override
  Future<List<ModelProfile>> listProfiles() async =>
      List.unmodifiable(_profiles.values);

  void replace(Iterable<ModelProfile> profiles) {
    final next = <String, ModelProfile>{};
    for (final profile in profiles) {
      if (next.containsKey(profile.id)) {
        throw ArgumentError('Duplicate model profile id: ${profile.id}');
      }
      next[profile.id] = profile;
    }
    _profiles
      ..clear()
      ..addAll(next);
  }

  void upsert(ModelProfile profile) => _profiles[profile.id] = profile;

  bool remove(String profileId) => _profiles.remove(profileId) != null;
}

abstract interface class ModelSelector {
  Future<ModelSelectionResult> select(ModelSelectionRequest request);
}

/// Deterministic baseline selector: hard-filter first, then score the
/// remaining candidates by quality, latency, equivalent cost, and reliability.
///
/// An LLM may be added around this boundary later to suggest preferences, but
/// it must not bypass these hard constraints.
final class WeightedModelSelector implements ModelSelector {
  final ModelRegistry registry;
  final ModelSelectionWeights weights;

  WeightedModelSelector({
    required this.registry,
    this.weights = const ModelSelectionWeights(),
  }) {
    final errors = weights.validate();
    if (errors.isNotEmpty) throw ArgumentError(errors.join('; '));
  }

  @override
  Future<ModelSelectionResult> select(ModelSelectionRequest request) async {
    final profiles = (await registry.listProfiles())
        .map(
          (profile) => request.performanceOverrides.containsKey(profile.id)
              ? profile.copyWith(
                  performance: request.performanceOverrides[profile.id],
                )
              : profile,
        )
        .toList(growable: false);
    if (profiles.isEmpty) {
      throw ModelSelectionException(
        role: request.role,
        bindingKey: request.bindingKey,
        reasons: const ['model registry is empty'],
      );
    }

    final considered = <String>[];
    final rejected = <String, String>{};
    final eligible = <ModelProfile>[];
    for (final profile in profiles) {
      considered.add(profile.id);
      final reason = _rejectionReason(profile, request);
      if (reason != null) {
        rejected[profile.id] = reason;
      } else {
        eligible.add(profile);
      }
    }
    if (eligible.isEmpty) {
      throw ModelSelectionException(
        role: request.role,
        bindingKey: request.bindingKey,
        reasons: rejected.isEmpty
            ? const ['no model satisfies the requested constraints']
            : rejected.entries
                  .map((entry) => '${entry.key}: ${entry.value}')
                  .toList(growable: false),
      );
    }

    final preferred = request.preferredModelId?.trim();
    final preferredMatches = preferred == null || preferred.isEmpty
        ? const <ModelProfile>[]
        : eligible
              .where((profile) => _matchesPreferred(profile, preferred))
              .toList(growable: false);
    final pool = preferredMatches.isNotEmpty ? preferredMatches : eligible;
    final scores = _scores(pool, request);
    final sorted = pool.toList()
      ..sort((left, right) {
        final scoreDifference = scores[right]! - scores[left]!;
        if (scoreDifference.abs() > 0.0000001) {
          return scoreDifference > 0 ? 1 : -1;
        }
        final qualityDifference = right.qualityScore - left.qualityScore;
        if (qualityDifference.abs() > 0.0000001) {
          return qualityDifference > 0 ? 1 : -1;
        }
        final latencyDifference =
            _latencyForSort(left) - _latencyForSort(right);
        if (latencyDifference != 0) return latencyDifference;
        return left.id.compareTo(right.id);
      });
    final selected = sorted.first;
    final preferredReason = preferredMatches.isNotEmpty
        ? 'preferred model `$preferred` was eligible'
        : 'selected highest weighted score';
    final selectedCost = selected.tryProjectedCost(
      inputTokens: request.estimatedInputTokens,
      outputTokens: request.requiredOutputTokens,
      at: request.evaluationTime,
    );
    return ModelSelectionResult(
      bindingKey: request.bindingKey,
      role: request.role,
      profile: selected,
      score: scores[selected]!,
      rationale:
          '$preferredReason; complexity=${request.complexity?.wireName ?? 'unspecified'}, '
          'quality=${selected.qualityScore.toStringAsFixed(3)}, '
          'reliability=${selected.effectiveReliability.toStringAsFixed(3)}, '
          'latency=${selected.effectiveLatency.inMilliseconds}ms, '
          'relativeCost=${selectedCost?.toStringAsFixed(3) ?? 'unknown'}',
      consideredModelIds: considered,
      rejectedModels: rejected,
      estimatedRelativeCost: selectedCost,
      costBasis: selected.relativeCost?.costBasis,
      observedPerformance: request.performanceOverrides,
    );
  }

  String? _rejectionReason(
    ModelProfile profile,
    ModelSelectionRequest request,
  ) {
    final policy = request.routingPolicy;
    if (!profile.roles.contains(request.role)) {
      return 'role ${request.role.wireName} is not supported';
    }
    if (request.excludedModelIds.contains(profile.id)) {
      return 'model was excluded after a previous failure';
    }
    if (!profile.available) return 'model is unavailable';
    final profileConcurrency = profile.rateLimits?.maxConcurrency;
    final maxConcurrency = profileConcurrency == null
        ? profile.maxConcurrency
        : profile.maxConcurrency == null
        ? profileConcurrency
        : profile.maxConcurrency! < profileConcurrency
        ? profile.maxConcurrency
        : profileConcurrency;
    if (maxConcurrency != null && profile.inFlight >= maxConcurrency) {
      return 'model concurrency is exhausted';
    }
    final allowed = request.allowedModelIds;
    if (allowed != null && !allowed.contains(profile.id)) {
      return 'model is outside the allowed model set';
    }
    if (!request.requiredTags.every(profile.tags.contains)) {
      return 'required model tags are missing';
    }
    if (request.forbiddenTags.any(profile.tags.contains)) {
      return 'model has a forbidden tag';
    }
    final minQuality = mathMax(
      request.minQualityScore,
      policy?.minQualityScore ?? 0,
    );
    if (profile.qualityScore < minQuality) {
      return 'quality score is below the required floor';
    }
    final maxLatency = _minimumDuration(
      request.maxExpectedLatency,
      _minimumDuration(policy?.maxExpectedLatency, policy?.deadline),
    );
    final effectiveLatency = profile.effectiveLatency;
    if (maxLatency != null && effectiveLatency <= Duration.zero) {
      return 'expected latency is unknown';
    }
    if (maxLatency != null &&
        effectiveLatency > maxLatency &&
        effectiveLatency > Duration.zero) {
      return 'expected latency exceeds the limit';
    }
    final maxCost = _minimumDouble(
      request.maxEquivalentCost,
      policy?.maxRelativeCost,
    );
    final projectedCost = profile.tryProjectedCost(
      inputTokens: request.estimatedInputTokens,
      outputTokens: request.requiredOutputTokens,
      at: request.evaluationTime,
    );
    if (maxCost != null && projectedCost == null) {
      return 'relative cost is unknown';
    }
    if (maxCost != null && projectedCost! > maxCost) {
      return 'equivalent cost exceeds the limit';
    }
    if (policy != null) {
      final provider = profile.config.provider;
      if (policy.allowedProviders.isNotEmpty &&
          (provider == null || !policy.allowedProviders.contains(provider))) {
        return 'provider is outside the allowed provider set';
      }
      if (!policy.allowExternalProcessing &&
          profile.security.allowsExternalProcessing) {
        return 'external processing is not allowed';
      }
      if (policy.requireNoTraining && !profile.security.noTraining) {
        return 'model no-training guarantee is missing';
      }
      if (policy.requireTrustedProvider && !profile.security.trusted) {
        return 'trusted provider is required';
      }
      if (profile.security.maxDataSensitivity.index <
          policy.dataSensitivity.index) {
        return 'model security profile cannot handle the requested data';
      }
      if (policy.allowedRegions.isNotEmpty &&
          profile.security.regions
              .intersection(policy.allowedRegions)
              .isEmpty) {
        return 'model region is outside the allowed region set';
      }
    }
    final capabilities = profile.capabilities;
    if (!request.requiredModalities.every(capabilities.accepts)) {
      return 'required input modality is unsupported';
    }
    if (request.requiresReasoning && !capabilities.supportsReasoning) {
      return 'reasoning is unsupported';
    }
    if (request.requiresToolCall && !capabilities.supportsToolCall) {
      return 'tool calls are unsupported';
    }
    if (request.requiresStreaming && !capabilities.supportsStreaming) {
      return 'streaming is unsupported';
    }
    if (request.requiresStructuredOutput && !profile.supportsStructuredOutput) {
      return 'structured output is unsupported';
    }
    final requiredContext = _saturatingAdd(
      request.estimatedInputTokens,
      request.requiredOutputTokens,
    );
    if (capabilities.contextWindowSize < requiredContext) {
      return 'context window ${capabilities.contextWindowSize} is smaller '
          'than required $requiredContext tokens';
    }
    return null;
  }

  Map<ModelProfile, double> _scores(
    List<ModelProfile> profiles,
    ModelSelectionRequest request,
  ) {
    final minLatency = profiles
        .map(_latencyForSort)
        .reduce((left, right) => left < right ? left : right);
    final maxLatency = profiles
        .map(_latencyForSort)
        .reduce((left, right) => left > right ? left : right);
    final costs = _costValues(profiles, request);
    final minCost = costs.values.reduce(
      (left, right) => left < right ? left : right,
    );
    final maxCost = costs.values.reduce(
      (left, right) => left > right ? left : right,
    );
    final scoringWeights = _weightsFor(
      request.complexity,
      request.routingPolicy?.weights,
    );
    final totalWeight =
        scoringWeights.quality +
        scoringWeights.latency +
        scoringWeights.cost +
        scoringWeights.reliability;
    return {
      for (final profile in profiles)
        profile:
            (scoringWeights.quality * profile.qualityScore +
                scoringWeights.latency *
                    _lowerIsBetterScore(
                      _latencyForSort(profile).toDouble(),
                      minLatency.toDouble(),
                      maxLatency.toDouble(),
                    ) +
                scoringWeights.cost *
                    _lowerIsBetterScore(costs[profile]!, minCost, maxCost) +
                scoringWeights.reliability * profile.effectiveReliability) /
            totalWeight,
    };
  }

  Map<ModelProfile, double> _costValues(
    List<ModelProfile> profiles,
    ModelSelectionRequest request,
  ) {
    final known = <double>[];
    final raw = <ModelProfile, double?>{};
    for (final profile in profiles) {
      final value = profile.tryProjectedCost(
        inputTokens: request.estimatedInputTokens,
        outputTokens: request.requiredOutputTokens,
        at: request.evaluationTime,
      );
      raw[profile] = value;
      if (value != null) known.add(value);
    }
    final neutral = known.isEmpty
        ? 1.0
        : known.reduce((left, right) => left + right) / known.length;
    return raw.map((profile, value) => MapEntry(profile, value ?? neutral));
  }

  ModelSelectionWeights _weightsFor(
    TaskComplexity? complexity,
    ModelSelectionWeights? policyWeights,
  ) {
    final base = policyWeights ?? weights;
    return switch (complexity) {
      TaskComplexity.simple => ModelSelectionWeights(
        quality: base.quality * 0.75,
        latency: base.latency + 0.10,
        cost: base.cost + 0.10,
        reliability: base.reliability,
      ),
      TaskComplexity.complex => ModelSelectionWeights(
        quality: base.quality + 0.20,
        latency: base.latency * 0.50,
        cost: base.cost * 0.50,
        reliability: base.reliability + 0.10,
      ),
      TaskComplexity.standard || null => base,
    };
  }

  bool _matchesPreferred(ModelProfile profile, String preferred) {
    if (profile.id == preferred || profile.config.model == preferred) {
      return true;
    }
    final provider = profile.config.provider;
    return provider != null && '$provider/${profile.config.model}' == preferred;
  }
}

double _lowerIsBetterScore(double value, double min, double max) {
  if ((max - min).abs() < 0.0000001) return 1;
  return 1 - ((value - min) / (max - min)).clamp(0, 1);
}

int _latencyForSort(ModelProfile profile) =>
    profile.effectiveLatency <= Duration.zero
    ? 1 << 60
    : profile.effectiveLatency.inMicroseconds;

Duration? _minimumDuration(Duration? first, Duration? second) {
  if (first == null) return second;
  if (second == null) return first;
  return first <= second ? first : second;
}

double? _minimumDouble(double? first, double? second) {
  if (first == null) return second;
  if (second == null) return first;
  return first <= second ? first : second;
}

double mathMax(double first, double second) => first >= second ? first : second;

int _saturatingAdd(int left, int right) {
  final result = left + right;
  if (result < left || result < right) return 1 << 62;
  return result;
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

Duration? _durationFromJson(Object? value) {
  if (value is num) {
    final milliseconds = value.toInt();
    return milliseconds < 0 ? null : Duration(milliseconds: milliseconds);
  }
  if (value is String) {
    final milliseconds = int.tryParse(value);
    return milliseconds == null || milliseconds < 0
        ? null
        : Duration(milliseconds: milliseconds);
  }
  return null;
}

Set<String> _stringSet(Object? value) {
  if (value is Iterable) {
    return value.whereType<String>().where((item) => item.isNotEmpty).toSet();
  }
  return const {};
}

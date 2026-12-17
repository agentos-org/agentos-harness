import '../api/harness_result.dart';
import '../control/harness_clock.dart';
import 'model_executor.dart';
import 'model_selection.dart';

enum ModelProviderFailureKind {
  transient,
  rateLimited,
  quotaExhausted,
  billingRequired,
  authenticationFailed,
  modelUnavailable,
  contextRejected,
  unknown,
}

enum ModelProviderFailureScope { model, deployment, provider, account }

/// Normalized provider failure facts used for retry, failover and operator
/// decisions. Adapters should throw this type when they can classify a
/// response more accurately than the conservative string classifier.
final class ModelProviderFailure implements Exception {
  final ModelProviderFailureKind kind;
  final ModelProviderFailureScope scope;
  final String message;
  final Duration? retryAfter;
  final bool safeToFailover;
  final Map<String, Object?> details;

  ModelProviderFailure({
    required this.kind,
    this.scope = ModelProviderFailureScope.provider,
    required this.message,
    this.retryAfter,
    this.safeToFailover = false,
    Map<String, Object?> details = const {},
  }) : details = Map.unmodifiable(details) {
    if (retryAfter != null && retryAfter! < Duration.zero) {
      throw ArgumentError.value(
        retryAfter,
        'retryAfter',
        'must not be negative',
      );
    }
  }

  HarnessError toHarnessError() => HarnessError(
    code: 'model_provider_${kind.name}',
    message: message,
    source: 'model_provider',
    retryable: safeToFailover || kind == ModelProviderFailureKind.transient,
    details: <String, Object?>{
      'kind': kind.name,
      'scope': scope.name,
      'safeToFailover': safeToFailover,
      if (retryAfter != null) 'retryAfterMs': retryAfter!.inMilliseconds,
      ...details,
    },
  );

  @override
  String toString() => message;
}

/// Conservative fallback classifier for adapters that expose only a generic
/// exception. Unknown transport failures intentionally remain unknown and are
/// not eligible for automatic failover.
ModelProviderFailure? classifyModelProviderFailure(Object error) {
  if (error is ModelProviderFailure) return error;
  final text = error.toString().toLowerCase();
  if (_containsAny(text, const [
    'context length',
    'context window',
    'too many tokens',
  ])) {
    return ModelProviderFailure(
      kind: ModelProviderFailureKind.contextRejected,
      scope: ModelProviderFailureScope.model,
      message: error.toString(),
      safeToFailover: true,
    );
  }
  if (_containsAny(text, const [
    'quota',
    'exceeded your current quota',
    'insufficient_quota',
  ])) {
    return ModelProviderFailure(
      kind: ModelProviderFailureKind.quotaExhausted,
      scope: ModelProviderFailureScope.account,
      message: error.toString(),
      safeToFailover: false,
    );
  }
  if (_containsAny(text, const [
    'rate limit',
    'too many requests',
    'http 429',
    'status 429',
  ])) {
    return ModelProviderFailure(
      kind: ModelProviderFailureKind.rateLimited,
      scope: ModelProviderFailureScope.provider,
      message: error.toString(),
      safeToFailover: true,
    );
  }
  if (_containsAny(text, const [
    'billing',
    'payment required',
    'past_due',
    'http 402',
    'status 402',
    'insufficient credits',
    'insufficient balance',
    '余额不足',
  ])) {
    return ModelProviderFailure(
      kind: ModelProviderFailureKind.billingRequired,
      scope: ModelProviderFailureScope.account,
      message: error.toString(),
      safeToFailover: false,
    );
  }
  if (_containsAny(text, const [
    'unauthorized',
    'invalid api key',
    'authentication',
    'http 401',
    'status 401',
  ])) {
    return ModelProviderFailure(
      kind: ModelProviderFailureKind.authenticationFailed,
      scope: ModelProviderFailureScope.account,
      message: error.toString(),
      safeToFailover: false,
    );
  }
  if (_containsAny(text, const [
    'not found',
    'model not found',
    'does not exist',
    'http 404',
    'status 404',
  ])) {
    return ModelProviderFailure(
      kind: ModelProviderFailureKind.modelUnavailable,
      scope: ModelProviderFailureScope.model,
      message: error.toString(),
      safeToFailover: true,
    );
  }
  if (_containsAny(text, const [
    'service unavailable',
    'temporarily unavailable',
    'http 503',
    'status 503',
  ])) {
    return ModelProviderFailure(
      kind: ModelProviderFailureKind.modelUnavailable,
      scope: ModelProviderFailureScope.provider,
      message: error.toString(),
      safeToFailover: true,
    );
  }
  return null;
}

bool _containsAny(String value, Iterable<String> needles) =>
    needles.any(value.contains);

typedef ModelFailoverHandler = Future<ModelRequest?> Function(
  ModelRequest request,
  ModelProviderFailure failure,
);

/// Runtime rate/concurrency feedback used by the model boundary.
///
/// A host may implement this interface to connect the Harness to a shared
/// provider quota service. The built-in implementation is deliberately
/// process-local and conservative: it limits bursts, tracks latency and
/// success rate, and exposes those observations to the selector.
abstract interface class ModelRateController {
  Future<void> acquire(ModelRequest request);

  void record(
    ModelRequest request, {
    required DateTime startedAt,
    ModelResponse? response,
    Object? error,
  });

  ModelPerformanceStats? performanceFor(String modelProfileId);
}

/// Adaptive in-process rate controller with optional provider supplied limits.
final class AdaptiveModelRateController
    implements ModelRateController, ModelPerformanceSnapshotProvider {
  final int defaultMaxConcurrency;
  final int? defaultRequestsPerMinute;
  final int sampleWindow;
  final HarnessClock clock;
  final Map<String, _RateState> _states = {};

  AdaptiveModelRateController({
    this.defaultMaxConcurrency = 4,
    this.defaultRequestsPerMinute = 60,
    this.sampleWindow = 32,
    this.clock = const SystemHarnessClock(),
  }) {
    if (defaultMaxConcurrency <= 0) {
      throw ArgumentError.value(
        defaultMaxConcurrency,
        'defaultMaxConcurrency',
        'must be greater than zero',
      );
    }
    if (defaultRequestsPerMinute != null && defaultRequestsPerMinute! <= 0) {
      throw ArgumentError.value(
        defaultRequestsPerMinute,
        'defaultRequestsPerMinute',
        'must be greater than zero',
      );
    }
    if (sampleWindow <= 0) {
      throw ArgumentError.value(
        sampleWindow,
        'sampleWindow',
        'must be greater than zero',
      );
    }
  }

  @override
  Future<void> acquire(ModelRequest request) async {
    final state = _states.putIfAbsent(_keyFor(request), _RateState.new);
    while (true) {
      request.control?.throwIfInterrupted();
      final now = clock.now;
      state.prune(now);
      final maxConcurrency =
          request.rateLimits?.maxConcurrency ?? defaultMaxConcurrency;
      final requestsPerMinute =
          request.rateLimits?.requestsPerMinute ?? defaultRequestsPerMinute;
      final inputTokensPerMinute = request.rateLimits?.inputTokensPerMinute;
      final outputTokensPerMinute = request.rateLimits?.outputTokensPerMinute;
      final estimatedInputTokens = _estimateInputTokens(request);
      final estimatedOutputTokens = outputTokensPerMinute == null
          ? 0
          : request.limits.maxOutputTokens < outputTokensPerMinute
          ? request.limits.maxOutputTokens
          : outputTokensPerMinute;
      final retryAfter = request.rateLimits?.retryAfter;
      final cooldownUntil = state.cooldownUntil;
      final staticCooldown = retryAfter == null
          ? null
          : state.lastStartedAt?.add(retryAfter);
      final waitUntil = _later(cooldownUntil, staticCooldown);
      final spacing = requestsPerMinute == null
          ? Duration.zero
          : Duration(
              microseconds: (Duration.microsecondsPerMinute / requestsPerMinute)
                  .ceil(),
            );
      final nextSpacedStart = state.lastStartedAt?.add(spacing);

      if (state.inFlight < maxConcurrency &&
          (requestsPerMinute == null ||
              state.requestStarts.length < requestsPerMinute) &&
          _tokensAvailable(
            state.inputReservations,
            inputTokensPerMinute,
            estimatedInputTokens,
          ) &&
          _tokensAvailable(
            state.outputReservations,
            outputTokensPerMinute,
            estimatedOutputTokens,
          ) &&
          (waitUntil == null || !now.isBefore(waitUntil)) &&
          (nextSpacedStart == null || !now.isBefore(nextSpacedStart))) {
        state.inFlight++;
        state.lastStartedAt = now;
        state.requestStarts.add(now);
        if (inputTokensPerMinute != null) {
          state.inputReservations.add(
            _TokenReservation(now, estimatedInputTokens),
          );
        }
        if (outputTokensPerMinute != null) {
          state.outputReservations.add(
            _TokenReservation(now, estimatedOutputTokens),
          );
        }
        return;
      }

      var delayUntil = waitUntil;
      if (nextSpacedStart != null &&
          (delayUntil == null || nextSpacedStart.isAfter(delayUntil))) {
        delayUntil = nextSpacedStart;
      }
      if (requestsPerMinute != null &&
          state.requestStarts.length >= requestsPerMinute &&
          state.requestStarts.isNotEmpty) {
        final rpmUntil = state.requestStarts.first.add(
          const Duration(minutes: 1),
        );
        if (delayUntil == null || rpmUntil.isAfter(delayUntil)) {
          delayUntil = rpmUntil;
        }
      }
      final tokenUntil = _tokenWaitUntil(
        state.inputReservations,
        inputTokensPerMinute,
        estimatedInputTokens,
      );
      final outputTokenUntil = _tokenWaitUntil(
        state.outputReservations,
        outputTokensPerMinute,
        estimatedOutputTokens,
      );
      if (tokenUntil != null &&
          (delayUntil == null || tokenUntil.isAfter(delayUntil))) {
        delayUntil = tokenUntil;
      }
      if (outputTokenUntil != null &&
          (delayUntil == null || outputTokenUntil.isAfter(delayUntil))) {
        delayUntil = outputTokenUntil;
      }
      final wait = delayUntil == null
          ? const Duration(milliseconds: 25)
          : delayUntil.difference(now);
      await clock.delay(
        wait <= Duration.zero
            ? const Duration(milliseconds: 1)
            : wait > const Duration(milliseconds: 250)
            ? const Duration(milliseconds: 250)
            : wait,
      );
    }
  }

  @override
  void record(
    ModelRequest request, {
    required DateTime startedAt,
    ModelResponse? response,
    Object? error,
  }) {
    final state = _states.putIfAbsent(_keyFor(request), _RateState.new);
    if (state.inFlight > 0) state.inFlight--;
    final completedAt = clock.now;
    final latency = completedAt.difference(startedAt);
    state.latencies.add(
      latency <= Duration.zero ? const Duration(microseconds: 1) : latency,
    );
    if (state.latencies.length > sampleWindow) {
      state.latencies.removeRange(0, state.latencies.length - sampleWindow);
    }
    final succeeded = error == null;
    state.samples++;
    if (succeeded) state.successes++;
    final outputTokens = response?.usage.outputTokens;
    if (outputTokens != null && latency > Duration.zero) {
      final seconds = latency.inMicroseconds / Duration.microsecondsPerSecond;
      if (seconds > 0) {
        state.outputTokenRates.add(outputTokens / seconds);
        if (state.outputTokenRates.length > sampleWindow) {
          state.outputTokenRates.removeRange(
            0,
            state.outputTokenRates.length - sampleWindow,
          );
        }
      }
    }
    final providerFailure = error is ModelProviderFailure ? error : null;
    if (providerFailure?.retryAfter != null) {
      final candidate = completedAt.add(providerFailure!.retryAfter!);
      if (state.cooldownUntil == null ||
          candidate.isAfter(state.cooldownUntil!)) {
        state.cooldownUntil = candidate;
      }
    }
  }

  @override
  ModelPerformanceStats? performanceFor(String modelProfileId) {
    final state = _states[modelProfileId];
    if (state == null || state.samples == 0) return null;
    final sorted = state.latencies.toList()..sort();
    Duration percentile(double fraction) {
      if (sorted.isEmpty) return Duration.zero;
      final index = ((sorted.length - 1) * fraction).round();
      return sorted[index.clamp(0, sorted.length - 1)];
    }

    final outputRate = state.outputTokenRates.isEmpty
        ? null
        : state.outputTokenRates.reduce((left, right) => left + right) /
              state.outputTokenRates.length;
    return ModelPerformanceStats(
      sampleCount: state.samples,
      p50Latency: percentile(0.50),
      p95Latency: percentile(0.95),
      outputTokensPerSecond: outputRate,
      successRate: state.successes / state.samples,
      updatedAt: clock.now,
    );
  }

  /// Returns a point-in-time snapshot that can be fed back into model
  /// selection. The snapshot is observational and never changes hard policy
  /// constraints by itself.
  @override
  Map<String, ModelPerformanceStats> get performanceSnapshot => {
    for (final modelId in _states.keys)
      if (performanceFor(modelId) case final stats?) modelId: stats,
  };

  String _keyFor(ModelRequest request) =>
      request.modelProfileId ??
      (request.llmConfig.provider == null
          ? request.llmConfig.model
          : '${request.llmConfig.provider}/${request.llmConfig.model}');

  int _estimateInputTokens(ModelRequest request) {
    final messageCharacters = request.messages.fold<int>(
      0,
      (total, message) => total + message.content.length,
    );
    final toolCharacters = request.tools.fold<int>(
      0,
      (total, tool) => total + tool.description.length + 64,
    );
    final estimate = ((messageCharacters + toolCharacters) / 4).ceil();
    return estimate <= 0 ? 1 : estimate;
  }

  bool _tokensAvailable(
    List<_TokenReservation> reservations,
    int? limit,
    int requested,
  ) {
    if (limit == null) return true;
    final used = reservations.fold<int>(
      0,
      (total, reservation) => total + reservation.tokens,
    );
    return used + requested <= limit;
  }

  DateTime? _tokenWaitUntil(
    List<_TokenReservation> reservations,
    int? limit,
    int requested,
  ) {
    if (limit == null || _tokensAvailable(reservations, limit, requested)) {
      return null;
    }
    return reservations.isEmpty
        ? null
        : reservations.first.startedAt.add(const Duration(minutes: 1));
  }

  DateTime? _later(DateTime? first, DateTime? second) {
    if (first == null) return second;
    if (second == null) return first;
    return first.isAfter(second) ? first : second;
  }
}

final class _RateState {
  int inFlight = 0;
  int samples = 0;
  int successes = 0;
  DateTime? lastStartedAt;
  DateTime? cooldownUntil;
  final List<DateTime> requestStarts = [];
  final List<_TokenReservation> inputReservations = [];
  final List<_TokenReservation> outputReservations = [];
  final List<Duration> latencies = [];
  final List<double> outputTokenRates = [];

  void prune(DateTime now) {
    final cutoff = now.subtract(const Duration(minutes: 1));
    requestStarts.removeWhere((value) => value.isBefore(cutoff));
    inputReservations.removeWhere((value) => value.startedAt.isBefore(cutoff));
    outputReservations.removeWhere((value) => value.startedAt.isBefore(cutoff));
  }
}

final class _TokenReservation {
  final DateTime startedAt;
  final int tokens;

  const _TokenReservation(this.startedAt, this.tokens);
}

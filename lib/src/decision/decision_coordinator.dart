import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Control-plane tasks have separate policies and never inherit permission
/// from another decision merely because they use the same model.
enum DecisionPurpose {
  complexity,
  toolRanking,
  authorization,
  skillRouting,
  steering,
  progress,
}

final class DecisionPolicy {
  final String version;
  final Duration timeout;
  final int maxInputBytes;
  final int maxCalls;
  const DecisionPolicy({
    required this.version,
    required this.timeout,
    this.maxInputBytes = 32768,
    this.maxCalls = 1,
  });
}

/// A host may share this budget across decisions in one run or ranking pass.
/// Usage remains explicit when a provider does not report token usage.
final class DecisionBudget {
  final int maxCalls;
  final int maxInputBytes;
  final Duration maxDuration;
  int calls = 0;
  int inputBytes = 0;
  Duration elapsed = Duration.zero;
  DecisionBudget({
    this.maxCalls = 32,
    this.maxInputBytes = 262144,
    this.maxDuration = const Duration(seconds: 30),
  });

  bool _reserve(int bytes) {
    if (calls >= maxCalls ||
        inputBytes + bytes > maxInputBytes ||
        elapsed >= maxDuration) {
      return false;
    }
    calls++;
    inputBytes += bytes;
    return true;
  }
}

final class DecisionAssessment {
  final String outcome;
  final String? fallbackReason;
  final double? confidence;
  final Map<String, Object?> details;
  const DecisionAssessment(
    this.outcome, {
    this.fallbackReason,
    this.confidence,
    this.details = const {},
  });
}

final class DecisionRecord {
  final String decisionId;
  final DecisionPurpose purpose;
  final String policyVersion;
  final String modelId;
  final String? modelVersion;
  final String? threadId;
  final String? runId;
  final String contextRevision;
  final String contextHash;
  final String outcome;
  final String? fallbackReason;
  final double? confidence;
  final int? inputTokens;
  final int? outputTokens;
  final int latencyMs;
  final DateTime createdAt;
  final Map<String, Object?> details;

  DecisionRecord({
    required this.decisionId,
    required this.purpose,
    required this.policyVersion,
    required this.modelId,
    this.modelVersion,
    this.threadId,
    this.runId,
    required this.contextRevision,
    required this.contextHash,
    required this.outcome,
    this.fallbackReason,
    this.confidence,
    this.inputTokens,
    this.outputTokens,
    required this.latencyMs,
    DateTime? createdAt,
    Map<String, Object?> details = const {},
  }) : createdAt = (createdAt ?? DateTime.now()).toUtc(),
       details = Map.unmodifiable(details);

  Map<String, Object?> toJson() => {
    'decisionId': decisionId,
    'purpose': purpose.name,
    'policyVersion': policyVersion,
    'modelId': modelId,
    if (modelVersion != null) 'modelVersion': modelVersion,
    if (threadId != null) 'threadId': threadId,
    if (runId != null) 'runId': runId,
    'contextRevision': contextRevision,
    'contextHash': contextHash,
    'outcome': outcome,
    if (fallbackReason != null) 'fallbackReason': fallbackReason,
    if (confidence != null) 'confidence': confidence,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'latencyMs': latencyMs,
    'createdAt': createdAt.toIso8601String(),
    'details': details,
  };

  factory DecisionRecord.fromJson(Map<String, Object?> json) => DecisionRecord(
    decisionId: json['decisionId'] as String,
    purpose: DecisionPurpose.values.byName(json['purpose'] as String),
    policyVersion: json['policyVersion'] as String,
    modelId: json['modelId'] as String,
    modelVersion: json['modelVersion'] as String?,
    threadId: json['threadId'] as String?,
    runId: json['runId'] as String?,
    contextRevision: json['contextRevision'] as String,
    contextHash: json['contextHash'] as String,
    outcome: json['outcome'] as String,
    fallbackReason: json['fallbackReason'] as String?,
    confidence: (json['confidence'] as num?)?.toDouble(),
    inputTokens: (json['inputTokens'] as num?)?.toInt(),
    outputTokens: (json['outputTokens'] as num?)?.toInt(),
    latencyMs: (json['latencyMs'] as num).toInt(),
    createdAt: DateTime.parse(json['createdAt'] as String),
    details: Map<String, Object?>.from(json['details'] as Map? ?? const {}),
  );
}

typedef DecisionRecordSink = FutureOr<void> Function(DecisionRecord record);

/// Bound by the host, not by tool output or a model. Zone propagation keeps
/// existing selector/classifier interfaces source compatible.
final class DecisionContext {
  final String? threadId;
  final String? runId;
  final bool desktopPanels;
  final String contextRevision;
  final Future<void>? cancellation;
  final bool Function()? isCurrent;
  final DecisionRecordSink? onRecord;
  final DecisionBudget? budget;
  final DecisionContext Function()? refresh;
  final void Function()? dispose;
  const DecisionContext({
    this.threadId,
    this.runId,
    this.desktopPanels = false,
    this.contextRevision = '0',
    this.cancellation,
    this.isCurrent,
    this.onRecord,
    this.budget,
    this.refresh,
    this.dispose,
  });
}

final class DecisionUnavailable implements Exception {
  final String reason;
  const DecisionUnavailable(this.reason);
  @override
  String toString() => 'Decision unavailable: $reason';
}

/// Shared lifecycle for App and Kit decisions. The host's scope supplies
/// correlation, revision guards, cancellation and durable event recording.
/// Native adapters own the purpose-specific interpretation and fallback.
final class DecisionCoordinator {
  static final Object _contextKey = Object();
  static int _sequence = 0;
  final DecisionRecordSink? onRecord;
  const DecisionCoordinator({this.onRecord});

  /// Thread associated with this asynchronous Run, without refreshing decision state.
  static String? get currentThreadId =>
      (Zone.current[_contextKey] as DecisionContext?)?.threadId;

  static String? get currentRunId =>
      (Zone.current[_contextKey] as DecisionContext?)?.runId;

  static bool get hasDesktopPanels =>
      (Zone.current[_contextKey] as DecisionContext?)?.desktopPanels ?? false;

  static DecisionContext? get currentContext {
    final context = Zone.current[_contextKey] as DecisionContext?;
    return context?.refresh?.call() ?? context;
  }

  static T withContext<T>(DecisionContext context, T Function() body) =>
      runZoned(body, zoneValues: {_contextKey: context});

  Future<T> execute<T>({
    required DecisionPurpose purpose,
    required DecisionPolicy policy,
    required String modelId,
    String? modelVersion,
    required Object? state,
    required Future<T> Function(Future<void> cancellation, Duration timeout)
    invoke,
    required DecisionAssessment Function(T result) assess,
    ({int? inputTokens, int? outputTokens}) Function(T result)? usage,
    Future<void>? cancellation,
    DecisionContext? context,
  }) async {
    final activeContext = context == null
        ? currentContext
        : context.refresh?.call() ?? context;
    final input = utf8.encode(jsonEncode(_canonical(state)));
    final stopwatch = Stopwatch()..start();
    final stopped = Completer<void>();
    final invalidated = Completer<T>();
    var finished = false;
    void interrupt() {
      if (finished) return;
      if (!stopped.isCompleted) stopped.complete();
      if (!invalidated.isCompleted) {
        invalidated.completeError(const DecisionUnavailable('cancelled'));
      }
    }

    // Register the losing future immediately, so even an already-completed
    // cancellation cannot produce an unhandled asynchronous error.
    final invalidation = invalidated.future;
    unawaited(
      invalidation.then<void>((_) {}, onError: (Object _, StackTrace __) {}),
    );
    if (cancellation != null) unawaited(cancellation.then((_) => interrupt()));
    if (activeContext?.cancellation != null) {
      unawaited(activeContext!.cancellation!.then((_) => interrupt()));
    }
    var assessment = const DecisionAssessment(
      'fallback',
      fallbackReason: 'request_failed',
    );
    ({int? inputTokens, int? outputTokens}) tokens = (
      inputTokens: null,
      outputTokens: null,
    );
    Timer? timer;
    try {
      if (policy.timeout <= Duration.zero ||
          policy.maxCalls < 1 ||
          input.length > policy.maxInputBytes ||
          (activeContext?.budget != null &&
              !activeContext!.budget!._reserve(input.length))) {
        throw const DecisionUnavailable('budget_exhausted');
      }
      if (activeContext?.isCurrent?.call() == false) {
        throw const DecisionUnavailable('stale_context');
      }
      var timeout = policy.timeout;
      final budget = activeContext?.budget;
      if (budget != null && budget.maxDuration - budget.elapsed < timeout) {
        timeout = budget.maxDuration - budget.elapsed;
      }
      timer = Timer(timeout, () {
        if (!stopped.isCompleted) stopped.complete();
        if (!invalidated.isCompleted) {
          invalidated.completeError(const DecisionUnavailable('timeout'));
        }
      });
      // Give an already-signalled cancellation precedence over dispatch.
      await Future<void>.value();
      if (stopped.isCompleted) throw const DecisionUnavailable('cancelled');
      final result = await Future.any<T>([
        invoke(stopped.future, timeout),
        invalidation,
      ]);
      tokens = usage?.call(result) ?? tokens;
      if (stopped.isCompleted) throw const DecisionUnavailable('cancelled');
      if (activeContext?.isCurrent?.call() == false) {
        throw const DecisionUnavailable('stale_context');
      }
      assessment = assess(result);
      return result;
    } on DecisionUnavailable catch (error) {
      assessment = DecisionAssessment('fallback', fallbackReason: error.reason);
      rethrow;
    } on TimeoutException {
      assessment = const DecisionAssessment(
        'fallback',
        fallbackReason: 'timeout',
      );
      rethrow;
    } finally {
      finished = true;
      timer?.cancel();
      stopwatch.stop();
      activeContext?.dispose?.call();
      if (!stopped.isCompleted) stopped.complete();
      if (activeContext?.budget != null) {
        activeContext!.budget!.elapsed += stopwatch.elapsed;
      }
      final record = DecisionRecord(
        decisionId: '${DateTime.now().microsecondsSinceEpoch}-${_sequence++}',
        purpose: purpose,
        policyVersion: policy.version,
        modelId: modelId,
        modelVersion: modelVersion,
        threadId: activeContext?.threadId,
        runId: activeContext?.runId,
        contextRevision: activeContext?.contextRevision ?? '0',
        contextHash: sha256.convert(input).toString(),
        outcome: assessment.outcome,
        fallbackReason: assessment.fallbackReason,
        confidence: assessment.confidence,
        inputTokens: tokens.inputTokens,
        outputTokens: tokens.outputTokens,
        latencyMs: stopwatch.elapsedMilliseconds,
        details: {'inputBytes': input.length, ...assessment.details},
      );
      await onRecord?.call(record);
      if (activeContext?.onRecord != onRecord) {
        await activeContext?.onRecord?.call(record);
      }
    }
  }
}

Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is Iterable) return value.map(_canonical).toList();
  return value;
}

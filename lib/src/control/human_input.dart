import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'harness_clock.dart';

/// A durable request for a human value needed by a plan step.
final class HarnessHumanInputRequest {
  final String threadId;
  final String turnId;
  final String runId;
  final String stepId;
  final String prompt;
  final String? actorId;
  final DateTime? expiresAt;

  const HarnessHumanInputRequest({
    required this.threadId,
    required this.turnId,
    required this.runId,
    required this.stepId,
    required this.prompt,
    this.actorId,
    this.expiresAt,
  });

  bool get isExpired => isExpiredAt(DateTime.now().toUtc());

  bool isExpiredAt(DateTime now) =>
      expiresAt != null && !expiresAt!.isAfter(now.toUtc());

  /// Binds a response to the exact run/step/prompt that requested it.
  String get bindingHash => humanInputBindingHash(
    threadId: threadId,
    turnId: turnId,
    runId: runId,
    stepId: stepId,
    prompt: prompt,
    actorId: actorId,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'threadId': threadId,
    'turnId': turnId,
    'runId': runId,
    'stepId': stepId,
    'prompt': prompt,
    'actorId': actorId,
    'expiresAt': expiresAt?.toUtc().toIso8601String(),
    'bindingHash': bindingHash,
  };

  factory HarnessHumanInputRequest.fromJson(Map<String, Object?> json) {
    final request = HarnessHumanInputRequest(
      threadId: json['threadId'] as String? ?? '',
      turnId: json['turnId'] as String? ?? '',
      runId: json['runId'] as String? ?? '',
      stepId: json['stepId'] as String? ?? '',
      prompt: json['prompt'] as String? ?? '',
      actorId: json['actorId'] as String?,
      expiresAt: DateTime.tryParse(json['expiresAt'] as String? ?? ''),
    );
    final persistedBinding = json['bindingHash'] as String?;
    if (persistedBinding != null && persistedBinding != request.bindingHash) {
      throw const FormatException(
        'Human input binding hash does not match the request',
      );
    }
    return request;
  }
}

final class HarnessHumanInputDecision {
  final String runId;
  final String stepId;
  final Object? value;
  final String? actorId;
  final String? bindingHash;

  const HarnessHumanInputDecision({
    required this.runId,
    required this.stepId,
    required this.value,
    this.actorId,
    this.bindingHash,
  });
}

String humanInputBindingHash({
  required String threadId,
  required String turnId,
  required String runId,
  required String stepId,
  required String prompt,
  String? actorId,
}) {
  final payload = <String, Object?>{
    'threadId': threadId,
    'turnId': turnId,
    'runId': runId,
    'stepId': stepId,
    'prompt': prompt,
    'actorId': actorId,
  };
  return sha256
      .convert(utf8.encode(jsonEncode(_canonicalize(payload))))
      .toString();
}

/// Boundary for a UI, workflow engine, or host-provided human task service.
abstract interface class HumanInputCoordinator {
  Future<Object?> request(HarnessHumanInputRequest request);

  Future<bool> resolve(HarnessHumanInputDecision decision);

  Future<void> cancelRun(String runId);

  List<HarnessHumanInputRequest> pending({String? runId});
}

/// Process-local coordinator used by the default engine and deterministic
/// tests. A host can replace it with a durable task service.
final class InMemoryHumanInputCoordinator implements HumanInputCoordinator {
  final HarnessClock clock;
  final Map<String, _PendingHumanInput> _pending = {};
  final Map<String, _ResolvedHumanInput> _resolvedBeforeRequest = {};

  InMemoryHumanInputCoordinator({this.clock = const SystemHarnessClock()});

  @override
  Future<Object?> request(HarnessHumanInputRequest request) async {
    final key = _key(request.runId, request.stepId);
    if (request.isExpiredAt(clock.now)) return null;
    final earlyDecision = _resolvedBeforeRequest.remove(key);
    if (earlyDecision != null) {
      if (earlyDecision.bindingHash != null &&
          earlyDecision.bindingHash != request.bindingHash) {
        return null;
      }
      return earlyDecision.value;
    }
    final existing = _pending[key];
    if (existing != null) {
      if (existing.request.isExpiredAt(clock.now)) {
        _pending.remove(key);
        if (!existing.result.isCompleted) existing.result.complete(null);
        return null;
      }
      return existing.result.future;
    }

    final pending = _PendingHumanInput(request);
    _pending[key] = pending;
    try {
      return await pending.result.future;
    } finally {
      if (identical(_pending[key], pending)) _pending.remove(key);
    }
  }

  @override
  Future<bool> resolve(HarnessHumanInputDecision decision) async {
    final key = _key(decision.runId, decision.stepId);
    final pending = _pending[key];
    if (pending?.request.isExpiredAt(clock.now) == true) {
      _pending.remove(key);
      if (!pending!.result.isCompleted) pending.result.complete(null);
      return false;
    }
    if (pending != null &&
        decision.bindingHash != null &&
        decision.bindingHash != pending.request.bindingHash) {
      return false;
    }
    _pending.remove(key);
    if (pending == null) {
      _resolvedBeforeRequest[key] = _ResolvedHumanInput(
        value: decision.value,
        bindingHash: decision.bindingHash,
      );
      return true;
    }
    if (!pending.result.isCompleted) pending.result.complete(decision.value);
    return true;
  }

  @override
  Future<void> cancelRun(String runId) async {
    final entries = _pending.entries
        .where((entry) => entry.value.request.runId == runId)
        .toList();
    for (final entry in entries) {
      _pending.remove(entry.key);
      if (!entry.value.result.isCompleted) entry.value.result.complete(null);
    }
    _resolvedBeforeRequest.removeWhere(
      (key, value) => key.startsWith('$runId:'),
    );
  }

  @override
  List<HarnessHumanInputRequest> pending({String? runId}) {
    return List.unmodifiable(
      _pending.values
          .map((entry) => entry.request)
          .where((request) => runId == null || request.runId == runId),
    );
  }

  String _key(String runId, String stepId) => '$runId:$stepId';
}

final class _PendingHumanInput {
  final HarnessHumanInputRequest request;
  final Completer<Object?> result = Completer<Object?>();

  _PendingHumanInput(this.request);
}

final class _ResolvedHumanInput {
  final Object? value;
  final String? bindingHash;

  const _ResolvedHumanInput({required this.value, required this.bindingHash});
}

Object? _canonicalize(Object? value) {
  if (value is Map) {
    final entries =
        value.entries
            .map(
              (entry) =>
                  MapEntry(entry.key.toString(), _canonicalize(entry.value)),
            )
            .toList()
          ..sort((left, right) => left.key.compareTo(right.key));
    return <String, Object?>{
      for (final entry in entries) entry.key: entry.value,
    };
  }
  if (value is Iterable) {
    return value.map(_canonicalize).toList(growable: false);
  }
  return value;
}

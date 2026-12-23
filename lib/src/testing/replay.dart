import 'dart:convert';

import 'package:opentool_dart/opentool_client.dart';

import '../agent/model_executor.dart';
import '../agent/model_receipts.dart';
import '../events/harness_event.dart';
import '../persistence/harness_persistence.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_receipts.dart';
import '../tools/tool_router.dart';

/// Raised when a deterministic replay fixture does not contain the requested
/// invocation. Replay must stop rather than silently calling a live adapter.
final class ReplayDataMissingException implements Exception {
  final String operation;
  final String key;

  const ReplayDataMissingException(this.operation, this.key);

  @override
  String toString() => 'Replay data missing for $operation ($key)';
}

/// Raised when a replay record exists, but does not describe the invocation
/// currently being executed.
final class ReplayContractMismatchException implements Exception {
  final String operation;
  final String key;
  final String message;

  const ReplayContractMismatchException(this.operation, this.key, this.message);

  @override
  String toString() =>
      'Replay contract mismatch for $operation ($key): $message';
}

/// Portable, versioned input for deterministic Harness replay.
///
/// A bundle contains completed model/tool receipts and, when captured from a
/// persistent Thread, the matching event slice. It deliberately stores hashes
/// rather than raw model requests/tool arguments; the completed responses and
/// tool results are enough for playback while avoiding a second copy of the
/// most sensitive request payloads. Callers should still protect the bundle
/// because responses/results may contain application data.
final class HarnessReplayBundle {
  static const currentSchemaVersion = 1;

  final String bundleId;
  final String runId;
  final String? threadId;
  final String? contractFingerprint;
  final DateTime createdAt;
  final List<ModelCallReceipt> modelReceipts;
  final List<ToolCallReceipt> toolReceipts;
  final List<HarnessEvent> events;
  final Map<String, Object?> metadata;

  HarnessReplayBundle({
    required this.bundleId,
    required this.runId,
    this.threadId,
    this.contractFingerprint,
    DateTime? createdAt,
    List<ModelCallReceipt> modelReceipts = const [],
    List<ToolCallReceipt> toolReceipts = const [],
    List<HarnessEvent> events = const [],
    Map<String, Object?> metadata = const {},
  }) : createdAt = (createdAt ?? DateTime.now().toUtc()).toUtc(),
       modelReceipts = List.unmodifiable(modelReceipts),
       toolReceipts = List.unmodifiable(toolReceipts),
       events = List.unmodifiable(events),
       metadata = Map.unmodifiable(metadata) {
    if (bundleId.trim().isEmpty) {
      throw ArgumentError.value(bundleId, 'bundleId', 'must not be empty');
    }
    if (runId.trim().isEmpty) {
      throw ArgumentError.value(runId, 'runId', 'must not be empty');
    }
  }

  /// Captures the receipts and optional event slice for one Run from the
  /// Harness maintenance boundaries. Unavailable stores simply contribute an
  /// empty list; playback will then fail closed when a record is requested.
  static Future<HarnessReplayBundle> capture({
    required String bundleId,
    required String runId,
    String? threadId,
    String? contractFingerprint,
    ModelCallReceiptMaintenanceStore? modelReceiptStore,
    ToolReceiptMaintenanceStore? toolReceiptStore,
    HarnessPersistence? persistence,
    Map<String, Object?> metadata = const {},
  }) async {
    final modelReceipts = modelReceiptStore == null
        ? const <ModelCallReceipt>[]
        : await modelReceiptStore.listModelReceipts(runId: runId);
    final toolReceipts = toolReceiptStore == null
        ? const <ToolCallReceipt>[]
        : await toolReceiptStore.listReceipts(runId: runId);
    final events = threadId == null || persistence == null
        ? const <HarnessEvent>[]
        : (await persistence.readEvents(threadId))
              .where((event) => event.runId == runId)
              .toList(growable: false);
    return HarnessReplayBundle(
      bundleId: bundleId,
      runId: runId,
      threadId: threadId,
      contractFingerprint: contractFingerprint,
      modelReceipts: modelReceipts,
      toolReceipts: toolReceipts,
      events: events,
      metadata: metadata,
    );
  }

  ReplayModelExecutor createModelExecutor() =>
      ReplayModelExecutor(modelReceipts);

  ReplayToolRouter createToolRouter() => ReplayToolRouter(toolReceipts);

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': currentSchemaVersion,
    'bundleId': bundleId,
    'runId': runId,
    'threadId': threadId,
    'contractFingerprint': contractFingerprint,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'modelReceipts': modelReceipts.map((receipt) => receipt.toJson()).toList(),
    'toolReceipts': toolReceipts.map((receipt) => receipt.toJson()).toList(),
    'events': events.map((event) => event.toJson()).toList(),
    'metadata': metadata,
  };

  factory HarnessReplayBundle.fromJson(Map<String, Object?> json) {
    final version = (json['schemaVersion'] as num?)?.toInt() ?? 1;
    if (version > currentSchemaVersion) {
      throw FormatException(
        'Unsupported Harness replay bundle version: $version',
      );
    }
    final modelsValue = json['modelReceipts'];
    final toolsValue = json['toolReceipts'];
    final eventsValue = json['events'];
    return HarnessReplayBundle(
      bundleId: json['bundleId'] as String? ?? 'restored-bundle',
      runId: json['runId'] as String? ?? 'restored-run',
      threadId: json['threadId'] as String?,
      contractFingerprint: json['contractFingerprint'] as String?,
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? ''),
      modelReceipts: modelsValue is List
          ? modelsValue
                .whereType<Map>()
                .map((value) => ModelCallReceipt.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      toolReceipts: toolsValue is List
          ? toolsValue
                .whereType<Map>()
                .map((value) => ToolCallReceipt.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      events: eventsValue is List
          ? eventsValue
                .whereType<Map>()
                .map((value) => HarnessEvent.fromJson(_asObjectMap(value)))
                .toList()
          : const [],
      metadata: _asObjectMap(json['metadata']),
    );
  }
}

/// Replays completed model receipts without contacting a provider.
///
/// The request must have the same Harness correlation fields and payload as
/// the recorded call because the receipt's [ModelCallReceipt.requestHash] is the replay key.
/// This makes accidental cross-run or cross-model playback fail closed.
final class ReplayModelExecutor implements ModelExecutor {
  final Map<String, ModelResponse> _responsesByRequestHash;

  ReplayModelExecutor(Iterable<ModelCallReceipt> receipts)
    : _responsesByRequestHash = _indexModelReceipts(receipts);

  ReplayModelExecutor.fromResponses(Map<String, ModelResponse> responses)
    : _responsesByRequestHash = Map.unmodifiable(responses);

  List<String> get requestHashes =>
      List.unmodifiable(_responsesByRequestHash.keys.toList()..sort());

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    request.control?.throwIfInterrupted();
    final key = modelRequestFingerprint(request);
    final response = _responsesByRequestHash[key];
    if (response == null) {
      throw ReplayDataMissingException('model request', key);
    }
    request.control?.throwIfInterrupted();
    return response.copyWith(replayed: true);
  }
}

/// Replays completed tool receipts without invoking a live tool runtime.
///
/// The route and call identity are checked against the receipt before the
/// recorded result is returned. This adapter intentionally supports completed
/// calls only; failed, pending, and unknown calls must be reconciled first.
final class ReplayToolRouter implements ToolRouter, ContextualToolRouter {
  final Map<String, ToolCallReceipt> _receiptsByIdempotencyKey;

  ReplayToolRouter(Iterable<ToolCallReceipt> receipts)
    : _receiptsByIdempotencyKey = _indexToolReceipts(receipts);

  List<String> get idempotencyKeys =>
      List.unmodifiable(_receiptsByIdempotencyKey.keys.toList()..sort());

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) {
    return executeWithContext(
      route,
      functionCall,
      context: ToolExecutionContext(
        idempotencyKey: functionCall.id,
        callId: functionCall.id,
        sideEffect: route.sideEffect,
      ),
    );
  }

  @override
  Future<ToolReturn> executeWithContext(
    ToolRoute route,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  }) async {
    final key = context.idempotencyKey;
    final receipt = _receiptsByIdempotencyKey[key];
    if (receipt == null) {
      throw ReplayDataMissingException('tool invocation', key);
    }
    if (receipt.toolId != route.toolId ||
        receipt.functionName != route.functionName ||
        receipt.callId != context.callId ||
        context.sideEffect != route.sideEffect ||
        (route.sideEffect &&
            receipt.sideEffectStatus != ToolSideEffectStatus.completed) ||
        (!route.sideEffect &&
            receipt.sideEffectStatus != ToolSideEffectStatus.notApplicable) ||
        (receipt.argumentsHash != null &&
            receipt.argumentsHash !=
                toolCallArgumentsFingerprint(functionCall))) {
      throw ReplayContractMismatchException(
        'tool invocation',
        key,
        'recorded ${receipt.toolId}/${receipt.functionName}/${receipt.callId}'
            '${receipt.argumentsHash == null ? '' : '/${receipt.argumentsHash}'}, '
            'requested ${route.toolId}/${route.functionName}/${context.callId}'
            '/${toolCallArgumentsFingerprint(functionCall)}',
      );
    }
    final result = receipt.result;
    final sideEffectResolved =
        receipt.sideEffectStatus == ToolSideEffectStatus.notApplicable ||
        receipt.sideEffectStatus == ToolSideEffectStatus.completed;
    if (receipt.status != ToolReceiptStatus.completed ||
        result == null ||
        !sideEffectResolved) {
      throw ReplayDataMissingException(
        'completed tool result',
        '$key (${receipt.status.wireName}/${receipt.sideEffectStatus.wireName})',
      );
    }
    return ToolReturn(
      id: functionCall.id,
      result: Map<String, dynamic>.from(result),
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

Map<String, ModelResponse> _indexModelReceipts(
  Iterable<ModelCallReceipt> receipts,
) {
  final indexed = <String, ModelResponse>{};
  for (final receipt in receipts) {
    if (receipt.status != ModelReceiptStatus.completed ||
        receipt.response == null ||
        receipt.requestHash.trim().isEmpty) {
      continue;
    }
    final existing = indexed[receipt.requestHash];
    if (existing != null &&
        !_sameJson(existing.toJson(), receipt.response!.toJson())) {
      throw ArgumentError(
        'Conflicting completed model receipts for ${receipt.requestHash}',
      );
    }
    indexed[receipt.requestHash] = receipt.response!;
  }
  return Map.unmodifiable(indexed);
}

Map<String, ToolCallReceipt> _indexToolReceipts(
  Iterable<ToolCallReceipt> receipts,
) {
  final indexed = <String, ToolCallReceipt>{};
  for (final receipt in receipts) {
    if (receipt.status != ToolReceiptStatus.completed ||
        receipt.result == null ||
        receipt.idempotencyKey.trim().isEmpty) {
      continue;
    }
    final existing = indexed[receipt.idempotencyKey];
    if (existing != null && !_sameJson(existing.toJson(), receipt.toJson())) {
      throw ArgumentError(
        'Conflicting completed tool receipts for ${receipt.idempotencyKey}',
      );
    }
    indexed[receipt.idempotencyKey] = receipt;
  }
  return Map.unmodifiable(indexed);
}

bool _sameJson(Object? left, Object? right) =>
    jsonEncode(_canonicalize(left)) == jsonEncode(_canonicalize(right));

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

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:opentool_dart/opentool_client.dart';

import '../tools/tool_policy.dart';
import 'harness_clock.dart';
import 'tool_operation_preview.dart';
export 'tool_operation_preview.dart';

/// The decision window closed without an executable authorization.
/// Distinct from an explicit refusal returned by the boolean approval handler.
final class ApprovalExpired implements Exception {
  const ApprovalExpired();
}

/// A side-effecting tool call waiting for an explicit outside decision.
final class HarnessApprovalRequest {
  final String threadId;
  final String turnId;
  final String runId;
  final String callId;

  /// Parent delegation call when approval belongs to an isolated subagent.
  final String? parentCallId;
  final String toolId;
  final String functionName;
  final FunctionCall functionCall;
  final Map<String, Object?> inputSchema;
  final ToolRiskLevel riskLevel;
  final ToolApprovalMode approvalMode;
  final String? actorId;
  final DateTime? expiresAt;
  final String? authorizationScopeHash;
  final ToolOperationPreview? operationPreview;

  const HarnessApprovalRequest({
    required this.threadId,
    required this.turnId,
    required this.runId,
    required this.callId,
    this.parentCallId,
    required this.toolId,
    required this.functionName,
    required this.functionCall,
    this.inputSchema = const <String, Object?>{},
    this.riskLevel = ToolRiskLevel.potentiallyUnsafe,
    this.approvalMode = ToolApprovalMode.onRisk,
    this.actorId,
    this.expiresAt,
    this.authorizationScopeHash,
    this.operationPreview,
  });

  bool get isExpired => isExpiredAt(DateTime.now().toUtc());

  bool isExpiredAt(DateTime now) =>
      expiresAt != null && !expiresAt!.isAfter(now.toUtc());

  /// Stable hash of the exact call and authorization context being approved.
  /// A host can bind its decision to this value to prevent approval replay
  /// against a different tool, argument set, or Run.
  String get bindingHash => approvalBindingHash(
    runId: runId,
    callId: callId,
    toolId: toolId,
    functionName: functionName,
    functionCall: functionCall,
    riskLevel: riskLevel,
    approvalMode: approvalMode,
    actorId: actorId,
    parentCallId: parentCallId,
    authorizationScopeHash: authorizationScopeHash,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'threadId': threadId,
    'turnId': turnId,
    'runId': runId,
    'callId': callId,
    if (parentCallId != null) 'parentCallId': parentCallId,
    'toolId': toolId,
    'functionName': functionName,
    'functionCall': functionCall.toJson(),
    'inputSchema': inputSchema,
    'riskLevel': riskLevel.wireName,
    'approvalMode': approvalMode.wireName,
    'actorId': actorId,
    'expiresAt': expiresAt?.toUtc().toIso8601String(),
    'bindingHash': bindingHash,
    if (authorizationScopeHash != null)
      'authorizationScopeHash': authorizationScopeHash,
    if (operationPreview != null)
      'operationPreview': operationPreview!.toJson(),
  };

  factory HarnessApprovalRequest.fromJson(Map<String, Object?> json) {
    final functionCallValue = json['functionCall'];
    if (functionCallValue is! Map) {
      throw const FormatException('Invalid approval function call');
    }
    final riskLevel = ToolRiskLevelWireName.tryParse(json['riskLevel']);
    final approvalMode = ToolApprovalModeWireName.tryParse(
      json['approvalMode'],
    );
    final request = HarnessApprovalRequest(
      threadId: json['threadId'] as String? ?? '',
      turnId: json['turnId'] as String? ?? '',
      runId: json['runId'] as String? ?? '',
      callId: json['callId'] as String? ?? '',
      parentCallId: json['parentCallId'] as String?,
      toolId: json['toolId'] as String? ?? '',
      functionName: json['functionName'] as String? ?? '',
      functionCall: FunctionCall.fromJson(
        functionCallValue.map((key, value) => MapEntry(key.toString(), value)),
      ),
      inputSchema: json['inputSchema'] is Map
          ? (json['inputSchema'] as Map).map(
              (key, value) => MapEntry(key.toString(), value),
            )
          : const <String, Object?>{},
      riskLevel: riskLevel ?? ToolRiskLevel.potentiallyUnsafe,
      approvalMode: approvalMode ?? ToolApprovalMode.onRisk,
      actorId: json['actorId'] as String?,
      expiresAt: DateTime.tryParse(json['expiresAt'] as String? ?? ''),
      authorizationScopeHash: json['authorizationScopeHash'] as String?,
      operationPreview: json['operationPreview'] is Map
          ? ToolOperationPreview.fromJson(
              Map<String, Object?>.from(json['operationPreview'] as Map),
            )
          : null,
    );
    final persistedBinding = json['bindingHash'] as String?;
    if (persistedBinding != null && persistedBinding != request.bindingHash) {
      throw const FormatException('Approval binding hash does not match call');
    }
    return request;
  }
}

final class HarnessApprovalDecision {
  final String runId;
  final String callId;
  final bool approved;
  final String? reason;
  final String? actorId;
  final String? bindingHash;

  const HarnessApprovalDecision({
    required this.runId,
    required this.callId,
    required this.approved,
    this.reason,
    this.actorId,
    this.bindingHash,
  });
}

/// Computes a deterministic binding for one approval request.
String approvalBindingHash({
  required String runId,
  required String callId,
  required String toolId,
  required String functionName,
  required FunctionCall functionCall,
  required ToolRiskLevel riskLevel,
  required ToolApprovalMode approvalMode,
  String? actorId,
  String? parentCallId,
  String? authorizationScopeHash,
}) {
  final payload = <String, Object?>{
    'runId': runId,
    'callId': callId,
    'toolId': toolId,
    'functionName': functionName,
    'functionCall': functionCall.toJson(),
    'riskLevel': riskLevel.wireName,
    'approvalMode': approvalMode.wireName,
    'actorId': actorId,
    if (parentCallId != null) 'parentCallId': parentCallId,
    if (authorizationScopeHash != null)
      'authorizationScopeHash': authorizationScopeHash,
  };
  return sha256
      .convert(utf8.encode(jsonEncode(_canonicalize(payload))))
      .toString();
}

/// Boundary for an approval service. A production implementation can persist
/// pending requests and resolve them from a UI, workflow engine, or queue.
abstract interface class ApprovalCoordinator {
  Future<bool> request(HarnessApprovalRequest request);

  Future<bool> resolve(HarnessApprovalDecision decision);

  Future<void> cancelRun(String runId);

  List<HarnessApprovalRequest> pending({String? runId});
}

/// Process-local approval coordinator for the default engine and tests.
final class InMemoryApprovalCoordinator implements ApprovalCoordinator {
  final HarnessClock clock;
  final Map<String, _PendingApproval> _pending = {};
  final Map<String, _ResolvedApproval> _resolvedBeforeRequest = {};

  InMemoryApprovalCoordinator({this.clock = const SystemHarnessClock()});

  @override
  Future<bool> request(HarnessApprovalRequest request) async {
    final key = _key(request.runId, request.callId);
    if (request.isExpiredAt(clock.now)) return false;
    final earlyDecision = _resolvedBeforeRequest.remove(key);
    if (earlyDecision != null) {
      if (earlyDecision.bindingHash != null &&
          earlyDecision.bindingHash != request.bindingHash) {
        return false;
      }
      return earlyDecision.approved;
    }
    final existing = _pending[key];
    if (existing != null) {
      if (existing.request.isExpiredAt(clock.now)) {
        _pending.remove(key);
        if (!existing.result.isCompleted) existing.result.complete(false);
        return false;
      }
      return existing.result.future;
    }

    final pending = _PendingApproval(request);
    _pending[key] = pending;
    try {
      return await pending.result.future;
    } finally {
      if (identical(_pending[key], pending)) _pending.remove(key);
    }
  }

  @override
  Future<bool> resolve(HarnessApprovalDecision decision) async {
    final key = _key(decision.runId, decision.callId);
    final pending = _pending[key];
    if (pending?.request.isExpiredAt(clock.now) == true) {
      _pending.remove(key);
      if (!pending!.result.isCompleted) pending.result.complete(false);
      return false;
    }
    if (pending != null &&
        decision.bindingHash != null &&
        decision.bindingHash != pending.request.bindingHash) {
      return false;
    }
    _pending.remove(key);
    if (pending == null) {
      _resolvedBeforeRequest[key] = _ResolvedApproval(
        approved: decision.approved,
        bindingHash: decision.bindingHash,
      );
      return true;
    }
    if (!pending.result.isCompleted) {
      pending.result.complete(decision.approved);
    }
    return true;
  }

  @override
  Future<void> cancelRun(String runId) async {
    final entries = _pending.entries
        .where((entry) => entry.value.request.runId == runId)
        .toList();
    for (final entry in entries) {
      _pending.remove(entry.key);
      if (!entry.value.result.isCompleted) entry.value.result.complete(false);
    }
    _resolvedBeforeRequest.removeWhere(
      (key, value) => key.startsWith('$runId:'),
    );
  }

  @override
  List<HarnessApprovalRequest> pending({String? runId}) {
    return List.unmodifiable(
      _pending.values
          .map((entry) => entry.request)
          .where(
            (request) =>
                !request.isExpiredAt(clock.now) &&
                (runId == null || request.runId == runId),
          ),
    );
  }

  String _key(String runId, String callId) => '$runId:$callId';
}

final class _PendingApproval {
  final HarnessApprovalRequest request;
  final Completer<bool> result = Completer<bool>();

  _PendingApproval(this.request);
}

final class _ResolvedApproval {
  final bool approved;
  final String? bindingHash;

  const _ResolvedApproval({required this.approved, this.bindingHash});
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

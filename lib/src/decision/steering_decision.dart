import '../agent/agent_message.dart';
import '../context/decision_model_config.dart';
import 'decision_coordinator.dart';

/// Only the proposed instruction and its target cross the client boundary.
/// Model, permission, run state and history are resolved by the host.
final class SteeringDecisionRequest {
  final String threadId;
  final String runId;
  final String newMessage;
  final String? contextRevision;
  SteeringDecisionRequest({
    required this.threadId,
    required this.runId,
    required this.newMessage,
    this.contextRevision,
  }) {
    if (threadId.trim().isEmpty ||
        runId.trim().isEmpty ||
        newMessage.trim().isEmpty) {
      throw ArgumentError('threadId, runId and newMessage are required');
    }
    if (newMessage.length > 65536) {
      throw ArgumentError('Steering message is too large');
    }
  }
  Map<String, Object?> toJson() => {
    'threadId': threadId,
    'runId': runId,
    'newMessage': newMessage,
    if (contextRevision != null) 'contextRevision': contextRevision,
  };
  factory SteeringDecisionRequest.fromJson(Map<String, Object?> json) =>
      SteeringDecisionRequest(
        threadId: json['threadId'] as String? ?? '',
        runId: json['runId'] as String? ?? '',
        newMessage: json['newMessage'] as String? ?? '',
        contextRevision: json['contextRevision'] as String?,
      );
}

final class SteeringDecisionResponse {
  final String decision;
  final String reason;
  final int durationMs;
  final String? modelId;
  final double? confidence;
  final DecisionRecord? record;
  const SteeringDecisionResponse({
    required this.decision,
    required this.reason,
    this.durationMs = 0,
    this.modelId,
    this.confidence,
    this.record,
  });
  Map<String, Object?> toJson() => {
    'decision': decision,
    'reason': reason,
    'durationMs': durationMs,
    if (modelId != null) 'modelId': modelId,
    if (confidence != null) 'confidence': confidence,
    if (record != null) 'record': record!.toJson(),
  };
  factory SteeringDecisionResponse.fromJson(Map<String, Object?> json) {
    final decision = json['decision'];
    if (decision != 'steer' && decision != 'queue') {
      throw const FormatException('Invalid steering decision');
    }
    return SteeringDecisionResponse(
      decision: decision as String,
      reason: json['reason'] as String? ?? '',
      durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
      modelId: json['modelId'] as String?,
      confidence: (json['confidence'] as num?)?.toDouble(),
      record: json['record'] is Map
          ? DecisionRecord.fromJson(
              Map<String, Object?>.from(json['record'] as Map),
            )
          : null,
    );
  }
}

/// Engine-supplied facts. Client data cannot grant automatic steering or pick
/// a different decision model. Process entries contain observations, not rules.
final class SteeringRunContext {
  final String threadId;
  final String runId;
  final String contextRevision;
  final String status;
  final bool automaticSteeringAllowed;
  final DecisionModelConfig? decisionModel;
  final String originalRequest;
  final String currentRequest;
  final List<AgentMessage> messages;
  final List<Map<String, Object?>> process;
  final List<String> appliedSteers;
  final List<String> queuedMessages;
  const SteeringRunContext({
    required this.threadId,
    required this.runId,
    required this.contextRevision,
    required this.status,
    required this.automaticSteeringAllowed,
    required this.decisionModel,
    required this.originalRequest,
    required this.currentRequest,
    this.messages = const [],
    this.process = const [],
    this.appliedSteers = const [],
    this.queuedMessages = const [],
  });

  String? rejectionReason(SteeringDecisionRequest request) {
    if (request.threadId != threadId ||
        request.runId != runId ||
        (request.contextRevision != null &&
            request.contextRevision != contextRevision)) {
      return 'target_changed';
    }
    if (status != 'running') return 'not_running';
    if (!automaticSteeringAllowed) return 'review_mode';
    if (decisionModel == null) return 'model_unavailable';
    return null;
  }
}

/// Optional engine API used by HTTP and by embedding/headless callers.
abstract interface class SteeringDecisionProvider {
  Future<SteeringDecisionResponse> decideSteering(
    SteeringDecisionRequest request,
  );
}

abstract interface class SteeringDecider {
  Future<SteeringDecisionResponse> decide(
    SteeringDecisionRequest request,
    SteeringRunContext context,
  );
}

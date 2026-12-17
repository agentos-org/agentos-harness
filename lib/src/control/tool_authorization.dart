import 'package:opentool_dart/opentool_client.dart';

import '../context/decision_model_config.dart';
import '../tools/tool_catalog.dart';
import '../workspace/workspace.dart';

/// Outcome from the configured authorization classifier for one tool call.
enum ToolAuthorizationOutcome { allow, requireApproval, uncertain }

/// Recorded answer from a tool authorization classifier.
final class ToolAuthorizationResult {
  final ToolAuthorizationOutcome outcome;
  final String reason;
  final double? confidence;
  final String? modelId;
  final Map<String, Object?>? requestBody;
  final String? requestBodyRaw;
  final Map<String, Object?>? responseBody;

  const ToolAuthorizationResult({
    required this.outcome,
    required this.reason,
    this.confidence,
    this.modelId,
    this.requestBody,
    this.requestBodyRaw,
    this.responseBody,
  });
}

/// Classifies whether one specific tool call should wait for user approval.
abstract interface class ToolAuthorizationClassifier {
  Future<ToolAuthorizationResult> classify({
    required DecisionModelConfig decisionModel,
    required String instruction,
    required ToolDefinition tool,
    required FunctionCall functionCall,
    required WorkspaceExecutionContext? workspace,
  });
}

/// Optional richer boundary; existing host classifiers stay source compatible.
abstract interface class ContextualToolAuthorizationClassifier
    implements ToolAuthorizationClassifier {
  Future<ToolAuthorizationResult> classifyWithContext({
    required DecisionModelConfig decisionModel,
    required String instruction,
    required ToolDefinition tool,
    required FunctionCall functionCall,
    required WorkspaceExecutionContext? workspace,
    required Map<String, Object?> context,
  });
}

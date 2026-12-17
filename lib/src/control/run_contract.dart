import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../context/llm_config.dart';
import '../context/decision_model_config.dart';
import '../core/limits.dart';
import '../agent/model_selection.dart';
import '../planning/complexity.dart';
import '../skills/skill_coordinator.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_policy.dart';
import 'admission.dart';
import 'reliability.dart';

/// Action taken when a recovered Run's execution contract differs from the
/// contract bound before it was paused or the worker restarted.
enum RunContractDriftAction { ignore, report, fail }

final class RunContractDriftPolicy {
  final RunContractDriftAction onResume;

  const RunContractDriftPolicy({this.onResume = RunContractDriftAction.ignore});

  static const compatible = RunContractDriftPolicy();
  static const report = RunContractDriftPolicy(
    onResume: RunContractDriftAction.report,
  );
  static const fail = RunContractDriftPolicy(
    onResume: RunContractDriftAction.fail,
  );

  bool get enabled => onResume != RunContractDriftAction.ignore;

  Map<String, Object?> toJson() => <String, Object?>{'onResume': onResume.name};
}

/// Computes the stable, non-secret identity of the environment a Run is
/// allowed to resume against.
final class RunContractFingerprint {
  const RunContractFingerprint._();

  static String compute({
    required LLMConfig config,
    DecisionModelConfig? decisionModelConfig,
    required RunLimits effectiveLimits,
    required ToolPolicy toolPolicy,
    required ToolCatalogSnapshot toolCatalog,
    required HarnessReliabilityProfile reliabilityProfile,
    required AdmissionWaitPolicy admissionWaitPolicy,
    required String plannerIdentity,
    String? modelExecutorIdentity,
    String? toolRouterIdentity,
    String? toolSelectorIdentity,
    String? planExecutorIdentity,
    String? skillCoordinatorIdentity,
    String? estimatorIdentity,
    String? modelSelectorIdentity,
    Map<String, Object?>? retryPolicy,
    Map<String, Object?>? modelRetryPolicy,
    ModelRoutingPolicy? modelRoutingPolicy,
    SkillActivation? skillActivation,
    ComplexityDecision? complexityDecision,
  }) {
    final payload = <String, Object?>{
      'config': config.toRedactedMap(),
      'decisionModelConfig': decisionModelConfig?.toJson(),
      'effectiveLimits': effectiveLimits.toJson(),
      'toolPolicy': _toolPolicyToStableJson(toolPolicy),
      'toolCatalog': _catalogToStableJson(toolCatalog),
      'skillActivation': _skillActivationToStableJson(skillActivation),
      'complexityDecision': complexityDecision?.toJson(),
      'reliabilityProfile': reliabilityProfile.toJson(),
      'admissionWaitPolicy': admissionWaitPolicy.toJson(),
      'plannerIdentity': plannerIdentity,
      'modelExecutorIdentity': modelExecutorIdentity,
      'toolRouterIdentity': toolRouterIdentity,
      'toolSelectorIdentity': toolSelectorIdentity,
      'planExecutorIdentity': planExecutorIdentity,
      'skillCoordinatorIdentity': skillCoordinatorIdentity,
      'estimatorIdentity': estimatorIdentity,
      'modelSelectorIdentity': modelSelectorIdentity,
      'retryPolicy': retryPolicy,
      'modelRetryPolicy': modelRetryPolicy,
      'modelRoutingPolicy': modelRoutingPolicy?.toJson(),
    };
    return sha256
        .convert(utf8.encode(jsonEncode(_canonicalize(payload))))
        .toString();
  }

  static Map<String, Object?> _toolPolicyToStableJson(ToolPolicy policy) =>
      <String, Object?>{
        'allowedToolIds': _sortedSet(policy.allowedToolIds),
        'deniedToolIds': policy.deniedToolIds.toList()..sort(),
        'approvalMode': policy.approvalMode.wireName,
      };

  static List<String>? _sortedSet(Set<String>? values) {
    if (values == null) return null;
    return values.toList()..sort();
  }

  static List<Map<String, Object?>> _catalogToStableJson(
    ToolCatalogSnapshot snapshot,
  ) {
    final tools = snapshot.tools
        .map(
          (tool) => <String, Object?>{
            'toolId': tool.toolId,
            'functionName': tool.functionName,
            'remoteFunctionName': tool.remoteFunctionName,
            'description': tool.description,
            'inputSchema': tool.inputSchema,
            'tags': tool.tags.toList()..sort(),
            'available': tool.available,
            'sideEffect': tool.sideEffect,
            'riskLevel': tool.riskLevel.wireName,
          },
        )
        .toList();
    tools.sort((left, right) {
      final leftKey = '${left['toolId']}/${left['functionName']}';
      final rightKey = '${right['toolId']}/${right['functionName']}';
      return leftKey.compareTo(rightKey);
    });
    return tools;
  }

  static Map<String, Object?>? _skillActivationToStableJson(
    SkillActivation? activation,
  ) {
    if (activation == null) return null;
    final records = activation.records
        .map(
          (record) => <String, Object?>{
            'skillId': record.skillId,
            'version': record.version,
            'source': record.source,
            'contentHash': record.contentHash,
            'estimatedInstructionTokens': record.estimatedInstructionTokens,
            'loadedResourceIds': record.loadedResourceIds.toList()..sort(),
          },
        )
        .toList();
    records.sort(
      (left, right) => '${left['skillId']}/${left['version']}'.compareTo(
        '${right['skillId']}/${right['version']}',
      ),
    );
    final dependencies =
        activation.toolDependencies
            .map((dependency) => dependency.toJson())
            .toList()
          ..sort((left, right) {
            final leftKey =
                '${left['provider']}/${left['toolId']}/${left['versionConstraint']}';
            final rightKey =
                '${right['provider']}/${right['toolId']}/${right['versionConstraint']}';
            return leftKey.compareTo(rightKey);
          });
    return <String, Object?>{
      'selectedReferences': activation.selectedReferences
          .map((reference) => reference.toJson())
          .toList(),
      'records': records,
      'toolDependencies': dependencies,
      'estimatedInstructionTokens': activation.estimatedInstructionTokens,
    };
  }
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

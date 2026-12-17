import '../context/llm_config.dart';
import '../agent/model_capabilities.dart';
import '../skills/skill_coordinator.dart';
import '../skills/skill_definition.dart';
import '../skills/skill_policy.dart';
import 'plan.dart';
import 'status.dart';

final class RunConfigSnapshot {
  final LLMConfig config;
  final int version;
  final DateTime boundAt;

  RunConfigSnapshot({
    required this.config,
    required this.version,
    required this.boundAt,
  });
}

final class HarnessThread {
  final String threadId;
  final ThreadStatus status;
  final LLMConfig defaultLLMConfig;
  final int configVersion;
  final String? activeTurnId;

  HarnessThread({
    required this.threadId,
    required this.defaultLLMConfig,
    this.status = ThreadStatus.idle,
    this.configVersion = 1,
    this.activeTurnId,
  });
}

final class HarnessTurn {
  final String turnId;
  final String threadId;
  final String input;
  final TurnStatus status;
  final String? parentTurnId;
  final String? runId;
  final LLMConfig? llmConfigOverride;
  final int? boundConfigVersion;
  final SkillSelectionSpec skillSelection;
  final SkillPolicy skillPolicy;
  final HarnessPlan? plan;
  final DateTime createdAt;

  HarnessTurn({
    required this.turnId,
    required this.threadId,
    required this.input,
    required this.createdAt,
    this.status = TurnStatus.queued,
    this.parentTurnId,
    this.runId,
    this.llmConfigOverride,
    this.boundConfigVersion,
    this.skillSelection = const SkillSelectionSpec(),
    SkillPolicy? skillPolicy,
    this.plan,
  }) : skillPolicy = skillPolicy ?? SkillPolicy();
}

final class HarnessRun {
  final String runId;
  final String threadId;
  final String turnId;
  final RunStatus status;
  final RunConfigSnapshot? configSnapshot;
  final SkillActivation? skillActivation;
  final ModelCapabilities? modelCapabilities;
  final String? currentStepId;
  final DateTime createdAt;
  final DateTime? startedAt;
  final DateTime? completedAt;

  HarnessRun({
    required this.runId,
    required this.threadId,
    required this.turnId,
    required this.createdAt,
    this.status = RunStatus.created,
    this.configSnapshot,
    this.skillActivation,
    this.modelCapabilities,
    this.currentStepId,
    this.startedAt,
    this.completedAt,
  });
}

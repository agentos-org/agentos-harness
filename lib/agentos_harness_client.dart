/// Remote HTTP/SSE client for a hosted Harness.
///
/// This entrypoint exports the client API and the wire-facing core models
/// needed to construct requests and consume results. It does not export the
/// HTTP server, native model adapters, or OpenTool daemon adapters.
library;

export 'src/client/client.dart';
export 'src/api/harness_command.dart';
export 'src/api/harness_request.dart';
export 'src/api/harness_result.dart';
export 'src/agent/model_executor.dart' show AgentMessage, AgentMessageRole;
export 'src/agent/content_part.dart';
export 'src/agent/model_capabilities.dart';
export 'src/agent/model_selection.dart';
export 'src/context/llm_config.dart';
export 'src/core/limits.dart';
export 'src/core/plan.dart';
export 'src/events/harness_event_projection.dart' show HarnessEventDto;
export 'src/engine/harness_engine.dart' show HarnessOperationalSnapshot;
export 'src/observability/process_log.dart';
export 'src/observability/trace.dart';
export 'src/skills/skill_coordinator.dart'
    show SkillActivation, SkillActivationRecord;
export 'src/skills/skill_definition.dart';
export 'src/skills/skill_policy.dart';
export 'src/tools/tool_policy.dart';

export 'src/client/remote_thread.dart';
export 'src/context/decision_model_config.dart';
export 'src/core/status.dart';
export 'src/core/plan_output_contract.dart';
export 'src/workspace/workspace.dart';
export 'src/planning/complexity.dart';
export 'src/skills/skill_tool_dependency.dart';
export 'src/control/approval.dart' show HarnessApprovalRequest;
export 'src/control/tool_operation_preview.dart';

export 'src/decision/steering_decision.dart';
export 'src/decision/decision_coordinator.dart'
    show DecisionRecord, DecisionPurpose;

export 'src/control/verification.dart'
    show VerificationCheck, VerificationResult, VerificationStatus;

import 'package:agentos_harness/agentos_harness_native.dart';

/// Host-owned model backend dependencies injected into a Harness runtime.
///
/// The web host can build the default AgentOS, Codex, and DeepSeek backends,
/// while an embedding application can provide its own [ModelExecutor],
/// planning policy, and cleanup behavior without changing the Harness engine.
final class HarnessBackend {
  final String id;
  final ModelExecutor modelExecutor;
  final ToolSelector? toolSelector;
  final ToolAuthorizationClassifier? toolAuthorizationClassifier;
  final SteeringDecider? steeringDecider;
  final NoProgressPolicy Function(DecisionModelConfig?)?
  noProgressPolicyFactory;

  /// Called after the engine exists for adapters that delegate tool execution
  /// back through the engine's receipt and approval coordinator.
  final Future<void> Function(HarnessEngine engine)? onEngineCreated;

  /// Releases provider processes and other resources created by the host.
  final Future<void> Function()? dispose;

  const HarnessBackend({
    required this.id,
    required this.modelExecutor,
    this.toolSelector,
    this.toolAuthorizationClassifier,
    this.steeringDecider,
    this.noProgressPolicyFactory,
    this.onEngineCreated,
    this.dispose,
  });
}

/// Creates one host-owned backend for a Harness runtime.
typedef HarnessBackendFactory = Future<HarnessBackend> Function(String id);

String normalizeHarnessBackendId(String value) {
  final normalized = value.trim().toLowerCase();
  return switch (normalized) {
    'agentos' || 'dart' || 'openai' || 'openai-compatible' => 'agentos',
    'codex' => 'codex',
    'deepseek' => 'deepseek',
    _ => throw ArgumentError(
      'Unsupported Harness engine "$value". '
      'Expected agentos, codex, or deepseek.',
    ),
  };
}

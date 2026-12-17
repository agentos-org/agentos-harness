import '../agent/model_executor.dart';
import '../agent/model_receipts.dart';
import '../events/event_bus.dart';
import '../persistence/harness_persistence.dart';
import '../persistence/run_lease.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_router.dart';
import '../tools/tool_receipts.dart';
import '../core/limits.dart';

/// Reliability guarantees requested from the Harness at composition time.
///
/// [compatible] keeps the backwards-compatible optional adapter behavior.
/// [strict] is fail-closed: a run is not admitted unless every capability
/// needed for durable ownership and side-effect recovery is present.
final class HarnessReliabilityProfile {
  final bool requireAtomicPersistence;
  final bool requireRunLease;
  final bool requireRunLeaseVerification;
  final bool requireModelFencing;
  final bool requireModelReceiptStore;
  final bool requireToolReceiptStoreForSideEffects;
  final bool requireProviderIdempotencyForSideEffects;
  final bool requireProviderFencingForSideEffects;
  final bool strictRecovery;
  final bool requireModelInputTokenEstimator;

  const HarnessReliabilityProfile({
    this.requireAtomicPersistence = false,
    this.requireRunLease = false,
    this.requireRunLeaseVerification = false,
    this.requireModelFencing = false,
    this.requireModelReceiptStore = false,
    this.requireToolReceiptStoreForSideEffects = false,
    this.requireProviderIdempotencyForSideEffects = false,
    this.requireProviderFencingForSideEffects = false,
    this.strictRecovery = false,
    this.requireModelInputTokenEstimator = false,
  });

  static const compatible = HarnessReliabilityProfile();

  /// Fail-closed for hard cumulative model token budgets.
  static const strictCost = HarnessReliabilityProfile(
    requireModelInputTokenEstimator: true,
  );

  static const strict = HarnessReliabilityProfile(
    requireAtomicPersistence: true,
    requireRunLease: true,
    requireRunLeaseVerification: true,
    requireModelFencing: true,
    requireModelReceiptStore: true,
    requireToolReceiptStoreForSideEffects: true,
    requireProviderIdempotencyForSideEffects: true,
    requireProviderFencingForSideEffects: true,
    strictRecovery: true,
    requireModelInputTokenEstimator: true,
  );

  List<String> validateInfrastructure({
    required HarnessPersistence? persistence,
    required EventBus eventBus,
    required RunLeaseStore? runLeaseStore,
    required ModelExecutor modelExecutor,
    ModelCallReceiptStore? modelCallReceiptStore,
  }) {
    final errors = <String>[];
    if (requireAtomicPersistence &&
        (persistence is! AtomicHarnessPersistence ||
            eventBus is! AtomicEventBus)) {
      errors.add(
        'atomic event/checkpoint persistence requires '
        'AtomicHarnessPersistence and AtomicEventBus',
      );
    }
    if (requireRunLease && runLeaseStore == null) {
      errors.add('a RunLeaseStore is required');
    }
    if (requireRunLeaseVerification && runLeaseStore is! RunLeaseVerifier) {
      errors.add('RunLeaseVerifier is required');
    }
    if (requireModelFencing && modelExecutor is! FencedModelExecutor) {
      errors.add('FencedModelExecutor is required');
    }
    if (requireModelReceiptStore && modelCallReceiptStore == null) {
      errors.add('a ModelCallReceiptStore is required');
    }
    if (strictRecovery &&
        (persistence is! StrictRecoveryPersistence ||
            !(persistence as StrictRecoveryPersistence)
                .strictRecoveryEnabled)) {
      errors.add('strict recovery decoding is required');
    }
    return List.unmodifiable(errors);
  }

  /// Validates the optional hard cumulative input/total token budget.
  ///
  /// Provider tokenization remains an adapter concern, but a strict cost
  /// profile can require the Engine to receive an estimator before it admits
  /// a Run whose input can spend against a hard ceiling.
  List<String> validateModelBudget({
    required RunLimits limits,
    required ModelInputTokenEstimator? estimator,
  }) {
    if (!requireModelInputTokenEstimator ||
        (limits.maxTotalInputTokens <= 0 && limits.maxTotalTokens <= 0) ||
        estimator != null) {
      return const [];
    }
    return const [
      'a ModelInputTokenEstimator is required for hard input/total token '
          'budgets',
    ];
  }

  /// Validates the usage fields required to enforce cumulative budgets after a
  /// provider call has completed.
  ///
  /// A provider may legally omit usage in compatible mode. In a strict cost
  /// profile that would make a hard ceiling unverifiable, so the Engine fails
  /// closed instead of treating an unknown amount as zero.
  List<String> validateModelUsageCompleteness({
    required RunLimits limits,
    required ModelUsage usage,
  }) {
    if (!requireModelInputTokenEstimator) return const [];
    final errors = <String>[];
    if (limits.maxTotalInputTokens > 0 && usage.inputTokens == null) {
      errors.add(
        'inputTokens is required to enforce maxTotalInputTokens in strict cost mode',
      );
    }
    if (limits.maxTotalOutputTokens > 0 && usage.outputTokens == null) {
      errors.add(
        'outputTokens is required to enforce maxTotalOutputTokens in strict cost mode',
      );
    }
    if (limits.maxTotalTokens > 0 && usage.totalTokens == null) {
      errors.add(
        'totalTokens is required to enforce maxTotalTokens in strict cost mode',
      );
    }
    return List.unmodifiable(errors);
  }

  /// Stable, non-secret representation used by recovery contract binding.
  Map<String, Object?> toJson() => <String, Object?>{
    'requireAtomicPersistence': requireAtomicPersistence,
    'requireRunLease': requireRunLease,
    'requireRunLeaseVerification': requireRunLeaseVerification,
    'requireModelFencing': requireModelFencing,
    'requireModelReceiptStore': requireModelReceiptStore,
    'requireToolReceiptStoreForSideEffects':
        requireToolReceiptStoreForSideEffects,
    'requireProviderIdempotencyForSideEffects':
        requireProviderIdempotencyForSideEffects,
    'requireProviderFencingForSideEffects':
        requireProviderFencingForSideEffects,
    'strictRecovery': strictRecovery,
    'requireModelInputTokenEstimator': requireModelInputTokenEstimator,
  };

  List<String> validateTools({
    required ToolCatalogSnapshot catalog,
    required ToolRouter toolRouter,
    required ToolReceiptStore? toolReceiptStore,
  }) {
    final sideEffects = catalog.tools.any((tool) => tool.sideEffect);
    if (!sideEffects) return const [];
    final errors = <String>[];
    if (requireToolReceiptStoreForSideEffects && toolReceiptStore == null) {
      errors.add('side-effecting tools require a ToolReceiptStore');
    }
    if (requireProviderIdempotencyForSideEffects &&
        (toolRouter is! IdempotentToolRouter ||
            !(toolRouter as IdempotentToolRouter)
                .supportsProviderIdempotency)) {
      errors.add('side-effecting tools require provider idempotency support');
    }
    if (requireProviderFencingForSideEffects &&
        (toolRouter is! FencedToolRouter ||
            !(toolRouter as FencedToolRouter).supportsProviderFencing)) {
      errors.add('side-effecting tools require provider fencing support');
    }
    return List.unmodifiable(errors);
  }
}

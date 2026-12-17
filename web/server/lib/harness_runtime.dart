import 'dart:async';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness/agentos_harness_server.dart';

import 'harness_backend.dart';
import 'harness_storage.dart';
import 'skill_library.dart';

/// Engine IDs exposed by the WebUI runtime selector.
const supportedHarnessEngines = <String>['agentos', 'codex', 'deepseek'];

/// The desktop supervisor binds both values. Standalone servers keep the
/// existing opt-in behavior, and an explicit switch always takes precedence.
bool desktopDeliveryVerification(Map<String, String> environment) {
  final bundle = environment['AGENTOS_BUNDLE_ID'];
  return !environment.containsKey('HARNESS_COMPLETION_VERIFICATION_ENABLED') &&
      bundle != null &&
      bundle.isNotEmpty &&
      environment['HARNESS_WORKER_ID'] == 'agentos:$bundle';
}

/// Owns the currently serving Harness engine and performs blue/green runtime
/// switches. The HTTP server stays bound while the implementation behind it
/// is replaced.
final class HarnessRuntimeManager {
  final HarnessStorage storage;
  final ToolCatalog toolCatalog;
  final ToolRouter toolRouter;
  final Future<Set<String>> Function()? disabledToolIdsProvider;
  final HarnessBackendFactory backendFactory;
  final ModelCapabilityResolver? modelCapabilityResolver;
  final RemoteExecutionFence? remoteExecutionFence;
  final AgentOSCurrentAccountCapabilities? currentAccountCapabilities;
  final WorkspaceExecutionContextResolver? workspaceContextResolver;
  final AppWorkspaceExecutionContextResolver? appWorkspaceContextResolver;
  final AppDefaultWorkspaceContextResolver? appDefaultWorkspaceContextResolver;
  final Future<void> Function(WorkspaceExecutionContext, String, String)?
  onWorkspaceRunCompleted;
  final WorkspaceExecutionContext? defaultWorkspaceContext;
  final String workerId;
  final bool Function(String threadId)? ownsSharedThread;
  final LocalSkillLibrary? skillLibrary;
  final bool automaticSkillSelection;
  final ModelExecutor? skillRoutingModelExecutor;
  final ModelExecutor? skillDecisionModelExecutor;
  final bool automaticCompletionVerification;
  final bool verifyDeliverables;

  /// Receives one line per run / tool / model lifecycle event. The AgentOS
  /// host persists the sink output as the Harness server log.
  final HarnessProcessLogSink? processLogSink;

  _HarnessRuntimeInstance? _active;
  Future<Map<String, Object?>>? _switchFuture;
  bool _switching = false;

  HarnessRuntimeManager({
    required this.storage,
    required this.toolCatalog,
    required this.toolRouter,
    this.disabledToolIdsProvider,
    required this.backendFactory,
    this.modelCapabilityResolver,
    this.remoteExecutionFence,
    this.currentAccountCapabilities,
    this.workspaceContextResolver,
    this.appWorkspaceContextResolver,
    this.appDefaultWorkspaceContextResolver,
    this.onWorkspaceRunCompleted,
    this.defaultWorkspaceContext,
    required this.workerId,
    this.ownsSharedThread,
    this.skillLibrary,
    this.automaticSkillSelection = true,
    this.skillRoutingModelExecutor,
    this.skillDecisionModelExecutor,
    this.automaticCompletionVerification = false,
    this.verifyDeliverables = false,
    this.processLogSink,
  });

  HarnessEngine get engine {
    final active = _active;
    if (active == null) throw StateError('Harness runtime has not started');
    return active.engine;
  }

  String get activeEngine {
    final active = _active;
    if (active == null) throw StateError('Harness runtime has not started');
    return active.name;
  }

  ModelExecutor get activeModelExecutor {
    final active = _active;
    if (active == null) throw StateError('Harness runtime has not started');
    return active.backend.modelExecutor;
  }

  /// Starts the initial engine before the HTTP listener is exposed.
  Future<void> start(String requestedEngine) async {
    if (_active != null) {
      throw StateError('Harness runtime has already started');
    }
    final name = _normalizeEngine(requestedEngine);
    _active = await _build(name);
  }

  /// Returns only runtime metadata; credentials and process arguments never
  /// cross the HTTP boundary.
  Map<String, Object?> info() {
    final active = _active;
    return <String, Object?>{
      'status': _switching
          ? 'switching'
          : active == null
          ? 'starting'
          : 'ready',
      'engine': active?.name ?? 'agentos',
      'activeEngine': active?.name ?? 'agentos',
      'availableEngines': supportedHarnessEngines,
      'switching': _switching,
    };
  }

  /// Starts the requested engine completely before making it active. If the
  /// candidate cannot complete its provider handshake, the old engine remains
  /// untouched and the failure is returned as a normal JSON result.
  Future<Map<String, Object?>> switchEngine(String requestedEngine) {
    final target = _normalizeEngine(requestedEngine);
    final current = _active;
    if (current == null) {
      throw StateError('Harness runtime has not started');
    }
    if (current.name == target) {
      return Future<Map<String, Object?>>.value(<String, Object?>{
        'status': 'unchanged',
        'engine': current.name,
        'activeEngine': current.name,
        'requestedEngine': target,
      });
    }

    final inFlight = _switchFuture;
    if (inFlight != null) return inFlight;

    final operation = _switchTo(target, current);
    _switchFuture = operation;
    unawaited(
      operation.whenComplete(() {
        if (identical(_switchFuture, operation)) _switchFuture = null;
      }),
    );
    return operation;
  }

  Future<void> close() async {
    final inFlight = _switchFuture;
    if (inFlight != null) await inFlight;
    final active = _active;
    _active = null;
    if (active != null) await active.close();
  }

  Future<Map<String, Object?>> _switchTo(
    String target,
    _HarnessRuntimeInstance previous,
  ) async {
    _switching = true;
    _HarnessRuntimeInstance? candidate;
    try {
      candidate = await _build(target);
      _active = candidate;

      // Cutover is already complete. A provider shutdown error must not make
      // the UI believe the candidate failed and close the new engine again.
      try {
        await previous.close();
      } catch (_) {
        // The new engine owns the HTTP boundary now; old-process cleanup is
        // best effort after a successful cutover.
      }
      return <String, Object?>{
        'status': 'switched',
        'engine': target,
        'activeEngine': target,
        'previousEngine': previous.name,
      };
    } catch (error) {
      if (candidate != null && !identical(_active, candidate)) {
        await candidate.close();
      }
      return <String, Object?>{
        'status': 'failed',
        'engine': previous.name,
        'activeEngine': previous.name,
        'requestedEngine': target,
        'message': error.toString(),
      };
    } finally {
      _switching = false;
    }
  }

  Future<_HarnessRuntimeInstance> _build(String name) async {
    final backend = await backendFactory(name);
    InMemoryHarnessEngine? engine;
    try {
      if (backend.id != name) {
        throw StateError(
          'Harness backend factory returned "${backend.id}" for "$name"',
        );
      }

      final modelExecutor = backend.modelExecutor;
      ModelExecutor gate(ModelExecutor modelExecutor) =>
          remoteExecutionFence == null
          ? modelExecutor
          : RemoteFencedModelExecutor(
              RemoteAwareModelExecutor(
                modelExecutor,
                currentAccountCapabilities == null
                    ? null
                    : AgentOSCurrentAccountModelExecutor(
                        currentAccountCapabilities!,
                        remoteExecutionFence!.access,
                      ),
                remoteExecutionFence!.access,
              ),
              remoteExecutionFence!,
            );
      final gatedModelExecutor = gate(modelExecutor);
      skillLibrary?.toolCatalog = toolCatalog;
      skillLibrary?.disabledToolIdsProvider = disabledToolIdsProvider;
      final skillTools = skillLibrary?.tools(() => engine!);
      final effectiveCatalog = skillTools == null
          ? toolCatalog
          : CompositeToolCatalog([toolCatalog, skillTools]);
      final effectiveRouter = skillTools == null
          ? toolRouter
          : CompositeToolRouter(
              routersByToolId: {'harness.skills': skillTools},
              fallback: toolRouter,
            );
      final persistence = storage.persistence;
      engine = await InMemoryHarnessEngine.restoreFrom(
        persistence: persistence,
        ownsSharedThread: ownsSharedThread,
        threadCatalog: persistence is HarnessThreadCatalog
            ? persistence as HarnessThreadCatalog
            : null,
        contextArtifactStore: storage.contextArtifactStore,
        commandQueue: storage.commandQueue,
        toolReceiptStore: storage.toolReceiptStore,
        modelCallReceiptStore: storage.modelCallReceiptStore,
        runLeaseStore: storage.runLeaseStore,
        workerId: workerId,
        modelExecutor: gatedModelExecutor,
        toolCatalog: effectiveCatalog,
        skillCoordinator: skillLibrary,
        automaticSkillSelection:
            skillLibrary != null && automaticSkillSelection,
        skillDecisionModelExecutor:
            name != 'agentos' || skillDecisionModelExecutor == null
            ? null
            : remoteExecutionFence == null
            ? skillDecisionModelExecutor
            : RemoteFencedModelExecutor(
                skillDecisionModelExecutor!,
                remoteExecutionFence!,
              ),
        contextualSkillRouting: skillLibrary != null,
        skillRoutingModelExecutor: skillRoutingModelExecutor == null
            ? null
            : gate(_BoundSkillRoutingExecutor(skillRoutingModelExecutor!)),
        toolRouter: remoteExecutionFence == null
            ? effectiveRouter
            : RemoteFencedToolRouter(effectiveRouter, remoteExecutionFence!),
        disabledToolIdsProvider: _readDisabledToolPreferenceIds,
        modelCapabilityResolver: modelCapabilityResolver,
        toolSelector: backend.toolSelector,
        automaticSteeringEnabled: name == 'agentos',
        completionVerificationEnabled:
            name == 'agentos' && automaticCompletionVerification,
        verifyDeliverables: name == 'agentos' && verifyDeliverables,
        steeringDecider: backend.steeringDecider,
        noProgressPolicyFactory: backend.noProgressPolicyFactory,
        toolAuthorizationClassifier: backend.toolAuthorizationClassifier,
        workspaceContextResolver: workspaceContextResolver,
        appWorkspaceContextResolver: appWorkspaceContextResolver,
        appDefaultWorkspaceContextResolver: appDefaultWorkspaceContextResolver,
        onWorkspaceRunCompleted: onWorkspaceRunCompleted,
        defaultWorkspaceContext: defaultWorkspaceContext,
        processLogSink: processLogSink,
      );
      await backend.onEngineCreated?.call(engine);
      return _HarnessRuntimeInstance(
        name: backend.id,
        engine: engine,
        backend: backend,
      );
    } catch (_) {
      try {
        await engine?.dispose();
      } catch (_) {
        // Preserve the build error; cleanup is best effort during rollback.
      }
      try {
        await backend.dispose?.call();
      } catch (_) {
        // Preserve the build error; cleanup is best effort during rollback.
      }
      rethrow;
    }
  }

  Future<Set<String>> _readDisabledToolPreferenceIds() async {
    final stored = await disabledToolIdsProvider?.call() ?? const <String>{};
    if (stored.isEmpty) return stored;
    final catalog = await toolCatalog.snapshot();
    return <String>{
      ...stored,
      for (final tool in catalog.tools)
        if (stored.contains(tool.toolId)) tool.preferenceId ?? tool.toolId,
    };
  }
}

final class _HarnessRuntimeInstance {
  final String name;
  final InMemoryHarnessEngine engine;
  final HarnessBackend backend;

  _HarnessRuntimeInstance({
    required this.name,
    required this.engine,
    required this.backend,
  });

  Future<void> close() async {
    try {
      await engine.dispose();
    } finally {
      await backend.dispose?.call();
    }
  }
}

String _normalizeEngine(String value) {
  return normalizeHarnessBackendId(value);
}

/// Native providers may have private process configuration instead of an HTTP
/// endpoint. In that case use contextual fallback rather than another service.
final class _BoundSkillRoutingExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final ModelExecutor delegate;
  _BoundSkillRoutingExecutor(this.delegate);
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) {
    if (request.llmConfig.baseUrl.trim().isEmpty) {
      throw StateError(
        'Semantic skill routing requires the selected model HTTP endpoint',
      );
    }
    return delegate.complete(request, events: events);
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    if (delegate is CancellableModelExecutor)
      await (delegate as CancellableModelExecutor).cancel(request);
  }
}

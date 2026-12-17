import 'dart:async';

import 'package:opentool_dart/opentool_client.dart';

import 'tool_catalog.dart';
import 'tool_runtime.dart';
import '../workspace/workspace.dart';
import '../control/execution_control.dart';

/// Cooperative cancellation. Cancellation does not prove a remote side effect
/// was rolled back; the execution receipt remains authoritative.
final class ToolCancellationToken {
  final Completer<void> _cancelled = Completer<void>();
  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;
  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }

  void throwIfCancelled() {
    if (isCancelled) throw const ExecutionCancelled();
  }
}

/// Provider-reported facts about an in-flight operation, not inferred progress.
final class ToolProgress {
  final String? message;
  final num? completed;
  final num? total;
  final String? event;
  final Map<String, Object?> data;

  const ToolProgress({
    this.message,
    this.completed,
    this.total,
    this.event,
    this.data = const {},
  });

  Map<String, Object?> toJson() => {
    if (message != null) 'message': message,
    if (completed != null) 'completed': completed,
    if (total != null) 'total': total,
    if (event != null) 'event': event,
    if (data.isNotEmpty) 'data': data,
  };
}

typedef ToolProgressHandler = FutureOr<void> Function(ToolProgress progress);

abstract interface class ToolRouter {
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall);
}

/// Optional execution context carrying a stable idempotency key to the host
/// or remote tool adapter. Legacy routers can continue implementing only
/// [ToolRouter]; reliable adapters should implement this boundary as well.
final class ToolExecutionContext {
  final String idempotencyKey;
  final String callId;
  final String? threadId;
  final String? turnId;
  final String? runId;

  /// Fencing token for the active Run owner, if lease coordination is used.
  final String? runLeaseId;
  final String? stepId;
  final bool sideEffect;
  final WorkspaceExecutionContext? workspaceContext;
  final int workspaceBindingVersion;

  /// Host-only synchronous check immediately before provider dispatch.
  final void Function()? validateAuthorization;
  final String? userWorkspaceInput;
  final FunctionCall? approvedWorkspaceCall;

  /// Effective call shown to the authorization policy for a workspace tool.
  final FunctionCall? preparedWorkspaceCall;
  final DateTime? deadline;
  final ToolCancellationToken? cancellation;
  final ToolProgressHandler? onProgress;

  const ToolExecutionContext({
    required this.idempotencyKey,
    required this.callId,
    this.threadId,
    this.turnId,
    this.runId,
    this.runLeaseId,
    this.stepId,
    this.sideEffect = false,
    this.workspaceContext,
    this.workspaceBindingVersion = 0,
    this.validateAuthorization,
    this.userWorkspaceInput,
    this.approvedWorkspaceCall,
    this.preparedWorkspaceCall,
    this.deadline,
    this.cancellation,
    this.onProgress,
  });

  Future<void> reportProgress(ToolProgress progress) async {
    if (cancellation?.isCancelled == true) return;
    await onProgress?.call(progress);
  }

  /// Retains authorization and idempotency facts while attaching call lifetime.
  ToolExecutionContext withExecution({
    DateTime? deadline,
    ToolCancellationToken? cancellation,
    ToolProgressHandler? onProgress,
  }) => ToolExecutionContext(
    idempotencyKey: idempotencyKey,
    callId: callId,
    threadId: threadId,
    turnId: turnId,
    runId: runId,
    runLeaseId: runLeaseId,
    stepId: stepId,
    sideEffect: sideEffect,
    workspaceContext: workspaceContext,
    workspaceBindingVersion: workspaceBindingVersion,
    validateAuthorization: validateAuthorization,
    userWorkspaceInput: userWorkspaceInput,
    approvedWorkspaceCall: approvedWorkspaceCall,
    preparedWorkspaceCall: preparedWorkspaceCall,
    deadline: deadline ?? this.deadline,
    cancellation: cancellation ?? this.cancellation,
    onProgress: onProgress ?? this.onProgress,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'idempotencyKey': idempotencyKey,
    'callId': callId,
    'threadId': threadId,
    'turnId': turnId,
    'runId': runId,
    'runLeaseId': runLeaseId,
    'stepId': stepId,
    'sideEffect': sideEffect,
    'workspaceContext': workspaceContext?.toJson(),
    'workspaceBindingVersion': workspaceBindingVersion,
    if (deadline != null) 'deadline': deadline!.toUtc().toIso8601String(),
  };
}

/// Optional richer router boundary. It lets the Harness pass an idempotency
/// key without breaking existing [ToolRouter] implementations.
abstract interface class ContextualToolRouter {
  Future<ToolReturn> executeWithContext(
    ToolRoute route,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  });
}

/// Optional ToolRuntime boundary for execution context, including deadline,
/// cancellation, progress and workspace policy. It is called even when there
/// is no workspace; providers must tolerate a null workspaceContext.
abstract interface class WorkspaceAwareToolRuntime {
  Future<ToolReturn> callWithExecutionContext(
    String toolId,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  });
}

/// A canonical call for authorization. A null override keeps the usual
/// approval mode and classifier.
typedef WorkspaceFileAccess = ({FunctionCall call, bool? requiresApproval});

/// Resolves recognized workspace operations before authorization.
abstract interface class WorkspaceToolApproval {
  Future<WorkspaceFileAccess?> workspaceApproval(
    ToolRoute route,
    FunctionCall call,
    ToolExecutionContext context,
  );
}

abstract interface class WorkspaceToolApprovalRuntime {
  Future<WorkspaceFileAccess?> workspaceApprovalFor(
    String toolId,
    FunctionCall call,
    ToolExecutionContext context,
  );
}

/// Optional declaration that the downstream tool provider enforces the Run
/// lease fencing token. The Harness can pass the token through a contextual
/// router, but only the provider/host can reject a stale worker at the edge.
abstract interface class FencedToolRouter {
  bool get supportsProviderFencing;
}

/// Optional declaration that the downstream provider actually consumes the
/// Harness idempotency key. The Harness receipt fence still protects retries
/// locally, but provider-level idempotency is required for an exactly-once
/// claim across a worker crash while a request is in flight.
abstract interface class IdempotentToolRouter {
  bool get supportsProviderIdempotency;
}

/// Optional compensation boundary. Compensation is explicit and host-owned;
/// the Harness never guesses how to undo a remote side effect.
abstract interface class CompensatableToolRouter {
  Future<void> compensate(
    ToolRoute route,
    FunctionCall functionCall, {
    required String idempotencyKey,
    required String compensationKey,
  });
}

/// Optional cancellation boundary. OpenTool daemon versions that do not
/// expose per-call cancellation simply omit this capability.
abstract interface class CancellableToolRouter {
  Future<void> cancel(ToolRoute route, FunctionCall functionCall);
}

/// Bridges the model-facing route name to the OpenTool runtime's tool ID and
/// remote function name.
final class RuntimeToolRouter
    implements
        ToolRouter,
        ContextualToolRouter,
        IdempotentToolRouter,
        FencedToolRouter,
        CompensatableToolRouter,
        CancellableToolRouter,
        WorkspaceToolApproval {
  final ToolRuntime runtime;

  const RuntimeToolRouter(this.runtime);

  @override
  Future<WorkspaceFileAccess?> workspaceApproval(
    ToolRoute route,
    FunctionCall call,
    ToolExecutionContext context,
  ) async {
    final provider = runtime;
    if (provider is! WorkspaceToolApprovalRuntime) return null;
    final canonical = await (provider as WorkspaceToolApprovalRuntime)
        .workspaceApprovalFor(
          route.toolId,
          FunctionCall(
            id: call.id,
            name: route.targetFunctionName,
            arguments: call.arguments,
          ),
          context,
        );
    return canonical == null
        ? null
        : (
            call: FunctionCall(
              id: canonical.call.id,
              name: call.name,
              arguments: canonical.call.arguments,
            ),
            requiresApproval: canonical.requiresApproval,
          );
  }

  @override
  bool get supportsProviderIdempotency => runtime is IdempotentToolRuntime;

  @override
  bool get supportsProviderFencing => runtime is FencedToolRuntime;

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
  }) {
    final routedCall = FunctionCall(
      id: functionCall.id,
      name: route.targetFunctionName,
      arguments: functionCall.arguments,
    );
    final workspaceAware = runtime;
    if (workspaceAware is WorkspaceAwareToolRuntime) {
      return (workspaceAware as WorkspaceAwareToolRuntime)
          .callWithExecutionContext(route.toolId, routedCall, context: context);
    }
    final fenced = runtime;
    if (context.runLeaseId != null && fenced is FencedToolRuntime) {
      return (fenced as FencedToolRuntime).callFenced(
        route.toolId,
        routedCall,
        idempotencyKey: context.idempotencyKey,
        runLeaseId: context.runLeaseId!,
      );
    }
    final idempotent = runtime;
    if (idempotent is IdempotentToolRuntime) {
      return (idempotent as IdempotentToolRuntime).callIdempotent(
        route.toolId,
        routedCall,
        idempotencyKey: context.idempotencyKey,
      );
    }
    return runtime.call(route.toolId, routedCall);
  }

  @override
  Future<void> cancel(ToolRoute route, FunctionCall functionCall) {
    final cancellable = runtime;
    if (cancellable is CancellableToolRuntime) {
      return (cancellable as CancellableToolRuntime).cancel(
        route.toolId,
        functionCall.id,
      );
    }
    return Future<void>.value();
  }

  @override
  Future<void> compensate(
    ToolRoute route,
    FunctionCall functionCall, {
    required String idempotencyKey,
    required String compensationKey,
  }) {
    final compensatable = runtime;
    if (compensatable is CompensatableToolRuntime) {
      return (compensatable as CompensatableToolRuntime).compensate(
        route.toolId,
        FunctionCall(
          id: functionCall.id,
          name: route.targetFunctionName,
          arguments: functionCall.arguments,
        ),
        idempotencyKey: idempotencyKey,
        compensationKey: compensationKey,
      );
    }
    return Future<void>.error(
      StateError('The configured ToolRuntime does not support compensation'),
    );
  }
}

/// Routes each tool ID to the provider selected by the host.
///
/// A fallback router is useful for a shared provider such as ToolKit, while
/// explicit entries route App-owned tools to their local callback provider.
final class CompositeToolRouter
    implements
        ToolRouter,
        ContextualToolRouter,
        FencedToolRouter,
        IdempotentToolRouter,
        CancellableToolRouter,
        CompensatableToolRouter {
  final Map<String, ToolRouter> routersByToolId;
  final ToolRouter? fallback;

  CompositeToolRouter({
    Map<String, ToolRouter> routersByToolId = const {},
    this.fallback,
  }) : routersByToolId = Map.unmodifiable(routersByToolId) {
    if (this.routersByToolId.isEmpty && fallback == null) {
      throw ArgumentError(
        'At least one tool router or a fallback router is required',
      );
    }
  }

  @override
  bool get supportsProviderFencing => _allRoutersSupport(
    (router) =>
        router is FencedToolRouter &&
        (router as FencedToolRouter).supportsProviderFencing,
  );

  @override
  bool get supportsProviderIdempotency => _allRoutersSupport(
    (router) =>
        router is IdempotentToolRouter &&
        (router as IdempotentToolRouter).supportsProviderIdempotency,
  );

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) {
    return _routerFor(route.toolId).execute(route, functionCall);
  }

  @override
  Future<ToolReturn> executeWithContext(
    ToolRoute route,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  }) {
    final router = _routerFor(route.toolId);
    if (router is ContextualToolRouter) {
      return (router as ContextualToolRouter).executeWithContext(
        route,
        functionCall,
        context: context,
      );
    }
    return router.execute(route, functionCall);
  }

  @override
  Future<void> cancel(ToolRoute route, FunctionCall functionCall) {
    final router = _routerFor(route.toolId);
    if (router is CancellableToolRouter) {
      return (router as CancellableToolRouter).cancel(route, functionCall);
    }
    return Future<void>.value();
  }

  @override
  Future<void> compensate(
    ToolRoute route,
    FunctionCall functionCall, {
    required String idempotencyKey,
    required String compensationKey,
  }) {
    final router = _routerFor(route.toolId);
    if (router is CompensatableToolRouter) {
      return (router as CompensatableToolRouter).compensate(
        route,
        functionCall,
        idempotencyKey: idempotencyKey,
        compensationKey: compensationKey,
      );
    }
    return Future<void>.error(
      StateError(
        'The configured tool router does not support compensation for "${route.toolId}"',
      ),
    );
  }

  ToolRouter _routerFor(String toolId) {
    final router = routersByToolId[toolId] ?? fallback;
    if (router == null) {
      throw StateError('No tool router is registered for "$toolId"');
    }
    return router;
  }

  bool _allRoutersSupport(bool Function(ToolRouter router) supports) {
    final routers = <ToolRouter>{
      ...routersByToolId.values,
      if (fallback != null) fallback!,
    };
    return routers.isNotEmpty && routers.every(supports);
  }
}

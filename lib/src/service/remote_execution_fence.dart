import 'dart:async';

import 'package:opentool_dart/opentool_client.dart';

import '../agent/model_executor.dart';
import '../control/execution_control.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_router.dart';
import 'remote_harness_access.dart';

/// Fences a remote Run against the account generation that admitted it.
/// Unbound local Runs retain their existing execution behavior.
final class RemoteExecutionFence {
  final RemoteHarnessAccess access;

  const RemoteExecutionFence(this.access);

  Future<T> protect<T>(
    String? runId,
    Future<T> Function(void Function() assertCurrent) operation, {
    Future<void> Function()? cancel,
  }) async {
    final generation = access.runGeneration(runId);
    if (generation == null) return operation(() {});

    void check() {
      if (!access.isCurrentGeneration(generation)) {
        throw const ExecutionPaused();
      }
    }

    final changed = Completer<T>();
    final subscription = access.accountChanges.listen((_) {
      if (access.isCurrentGeneration(generation) || changed.isCompleted) {
        return;
      }
      if (cancel != null) {
        unawaited(Future<void>.sync(cancel).catchError((Object _) {}));
      }
      changed.completeError(const ExecutionPaused());
    });
    try {
      final guarded = Future<T>.sync(() {
        check();
        return operation(check);
      });
      final result = await Future.any<T>([guarded, changed.future]);
      check();
      return result;
    } finally {
      await subscription.cancel();
    }
  }
}

final class RemoteFencedModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final ModelExecutor delegate;
  final RemoteExecutionFence fence;

  const RemoteFencedModelExecutor(this.delegate, this.fence);

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) => fence.protect(
    request.runId,
    (check) => delegate.complete(
      request,
      events: (event) {
        check();
        return events(event);
      },
    ),
    cancel: () => cancel(request),
  );

  @override
  Future<void> cancel(ModelRequest request) async {
    final cancellable = delegate;
    if (cancellable is CancellableModelExecutor) {
      await (cancellable as CancellableModelExecutor).cancel(request);
    }
  }
}

final class RemoteFencedToolRouter
    implements
        ToolRouter,
        ContextualToolRouter,
        CancellableToolRouter,
        FencedToolRouter,
        IdempotentToolRouter,
        WorkspaceToolApproval {
  final ToolRouter delegate;
  final RemoteExecutionFence fence;

  const RemoteFencedToolRouter(this.delegate, this.fence);

  @override
  Future<WorkspaceFileAccess?> workspaceApproval(
    ToolRoute route,
    FunctionCall call,
    ToolExecutionContext context,
  ) async {
    final router = delegate;
    if (router is WorkspaceToolApproval) {
      return (router as WorkspaceToolApproval).workspaceApproval(
        route,
        call,
        context,
      );
    }
    return null;
  }

  @override
  bool get supportsProviderFencing =>
      delegate is FencedToolRouter &&
      (delegate as FencedToolRouter).supportsProviderFencing;

  @override
  bool get supportsProviderIdempotency =>
      delegate is IdempotentToolRouter &&
      (delegate as IdempotentToolRouter).supportsProviderIdempotency;

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) =>
      delegate.execute(route, functionCall);

  @override
  Future<ToolReturn> executeWithContext(
    ToolRoute route,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  }) => fence.protect(context.runId, (check) async {
    check();
    final contextual = delegate;
    final result = contextual is ContextualToolRouter
        ? await (contextual as ContextualToolRouter).executeWithContext(
            route,
            functionCall,
            context: context,
          )
        : await delegate.execute(route, functionCall);
    check();
    return result;
  }, cancel: () => cancel(route, functionCall));

  @override
  Future<void> cancel(ToolRoute route, FunctionCall functionCall) async {
    final cancellable = delegate;
    if (cancellable is CancellableToolRouter) {
      await (cancellable as CancellableToolRouter).cancel(route, functionCall);
    }
  }
}

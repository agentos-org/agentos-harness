import 'dart:async';

import 'package:opentool_dart/opentool_client.dart';

typedef ToolStreamEventHandler = FutureOr<void> Function(
  String event,
  ToolReturn toolReturn,
);

/// OpenTool execution boundary used by AgentLoop and ToolRouter.
///
/// The production implementation is backed by `opentool_daemon` through the
/// adapter in `opentool_daemon_adapters.dart`.
abstract interface class ToolRuntime {
  Future<ToolReturn> call(String toolId, FunctionCall functionCall);

  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  );
}

/// Optional cancellation hook for runtimes that can abort an in-flight call.
abstract interface class CancellableToolRuntime {
  Future<void> cancel(String toolId, String callId);
}

/// Optional runtime capability for propagating Harness idempotency keys to a
/// daemon or host-side operation registry.
abstract interface class IdempotentToolRuntime {
  Future<ToolReturn> callIdempotent(
    String toolId,
    FunctionCall functionCall, {
    required String idempotencyKey,
  });
}

/// Optional provider boundary that enforces the active Run lease token before
/// accepting a call. It is separate from [IdempotentToolRuntime] because a
/// provider may deduplicate requests without fencing stale workers.
abstract interface class FencedToolRuntime {
  Future<ToolReturn> callFenced(
    String toolId,
    FunctionCall functionCall, {
    required String idempotencyKey,
    required String runLeaseId,
  });
}

/// Optional runtime capability for an explicit, domain-defined compensation
/// operation. It is intentionally not part of [ToolRuntime]'s mandatory
/// contract because many read-only tools have nothing to compensate.
abstract interface class CompensatableToolRuntime {
  Future<void> compensate(
    String toolId,
    FunctionCall functionCall, {
    required String idempotencyKey,
    required String compensationKey,
  });
}

import 'dart:async';

import 'package:opentool_dart/opentool_client.dart';

import 'tool_catalog.dart';
import 'tool_router.dart';

/// Context supplied to an App-owned tool callback.
final class CallbackToolCall {
  final ToolDefinition tool;
  final FunctionCall functionCall;
  final ToolExecutionContext execution;

  const CallbackToolCall({
    required this.tool,
    required this.functionCall,
    required this.execution,
  });
}

/// Returns the JSON object that should be exposed to the model as tool output.
typedef CallbackToolHandler = FutureOr<Map<String, Object?>> Function(
  CallbackToolCall call,
);

/// One model-visible tool and its App-owned implementation.
final class CallbackTool {
  final ToolDefinition definition;
  final CallbackToolHandler handler;

  const CallbackTool({required this.definition, required this.handler});
}

/// In-process tool catalog and executor for callbacks owned by an App.
///
/// Construct one provider per runtime and keep its definitions stable while
/// Runs are active. The host can combine it with platform catalogs and
/// routers through [CompositeToolCatalog] and [CompositeToolRouter].
final class CallbackToolProvider
    implements
        ToolCatalog,
        ToolRouter,
        ContextualToolRouter,
        CancellableToolRouter,
        FencedToolRouter,
        IdempotentToolRouter {
  final List<CallbackTool> _tools;
  final Map<String, CallbackTool> _handlers;
  final DateTime createdAt;
  final bool _supportsProviderIdempotency;
  final Map<String, Set<ToolCancellationToken>> _active = {};

  factory CallbackToolProvider(
    Iterable<CallbackTool> tools, {
    bool supportsProviderIdempotency = false,
    DateTime? createdAt,
  }) {
    // Materialize once so one-shot iterables work for both the catalog and
    // handler index.
    final definitions = List<CallbackTool>.unmodifiable(tools);
    return CallbackToolProvider._(
      definitions,
      _indexHandlers(definitions),
      createdAt ?? DateTime.now().toUtc(),
      supportsProviderIdempotency,
    );
  }

  CallbackToolProvider._(
    this._tools,
    this._handlers,
    this.createdAt,
    this._supportsProviderIdempotency,
  );

  static Map<String, CallbackTool> _indexHandlers(
    Iterable<CallbackTool> tools,
  ) {
    final handlers = <String, CallbackTool>{};
    final functionNames = <String>{};
    for (final tool in tools) {
      final definition = tool.definition;
      if (!functionNames.add(definition.functionName)) {
        throw ArgumentError(
          'Duplicate model function name "${definition.functionName}"',
        );
      }
      final key = _handlerKey(definition.toolId, definition.targetFunctionName);
      if (handlers.containsKey(key)) {
        throw ArgumentError(
          'Duplicate callback for "${definition.toolId}/${definition.targetFunctionName}"',
        );
      }
      handlers[key] = tool;
    }
    return Map.unmodifiable(handlers);
  }

  @override
  bool get supportsProviderFencing => false;

  @override
  bool get supportsProviderIdempotency => _supportsProviderIdempotency;

  @override
  Future<void> refresh() async {}

  @override
  Future<ToolCatalogSnapshot> snapshot() async => ToolCatalogSnapshot(
    tools: _tools.map((tool) => tool.definition).toList(growable: false),
    createdAt: createdAt,
  );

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
  }) async {
    final callback =
        _handlers[_handlerKey(route.toolId, route.targetFunctionName)];
    if (callback == null) {
      throw StateError(
        'No callback is registered for "${route.toolId}/${route.targetFunctionName}"',
      );
    }
    final cancellation = context.cancellation ?? ToolCancellationToken();
    cancellation.throwIfCancelled();
    context.validateAuthorization?.call();
    final key = _handlerKey(route.toolId, functionCall.id);
    (_active[key] ??= {}).add(cancellation);
    try {
      final result = await callback.handler(
        CallbackToolCall(
          tool: callback.definition,
          functionCall: functionCall,
          execution: context.withExecution(cancellation: cancellation),
        ),
      );
      cancellation.throwIfCancelled();
      return ToolReturn(id: functionCall.id, result: result);
    } finally {
      _active[key]?.remove(cancellation);
      if (_active[key]?.isEmpty == true) _active.remove(key);
    }
  }

  @override
  Future<void> cancel(ToolRoute route, FunctionCall functionCall) async {
    for (final token
        in _active[_handlerKey(route.toolId, functionCall.id)] ??
            const <ToolCancellationToken>{}) {
      token.cancel();
    }
  }
}

String _handlerKey(String toolId, String functionName) =>
    '$toolId\u0000$functionName';

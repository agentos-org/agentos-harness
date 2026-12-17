import 'tool_result.dart';

import 'dart:async';

import 'package:opentool_dart/opentool_client.dart';
import 'package:opentool_daemon/opentool_daemon_client.dart';

import 'tool_catalog.dart';
import 'tool_function_naming.dart';
import 'tool_policy.dart';
import 'tool_runtime.dart';
import 'opentool_schema_exporter.dart';

/// The small part of the daemon client needed by Harness. Keeping this
/// boundary separate makes catalog/runtime behavior testable without a live
/// daemon and avoids coupling AgentLoop to daemon management APIs.
abstract interface class OpenToolDaemonToolApi {
  Future<List<ToolDto>> listTools({required bool includeUnavailable});

  Future<OpenTool?> loadTool(String toolId);

  Future<ToolReturn> callTool(String toolId, FunctionCall functionCall);

  Future<void> streamCallTool(
    String toolId,
    FunctionCall functionCall, {
    required void Function(String event, ToolReturn toolReturn) onEvent,
    void Function(Object error, StackTrace stackTrace)? onError,
  });
}

/// Production adapter over `opentool_daemon`'s HTTP client.
final class DaemonClientToolApi implements OpenToolDaemonToolApi {
  final DaemonClient client;

  const DaemonClientToolApi(this.client);

  @override
  Future<List<ToolDto>> listTools({required bool includeUnavailable}) {
    return client.listTool(includeUnavailable ? '1' : '0');
  }

  @override
  Future<OpenTool?> loadTool(String toolId) => client.loadTool(toolId);

  @override
  Future<ToolReturn> callTool(String toolId, FunctionCall functionCall) =>
      client.callTool(toolId, functionCall);

  @override
  Future<void> streamCallTool(
    String toolId,
    FunctionCall functionCall, {
    required void Function(String event, ToolReturn toolReturn) onEvent,
    void Function(Object error, StackTrace stackTrace)? onError,
  }) {
    return client.streamCallTool(
      toolId,
      functionCall,
      onEvent: (event, data) {
        onEvent(event, ToolReturn(id: functionCall.id, result: data));
      },
      onError: onError,
    );
  }
}

/// Discovers OpenTool functions from the daemon and turns them into the
/// model-neutral catalog used by [BudgetedToolSelector].
final class OpenToolDaemonCatalog implements ToolCatalog {
  static const _schemaExporter = OpenToolSchemaExporter();
  final OpenToolDaemonToolApi api;
  final bool includeUnavailable;
  final bool Function(ToolDto tool, FunctionModel function)? isSideEffect;
  final ToolRiskLevel Function(ToolDto tool, FunctionModel function)? riskLevel;
  final TrustedReadAuthorization? Function(
    ToolDto tool,
    FunctionModel function,
  )?
  readAuthorization;

  ToolCatalogSnapshot? _snapshot;
  Future<void>? _refreshing;

  OpenToolDaemonCatalog({
    required this.api,
    this.includeUnavailable = false,
    this.isSideEffect,
    this.riskLevel,
    this.readAuthorization,
  });

  @override
  Future<void> refresh() {
    final activeRefresh = _refreshing;
    if (activeRefresh != null) return activeRefresh;

    late Future<void> refreshOperation;
    refreshOperation = _refresh().whenComplete(() {
      if (identical(_refreshing, refreshOperation)) _refreshing = null;
    });
    _refreshing = refreshOperation;
    return refreshOperation;
  }

  @override
  Future<ToolCatalogSnapshot> snapshot() async {
    final snapshot = _snapshot;
    if (snapshot != null) return snapshot;
    await refresh();
    return _snapshot!;
  }

  Future<void> _refresh() async {
    final daemonTools = await api.listTools(
      includeUnavailable: includeUnavailable,
    );
    final candidates = <_OpenToolFunctionCandidate>[];

    // Loading specs is intentionally isolated per tool. One stale/unreachable
    // daemon entry should not hide every other healthy tool.
    for (final daemonTool in daemonTools) {
      OpenTool? specification;
      try {
        specification = await api.loadTool(daemonTool.id);
      } catch (_) {
        continue;
      }
      if (specification == null) continue;

      for (final function in specification.functions) {
        if (function.name.trim().isEmpty) continue;
        candidates.add(
          _OpenToolFunctionCandidate(
            tool: daemonTool,
            specificationTitle: specification.info.title,
            specification: specification,
            function: function,
            sideEffect: isSideEffect?.call(daemonTool, function) ?? false,
          ),
        );
      }
    }

    final nameRequests = <_OpenToolFunctionCandidate, ToolFunctionNameInput>{
      for (final candidate in candidates)
        candidate: ToolFunctionNameInput(
          toolId: candidate.tool.id,
          title: candidate.specificationTitle,
          functionName: candidate.function.name,
          fallbackSourcePrefix: 's',
        ),
    };
    final allocatedNames = allocateToolFunctionNames(nameRequests.values);
    final definitions = <ToolDefinition>[];
    for (final candidate in candidates) {
      final daemonTool = candidate.tool;
      final function = candidate.function;
      definitions.add(
        ToolDefinition(
          toolId: daemonTool.id,
          functionName: allocatedNames[nameRequests[candidate]!]!,
          remoteFunctionName: function.name,
          description: function.description,
          inputSchema: _schemaExporter.exportFunctionParameters(
            candidate.specification,
            function,
          ),
          tags: _tags(daemonTool),
          available: _isAvailable(daemonTool.status),
          sideEffect: candidate.sideEffect,
          sideEffectKnown: isSideEffect != null,
          readAuthorization: readAuthorization?.call(daemonTool, function),
          riskLevel:
              riskLevel?.call(daemonTool, function) ??
              ToolRiskLevel.potentiallyUnsafe,
        ),
      );
    }

    _snapshot = ToolCatalogSnapshot(
      tools: definitions,
      createdAt: DateTime.now().toUtc(),
    );
  }

  Set<String> _tags(ToolDto daemonTool) => <String>{
    if (daemonTool.alias.trim().isNotEmpty) daemonTool.alias,
    if (daemonTool.server?.name.trim().isNotEmpty == true)
      daemonTool.server!.name,
    if (daemonTool.status.trim().isNotEmpty) daemonTool.status,
  };

  bool _isAvailable(String status) => status == 'running';
}

final class _OpenToolFunctionCandidate {
  final ToolDto tool;
  final String specificationTitle;
  final OpenTool specification;
  final FunctionModel function;
  final bool sideEffect;

  const _OpenToolFunctionCandidate({
    required this.tool,
    required this.specificationTitle,
    required this.specification,
    required this.function,
    required this.sideEffect,
  });
}

/// OpenTool daemon runtime for unary and SSE calls.
final class OpenToolDaemonRuntime
    implements ToolRuntime, CancellableToolRuntime {
  static const _schemaExporter = OpenToolSchemaExporter();
  final OpenToolDaemonToolApi api;
  final Future<void> Function(String toolId, String callId)? cancelCall;
  final Map<String, Future<OpenTool?>> _specificationCache = {};

  OpenToolDaemonRuntime(this.api, {this.cancelCall});

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) {
    return _callValidated(toolId, functionCall);
  }

  Future<ToolReturn> _callValidated(
    String toolId,
    FunctionCall functionCall,
  ) async {
    await _validateArguments(toolId, functionCall);
    final returned = await api.callTool(toolId, functionCall);
    ToolResultFailure.check(returned.result);
    return returned;
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {
    await _validateArguments(toolId, functionCall);
    final completer = Completer<void>();

    void completeError(Object error, StackTrace stackTrace) {
      if (!completer.isCompleted) completer.completeError(error, stackTrace);
    }

    try {
      await api.streamCallTool(
        toolId,
        functionCall,
        onEvent: (event, toolReturn) {
          if (event == EventType.DONE) {
            ToolResultFailure.check(toolReturn.result);
          }
          onEvent(event, toolReturn);
          if (event == EventType.DONE && !completer.isCompleted) {
            completer.complete();
          } else if (event == EventType.ERROR) {
            completeError(
              OpenToolStreamException(_streamErrorMessage(toolReturn.result)),
              StackTrace.current,
            );
          }
        },
        onError: completeError,
      );
    } catch (error, stackTrace) {
      completeError(error, stackTrace);
    }

    return completer.future;
  }

  Future<void> _validateArguments(
    String toolId,
    FunctionCall functionCall,
  ) async {
    final specificationFuture = _specificationCache.putIfAbsent(
      toolId,
      () => api.loadTool(toolId),
    );
    OpenTool? specification;
    try {
      specification = await specificationFuture;
    } catch (_) {
      _specificationCache.remove(toolId);
      rethrow;
    }
    if (specification == null) return;
    for (final function in specification.functions) {
      if (function.name == functionCall.name) {
        _schemaExporter.validateArguments(function, functionCall.arguments);
        return;
      }
    }
  }

  void invalidateToolSchema(String toolId) {
    _specificationCache.remove(toolId);
  }

  @override
  Future<void> cancel(String toolId, String callId) async {
    await cancelCall?.call(toolId, callId);
  }

  String _streamErrorMessage(Map<String, dynamic> result) {
    final message = result['message'] ?? result['error'] ?? result['detail'];
    return message == null ? 'OpenTool stream call failed' : '$message';
  }
}

final class OpenToolStreamException implements Exception {
  final String message;

  const OpenToolStreamException(this.message);

  @override
  String toString() => message;
}

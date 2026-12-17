import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:opentool_dart/opentool_client.dart';

/// Keeps a tool provider scoped to one authenticated Harness thread.
final class PrivateAppTools
    implements
        ToolCatalog,
        ContextualToolRouter,
        ToolRouter,
        CancellableToolRouter {
  PrivateAppTools(this.ownerForThread, {http.Client? client})
    : _client = client ?? http.Client() {
    _healthTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      unawaited(pruneDeadBindings());
    });
  }

  final String? Function(String threadId) ownerForThread;
  final http.Client _client;
  final Map<String, _Binding> _bindings = {};
  late final Timer _healthTimer;
  bool _checkingHealth = false;
  static const _schemaExporter = OpenToolSchemaExporter();

  Future<Map<String, Object?>> register({
    required String actorId,
    required String threadId,
    required Map<String, dynamic> data,
  }) async {
    if (ownerForThread(threadId) != actorId) {
      throw const FormatException('Thread does not belong to this app');
    }
    final endpoint = Uri.tryParse(
      data['endpoint'] is String ? data['endpoint'] : '',
    );
    if (endpoint == null ||
        endpoint.scheme != 'http' ||
        endpoint.host != '127.0.0.1' ||
        !endpoint.hasPort ||
        endpoint.port < 1 ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment ||
        endpoint.path != '/') {
      throw const FormatException(
        'App tool endpoint must be a local backend root',
      );
    }
    final token = data['token'];
    if (token is! String || !RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(token)) {
      throw const FormatException('Invalid app tool callback token');
    }
    final rawSpec = data['specification'];
    if (rawSpec is! Map)
      throw const FormatException('Tool specification is required');
    final spec = OpenTool.fromJson(Map<String, dynamic>.from(rawSpec));
    if (spec.functions.isEmpty || spec.functions.length > 128) {
      throw const FormatException(
        'App tool specification has an invalid number of functions',
      );
    }
    if (!_bindings.containsKey(threadId) && _bindings.length >= 1024) {
      throw StateError('Too many app tool bindings');
    }
    final digest = sha256
        .convert(utf8.encode(threadId))
        .toString()
        .substring(0, 12);
    final toolId = 'app-private:$digest';
    final names = <String>{};
    final callbacks = <CallbackTool>[];
    for (final function in spec.functions) {
      final name = function.name;
      if (!RegExp(r'^[A-Za-z][A-Za-z0-9_-]{0,45}$').hasMatch(name) ||
          !names.add(name)) {
        throw const FormatException('Invalid or duplicate app tool function');
      }
      final stream =
          function.return_ == null && function.stream?.isNotEmpty == true;
      callbacks.add(
        CallbackTool(
          definition: ToolDefinition(
            toolId: toolId,
            functionName: 'app_${digest}_$name',
            remoteFunctionName: name,
            description: function.description,
            // OpenTool has no side-effect declaration; retain the same
            // conservative unknown classification as other OpenTool adapters.
            sideEffectKnown: false,
            inputSchema: _schemaExporter.exportFunctionParameters(
              spec,
              function,
            ),
          ),
          handler: (call) => _call(endpoint, token, name, call, stream: stream),
        ),
      );
    }
    final provider = CallbackToolProvider(callbacks);
    _bindings[threadId] = _Binding(actorId, toolId, provider, endpoint, token);
    return {'toolId': toolId};
  }

  @override
  Future<void> refresh() async {}

  @override
  Future<ToolCatalogSnapshot> snapshot() async {
    final threadId = DecisionCoordinator.currentThreadId;
    final binding = threadId == null ? null : _bindings[threadId];
    if (binding == null || ownerForThread(threadId!) != binding.actorId) {
      return ToolCatalogSnapshot(
        tools: const [],
        createdAt: DateTime.now().toUtc(),
      );
    }
    return binding.provider.snapshot();
  }

  _Binding _binding(ToolRoute route, ToolExecutionContext context) {
    final threadId = context.threadId;
    final binding = threadId == null ? null : _bindings[threadId];
    if (binding == null ||
        binding.toolId != route.toolId ||
        ownerForThread(threadId!) != binding.actorId) {
      throw StateError('Private tool is unavailable for this conversation');
    }
    return binding;
  }

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) =>
      Future.error(
        StateError('A thread context is required for private tools'),
      );

  @override
  Future<ToolReturn> executeWithContext(
    ToolRoute route,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  }) => _binding(
    route,
    context,
  ).provider.executeWithContext(route, functionCall, context: context);

  @override
  Future<void> cancel(ToolRoute route, FunctionCall functionCall) async {
    for (final binding in _bindings.values.where(
      (item) => item.toolId == route.toolId,
    )) {
      await binding.provider.cancel(route, functionCall);
    }
  }

  Future<Map<String, dynamic>> _call(
    Uri endpoint,
    String token,
    String method,
    CallbackToolCall call, {
    required bool stream,
  }) async {
    call.execution.cancellation?.throwIfCancelled();
    call.execution.validateAuthorization?.call();
    final request = http.AbortableRequest(
      'POST',
      endpoint.resolve(
        stream
            ? 'private-tools/opentool/streamCall'
            : 'private-tools/opentool/call',
      ),
      abortTrigger: call.execution.cancellation?.whenCancelled,
    );
    request.headers.addAll({
      'content-type': 'application/json',
      'accept': stream ? 'text/event-stream' : 'application/json',
      'authorization': 'Bearer $token',
    });
    request.body = jsonEncode({
      'jsonrpc': '2.0.0',
      'id': call.functionCall.id,
      'method': method,
      'params': call.functionCall.arguments,
    });
    final response = await _client
        .send(request)
        .timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) {
      throw StateError('App tool returned HTTP ${response.statusCode}');
    }
    Map<String, dynamic> decode(String raw) {
      final decoded = jsonDecode(raw);
      if (decoded is! Map ||
          decoded['jsonrpc'] != '2.0.0' ||
          decoded['id'] != call.functionCall.id) {
        throw const FormatException('Invalid app tool response');
      }
      if (decoded['error'] != null)
        throw StateError('App tool call failed: ${decoded['error']}');
      final result = decoded['result'];
      final value = result is Map
          ? Map<String, dynamic>.from(result)
          : <String, dynamic>{'items': result};
      ToolResultFailure.check(value);
      return value;
    }

    if (!stream) {
      return decode(
        await response.stream.bytesToString().timeout(
          const Duration(minutes: 5),
        ),
      );
    }
    var event = '';
    var done = false;
    var last = <String, dynamic>{};
    final data = <String>[];
    final events = <Map<String, dynamic>>[];
    var storedLength = 0;
    Future<void> flush() async {
      if (event.toUpperCase() == 'DONE') {
        done = true;
      } else if (event.toUpperCase() != 'START' && data.isNotEmpty) {
        final value = decode(data.join('\n'));
        last = value;
        await call.execution.reportProgress(
          ToolProgress(
            event: event.toLowerCase(),
            data: Map<String, Object?>.from(value),
          ),
        );
        final entry = <String, dynamic>{
          'event': event.toLowerCase(),
          'result': value,
        };
        final length = jsonEncode(entry).length;
        if (events.length < 1024 && storedLength + length <= 256 * 1024) {
          events.add(entry);
          storedLength += length;
        }
      }
      event = '';
      data.clear();
    }

    await for (final line
        in response.stream
            .timeout(const Duration(seconds: 90))
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (line.startsWith('event:')) {
        event = line.substring(6).trim();
      } else if (line.startsWith('data:')) {
        data.add(line.substring(5).trimLeft());
      } else if (line.isEmpty) {
        await flush();
        if (done) break;
      }
    }
    if (!done) throw StateError('App tool stream ended before DONE');
    return {...last, 'streamEvents': events};
  }

  void unregister(String threadId) => _bindings.remove(threadId);

  /// Remove registrations after their local app has stopped. One missed
  /// heartbeat is tolerated so a brief scheduling pause does not disrupt runs.
  Future<void> pruneDeadBindings() async {
    if (_checkingHealth || _bindings.isEmpty) return;
    _checkingHealth = true;
    try {
      final checks = <String, Future<bool>>{};
      final bindings = _bindings.entries.toList();
      await Future.wait(
        bindings.map((entry) async {
          final binding = entry.value;
          final key = '${binding.endpoint}|${binding.token}';
          final healthy = await checks.putIfAbsent(key, () async {
            try {
              final response = await _client
                  .get(
                    binding.endpoint.resolve('private-tools/opentool/version'),
                    headers: {'authorization': 'Bearer ${binding.token}'},
                  )
                  .timeout(const Duration(seconds: 3));
              return response.statusCode == 200;
            } catch (_) {
              return false;
            }
          });
          if (!identical(_bindings[entry.key], binding)) return;
          binding.failedHealthChecks = healthy
              ? 0
              : binding.failedHealthChecks + 1;
          if (binding.failedHealthChecks >= 2) _bindings.remove(entry.key);
        }),
      );
    } finally {
      _checkingHealth = false;
    }
  }

  void close() {
    _healthTimer.cancel();
    _bindings.clear();
    _client.close();
  }
}

final class _Binding {
  _Binding(this.actorId, this.toolId, this.provider, this.endpoint, this.token);
  final String actorId;
  final String toolId;
  final CallbackToolProvider provider;
  final Uri endpoint;
  final String token;
  int failedHealthChecks = 0;
}

/// Routes private tool IDs locally and preserves the existing host router.
final class PrivateAppToolRouter
    implements
        ToolRouter,
        ContextualToolRouter,
        CancellableToolRouter,
        WorkspaceToolApproval,
        FencedToolRouter,
        IdempotentToolRouter,
        CompensatableToolRouter {
  const PrivateAppToolRouter(
    this.privateTools,
    this.fallback, {
    this.localRouters = const {},
  });
  final PrivateAppTools privateTools;
  final ToolRouter fallback;
  final Map<String, ToolRouter> localRouters;

  bool _private(ToolRoute route) => route.toolId.startsWith('app-private:');

  ToolRouter _router(ToolRoute route) =>
      _private(route) ? privateTools : localRouters[route.toolId] ?? fallback;

  @override
  bool get supportsProviderFencing => false;

  @override
  bool get supportsProviderIdempotency => false;

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall call) =>
      _router(route).execute(route, call);

  @override
  Future<ToolReturn> executeWithContext(
    ToolRoute route,
    FunctionCall call, {
    required ToolExecutionContext context,
  }) {
    final router = _router(route);
    if (router is ContextualToolRouter) {
      return (router as ContextualToolRouter).executeWithContext(
        route,
        call,
        context: context,
      );
    }
    return router.execute(route, call);
  }

  @override
  Future<void> cancel(ToolRoute route, FunctionCall call) {
    final router = _router(route);
    return router is CancellableToolRouter
        ? (router as CancellableToolRouter).cancel(route, call)
        : Future.value();
  }

  @override
  Future<WorkspaceFileAccess?> workspaceApproval(
    ToolRoute route,
    FunctionCall call,
    ToolExecutionContext context,
  ) {
    final router = _router(route);
    if (router is WorkspaceToolApproval) {
      return (router as WorkspaceToolApproval).workspaceApproval(
        route,
        call,
        context,
      );
    }
    return Future.value(null);
  }

  @override
  Future<void> compensate(
    ToolRoute route,
    FunctionCall call, {
    required String idempotencyKey,
    required String compensationKey,
  }) {
    final router = _router(route);
    if (router is CompensatableToolRouter) {
      return (router as CompensatableToolRouter).compensate(
        route,
        call,
        idempotencyKey: idempotencyKey,
        compensationKey: compensationKey,
      );
    }
    return Future.error(StateError('This tool does not support compensation'));
  }
}

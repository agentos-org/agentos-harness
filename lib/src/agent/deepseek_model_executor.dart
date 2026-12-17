import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:opentool_dart/opentool_client.dart';

import '../native/native_model_proxy.dart';
import '../context/llm_config.dart';
import '../api/harness_result.dart';
import '../control/execution_control.dart';
import '../deepseek/deepseek_acp_client.dart';
import '../deepseek/deepseek_mcp_bridge.dart';
import '../events/harness_event.dart';
import '../persistence/provider_session_store.dart';
import '../tools/tool_arguments.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_policy.dart';
import '../tools/tool_receipts.dart';
import '../tools/tool_router.dart';
import 'content_part.dart';
import 'model_capabilities.dart';
import 'model_executor.dart';
import 'provider_session_context.dart';

/// A provider adapter error raised by the DeepSeek Harness ACP integration.
final class DeepSeekModelException implements Exception {
  final String message;
  final Object? cause;

  const DeepSeekModelException(this.message, {this.cause});

  @override
  String toString() => 'DeepSeekModelException: $message';
}

/// Runs one Harness model boundary through DeepSeek Harness's ACP profile.
///
/// Without a [sessionStore], each request uses a fresh ACP session. Hosts can
/// supply a persistent DeepSeek home and session index to resume native
/// history across requests and process restarts.
final class DeepSeekModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final DeepSeekAcpClient client;
  final DeepSeekMcpBridge mcpBridge;
  final bool emitLifecycleEvents;
  final ProviderSessionStore? sessionStore;
  final bool _ownsClient;
  final bool _ownsMcpBridge;
  final bool _modelKitRouteConfigured;
  final _SharedDeepSeekModelKit? _sharedModelKit;
  Future<_ModelKitWorker>? _sharedWorker;
  final _sharedThreads = <String>{};
  Future<void> _sharedAdmissions = Future.value();

  ToolRouter? toolRouter;
  late final StreamSubscription<Map<String, Object?>> _notificationSubscription;
  Future<void> _notificationTail = Future<void>.value();
  final Map<String, _PendingDeepSeekTurn> _pendingBySession =
      <String, _PendingDeepSeekTurn>{};
  final Map<ModelRequest, _PendingDeepSeekTurn> _pendingByRequest =
      <ModelRequest, _PendingDeepSeekTurn>{};
  final Map<String, _PendingDeepSeekTurn> _pendingByThread =
      <String, _PendingDeepSeekTurn>{};
  static const _maxIdleModelKitWorkers = 4;
  final _idleModelKitWorkers = <_ModelKitBinding, _ModelKitWorker>{};
  final _activeModelKitWorkers = <ModelRequest, Future<_ModelKitWorker>>{};

  var _eventCounter = 0;
  bool _closed = false;

  DeepSeekModelExecutor({
    DeepSeekAcpClient? client,
    DeepSeekAcpOptions? options,
    DeepSeekMcpBridge? mcpBridge,
    ToolRouter? toolRouter,
    bool emitLifecycleEvents = true,
    ProviderSessionStore? sessionStore,
    bool shareModelKit = false,
  }) : this._(
         client: client,
         options: options,
         mcpBridge: mcpBridge,
         toolRouter: toolRouter,
         emitLifecycleEvents: emitLifecycleEvents,
         sessionStore: sessionStore,
         sharedModelKit: shareModelKit ? _SharedDeepSeekModelKit() : null,
       );

  DeepSeekModelExecutor._({
    DeepSeekAcpClient? client,
    DeepSeekAcpOptions? options,
    DeepSeekMcpBridge? mcpBridge,
    this.toolRouter,
    this.emitLifecycleEvents = true,
    this.sessionStore,
    this._modelKitRouteConfigured = false,
    this._sharedModelKit,
  }) : client = client ?? DeepSeekAcpClient(options: options),
       mcpBridge = mcpBridge ?? DeepSeekMcpBridge(),
       _ownsClient = client == null,
       _ownsMcpBridge = mcpBridge == null {
    this.client.serverRequestHandler = _handleServerRequest;
    _notificationSubscription = this.client.notifications.listen((message) {
      _notificationTail = _notificationTail.then<void>((_) async {
        try {
          await _handleNotification(message);
        } catch (_) {
          // Provider updates are diagnostic; a malformed one must not stop
          // the ACP reader or leave another session without a response.
        }
      });
    });
  }

  /// Attaches the engine's durable receipt-aware tool coordinator.
  void attachToolRouter(ToolRouter router) {
    if (_closed) throw StateError('DeepSeekModelExecutor is closed');
    toolRouter = router;
  }

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    _ensureOpen();
    final providerOptions = request.llmConfig.providerOptions ?? const {};
    if (!_modelKitRouteConfigured && request.llmConfig.provider == 'agentos') {
      return _completeThroughModelKit(request, events);
    }
    final harnessThreadId =
        request.threadId ?? request.runId ?? request.turnId ?? 'local-thread';
    if (request.tools.isNotEmpty &&
        request.modelCapabilities?.supportsToolCall == false) {
      throw const ModelProviderCapabilityException(
        'The bound DeepSeek model does not advertise tool support',
      );
    }

    if (emitLifecycleEvents) {
      await events(
        _requestEvent(
          request,
          lifecycle: EventLifecycle.started,
          payload: <String, Object?>{
            'provider': 'deepseek',
            'model': request.llmConfig.model,
            'transport': 'acp-stdio',
            'sessionMode': sessionStore == null ? 'ephemeral' : 'persistent',
            'mcpToolCount': _visibleTools(request).length,
          },
        ),
      );
    }

    _PendingDeepSeekTurn? pending;
    DeepSeekMcpRegistration? registration;
    String? sessionId;
    ProviderSessionBinding? binding;
    try {
      request.control?.throwIfInterrupted();
      // A Web Host may prewarm the ACP child during a runtime-engine
      // cutover. Once that process is initialized, its trusted environment
      // binding is already fixed; do not ask it to rebind to the browser's
      // request-level endpoint on every turn.
      final shared = _sharedModelKit;
      final environmentOverrides = client.isInitialized || shared != null
          ? const <String, String>{}
          : _environmentOverrides(request, providerOptions);
      await client.start(
        apiKey: shared?.routeKey ?? request.llmConfig.apiKey,
        environmentOverrides: environmentOverrides,
      );

      pending = _PendingDeepSeekTurn(
        request: request,
        events: events,
        harnessThreadId: harnessThreadId,
      );
      _pendingByRequest[request] = pending;
      _pendingByThread[harnessThreadId] = pending;

      final visibleTools = _visibleTools(request);
      if (visibleTools.length > request.limits.maxExposedTools) {
        throw DeepSeekModelException(
          'DeepSeek MCP tool count ${visibleTools.length} exceeds '
          'maxExposedTools ${request.limits.maxExposedTools}',
        );
      }
      if (visibleTools.isNotEmpty) {
        registration = await mcpBridge.register(
          tools: visibleTools,
          call: (rawName, arguments) =>
              _callMcpTool(pending!, rawName, arguments),
        );
      }

      final cwd = _sessionCwd(request, providerOptions);
      final bindingKey = jsonEncode([
        harnessThreadId,
        cwd,
        request.workspaceBindingVersion,
        client.options.homeDirectory,
        if (_modelKitRouteConfigured) request.llmConfig.model,
        // A text-only route must not resume a native transcript with images.
        if (client.supportsImagePrompts &&
            request.modelCapabilities?.supportsVision == true)
          'image',
      ]);
      binding = await sessionStore?.read('deepseek', bindingKey);
      final previous = binding;
      if (binding != null &&
          providerSessionDiverged(request.messages, binding)) {
        binding = null;
      }
      final prompt = _promptFor(request, binding: binding);
      final sessionResponse = _asObjectMap(
        await _raceWithControl(
          client.request(
            binding == null ? 'session/new' : 'session/resume',
            <String, Object?>{
              if (binding != null) 'sessionId': binding.sessionId,
              'cwd': cwd,
              'mcpServers': registration == null
                  ? const <Object?>[]
                  : <Map<String, Object?>>[
                      <String, Object?>{
                        'type': 'http',
                        'name': 'agentos',
                        'url': registration.endpoint.toString(),
                        'headers': const <Object?>[],
                      },
                    ],
            },
          ),
          request.control,
        ),
      );
      sessionId =
          binding?.sessionId ?? _readString(sessionResponse, 'sessionId');
      if (sessionId == null || sessionId.isEmpty) {
        throw const DeepSeekModelException(
          'DeepSeek ACP session/new did not return a sessionId',
        );
      }
      pending.sessionId = sessionId;
      _pendingBySession[sessionId] = pending;
      shared?.active[sessionId] = request.llmConfig;
      if (binding == null && sessionStore != null) {
        binding = ProviderSessionBinding(
          provider: 'deepseek',
          threadId: harnessThreadId,
          key: bindingKey,
          sessionId: sessionId,
          cwd: cwd,
          storageRoot: client.options.homeDirectory,
          previousSessionIds: previous == null
              ? const []
              : [...previous.previousSessionIds, previous.sessionId],
        );
        await sessionStore!.write(binding);
      }

      await _selectSessionConfig(
        request,
        providerOptions,
        sessionId,
        _asList(sessionResponse['configOptions']),
      );
      request.control?.throwIfInterrupted();

      final promptResponse = _asObjectMap(
        await _raceWithControl(
          client.request('session/prompt', <String, Object?>{
            'sessionId': sessionId,
            'prompt': prompt,
          }),
          request.control,
          onCancel: () => _cancelSession(sessionId),
        ),
      );
      // All preceding wire notifications have been queued. Finish applying
      // their deltas and tool updates before inspecting the stop reason.
      await _notificationTail;
      final stopReason =
          _readString(promptResponse, 'stopReason') ?? 'end_turn';
      if (stopReason == 'cancelled' ||
          request.control?.cancelRequested == true) {
        throw const ExecutionCancelled();
      }
      if (stopReason == 'max_turn_requests' || stopReason == 'refusal') {
        throw DeepSeekModelException(
          'DeepSeek ACP prompt ended with stopReason $stopReason',
        );
      }

      final text = pending.text.toString();
      if (binding != null && sessionStore != null) {
        await sessionStore!.write(
          binding.started(assistantDigest: providerAssistantDigest(text)),
        );
      }
      final response = ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: text,
          metadata: <String, Object?>{
            'provider': 'deepseek',
            'deepseekSessionId': sessionId,
            'stopReason': stopReason,
            if (pending.thoughts.isNotEmpty)
              'reasoningContent': pending.thoughts.toString(),
          },
        ),
        finishReason: _finishReason(stopReason),
        usage: pending.usage,
        toolCalls: pending.toolCalls,
      );
      if (emitLifecycleEvents && request.control?.cancelRequested != true) {
        await events(
          _requestEvent(
            request,
            lifecycle: EventLifecycle.completed,
            payload: <String, Object?>{
              'provider': 'deepseek',
              'model': request.llmConfig.model,
              'transport': 'acp-stdio',
              'sessionId': sessionId,
              'stopReason': stopReason,
              'text': text,
              'toolCallCount': pending.toolCalls.length,
              'usage': response.usage.toJson(),
            },
          ),
        );
      }
      return response;
    } catch (error, stackTrace) {
      if (emitLifecycleEvents &&
          request.control?.cancelRequested != true &&
          request.control?.pauseRequested != true &&
          error is! ExecutionPaused &&
          error is! ExecutionCancelled &&
          error is! ExecutionSteered) {
        await events(
          _requestEvent(
            request,
            lifecycle: EventLifecycle.failed,
            payload: <String, Object?>{
              'provider': 'deepseek',
              'model': request.llmConfig.model,
              'transport': 'acp-stdio',
              if (sessionId != null) 'sessionId': sessionId,
              'error': error.toString(),
            },
          ),
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    } finally {
      final active = pending;
      if (active != null) {
        if (sessionId != null &&
            identical(_pendingBySession[sessionId], active)) {
          _pendingBySession.remove(sessionId);
          _sharedModelKit?.active.remove(sessionId);
        }
        if (identical(_pendingByRequest[request], active)) {
          _pendingByRequest.remove(request);
        }
        if (identical(_pendingByThread[harnessThreadId], active)) {
          _pendingByThread.remove(harnessThreadId);
        }
      }
      if (sessionId != null) await _closeSession(sessionId);
      if (registration != null) mcpBridge.unregister(registration);
    }
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    final activeWorker = _activeModelKitWorkers[request];
    if (activeWorker != null) {
      final worker = await activeWorker.then<_ModelKitWorker?>(
        (worker) => worker,
        onError: (Object _) => null,
      );
      if (identical(_activeModelKitWorkers[request], activeWorker)) {
        await worker?.executor.cancel(request);
      }
      return;
    }
    final pending =
        _pendingByRequest[request] ??
        _pendingByThread[request.threadId ??
            request.runId ??
            request.turnId ??
            'local-thread'];
    final sessionId = pending?.sessionId;
    if (sessionId != null) await _cancelSession(sessionId);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final sharedWorker = _sharedWorker;
    final idleWorkers = _idleModelKitWorkers.values.toList();
    _idleModelKitWorkers.clear();
    await Future.wait([
      ...idleWorkers.map((worker) => worker.close()),
      ..._activeModelKitWorkers.values.map((active) async {
        final worker = await active.then<_ModelKitWorker?>(
          (worker) => worker,
          onError: (Object _) => null,
        );
        if (!identical(active, sharedWorker)) await worker?.close();
      }),
    ]);
    if (sharedWorker != null) {
      final worker = await sharedWorker.then<_ModelKitWorker?>(
        (worker) => worker,
        onError: (Object _) => null,
      );
      await worker?.close();
    }
    if (!_modelKitRouteConfigured) await _sharedModelKit?.close();
    for (final pending in _pendingByRequest.values.toList()) {
      await _cancelSession(pending.sessionId);
    }
    _pendingBySession.clear();
    _pendingByRequest.clear();
    _pendingByThread.clear();
    await _notificationSubscription.cancel();
    if (_ownsClient) await client.close();
    if (_ownsMcpBridge) await mcpBridge.close();
  }

  Future<ModelResponse> _completeThroughModelKit(
    ModelRequest request,
    AgentEventSink events,
  ) async {
    request.control?.throwIfInterrupted();
    final config = request.llmConfig;
    final binding = (
      baseUrl: config.baseUrl,
      environmentBaseUrl: _environmentOverrides(
        request,
        config.providerOptions ?? const {},
      )['DEEPSEEK_BASE_URL'],
      apiKey: config.apiKey,
      model: config.model,
      contextWindow: config.contextWindowSize,
      maxTokens: config.maxTokens,
      reasoning: config.supportsReasoning,
      vision: request.modelCapabilities?.supportsVision == true,
    );
    final shared = _sharedModelKit;
    if (shared != null) {
      final thread = request.threadId ?? request.runId ?? request.turnId;
      if (thread == null || !_sharedThreads.add(thread)) {
        throw const DeepSeekModelException(
          'The shared DeepSeek session is busy or missing',
        );
      }
      Future<_ModelKitWorker>? active;
      _ModelKitWorker? worker;
      try {
        active = (await _admitSharedModel(request, binding, shared)).worker;
        worker = await active;
        _ensureOpen();
        request.control?.throwIfInterrupted();
        worker.executor.toolRouter = toolRouter;
        return await worker.executor.complete(request, events: events);
      } catch (_) {
        // Ordinary turn failures leave the shared process available. A failed
        // startup or dead child must release the binding for the next turn.
        if (active != null &&
            worker?.executor.client.isInitialized != true &&
            identical(_sharedWorker, active)) {
          _sharedWorker = null;
          await worker?.close();
        }
        rethrow;
      } finally {
        _activeModelKitWorkers.remove(request);
        _sharedThreads.remove(thread);
      }
    }
    // A worker is leased to one request until its ACP session and MCP
    // registration are released. Keep a few recently used bindings warm.
    final idle = _idleModelKitWorkers.remove(binding);
    final active = idle?.executor.client.isInitialized == true
        ? Future.value(idle!)
        : _createModelKitWorker(binding, previous: idle);
    _activeModelKitWorkers[request] = active;
    _ModelKitWorker? worker;
    try {
      worker = await active;
      _ensureOpen();
      request.control?.throwIfInterrupted();
      worker.executor.toolRouter = toolRouter;
      return await worker.executor.complete(request, events: events);
    } finally {
      _activeModelKitWorkers.remove(request);
      if (worker != null) await _releaseModelKitWorker(binding, worker);
    }
  }

  // Only concurrent catalog writes serialize. A registered model can enter
  // the worker immediately while a different model is being added.
  Future<({Future<_ModelKitWorker> worker})> _admitSharedModel(
    ModelRequest request,
    _ModelKitBinding binding,
    _SharedDeepSeekModelKit shared,
  ) async {
    final model = _modelKitDefinition(binding);
    bool isRegistered() =>
        jsonEncode(shared.models[binding.model]) == jsonEncode(model);
    final running = _sharedWorker;
    if (running != null && isRegistered()) {
      _activeModelKitWorkers[request] = running;
      return (worker: running);
    }

    final previous = _sharedAdmissions;
    final admitted = Completer<void>();
    _sharedAdmissions = admitted.future;
    try {
      await previous;
      _ensureOpen();
      request.control?.throwIfInterrupted();
      var worker = _sharedWorker;
      if (worker == null) {
        worker = _sharedWorker = _createModelKitWorker(binding, shared: shared);
        try {
          await worker;
        } catch (_) {
          if (identical(_sharedWorker, worker)) _sharedWorker = null;
          rethrow;
        }
        shared.models[binding.model] = model;
      } else if (!isRegistered()) {
        await worker;
        final models = {...shared.models, binding.model: model};
        await shared.register(models.values, client.options.requestTimeout);
        shared.models[binding.model] = model;
      }
      _ensureOpen();
      request.control?.throwIfInterrupted();
      _activeModelKitWorkers[request] = worker;
      return (worker: worker);
    } finally {
      admitted.complete();
    }
  }

  Map<String, Object?> _modelKitDefinition(_ModelKitBinding binding) => {
    'id': binding.model,
    if (binding.contextWindow != null) 'contextWindow': binding.contextWindow,
    'maxTokens': binding.maxTokens,
    'reasoning': binding.reasoning,
    'input': ['text', if (binding.vision) 'image'],
  };

  Future<void> _releaseModelKitWorker(
    _ModelKitBinding binding,
    _ModelKitWorker worker,
  ) async {
    if (_closed ||
        !worker.executor.client.isInitialized ||
        _idleModelKitWorkers.containsKey(binding)) {
      await worker.close();
      return;
    }
    _idleModelKitWorkers[binding] = worker;
    if (_idleModelKitWorkers.length > _maxIdleModelKitWorkers) {
      final oldest = _idleModelKitWorkers.remove(
        _idleModelKitWorkers.keys.first,
      );
      await oldest?.close();
    }
  }

  Future<_ModelKitWorker> _createModelKitWorker(
    _ModelKitBinding binding, {
    _ModelKitWorker? previous,
    _SharedDeepSeekModelKit? shared,
  }) async {
    await previous?.close();
    // DSH's native provider uses Anthropic Messages. Register the selected
    // ModelKit ID with the Chat Completions adapter when a worker starts.
    final directory = await Directory.systemTemp.createTemp(
      'agentos-dsh-modelkit-',
    );
    try {
      final proxyUrl = shared == null
          ? null
          : '${await shared.proxy.address(shared.forward)}/${shared.routeKey}';
      final baseUrl = proxyUrl == null ? binding.baseUrl : '$proxyUrl/v1';
      final model = _modelKitDefinition(binding);
      final models = shared == null
          ? [model]
          : shared.catalog({...shared.models, binding.model: model}.values);
      // The bootstrap route reserves ACP image support even if a vision model
      // is only registered later. Each turn still uses its actual model.
      final initialModel = shared?.bootstrap['id'] ?? binding.model;
      final control = shared?.prepareControl();
      final plugin = control == null
          ? null
          : await File(
              '${directory.path}${Platform.pathSeparator}model-registry.mjs',
            ).writeAsString(_deepSeekModelRegistryPlugin);
      final patch =
          await File('${directory.path}${Platform.pathSeparator}modelkit.json')
              .writeAsString(
                jsonEncode([
                  {
                    'id': 'llm-pi-ai',
                    'config': {
                      'providers': {
                        'agentos-modelkit': {
                          'api': 'openai-completions',
                          'apiKeyEnv': 'DEEPSEEK_API_KEY',
                          'baseURL': baseUrl,
                          if (shared != null) ...{
                            'cacheRetention': 'long',
                            'compat': {'supportsLongCacheRetention': true},
                          },
                          'models': models,
                        },
                      },
                    },
                  },
                  // ACP negotiates image input against its startup route.
                  // Selecting a vision model after initialize is too late.
                  {
                    'id': 'acp',
                    'config': {
                      'provider': 'agentos-modelkit',
                      'model': initialModel,
                    },
                  },
                  if (plugin != null)
                    {
                      'insert': [
                        {
                          'id': 'agentos-model-registry',
                          'name': plugin.uri.toString(),
                        },
                      ],
                    },
                ]),
              );
      _ensureOpen();
      final options = client.options;
      final executor = DeepSeekModelExecutor._(
        options: DeepSeekAcpOptions(
          executable: options.executable,
          arguments: [...options.arguments, '--patch', patch.path],
          environment: {
            ...options.environment,
            if (control != null) ...{
              'AGENTOS_DSH_MODEL_REGISTRY_KEY': control.key,
              'AGENTOS_DSH_MODEL_REGISTRY_READY': '$proxyUrl/registry-ready',
            },
          },
          workingDirectory: options.workingDirectory,
          requestTimeout: options.requestTimeout,
          ephemeralHome: options.ephemeralHome,
          homeDirectory: options.homeDirectory,
        ),
        mcpBridge: mcpBridge,
        toolRouter: toolRouter,
        emitLifecycleEvents: emitLifecycleEvents,
        sessionStore: sessionStore,
        modelKitRouteConfigured: true,
        sharedModelKit: shared,
      );
      if (shared != null) {
        try {
          await executor.client.start(apiKey: shared.routeKey);
          await control!.port.future.timeout(options.requestTimeout);
        } catch (_) {
          await executor.close();
          rethrow;
        }
      }
      return _ModelKitWorker(executor, directory);
    } catch (_) {
      await _removePatchDirectory(directory);
      rethrow;
    }
  }

  Future<void> _selectSessionConfig(
    ModelRequest request,
    Map<String, Object?> providerOptions,
    String sessionId,
    List<Object?> configOptions,
  ) async {
    if (!_modelKitRouteConfigured &&
        _readBool(providerOptions, 'deepseekSkipModelSelection') == true) {
      return;
    }
    final provider = _modelKitRouteConfigured
        ? 'agentos-modelkit'
        : request.llmConfig.provider ??
              _readString(providerOptions, 'deepseekProvider') ??
              'deepseek-official';
    final desiredModel = jsonEncode(<String>[
      provider,
      request.llmConfig.model,
    ]);
    final modelOption = configOptions
        .map(_asObjectMap)
        .where((option) => _readString(option, 'id') == 'model')
        .firstOrNull;
    if (modelOption == null) return;
    final current = _readString(modelOption, 'currentValue');
    if (current == desiredModel) {
      await _selectReasoning(
        request,
        providerOptions,
        sessionId,
        configOptions,
      );
      return;
    }
    final available = _containsModelValue(modelOption, desiredModel);
    if (!available) {
      throw DeepSeekModelException(
        'DeepSeek ACP does not advertise model route $provider/${request.llmConfig.model}; '
        'configure that route in DSH or set deepseekSkipModelSelection=true',
      );
    }
    final updated = _asObjectMap(
      await client.request('session/set_config_option', <String, Object?>{
        'sessionId': sessionId,
        'configId': 'model',
        'value': desiredModel,
      }),
    );
    await _selectReasoning(
      request,
      providerOptions,
      sessionId,
      _asList(updated['configOptions']),
    );
  }

  Future<void> _selectReasoning(
    ModelRequest request,
    Map<String, Object?> providerOptions,
    String sessionId,
    List<Object?> configOptions,
  ) async {
    final effort =
        _readString(providerOptions, 'deepseekReasoningEffort') ??
        _readString(providerOptions, 'reasoningEffort') ??
        _readString(providerOptions, 'reasoning_effort');
    if (effort == null || effort.isEmpty) return;
    final option = configOptions
        .map(_asObjectMap)
        .where((item) => _readString(item, 'id') == 'reasoning_effort')
        .firstOrNull;
    if (option == null || _readString(option, 'currentValue') == effort) return;
    if (!_containsFlatOption(option, effort)) {
      throw DeepSeekModelException(
        'DeepSeek ACP does not advertise reasoning effort $effort',
      );
    }
    await client.request('session/set_config_option', <String, Object?>{
      'sessionId': sessionId,
      'configId': 'reasoning_effort',
      'value': effort,
    });
  }

  Future<Object?> _handleServerRequest(
    String method,
    Map<String, Object?> params,
  ) async {
    if (method != 'session/request_permission') {
      throw DeepSeekModelException(
        'Unsupported DeepSeek ACP server request: $method',
      );
    }
    final sessionId = _readString(params, 'sessionId');
    final pending = sessionId == null ? null : _pendingBySession[sessionId];
    final toolCall = _asObjectMap(params['toolCall']);
    final callId = _readString(toolCall, 'toolCallId');
    if (pending == null || callId == null || callId.isEmpty) {
      return <String, Object?>{
        'outcome': <String, Object?>{'outcome': 'cancelled'},
      };
    }
    final observed = pending.observations[callId];
    final definition = observed == null
        ? null
        : _findTool(pending.request.tools, observed.functionName);
    if (definition == null || !definition.available) {
      return <String, Object?>{
        'outcome': <String, Object?>{'outcome': 'cancelled'},
      };
    }
    if (!pending.request.toolPolicy.canExpose(definition.toolId)) {
      return <String, Object?>{
        'outcome': <String, Object?>{'outcome': 'cancelled'},
      };
    }
    final functionCall = FunctionCall(
      id: callId,
      name: definition.functionName,
      arguments: Map<String, dynamic>.from(observed!.arguments),
    );
    // ACP may ask permission before the MCP execution request arrives.
    if (definition.workspaceArgumentCheck != null) {
      final error = await const ToolArgumentValidator().validateForExecution(
        definition,
        functionCall.arguments,
        workspace: pending.request.workspaceContext,
      );
      if (error != null) {
        await _emitToolFailure(
          pending,
          definition,
          callId,
          error,
          code: 'tool_invalid_arguments',
        );
        return <String, Object?>{
          'outcome': <String, Object?>{'outcome': 'cancelled'},
        };
      }
    }
    final approved = await _authorizeTool(
      pending,
      definition,
      functionCall,
      forceHumanApproval: true,
      reason: 'DeepSeek requested additional permission through ACP',
    );
    if (!approved) {
      return <String, Object?>{
        'outcome': <String, Object?>{'outcome': 'cancelled'},
      };
    }
    final options = _asList(params['options']);
    final allow = options
        .map(_asObjectMap)
        .firstWhere(
          (option) => _readString(option, 'kind') == 'allow_once',
          orElse: () => const <String, Object?>{},
        );
    final optionId = _readString(allow, 'optionId');
    if (optionId == null) {
      pending.approvals[callId] = false;
      return <String, Object?>{
        'outcome': <String, Object?>{'outcome': 'cancelled'},
      };
    }
    pending.approvals[callId] = true;
    return <String, Object?>{
      'outcome': <String, Object?>{'outcome': 'selected', 'optionId': optionId},
    };
  }

  Future<DeepSeekMcpToolResult> _callMcpTool(
    _PendingDeepSeekTurn pending,
    String rawName,
    Map<String, Object?> arguments,
  ) async {
    final callId = pending.callIdFor(rawName, ++_eventCounter);
    final requestedAt = DateTime.now().toUtc();
    final definition = _findTool(pending.request.tools, rawName);
    if (definition == null || !definition.available) {
      return _failedToolResult(
        'Tool $rawName is not in the selected Harness tool set',
      );
    }
    if (!pending.request.toolPolicy.canExpose(definition.toolId)) {
      final message =
          'Tool ${definition.toolId} is denied by the active Harness policy';
      await _emitToolFailure(
        pending,
        definition,
        callId,
        message,
        code: 'tool_not_allowed',
      );
      _addToolCall(
        pending,
        definition,
        callId,
        status: 'rejected',
        startedAt: requestedAt,
        completedAt: DateTime.now().toUtc(),
        receiptStatus: 'not_attempted',
        sideEffectStatus: definition.sideEffect
            ? 'not_started'
            : 'not_applicable',
        error: HarnessError(
          code: 'tool_not_allowed',
          message: message,
          source: 'tool_policy',
        ),
      );
      return _failedToolResult(message);
    }
    if (pending.request.toolCallCount + pending.toolCallCount >=
        pending.request.limits.maxToolCalls) {
      final message =
          'The run exceeded maxToolCalls '
          '(${pending.request.limits.maxToolCalls})';
      await _emitToolFailure(
        pending,
        definition,
        callId,
        message,
        code: 'tool_call_limit_exceeded',
      );
      _addToolCall(
        pending,
        definition,
        callId,
        status: 'rejected',
        startedAt: requestedAt,
        completedAt: DateTime.now().toUtc(),
        receiptStatus: 'not_attempted',
        sideEffectStatus: definition.sideEffect
            ? 'not_started'
            : 'not_applicable',
        error: HarnessError(
          code: 'tool_call_limit_exceeded',
          message: message,
          source: 'agent_loop',
        ),
      );
      return _failedToolResult(message);
    }
    pending.toolCallCount++;
    final argumentError = await const ToolArgumentValidator()
        .validateForExecution(
          definition,
          arguments,
          workspace: pending.request.workspaceContext,
          subject: 'Tool call $rawName',
        );
    if (argumentError != null) {
      await _emitToolFailure(
        pending,
        definition,
        callId,
        argumentError,
        code: 'tool_invalid_arguments',
      );
      _addToolCall(
        pending,
        definition,
        callId,
        status: 'rejected',
        startedAt: requestedAt,
        completedAt: DateTime.now().toUtc(),
        receiptStatus: 'not_attempted',
        sideEffectStatus: definition.sideEffect
            ? 'not_started'
            : 'not_applicable',
        error: HarnessError(
          code: 'tool_invalid_arguments',
          message: argumentError,
          source: 'tool_validator',
          retryable: false,
        ),
      );
      return _failedToolResult(argumentError);
    }

    final functionCall = FunctionCall(
      id: callId,
      name: definition.functionName,
      arguments: Map<String, dynamic>.from(arguments),
    );
    if (pending.approvals[callId] == false) {
      const message = 'The native DeepSeek permission request was denied';
      await _emitToolFailure(
        pending,
        definition,
        callId,
        message,
        code: 'approval_required',
      );
      _addToolCall(
        pending,
        definition,
        callId,
        status: 'blocked',
        startedAt: requestedAt,
        completedAt: DateTime.now().toUtc(),
        receiptStatus: 'not_attempted',
        sideEffectStatus: definition.sideEffect
            ? 'not_started'
            : 'not_applicable',
        error: HarnessError(
          code: 'approval_required',
          message: 'The native DeepSeek permission request was denied',
          source: 'approval_gate',
        ),
      );
      return _failedToolResult(message);
    }
    final approvalRequired = pending.request.toolPolicy.requiresApproval(
      riskLevel: definition.riskLevel,
      sideEffect: definition.sideEffect,
      workspaceRequiresApprovalForSideEffects:
          pending
              .request
              .workspaceContext
              ?.accessPolicy
              .requireApprovalForSideEffects ==
          true,
    );
    if (approvalRequired) {
      final approved = await _authorizeTool(pending, definition, functionCall);
      if (!approved) {
        final message =
            'Tool call requires approval before execution: '
            '${definition.functionName}';
        await _emitToolFailure(
          pending,
          definition,
          callId,
          message,
          code: 'approval_required',
        );
        _addToolCall(
          pending,
          definition,
          callId,
          status: 'blocked',
          startedAt: requestedAt,
          completedAt: DateTime.now().toUtc(),
          receiptStatus: 'not_attempted',
          sideEffectStatus: definition.sideEffect
              ? 'not_started'
              : 'not_applicable',
          error: HarnessError(
            code: 'approval_required',
            message: message,
            source: 'approval_gate',
          ),
        );
        return _failedToolResult(message);
      }
    }

    final startedAt = DateTime.now().toUtc();
    await _emitPending(
      pending,
      HarnessEventType.toolStarted,
      EventLifecycle.started,
      <String, Object?>{
        'provider': 'deepseek',
        'transport': 'mcp-streamable-http',
        'toolId': definition.toolId,
        'functionName': definition.functionName,
        'arguments': functionCall.arguments,
        'riskLevel': definition.riskLevel.wireName,
        'idempotencyKey': _toolIdempotencyKey(pending.request, callId),
        'approvalMode': pending.request.toolPolicy.approvalMode.wireName,
        'authorization': 'approved_or_auto_allowed',
      },
      callId: callId,
    );
    try {
      pending.request.control?.throwIfInterrupted();
      final router = toolRouter;
      if (router == null) {
        throw const DeepSeekModelException(
          'No ToolRouter is attached to DeepSeekModelExecutor',
        );
      }
      final returned = await _executeTool(
        router,
        ToolRoute(
          toolId: definition.toolId,
          functionName: definition.functionName,
          remoteFunctionName: definition.remoteFunctionName,
          sideEffect: definition.sideEffect,
        ),
        functionCall,
        pending.request,
      );
      pending.request.control?.throwIfInterrupted();
      final result = Map<String, Object?>.from(returned.result);
      _addToolCall(
        pending,
        definition,
        callId,
        status: 'completed',
        startedAt: startedAt,
        completedAt: DateTime.now().toUtc(),
        receiptStatus: 'completed',
        sideEffectStatus: definition.sideEffect
            ? 'completed'
            : 'not_applicable',
      );
      await _emitPending(
        pending,
        HarnessEventType.toolData,
        EventLifecycle.completed,
        <String, Object?>{
          'provider': 'deepseek',
          'toolId': definition.toolId,
          'functionName': definition.functionName,
          'result': result,
        },
        callId: callId,
      );
      await _emitPending(
        pending,
        HarnessEventType.toolCompleted,
        EventLifecycle.completed,
        <String, Object?>{
          'provider': 'deepseek',
          'toolId': definition.toolId,
          'functionName': definition.functionName,
          'idempotencyKey': _toolIdempotencyKey(pending.request, callId),
          'sideEffectStatus': definition.sideEffect
              ? 'completed'
              : 'not_applicable',
        },
        callId: callId,
      );
      return DeepSeekMcpToolResult(result: result);
    } on ExecutionCancelled {
      await _emitToolFailure(
        pending,
        definition,
        callId,
        'Tool call was cancelled',
        code: 'tool_cancelled',
      );
      _addToolCall(
        pending,
        definition,
        callId,
        status: 'cancelled',
        startedAt: startedAt,
        completedAt: DateTime.now().toUtc(),
        receiptStatus: 'unknown',
        sideEffectStatus: 'unknown',
        error: HarnessError(
          code: 'tool_cancelled',
          message: 'Tool call was cancelled',
          source: 'execution_control',
        ),
      );
      return _failedToolResult('Tool call was cancelled');
    } on ExecutionTimedOut catch (error) {
      await _emitToolFailure(
        pending,
        definition,
        callId,
        error.toString(),
        code: 'tool_timeout',
      );
      _addToolCall(
        pending,
        definition,
        callId,
        status: 'failed',
        startedAt: startedAt,
        completedAt: DateTime.now().toUtc(),
        receiptStatus: definition.sideEffect ? 'unknown' : 'failed',
        sideEffectStatus: definition.sideEffect ? 'unknown' : 'not_observed',
        error: HarnessError(
          code: 'tool_timeout',
          message: error.toString(),
          source: 'tool_runtime',
          retryable: !definition.sideEffect,
        ),
      );
      return _failedToolResult(error.toString());
    } catch (error) {
      await _emitToolFailure(
        pending,
        definition,
        callId,
        error.toString(),
        code: 'tool_call_failed',
      );
      _addToolCall(
        pending,
        definition,
        callId,
        status: 'failed',
        startedAt: startedAt,
        completedAt: DateTime.now().toUtc(),
        receiptStatus: definition.sideEffect ? 'unknown' : 'failed',
        sideEffectStatus: definition.sideEffect ? 'unknown' : 'not_observed',
        error: HarnessError(
          code: 'tool_call_failed',
          message: error.toString(),
          source: 'tool_runtime',
          retryable: !definition.sideEffect,
        ),
      );
      return _failedToolResult(error.toString());
    }
  }

  Future<bool> _authorizeTool(
    _PendingDeepSeekTurn pending,
    ToolDefinition definition,
    FunctionCall functionCall, {
    bool forceHumanApproval = false,
    String? reason,
  }) async {
    final cached = pending.approvals[functionCall.id];
    // ACP approval may precede MCP execution. A corrected write needs
    // its own decision even when the transport reuses a call ID.
    final guarded = definition.workspaceArgumentCheck != null;
    final signature = guarded
        ? jsonEncode([
            definition.toolId,
            functionCall.name,
            toolCallArgumentsFingerprint(functionCall),
          ])
        : null;
    if (cached != null &&
        (!cached ||
            !guarded ||
            pending.approvedSignatures[functionCall.id] == signature)) {
      return cached;
    }
    if (!forceHumanApproval &&
        !pending.request.toolPolicy.requiresApproval(
          riskLevel: definition.riskLevel,
          sideEffect: definition.sideEffect,
          workspaceRequiresApprovalForSideEffects:
              pending
                  .request
                  .workspaceContext
                  ?.accessPolicy
                  .requireApprovalForSideEffects ==
              true,
        )) {
      pending.approvals[functionCall.id] = true;
      return true;
    }
    final payload = <String, Object?>{
      'provider': 'deepseek',
      'toolId': definition.toolId,
      'functionName': definition.functionName,
      'riskLevel': definition.riskLevel.wireName,
      'approvalMode': pending.request.toolPolicy.approvalMode.wireName,
      'functionCall': functionCall.toJson(),
      if (reason != null) 'reason': reason,
      if (forceHumanApproval) 'nativePermissionRequest': true,
    };
    await _emitPending(
      pending,
      HarnessEventType.approvalRequired,
      EventLifecycle.info,
      payload,
      callId: functionCall.id,
    );
    var approved = false;
    String? approvalError;
    final handler = pending.request.approveToolCall;
    if (handler == null) {
      approvalError =
          'No Harness approval handler is configured for DeepSeek tool calls';
    } else {
      try {
        pending.request.control?.throwIfInterrupted();
        approved = await handler(definition, functionCall);
        pending.request.control?.throwIfInterrupted();
      } catch (error) {
        approvalError = error.toString();
      }
    }
    await _emitPending(
      pending,
      HarnessEventType.approvalResolved,
      approved ? EventLifecycle.completed : EventLifecycle.failed,
      <String, Object?>{
        ...payload,
        'approved': approved,
        if (approvalError != null) 'error': approvalError,
      },
      callId: functionCall.id,
    );
    if (approved && signature != null) {
      pending.approvedSignatures[functionCall.id] = signature;
    }
    pending.approvals[functionCall.id] = approved;
    return approved;
  }

  Future<ToolReturn> _executeTool(
    ToolRouter router,
    ToolRoute route,
    FunctionCall functionCall,
    ModelRequest request,
  ) {
    final context = ToolExecutionContext(
      idempotencyKey: _toolIdempotencyKey(request, functionCall.id),
      callId: functionCall.id,
      threadId: request.threadId,
      turnId: request.turnId,
      runId: request.runId,
      runLeaseId: request.runLeaseId,
      stepId: request.stepId,
      sideEffect: route.sideEffect,
      workspaceContext: request.workspaceContext,
      workspaceBindingVersion: request.workspaceBindingVersion,
    );
    final operation = router is ToolExecutionCoordinator
        ? router.executeReliable(
            route,
            functionCall,
            context: context,
            timeout: request.limits.toolTimeout,
            control: request.control,
          )
        : router is ContextualToolRouter
        ? (router as ContextualToolRouter).executeWithContext(
            route,
            functionCall,
            context: context,
          )
        : router.execute(route, functionCall);
    final futures = <Future<ToolReturn>>[
      operation,
      Future<ToolReturn>.delayed(
        request.limits.toolTimeout,
        () => throw const ExecutionTimedOut('tool'),
      ),
    ];
    final control = request.control;
    if (control != null) {
      futures.add(
        control.whenCancelled.then<ToolReturn>(
          (_) => throw const ExecutionCancelled(),
        ),
      );
    }
    return Future.any(futures);
  }

  Future<void> _handleNotification(Map<String, Object?> message) async {
    final method = _readString(message, 'method');
    if (method != 'session/update') return;
    final params = _asObjectMap(message['params']);
    final sessionId = _readString(params, 'sessionId');
    final pending = sessionId == null ? null : _pendingBySession[sessionId];
    if (pending == null) return;
    final update = _asObjectMap(params['update']);
    final updateType = _readString(update, 'sessionUpdate');
    switch (updateType) {
      case 'agent_thought_chunk':
        final text = _contentText(update['content']);
        if (text.isEmpty) return;
        pending.thoughts.write(text);
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.delta,
          <String, Object?>{
            'provider': 'deepseek',
            'kind': 'thought',
            'text': text,
            'sessionUpdate': updateType,
          },
        );
      case 'agent_message_chunk':
        final text = _contentText(update['content']);
        if (text.isEmpty) return;
        pending.text.write(text);
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.delta,
          <String, Object?>{
            'provider': 'deepseek',
            'kind': 'message',
            'text': text,
            'messageId': _readString(update, 'messageId'),
            'sessionUpdate': updateType,
          },
        );
      case 'tool_call':
        final callId = _readString(update, 'toolCallId');
        if (callId == null || callId.isEmpty) return;
        final title = _readString(update, 'title') ?? '';
        final functionName = _toolNameFromTitle(pending.request.tools, title);
        pending.observations[callId] = _DeepSeekToolObservation(
          functionName: functionName,
          arguments: _asObjectMap(update['rawInput']),
        );
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.info,
          <String, Object?>{
            'provider': 'deepseek',
            'kind': 'tool_call',
            'sessionUpdate': updateType,
            'toolCallId': callId,
            'title': title,
            'rawInput': update['rawInput'],
          },
          callId: callId,
        );
      case 'tool_call_update':
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.info,
          <String, Object?>{
            'provider': 'deepseek',
            'kind': 'tool_call_update',
            'sessionUpdate': updateType,
            'toolCallId': _readString(update, 'toolCallId'),
            'status': _readString(update, 'status'),
            'content': update['content'],
          },
          callId: _readString(update, 'toolCallId'),
        );
      case 'usage_update':
        final used = _readInt(update, 'used');
        final size = _readInt(update, 'size');
        if (used != null) pending.contextUsed = used;
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.info,
          <String, Object?>{
            'provider': 'deepseek',
            'kind': 'usage',
            'sessionUpdate': updateType,
            'used': used,
            'size': size,
          },
        );
      default:
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.info,
          <String, Object?>{
            'provider': 'deepseek',
            'sessionUpdate': updateType,
            'update': update,
          },
        );
    }
  }

  Future<void> _emitToolFailure(
    _PendingDeepSeekTurn pending,
    ToolDefinition definition,
    String callId,
    String message, {
    required String code,
  }) {
    return _emitPending(
      pending,
      HarnessEventType.toolFailed,
      EventLifecycle.failed,
      <String, Object?>{
        'provider': 'deepseek',
        'code': code,
        'message': message,
        'toolId': definition.toolId,
        'functionName': definition.functionName,
        'idempotencyKey': _toolIdempotencyKey(pending.request, callId),
        'sideEffectStatus': definition.sideEffect
            ? 'unknown'
            : 'not_applicable',
      },
      callId: callId,
    );
  }

  void _addToolCall(
    _PendingDeepSeekTurn pending,
    ToolDefinition definition,
    String callId, {
    required String status,
    required DateTime startedAt,
    DateTime? completedAt,
    String? receiptStatus,
    String? sideEffectStatus,
    HarnessError? error,
  }) {
    pending.toolCalls.add(
      ToolCallRecord(
        callId: callId,
        toolId: definition.toolId,
        functionName: definition.functionName,
        status: status,
        startedAt: startedAt,
        completedAt: completedAt,
        idempotencyKey: _toolIdempotencyKey(pending.request, callId),
        receiptStatus: receiptStatus,
        sideEffectStatus: sideEffectStatus,
        error: error,
      ),
    );
  }

  List<ToolDefinition> _visibleTools(ModelRequest request) {
    final visible = request.tools
        .where(
          (tool) => tool.available && request.toolPolicy.canExpose(tool.toolId),
        )
        .toList(growable: false);
    final names = <String>{};
    for (final tool in visible) {
      if (!names.add(tool.functionName)) {
        throw DeepSeekModelException(
          'DeepSeek MCP tool names must be unique: ${tool.functionName}',
        );
      }
    }
    return visible;
  }

  ToolDefinition? _findTool(List<ToolDefinition> tools, String name) {
    for (final tool in tools) {
      if (tool.available && tool.functionName == name) return tool;
    }
    if (name.startsWith('mcp__agentos__')) {
      final suffix = name.substring('mcp__agentos__'.length);
      for (final tool in tools) {
        if (tool.available && tool.functionName == suffix) return tool;
      }
    }
    return null;
  }

  String _toolNameFromTitle(List<ToolDefinition> tools, String title) {
    final exact = _findTool(tools, title);
    if (exact != null) return exact.functionName;
    for (final tool in tools) {
      if (title.endsWith('__${tool.functionName}')) return tool.functionName;
    }
    return title;
  }

  String _sessionCwd(
    ModelRequest request,
    Map<String, Object?> providerOptions,
  ) {
    final value =
        request.workspaceContext?.workingDirectory ??
        _readString(providerOptions, 'deepseekCwd') ??
        _readString(providerOptions, 'cwd') ??
        Directory.current.path;
    if (!pathIsAbsolute(value)) {
      throw DeepSeekModelException(
        'DeepSeek ACP session cwd must be absolute: $value',
      );
    }
    return value;
  }

  Map<String, String> _environmentOverrides(
    ModelRequest request,
    Map<String, Object?> providerOptions,
  ) {
    final result = <String, String>{};
    final baseUrl =
        _readString(providerOptions, 'deepseekBaseUrl') ??
        (request.llmConfig.baseUrl.trim().isEmpty
            ? null
            : request.llmConfig.baseUrl.trim());
    if (baseUrl != null && baseUrl.isNotEmpty) {
      result['DEEPSEEK_BASE_URL'] = baseUrl;
    }
    return result;
  }

  Future<void> _cancelSession(String? sessionId) async {
    if (sessionId == null || !client.isInitialized) return;
    try {
      await client.notify('session/cancel', <String, Object?>{
        'sessionId': sessionId,
      });
    } catch (_) {
      // The Harness interruption remains authoritative when the child exits.
    }
  }

  Future<void> _closeSession(String sessionId) async {
    if (!client.isInitialized) return;
    try {
      await client.request('session/close', <String, Object?>{
        'sessionId': sessionId,
      });
    } catch (_) {
      // Session teardown is best effort after a failed or cancelled prompt.
    }
  }

  Future<T> _raceWithControl<T>(
    Future<T> operation,
    ExecutionControl? control, {
    Future<void> Function()? onCancel,
  }) {
    if (control == null) return operation;
    return Future.any<T>(<Future<T>>[
      operation,
      control.whenCancelled.then<T>((_) async {
        if (onCancel != null) await onCancel();
        throw const ExecutionCancelled();
      }),
    ]);
  }

  Future<void> _emitPending(
    _PendingDeepSeekTurn pending,
    HarnessEventType type,
    EventLifecycle lifecycle,
    Map<String, Object?> payload, {
    String? callId,
  }) async {
    if (pending.request.control?.cancelRequested == true &&
        lifecycle != EventLifecycle.failed) {
      return;
    }
    await pending.events(
      HarnessEvent(
        eventId: _eventId(pending.request),
        threadId: pending.request.threadId ?? pending.harnessThreadId,
        turnId: pending.request.turnId,
        runId: pending.request.runId,
        stepId: pending.request.stepId,
        callId: callId,
        sequence: 0,
        timestamp: DateTime.now().toUtc(),
        type: type,
        lifecycle: lifecycle,
        payload: payload,
      ),
    );
  }

  HarnessEvent _requestEvent(
    ModelRequest request, {
    required EventLifecycle lifecycle,
    required Map<String, Object?> payload,
  }) {
    return HarnessEvent(
      eventId: _eventId(request),
      threadId: request.threadId ?? 'local-thread',
      turnId: request.turnId,
      runId: request.runId,
      stepId: request.stepId,
      sequence: 0,
      timestamp: DateTime.now().toUtc(),
      type: HarnessEventType.agentChunk,
      lifecycle: lifecycle,
      payload: payload,
    );
  }

  String _eventId(ModelRequest request) {
    _eventCounter++;
    final scope =
        request.runId ?? request.turnId ?? request.threadId ?? 'local';
    return '$scope:deepseek:$_eventCounter';
  }

  String _toolIdempotencyKey(ModelRequest request, String callId) =>
      '${request.idempotencyKey ?? request.runId ?? request.threadId ?? 'local'}:deepseek-tool:$callId';

  List<Map<String, Object?>> _promptFor(
    ModelRequest request, {
    ProviderSessionBinding? binding,
  }) {
    final selected = providerSessionInput(request.messages, binding);
    final messages = client.supportsImagePrompts
        ? ModelCapabilityGate.messagesForModel(
            messages: selected,
            capabilities: request.modelCapabilities,
          )
        : ModelCapabilityGate.withoutHistoricalImages(selected);
    ModelCapabilityGate.validateMessages(
      messages: messages,
      capabilities: request.modelCapabilities,
    );
    if (!client.supportsImagePrompts &&
        messages.any((message) => message.hasMedia)) {
      throw const ModelProviderCapabilityException(
        'This DeepSeek ACP connection does not advertise image input. Select a vision-capable model and runtime.',
      );
    }
    return [
      for (final part in providerPromptParts(
        messages,
        includeToolCallIds: true,
      ))
        switch (part) {
          TextContentPart() => {'type': 'text', 'text': part.text},
          ImageContentPart() => _acpImage(part.source),
        },
    ];
  }

  ModelFinishReason _finishReason(String stopReason) {
    switch (stopReason) {
      case 'max_tokens':
        return ModelFinishReason.length;
      case 'end_turn':
        return ModelFinishReason.stop;
      default:
        return ModelFinishReason.unknown;
    }
  }

  void _ensureOpen() {
    if (_closed) throw StateError('DeepSeekModelExecutor is closed');
  }
}

/// Matches Chat requests to ACP sessions without sharing user credentials with ACP.
final class _SharedDeepSeekModelKit {
  final models = <String, Map<String, Object?>>{};
  final routeKey = NativeModelProxy.newRouteKey();
  final proxy = NativeModelProxy();
  final active = <String, LLMConfig>{};

  final _registryClient = HttpClient();
  ({String key, Completer<int> port})? _control;

  Map<String, Object?> get bootstrap => {
    'id': 'agentos-bootstrap-$routeKey',
    'contextWindow': 8192,
    'maxTokens': 1024,
    'input': ['text', 'image'],
  };

  List<Map<String, Object?>> catalog(Iterable<Map<String, Object?>> models) => [
    bootstrap,
    ...models,
  ];

  ({String key, Completer<int> port}) prepareControl() =>
      _control = (key: NativeModelProxy.newRouteKey(), port: Completer<int>());

  Future<void> register(
    Iterable<Map<String, Object?>> models,
    Duration timeout,
  ) => _register(models).timeout(timeout);

  Future<void> _register(Iterable<Map<String, Object?>> models) async {
    final control = _control!;
    final port = await control.port.future;
    final request = await _registryClient.post('127.0.0.1', port, '/models');
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    request.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer ${control.key}',
    );
    request.write(jsonEncode(catalog(models)));
    final response = await request.close();
    await response.drain<void>();
    if (response.statusCode != HttpStatus.noContent) {
      throw const DeepSeekModelException(
        'DeepSeek ACP could not register the model',
      );
    }
  }

  Future<void> close() async {
    _registryClient.close(force: true);
    await proxy.close();
  }

  Future<void> forward(HttpRequest request) async {
    final control = _control;
    if (control != null &&
        request.method == 'POST' &&
        request.uri.path == '/$routeKey/registry-ready' &&
        request.headers.value(HttpHeaders.authorizationHeader) ==
            'Bearer ${control.key}') {
      final body = await NativeModelProxy.readBody(request);
      final port = body['port'];
      if (port is! int ||
          port < 1 ||
          port > 65535 ||
          control.port.isCompleted) {
        return NativeModelProxy.reject(request, HttpStatus.badRequest);
      }
      control.port.complete(port);
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }

    if (request.method != 'POST' ||
        request.uri.path != '/$routeKey/v1/chat/completions' ||
        request.headers.value(HttpHeaders.authorizationHeader) !=
            'Bearer $routeKey') {
      return NativeModelProxy.reject(request, HttpStatus.notFound);
    }
    final body = await NativeModelProxy.readBody(request);
    // pi-ai includes the ACP session ID as a cache key on this internal
    // route. The real upstream receives neither our routing key nor this ID.
    final config = active[body.remove('prompt_cache_key')];
    if (config == null || body['model'] != config.model) {
      return NativeModelProxy.reject(request, HttpStatus.notFound);
    }
    body.remove('prompt_cache_retention');
    return proxy.forward(request, config, 'chat/completions', body: body);
  }
}

// Loaded by ACP as an independent Cordis extension. Update the effective
// provider entry in memory so Desktop profile settings stay untouched.
const _deepSeekModelRegistryPlugin = r'''
import { createServer } from 'node:http'

export const inject = ['loader', 'llm']

export function apply(ctx) {
  if (process.env.AGENTOS_HARNESS_CLOUD_NATIVE === '1') {
    ctx.on('tools/pre-execute', async () => ({
      kind: 'deny',
      reason: 'Native tools are unavailable in Cloud Harness',
    }))
  }
  const key = process.env.AGENTOS_DSH_MODEL_REGISTRY_KEY
  const ready = process.env.AGENTOS_DSH_MODEL_REGISTRY_READY
  let writes = Promise.resolve()
  const server = createServer(async (req, res) => {
    if (req.method !== 'POST' || req.url !== '/models' ||
        req.headers.authorization !== 'Bearer ' + key) {
      res.writeHead(404).end()
      return
    }
    try {
      const chunks = []
      for await (const chunk of req) chunks.push(chunk)
      const models = JSON.parse(Buffer.concat(chunks).toString('utf8'))
      // Keep edits ordered even when Dart has timed out waiting for an
      // earlier registration. New turns already have their own LLM snapshot.
      const write = writes.then(async () => {
        const entry = [...ctx.loader.entries()].find(row => row.options.id === 'llm-pi-ai')
        const before = entry.options.config
        const providers = before.providers
        await entry.update({ config: {
          ...before,
          providers: {
            ...providers,
            'agentos-modelkit': { ...providers['agentos-modelkit'], models },
          },
        } })
        await entry.fiber.await()
        const registered = new Set((await ctx.llm.listModels('agentos-modelkit')).map(model => model.id))
        return models.every(model => registered.has(model.id))
      })
      writes = write.catch(() => {})
      res.writeHead(await write ? 204 : 422).end()
    } catch {
      res.writeHead(500).end()
    }
  })
  server.listen(0, '127.0.0.1', async () => {
    try {
      await fetch(ready, {
        method: 'POST',
        headers: { authorization: 'Bearer ' + key, 'content-type': 'application/json' },
        body: JSON.stringify({ port: server.address().port }),
      })
    } catch {
      server.close()
    }
  })
  ctx.effect(() => () => server.close())
}
''';

typedef _ModelKitBinding = ({
  String baseUrl,
  String? environmentBaseUrl,
  String? apiKey,
  String model,
  int? contextWindow,
  int maxTokens,
  bool reasoning,
  bool vision,
});

Map<String, Object?> _acpImage(MediaReference source) {
  if (source.kind == MediaReferenceKind.base64) {
    return {
      'type': 'image',
      'mimeType': source.mimeType ?? 'image/jpeg',
      'data': source.value,
    };
  }
  if (source.kind == MediaReferenceKind.url) {
    final header = RegExp(r'^data:(image/[a-zA-Z0-9.+-]+);base64,')
        .firstMatch(source.value);
    if (header != null) {
      return {
        'type': 'image',
        'mimeType': header[1],
        'data': source.value.substring(header.end),
      };
    }
  }
  throw const ModelProviderCapabilityException(
    'DeepSeek ACP requires inline image data. Attach the image as base64 or an image data URL.',
  );
}

final class _ModelKitWorker {
  final DeepSeekModelExecutor executor;
  final Directory patchDirectory;
  Future<void>? _closing;

  _ModelKitWorker(this.executor, this.patchDirectory);

  Future<void> close() => _closing ??= _dispose();

  Future<void> _dispose() async {
    try {
      await executor.close();
    } finally {
      await _removePatchDirectory(patchDirectory);
    }
  }
}

Future<void> _removePatchDirectory(Directory directory) async {
  try {
    await directory.delete(recursive: true);
  } on FileSystemException {
    // A scratch directory cleanup failure must not invalidate a model result.
  }
}

final class _PendingDeepSeekTurn {
  final ModelRequest request;
  final AgentEventSink events;
  final String harnessThreadId;
  final StringBuffer text = StringBuffer();
  final StringBuffer thoughts = StringBuffer();
  final List<ToolCallRecord> toolCalls = <ToolCallRecord>[];
  final Map<String, _DeepSeekToolObservation> observations =
      <String, _DeepSeekToolObservation>{};
  final Map<String, String> approvedSignatures = {};
  final Map<String, bool> approvals = <String, bool>{};
  ModelUsage usage = const ModelUsage();
  String? sessionId;
  int toolCallCount = 0;
  int? contextUsed;

  _PendingDeepSeekTurn({
    required this.request,
    required this.events,
    required this.harnessThreadId,
  });

  String callIdFor(String rawName, int sequence) {
    for (final entry in observations.entries) {
      final observation = entry.value;
      if (!observation.consumed && observation.functionName == rawName) {
        observation.consumed = true;
        return entry.key;
      }
    }
    return 'deepseek-tool-$sequence';
  }
}

final class _DeepSeekToolObservation {
  final String functionName;
  final Map<String, Object?> arguments;
  bool consumed = false;

  _DeepSeekToolObservation({
    required this.functionName,
    required this.arguments,
  });
}

DeepSeekMcpToolResult _failedToolResult(String message) =>
    DeepSeekMcpToolResult(
      result: <String, Object?>{'error': message},
      isError: true,
    );

String? _readString(Map<String, Object?> map, String key) {
  final value = map[key];
  return value is String ? value : null;
}

int? _readInt(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is num) return value.toInt();
  return value is String ? int.tryParse(value) : null;
}

bool? _readBool(Map<String, Object?> map, String key) {
  final value = map[key];
  return value is bool ? value : null;
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  return const <String, Object?>{};
}

List<Object?> _asList(Object? value) =>
    value is List ? List<Object?>.from(value) : const <Object?>[];

String _contentText(Object? value) {
  final content = _asObjectMap(value);
  return _readString(content, 'text') ?? '';
}

bool _containsModelValue(Map<String, Object?> option, String desired) {
  final groups = _asList(option['options']);
  for (final groupValue in groups) {
    final group = _asObjectMap(groupValue);
    for (final entry in _asList(group['options'])) {
      if (_readString(_asObjectMap(entry), 'value') == desired) return true;
    }
  }
  return false;
}

bool _containsFlatOption(Map<String, Object?> option, String desired) {
  for (final entry in _asList(option['options'])) {
    if (_readString(_asObjectMap(entry), 'value') == desired) return true;
  }
  return false;
}

bool pathIsAbsolute(String value) {
  if (value.startsWith('/')) return true;
  // Windows paths are accepted for callers embedding the adapter on Windows.
  return RegExp(r'^[A-Za-z]:[\\/]').hasMatch(value);
}

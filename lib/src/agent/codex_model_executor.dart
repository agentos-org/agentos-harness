import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:opentool_dart/opentool_client.dart';
import 'package:crypto/crypto.dart';

import '../api/harness_result.dart';
import '../control/execution_control.dart';
import '../events/harness_event.dart';
import '../persistence/provider_session_store.dart';
import '../context/llm_config.dart';
import '../native/native_model_proxy.dart';
import '../tools/tool_arguments.dart';
import '../tools/tool_catalog.dart';
import '../tools/tool_policy.dart';
import '../tools/tool_receipts.dart';
import '../tools/tool_router.dart';
import '../codex/codex_app_server_client.dart';
import '../codex/codex_relay.dart';
import '../codex/codex_process_retention.dart';
import 'content_part.dart';
import 'model_capabilities.dart';
import 'model_executor.dart';
import 'provider_session_context.dart';

/// A provider adapter error raised by the Codex app-server integration.
final class CodexModelException implements Exception {
  final String message;
  final Object? cause;

  const CodexModelException(this.message, {this.cause});

  @override
  String toString() => 'CodexModelException: $message';
}

/// Runs one Harness model boundary through a long-lived Codex app-server.
///
/// The Harness remains the owner of the HTTP API, Run lifecycle, context
/// selection, and outer event journal. Codex owns the provider-side turn and
/// can call the selected Harness tools through the app-server's experimental
/// `dynamicTools` / `item/tool/call` protocol.
///
/// Threads are ephemeral by default. A host can enable persistent native
/// sessions and supply [sessionStore] to resume them across restarts.
///
/// When [relaySupervisor] or [relayOptions] is supplied, `LLMConfig.baseUrl`
/// is interpreted as the upstream Chat Completions base URL and the resolved
/// relay Responses URL is sent to Codex. Without a relay, the base URL keeps
/// the direct Codex Responses semantics for callers that manage that endpoint
/// themselves.
final class CodexModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final CodexAppServerClient client;
  final CodexRelaySupervisor? relaySupervisor;
  final bool emitLifecycleEvents;
  final bool ephemeralThreads;
  final ProviderSessionStore? sessionStore;
  final bool _ownsClient;
  final bool _ownsRelaySupervisor;
  final Map<String, _CodexThreadState> _threads = <String, _CodexThreadState>{};
  final Map<String, _PendingCodexTurn> _pendingByCodexThread =
      <String, _PendingCodexTurn>{};
  final Map<String, _PendingCodexTurn> _pendingByCodexTurn =
      <String, _PendingCodexTurn>{};

  // A Codex app-server binds its credential for its entire lifetime. Keep
  // native Responses sessions separate from the process used for relay calls.
  final _responsesExecutors = <String, _ResponsesWorker>{};
  late final CodexProcessRetention _retention;
  final _SharedCodexModelKit? _sharedModelKit;

  ToolRouter? toolRouter;
  late final StreamSubscription<Map<String, Object?>> _notificationSubscription;
  Future<void> _notificationTail = Future<void>.value();
  var _eventCounter = 0;
  bool _closed = false;

  CodexModelExecutor({
    CodexAppServerClient? client,
    CodexAppServerOptions? options,
    CodexRelaySupervisor? relaySupervisor,
    CodexRelayOptions? relayOptions,
    CodexProcessRetention? processRetention,
    bool shareModelKitResponses = false,
    bool shareModelKitChat = false,
    this.toolRouter,
    this.emitLifecycleEvents = true,
    this.ephemeralThreads = true,
    this.sessionStore,
  }) : client = client ?? CodexAppServerClient(options: options),
       relaySupervisor =
           relaySupervisor ??
           (relayOptions == null
               ? null
               : CodexRelaySupervisor(
                   options: relayOptions,
                   retention: processRetention,
                 )),
       _sharedModelKit = shareModelKitResponses || shareModelKitChat
           ? _SharedCodexModelKit(shareModelKitResponses, shareModelKitChat)
           : null,
       _ownsClient = client == null,
       _ownsRelaySupervisor = relaySupervisor == null && relayOptions != null {
    _retention =
        this.relaySupervisor?.retention ??
        processRetention ??
        CodexProcessRetention.fromEnvironment();
    this.client.serverRequestHandler = _handleServerRequest;
    this.client.onDisconnect = (error) {
      _threads.clear();
      _failPendingTurns(error);
    };
    _notificationSubscription = this.client.notifications.listen((message) {
      _notificationTail = _notificationTail.then<void>((_) async {
        try {
          await _handleNotification(message);
        } catch (_) {
          // A diagnostic/event sink must not stop the protocol reader. The
          // turn itself is completed by a protocol response or timeout.
        }
      });
    });
  }

  /// Attaches the engine's coordinated router after engine construction.
  ///
  /// This is useful for the native server composition: the engine creates its
  /// durable [ToolExecutionCoordinator] internally, so the Codex adapter can
  /// use that exact coordinator for dynamic tool calls as well.
  void attachToolRouter(ToolRouter router) {
    if (_closed) throw StateError('CodexModelExecutor is closed');
    toolRouter = router;
    for (final worker in _responsesExecutors.values) {
      worker.executor.attachToolRouter(router);
    }
  }

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    _ensureOpen();
    final shared = _sharedModelKit;
    final options = request.llmConfig.providerOptions ?? const {};
    final direct = _isModelKitResponses(request);
    final relay = relaySupervisor;
    if (shared != null &&
        request.threadId != null &&
        request.llmConfig.provider == 'agentos' &&
        (direct
            ? shared.responses
            : shared.chat &&
                  relay != null &&
                  !_codexRelayDisabled(options) &&
                  relay.options.baseUrl == null &&
                  _readString(options, 'codexRelayBaseUrl') == null &&
                  _readString(options, 'codexResponsesBaseUrl') == null)) {
      final routed = await shared.attach(request, direct ? null : relay);
      try {
        return await _complete(routed, events: events);
      } finally {
        shared.detach(request);
      }
    }
    if (direct) {
      final binding = _responsesBindingId(request);
      final worker = _responsesExecutors.putIfAbsent(
        binding,
        () => _ResponsesWorker(
          CodexModelExecutor(
            options: _responsesProcessOptions(request),
            toolRouter: toolRouter,
            emitLifecycleEvents: emitLifecycleEvents,
            ephemeralThreads: ephemeralThreads,
            sessionStore: sessionStore,
            processRetention: _retention,
          ),
        ),
      );
      _retention.activate(worker);
      worker.users++;
      try {
        return await worker.executor._complete(request, events: events);
      } finally {
        worker.users--;
        if (!_closed && worker.users == 0) {
          Future<void> retire() {
            _responsesExecutors.remove(binding);
            return worker.executor._close(waitForEvictions: false);
          }

          if (worker.executor.client.isInitialized) {
            _retention.release(worker, retire);
          } else {
            await retire();
          }
        }
      }
    }
    if (relay == null || _codexRelayDisabled(options)) {
      return _complete(request, events: events);
    }
    final lease = await relay.acquire(
      upstreamBaseUrl: request.llmConfig.baseUrl,
      apiKey: request.llmConfig.apiKey,
      explicitBaseUrl:
          _readString(options, 'codexRelayBaseUrl') ??
          _readString(options, 'codexResponsesBaseUrl'),
    );
    try {
      return await _complete(request, events: events, relayLease: lease);
    } finally {
      lease.release();
    }
  }

  Future<ModelResponse> _complete(
    ModelRequest request, {
    CodexRelayLease? relayLease,
    required AgentEventSink events,
  }) async {
    final providerOptions = request.llmConfig.providerOptions ?? const {};
    final requestThreadId =
        request.threadId ?? request.runId ?? request.turnId ?? 'local-thread';
    final providerThreadKey = _providerThreadKey(request);

    if (request.tools.isNotEmpty &&
        request.modelCapabilities?.supportsToolCall == false) {
      throw const ModelProviderCapabilityException(
        'The bound Codex model does not advertise dynamic tool support',
      );
    }

    if (emitLifecycleEvents) {
      await events(
        _requestEvent(
          request,
          lifecycle: EventLifecycle.started,
          payload: <String, Object?>{
            'provider': 'codex',
            'model': request.llmConfig.model,
            'transport':
                relaySupervisor == null || _codexRelayDisabled(providerOptions)
                ? 'app-server-stdio'
                : 'app-server-stdio+codex-relay',
            'ephemeral':
                _readBool(providerOptions, 'codexEphemeral') ??
                ephemeralThreads,
            'dynamicToolCount': request.tools
                .where((tool) => tool.available)
                .length,
          },
        ),
      );
    }

    try {
      request.control?.throwIfInterrupted();
      final state = await _ensureThread(request, providerThreadKey, relayLease);
      final codexThreadId = state.codexThreadId;
      if (codexThreadId == null) {
        throw const CodexModelException(
          'Codex app-server did not return a thread ID',
        );
      }
      if (_pendingByCodexThread.containsKey(codexThreadId)) {
        throw CodexModelException(
          'Codex thread $codexThreadId already has an active turn',
        );
      }

      final pending = _PendingCodexTurn(
        request: request,
        events: events,
        harnessThreadId: requestThreadId,
        codexThreadId: codexThreadId,
      );
      // A disconnect can complete the turn while turn/start is still awaiting
      // its acknowledgement. The normal await below still observes the error.
      pending.completer.future.ignore();
      _pendingByCodexThread[codexThreadId] = pending;

      try {
        final response = await client.request(
          'turn/start',
          _turnStartParams(request, codexThreadId, state),
        );
        final codexTurnId = _readNestedString(response, 'turn', 'id');
        if (codexTurnId == null || codexTurnId.isEmpty) {
          throw const CodexModelException(
            'Codex app-server did not return a turn ID',
          );
        }
        pending.codexTurnId = codexTurnId;
        _pendingByCodexTurn[codexTurnId] = pending;
        state.hasStartedTurn = true;
        if (pending.completer.isCompleted) {
          _pendingByCodexTurn.remove(codexTurnId);
        }
      } catch (_) {
        _removePending(pending);
        rethrow;
      }

      final result = await pending.completer.future;
      final binding = state.binding;
      if (binding != null && sessionStore != null) {
        final started = binding.started(
          assistantDigest: providerAssistantDigest(result.message?.content),
        );
        await sessionStore!.write(started);
        state.binding = started;
      }
      return result;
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
              'provider': 'codex',
              'model': request.llmConfig.model,
              'error': error.toString(),
            },
          ),
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    final routed = _sharedModelKit?.requestFor(request);
    if (routed != null) {
      await _cancel(routed);
      return;
    }
    if (_isModelKitResponses(request)) {
      await _responsesExecutors[_responsesBindingId(request)]?.executor._cancel(
        request,
      );
      return;
    }
    await _cancel(request);
  }

  Future<void> _cancel(ModelRequest request) async {
    final state = _threads[_providerThreadKey(request)];
    final codexThreadId = state?.codexThreadId;
    if (codexThreadId == null) return;
    final pending = _pendingByCodexThread[codexThreadId];
    final codexTurnId = pending?.codexTurnId;
    if (codexTurnId == null || !client.isInitialized) return;
    try {
      await client.request('turn/interrupt', <String, Object?>{
        'threadId': codexThreadId,
        'turnId': codexTurnId,
      });
    } catch (_) {
      // The Harness cancellation remains authoritative; interruption is best
      // effort when the app-server is already shutting down.
    }
  }

  void _failPendingTurns(Object error) {
    for (final pending in _pendingByCodexThread.values.toList()) {
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(error);
      }
    }
    _pendingByCodexThread.clear();
    _pendingByCodexTurn.clear();
  }

  Future<void> close() => _close(waitForEvictions: true);

  Future<void> _close({required bool waitForEvictions}) async {
    if (_closed) return;
    _closed = true;
    client.onDisconnect = null;
    _failPendingTurns(const CodexModelException('Codex model executor closed'));
    final workers = _responsesExecutors.values.toList();
    _responsesExecutors.clear();
    for (final worker in workers) {
      _retention.activate(worker);
    }
    await Future.wait(
      workers.map((worker) => worker.executor._close(waitForEvictions: false)),
    );
    await _notificationSubscription.cancel();
    try {
      if (_ownsClient) await client.close();
    } finally {
      await _sharedModelKit?.close();
    }
    if (_ownsRelaySupervisor) await relaySupervisor?.close();
    if (waitForEvictions) await _retention.waitForClosing();
  }

  Future<_CodexThreadState> _ensureThread(
    ModelRequest request,
    String requestThreadId,
    CodexRelayLease? relayLease,
  ) async {
    var state = _threads.putIfAbsent(
      requestThreadId,
      () => _CodexThreadState(),
    );
    final inFlight = state.startFuture;
    if (inFlight != null) {
      await inFlight;
      _validateThreadBinding(request, state);
      return state;
    }
    final managedRouteChanged =
        state.codexThreadId != null &&
        relayLease?.isManaged == true &&
        !identical(state.relayGeneration, relayLease!.generation);
    final previousThreadId = state.codexThreadId;
    if (previousThreadId != null) {
      // A new relay or a rotated token needs a fresh native thread. An
      // already-loaded Codex thread ignores provider overrides on resume.
      if (managedRouteChanged) {
        if (_pendingByCodexThread.containsKey(state.codexThreadId)) {
          throw const CodexModelException(
            'Cannot switch relay during an active turn',
          );
        }
        _validateThreadBinding(request, state, replacingManagedRoute: true);
      }
      final binding = state.binding;
      if (!managedRouteChanged &&
          (binding == null ||
              !providerSessionDiverged(request.messages, binding))) {
        _validateThreadBinding(request, state);
        return state;
      }
      state = _CodexThreadState();
      _threads[requestThreadId] = state;
    }

    final operation = _startThread(
      request,
      requestThreadId,
      state,
      relayLease,
      fresh: managedRouteChanged,
    );
    state.startFuture = operation;
    try {
      await operation;
      if (managedRouteChanged && previousThreadId != null) {
        await client.request('thread/unsubscribe', {
          'threadId': previousThreadId,
        });
      }
    } finally {
      if (identical(state.startFuture, operation)) state.startFuture = null;
    }
    return state;
  }

  Future<void> _startThread(
    ModelRequest request,
    String providerThreadKey,
    _CodexThreadState state,
    CodexRelayLease? relayLease, {
    required bool fresh,
  }) async {
    final providerOptions = request.llmConfig.providerOptions ?? const {};
    await client.start(apiKey: _codexAppServerApiKey(request, providerOptions));
    final dynamicTools = _dynamicTools(request.tools);
    final toolSignature = jsonEncode(dynamicTools);
    final baseUrl = request.llmConfig.baseUrl.trim();
    final codexBaseUrl = relayLease?.baseUrl.isNotEmpty == true
        ? relayLease!.baseUrl
        : _resolveCodexBaseUrl(request, providerOptions);
    final startParams = _threadStartParams(
      request,
      dynamicTools: dynamicTools,
      providerOptions: providerOptions,
      codexBaseUrl: codexBaseUrl,
    );
    final ephemeral = startParams['ephemeral'] == true;
    final bindingParts = [
      baseUrl,
      client.codexHome,
      if (relayLease?.isManaged == true) _responsesBindingId(request),
    ];
    final bindingKey =
        '$providerThreadKey:${sha256.convert(utf8.encode(jsonEncode(bindingParts)))}';
    final previous = ephemeral
        ? null
        : await sessionStore?.read('codex', bindingKey);
    var binding =
        fresh ||
            (previous != null &&
                providerSessionDiverged(request.messages, previous))
        ? null
        : previous;
    Object? response;
    if (binding == null) {
      response = await client.request('thread/start', startParams);
    } else {
      try {
        response = await client.request('thread/resume', <String, Object?>{
          'threadId': binding.sessionId,
          for (final key in [
            'model',
            'modelProvider',
            'cwd',
            'approvalPolicy',
            'sandbox',
            'config',
          ])
            if (startParams.containsKey(key)) key: startParams[key],
        });
      } on CodexProtocolException catch (error) {
        // Codex creates the rollout lazily. A crash before the first turn
        // can leave an index entry with no native file to resume.
        if (binding.hasStartedTurn ||
            !error.message.toLowerCase().contains('no rollout found')) {
          rethrow;
        }
        binding = null;
        response = await client.request('thread/start', startParams);
      }
    }
    final codexThreadId = _readNestedString(response, 'thread', 'id');
    if (codexThreadId == null || codexThreadId.isEmpty) {
      throw const CodexModelException(
        'Codex app-server did not return a thread ID from thread/start',
      );
    }
    if (binding != null && codexThreadId != binding.sessionId) {
      throw const CodexModelException('Codex resumed an unexpected thread');
    }
    if (!ephemeral && sessionStore != null) {
      final threadId =
          request.threadId ?? request.runId ?? request.turnId ?? 'local-thread';
      var next =
          binding ??
          ProviderSessionBinding(
            provider: 'codex',
            threadId: threadId,
            key: bindingKey,
            sessionId: codexThreadId,
            cwd: startParams['cwd'] as String?,
            storageRoot: client.codexHome,
            previousSessionIds: previous == null
                ? const []
                : [...previous.previousSessionIds, previous.sessionId],
          );
      final thread = _asObjectMap(_asObjectMap(response)['thread']);
      state.hasStartedTurn =
          next.hasStartedTurn ||
          (thread['turns'] is List && (thread['turns'] as List).isNotEmpty);
      if (state.hasStartedTurn && !next.hasStartedTurn) next = next.started();
      if (binding == null || next != binding) await sessionStore!.write(next);
      state.binding = next;
    }
    state.codexThreadId = codexThreadId;
    state.baseUrl = baseUrl;
    state.codexBaseUrl = codexBaseUrl;
    state.relayGeneration = relayLease?.generation;
    state.credentialBinding = _responsesBindingId(request);
    state.toolSignature = toolSignature;
    state.threadStartSignature = _threadStartSignature(startParams);
  }

  void _validateThreadBinding(
    ModelRequest request,
    _CodexThreadState state, {
    bool replacingManagedRoute = false,
  }) {
    final baseUrl = request.llmConfig.baseUrl.trim();
    if (state.baseUrl != null && state.baseUrl != baseUrl) {
      throw const CodexModelException(
        'A Codex thread cannot change baseUrl after thread/start; '
        'create a new Harness thread or CodexModelExecutor',
      );
    }
    if (!replacingManagedRoute &&
        state.credentialBinding != _responsesBindingId(request)) {
      throw const CodexModelException(
        'A Codex thread cannot change apiKey after thread/start; '
        'create a new Harness thread or CodexModelExecutor',
      );
    }
    final signature = jsonEncode(_dynamicTools(request.tools));
    if (state.toolSignature != null && state.toolSignature != signature) {
      throw const CodexModelException(
        'Codex dynamic tools are fixed at thread/start; '
        'create a new Harness thread when the selected tool set changes',
      );
    }
    final providerOptions = request.llmConfig.providerOptions ?? const {};
    final startParams = _threadStartParams(
      request,
      dynamicTools: _dynamicTools(request.tools),
      providerOptions: providerOptions,
      codexBaseUrl: state.codexBaseUrl ?? baseUrl,
    );
    if (state.threadStartSignature != null &&
        state.threadStartSignature != _threadStartSignature(startParams)) {
      throw const CodexModelException(
        'Codex thread-scoped runtime options are fixed at thread/start; '
        'create a new Harness thread when provider, cwd, sandbox, approval, '
        'or config bindings change',
      );
    }
  }

  String _threadStartSignature(Map<String, Object?> startParams) {
    final binding = <String, Object?>{...startParams}..remove('model');
    return jsonEncode(binding);
  }

  Map<String, Object?> _threadStartParams(
    ModelRequest request, {
    required List<Map<String, Object?>> dynamicTools,
    required Map<String, Object?> providerOptions,
    required String codexBaseUrl,
  }) {
    final codexConfig = _asObjectMap(providerOptions['codexConfig']);
    final cloudNative = _readBool(providerOptions, 'cloudNative') == true;
    final config = <String, Object?>{
      ...codexConfig,
      if (cloudNative) ...{
        'features.shell_tool': false,
        'features.view_image': false,
        'features.multi_agent': false,
        'features.multi_agent_v2': false,
        'features.goals': false,
        'web_search': 'disabled',
      },
    };
    if (codexBaseUrl.isNotEmpty) {
      config['openai_base_url'] = codexBaseUrl;
    }
    final usesRelay = _usesCodexRelay(providerOptions);
    final nativeResponses = _isModelKitResponses(request);
    if (usesRelay || nativeResponses) {
      // Both ModelKit and the Chat relay accept uncompressed JSON requests.
      config['features.enable_request_compression'] = false;
    }
    var configuredProvider = nativeResponses
        ? 'agentos_modelkit'
        : _readString(providerOptions, 'codexModelProvider');
    if (usesRelay && !nativeResponses && codexBaseUrl.isNotEmpty) {
      // The relay accepts HTTP Responses requests only. The built-in OpenAI
      // provider probes WebSockets and retries before falling back to HTTP.
      if (configuredProvider == null ||
          configuredProvider.isEmpty ||
          configuredProvider == 'openai') {
        configuredProvider = 'agentos_chat_relay';
        final key = _codexAppServerApiKey(request, providerOptions)?.trim();
        config['model_providers.$configuredProvider'] = <String, Object?>{
          'name': 'AgentOS Chat Relay',
          'base_url': codexBaseUrl,
          'wire_api': 'responses',
          'supports_websockets': false,
          if (key != null && key.isNotEmpty) 'env_key': 'CODEX_API_KEY',
        };
      } else {
        config['model_providers.$configuredProvider.supports_websockets'] =
            false;
      }
    }
    final cwd =
        request.workspaceContext?.workingDirectory ??
        _readString(providerOptions, 'codexCwd') ??
        _readString(providerOptions, 'cwd');
    final approvalPolicy = cloudNative
        ? 'never'
        : _readString(providerOptions, 'codexApprovalPolicy');
    final workspaceRestricted =
        request.workspaceContext?.accessPolicy.restrictFilesystemToWorkspace ==
        true;
    final workspaceRoots =
        request.workspaceContext?.canonicalRoots ??
        (request.workspaceContext?.canonicalRoot == null
            ? const <String>[]
            : <String>[request.workspaceContext!.canonicalRoot]);
    if (!cloudNative && workspaceRestricted && workspaceRoots.length > 1) {
      final existingWriteConfig = _asObjectMap(
        config['sandbox_workspace_write'],
      );
      config['sandbox_workspace_write'] = <String, Object?>{
        ...existingWriteConfig,
        // Codex treats cwd as writable in workspace-write mode. Add only the
        // other explicitly registered workspace roots; never widen this to a
        // common parent directory.
        'writable_roots': workspaceRoots.skip(1).toList(growable: false),
      };
    }
    final sandbox = cloudNative
        ? 'read-only'
        : workspaceRestricted
        ? 'workspace-write'
        : _readString(providerOptions, 'codexSandbox');
    final ephemeral =
        _readBool(providerOptions, 'codexEphemeral') ?? ephemeralThreads;

    return <String, Object?>{
      'model': request.llmConfig.model,
      if (configuredProvider != null && configuredProvider.isNotEmpty)
        'modelProvider': configuredProvider,
      'cwd': cwd ?? _currentDirectory(),
      if (approvalPolicy != null) 'approvalPolicy': approvalPolicy,
      if (sandbox != null) 'sandbox': sandbox,
      if (config.isNotEmpty) 'config': config,
      'ephemeral': ephemeral,
      if (dynamicTools.isNotEmpty) 'dynamicTools': dynamicTools,
    };
  }

  bool _isModelKitResponses(ModelRequest request) =>
      request.llmConfig.provider == 'agentos' &&
      request.llmConfig.providerOptions?['modelKitEndpointProtocol'] ==
          '/v1/responses';

  String _responsesBindingId(ModelRequest request) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            request.llmConfig.baseUrl.trim(),
            request.llmConfig.apiKey?.trim() ?? '',
          ]),
        ),
      )
      .toString();

  CodexAppServerOptions _responsesProcessOptions(ModelRequest request) {
    final options = client.options;
    final url = request.llmConfig.baseUrl.trim();
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !(uri.isScheme('http') || uri.isScheme('https')) ||
        uri.host.isEmpty) {
      throw const CodexModelException(
        'ModelKit Responses requires an HTTP(S) base URL',
      );
    }
    final key = request.llmConfig.apiKey?.trim();
    // Codex binds the provider at process startup as well as at thread/start.
    // A named HTTP provider avoids WebSocket probes and reads only the model's
    // credential from its own process environment.
    const prefix = 'model_providers.agentos_modelkit';
    return CodexAppServerOptions(
      executable: options.executable,
      arguments: [
        ...options.arguments,
        '-c',
        'model_provider="agentos_modelkit"',
        '-c',
        '$prefix.name="AgentOS ModelKit"',
        '-c',
        '$prefix.base_url=${jsonEncode(url)}',
        '-c',
        '$prefix.wire_api="responses"',
        '-c',
        '$prefix.supports_websockets=false',
        if (key != null && key.isNotEmpty) ...[
          '-c',
          '$prefix.env_key="AGENTOS_MODELKIT_API_KEY"',
        ],
      ],
      environment: {
        ...options.environment,
        if (key != null && key.isNotEmpty) 'AGENTOS_MODELKIT_API_KEY': key,
      },
      workingDirectory: options.workingDirectory,
      requestTimeout: options.requestTimeout,
      createCodexHome: options.createCodexHome,
    );
  }

  String _providerThreadKey(ModelRequest request) {
    final threadId =
        request.threadId ?? request.runId ?? request.turnId ?? 'local-thread';
    final workspace = request.workspaceContext;
    final route = _isModelKitResponses(request)
        ? ':responses:${_responsesBindingId(request)}'
        : '';
    return '$threadId$route:workspace:${request.workspaceBindingVersion}:'
        '${workspace?.workspaceId ?? 'none'}:${workspace?.workspaceRevision ?? 0}:'
        '${workspace?.canonicalRoot ?? ''}:'
        '${sha256.convert(utf8.encode(jsonEncode(_dynamicTools(request.tools))))}:'
        '${sha256.convert(utf8.encode(request.messages.where((m) => m.metadata['source'] == 'skill').map((m) => m.content).join('\n')))}';
  }

  String _resolveCodexBaseUrl(
    ModelRequest request,
    Map<String, Object?> providerOptions,
  ) {
    final baseUrl = request.llmConfig.baseUrl.trim();
    final direct = _codexRelayDisabled(providerOptions);
    final explicitRelayBaseUrl =
        _readString(providerOptions, 'codexRelayBaseUrl') ??
        _readString(providerOptions, 'codexResponsesBaseUrl');
    final codexConfig = _asObjectMap(providerOptions['codexConfig']);
    final configuredCodexBaseUrl = _readString(
      codexConfig,
      'openai_base_url',
    )?.trim();

    if (direct || _isModelKitResponses(request)) {
      return baseUrl.isNotEmpty ? baseUrl : configuredCodexBaseUrl ?? '';
    }

    return explicitRelayBaseUrl?.trim() ??
        (baseUrl.isNotEmpty ? baseUrl : configuredCodexBaseUrl ?? '');
  }

  String? _codexAppServerApiKey(
    ModelRequest request,
    Map<String, Object?> providerOptions,
  ) {
    // The named ModelKit provider reads its scoped environment variable.
    if (_isModelKitResponses(request)) return null;
    // In relay mode the LLM credential belongs to the relay's upstream Chat
    // request. Keeping it out of the app-server process also allows different
    // relay credentials to coexist while one Codex app-server stays alive.
    if (relaySupervisor != null && !_codexRelayDisabled(providerOptions)) {
      return _readString(providerOptions, 'codexApiKey');
    }
    return request.llmConfig.apiKey;
  }

  bool _codexRelayDisabled(Map<String, Object?> providerOptions) {
    if (_readBool(providerOptions, 'codexUseRelay') == false) return true;
    final mode = _readString(providerOptions, 'codexRelayMode')?.toLowerCase();
    return mode == 'direct';
  }

  bool _usesCodexRelay(Map<String, Object?> providerOptions) {
    if (_codexRelayDisabled(providerOptions)) return false;
    final explicitRelayBaseUrl =
        _readString(providerOptions, 'codexRelayBaseUrl') ??
        _readString(providerOptions, 'codexResponsesBaseUrl');
    return relaySupervisor != null ||
        (explicitRelayBaseUrl?.trim().isNotEmpty ?? false);
  }

  Map<String, Object?> _turnStartParams(
    ModelRequest request,
    String codexThreadId,
    _CodexThreadState state,
  ) {
    final providerOptions = request.llmConfig.providerOptions ?? const {};
    final params = <String, Object?>{
      'threadId': codexThreadId,
      'input': _turnInput(request, state),
      'model': request.llmConfig.model,
    };
    final cwd =
        request.workspaceContext?.workingDirectory ??
        _readString(providerOptions, 'codexCwd') ??
        _readString(providerOptions, 'cwd');
    final effort =
        _readString(providerOptions, 'codexReasoningEffort') ??
        _readString(providerOptions, 'reasoningEffort') ??
        _readString(providerOptions, 'reasoning_effort');
    if (cwd != null && cwd.isNotEmpty) params['cwd'] = cwd;
    if (effort != null && effort.isNotEmpty) params['effort'] = effort;
    final summary =
        _readString(providerOptions, 'codexReasoningSummary') ??
        _readString(providerOptions, 'reasoningSummary') ??
        (request.modelCapabilities?.supportsReasoning == true ? 'auto' : null);
    if (summary != null && summary.isNotEmpty) params['summary'] = summary;
    return params;
  }

  Future<Object?> _handleServerRequest(
    String method,
    Map<String, Object?> params,
  ) async {
    if (method == 'item/tool/call') {
      return _handleDynamicToolCall(params);
    }

    final pending = _pendingFor(params);
    if (method == 'item/commandExecution/requestApproval' ||
        method == 'item/fileChange/requestApproval') {
      final approved = pending == null
          ? false
          : await _requestNativeApproval(
              pending,
              method,
              params,
              category: method == 'item/fileChange/requestApproval'
                  ? 'file change'
                  : 'command execution',
            );
      final availableDecisions = params['availableDecisions'];
      final available = availableDecisions is List
          ? availableDecisions.whereType<String>().toSet()
          : <String>{};
      final hasAcceptOption = available.isEmpty || available.contains('accept');
      return <String, Object?>{
        'decision': approved && hasAcceptOption ? 'accept' : 'decline',
      };
    }

    if (method == 'item/permissions/requestApproval') {
      final approved = pending == null
          ? false
          : await _requestNativeApproval(
              pending,
              method,
              params,
              category: 'additional permissions',
            );
      return <String, Object?>{
        'permissions': approved
            ? _asObjectMap(params['permissions'])
            : const {},
        'scope': 'turn',
      };
    }

    throw CodexModelException('Unsupported Codex server request: $method');
  }

  Future<bool> _requestNativeApproval(
    _PendingCodexTurn pending,
    String method,
    Map<String, Object?> params, {
    required String category,
  }) async {
    final callId =
        _readString(params, 'approvalId') ??
        _readString(params, 'itemId') ??
        '$method-${++_eventCounter}';
    final functionName = method == 'item/commandExecution/requestApproval'
        ? 'codex_command_execution'
        : method == 'item/fileChange/requestApproval'
        ? 'codex_file_change'
        : 'codex_permission_grant';
    final definition = ToolDefinition(
      toolId: 'codex.native_approval',
      functionName: functionName,
      description: 'Codex requests approval for $category',
      sideEffect: true,
      riskLevel: ToolRiskLevel.dangerous,
    );
    final functionCall = FunctionCall(
      id: callId,
      name: functionName,
      arguments: Map<String, dynamic>.from(params),
    );
    final approvalPayload = <String, Object?>{
      'provider': 'codex',
      'toolId': definition.toolId,
      'functionName': functionName,
      'riskLevel': definition.riskLevel.wireName,
      'reason': 'Codex requested approval for $category',
      'nativePermissionRequest': true,
      'functionCall': functionCall.toJson(),
    };
    await _emitPending(
      pending,
      HarnessEventType.approvalRequired,
      EventLifecycle.info,
      approvalPayload,
      callId: callId,
    );
    await _emitPending(
      pending,
      HarnessEventType.modelActionRequired,
      EventLifecycle.info,
      <String, Object?>{
        'provider': 'codex',
        'codexMethod': method,
        'category': category,
        'functionCall': functionCall.toJson(),
      },
      callId: callId,
    );
    final handler = pending.request.approveToolCall;
    var approved = false;
    String? approvalError;
    if (handler == null) {
      approvalError = 'No Harness approval handler is configured for Codex';
    }
    try {
      if (handler != null) {
        pending.request.control?.throwIfInterrupted();
        approved = await handler(definition, functionCall);
        pending.request.control?.throwIfInterrupted();
      }
    } catch (error) {
      approvalError = error.toString();
    }
    await _emitPending(
      pending,
      HarnessEventType.approvalResolved,
      approved ? EventLifecycle.completed : EventLifecycle.failed,
      <String, Object?>{
        ...approvalPayload,
        'approved': approved,
        if (approvalError != null) 'error': approvalError,
      },
      callId: callId,
    );
    return approved;
  }

  Future<Object?> _handleDynamicToolCall(Map<String, Object?> params) async {
    final pending = _pendingFor(params);
    final callId =
        _readString(params, 'callId') ?? 'codex-tool-${++_eventCounter}';
    final functionName = _readString(params, 'tool');
    if (pending == null) {
      return _failedToolResponse(
        'No active Harness request matches Codex dynamic tool call $callId',
      );
    }
    if (functionName == null || functionName.isEmpty) {
      return _failedToolResponse('Codex dynamic tool call has no tool name');
    }

    final requestedAt = DateTime.now().toUtc();
    final definition = _findTool(pending.request.tools, functionName);
    if (definition == null || !definition.available) {
      return _failedToolResponse(
        'Tool $functionName is not in the selected Harness tool set',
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
      return _failedToolResponse(message);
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
      return _failedToolResponse(message);
    }
    pending.toolCallCount++;
    final arguments = _asObjectMap(params['arguments']);
    final argumentError = await const ToolArgumentValidator()
        .validateForExecution(
          definition,
          arguments,
          workspace: pending.request.workspaceContext,
          subject: 'Tool call $functionName',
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
      return _failedToolResponse(argumentError);
    }

    final functionCall = FunctionCall(
      id: callId,
      name: functionName,
      arguments: Map<String, dynamic>.from(arguments),
    );
    final route = ToolRoute(
      toolId: definition.toolId,
      functionName: definition.functionName,
      remoteFunctionName: definition.remoteFunctionName,
      sideEffect: definition.sideEffect,
    );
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
      final approvalPayload = <String, Object?>{
        'provider': 'codex',
        'toolId': definition.toolId,
        'functionName': definition.functionName,
        'arguments': arguments,
        'riskLevel': definition.riskLevel.wireName,
        'approvalMode': pending.request.toolPolicy.approvalMode.wireName,
        'functionCall': functionCall.toJson(),
      };
      await _emitPending(
        pending,
        HarnessEventType.approvalRequired,
        EventLifecycle.info,
        approvalPayload,
        callId: callId,
      );
      var approved = false;
      String? approvalError;
      final approveToolCall = pending.request.approveToolCall;
      if (approveToolCall == null) {
        approvalError =
            'No Harness approval handler is configured for Codex tool calls';
      } else {
        try {
          approved = await approveToolCall(definition, functionCall);
        } catch (error) {
          approvalError = error.toString();
        }
      }
      await _emitPending(
        pending,
        HarnessEventType.approvalResolved,
        approved ? EventLifecycle.completed : EventLifecycle.failed,
        <String, Object?>{
          ...approvalPayload,
          'approved': approved,
          if (approvalError != null) 'error': approvalError,
        },
        callId: callId,
      );
      if (!approved) {
        final message =
            approvalError ??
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
        return _failedToolResponse(message);
      }
    }
    final startedAt = DateTime.now().toUtc();
    await _emitPending(
      pending,
      HarnessEventType.toolStarted,
      EventLifecycle.started,
      <String, Object?>{
        'provider': 'codex',
        'toolId': definition.toolId,
        'functionName': definition.functionName,
        'arguments': arguments,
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
        throw const CodexModelException(
          'No ToolRouter is attached to CodexModelExecutor',
        );
      }
      final returned = await _executeTool(
        router,
        route,
        functionCall,
        pending.request,
      );
      pending.request.control?.throwIfInterrupted();
      final result = Map<String, dynamic>.from(returned.result);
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
          'provider': 'codex',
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
          'provider': 'codex',
          'toolId': definition.toolId,
          'functionName': definition.functionName,
          'idempotencyKey': _toolIdempotencyKey(pending.request, callId),
          'sideEffectStatus': definition.sideEffect
              ? 'completed'
              : 'not_applicable',
        },
        callId: callId,
      );
      return <String, Object?>{
        'contentItems': <Map<String, Object?>>[
          <String, Object?>{'type': 'inputText', 'text': _jsonText(result)},
        ],
        'success': true,
      };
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
      rethrow;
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
      return _failedToolResponse(error.toString());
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
      return _failedToolResponse(error.toString());
    }
  }

  Future<ToolReturn> _executeTool(
    ToolRouter router,
    ToolRoute route,
    FunctionCall functionCall,
    ModelRequest request,
  ) async {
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

  Future<void> _emitToolFailure(
    _PendingCodexTurn pending,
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
        'provider': 'codex',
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
    _PendingCodexTurn pending,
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

  Future<void> _handleNotification(Map<String, Object?> message) async {
    final method = _readString(message, 'method');
    if (method == null) return;
    final params = _asObjectMap(message['params']);
    final pending = _pendingFor(params);
    if (pending == null) return;

    switch (method) {
      case 'item/reasoning/summaryTextDelta':
        final delta = _readString(params, 'delta') ?? '';
        if (delta.isEmpty) return;
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.delta,
          <String, Object?>{
            'provider': 'codex',
            'kind': 'reasoning',
            'text': delta,
            'itemId': _readString(params, 'itemId'),
            'codexMethod': method,
          },
        );
      case 'item/agentMessage/delta':
        final delta = _readString(params, 'delta') ?? '';
        if (delta.isEmpty) return;
        pending.text.write(delta);
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.delta,
          <String, Object?>{
            'provider': 'codex',
            'text': delta,
            'itemId': _readString(params, 'itemId'),
            'codexMethod': method,
          },
        );
      case 'item/completed':
        final item = _asObjectMap(params['item']);
        if (_readString(item, 'type') == 'agentMessage') {
          final text = _readString(item, 'text');
          if (text != null) pending.finalText = text;
        }
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.completed,
          <String, Object?>{
            'provider': 'codex',
            'codexMethod': method,
            'itemType': _readString(item, 'type'),
            'itemId': _readString(item, 'id'),
          },
        );
      case 'item/reasoning/textDelta':
        // Codex's unredacted reasoning channel is private. The UI displays
        // only the explicitly generated reasoning summary channel above.
        return;
      case 'turn/completed':
        final turn = _asObjectMap(params['turn']);
        final status = _readString(turn, 'status') ?? 'completed';
        final usage = _usageFrom(params, turn);
        final error = _asObjectMap(turn['error']);
        if (status == 'failed' || status == 'interrupted') {
          final messageText =
              _readString(error, 'message') ??
              'Codex turn ended with status $status';
          await _emitPending(
            pending,
            HarnessEventType.agentChunk,
            EventLifecycle.failed,
            <String, Object?>{
              'provider': 'codex',
              'codexMethod': method,
              'status': status,
              'error': messageText,
              'usage': usage.toJson(),
            },
          );
          _removePending(pending);
          if (pending.request.control?.cancelRequested == true ||
              status == 'interrupted') {
            pending.completer.completeError(const ExecutionCancelled());
          } else {
            pending.completer.completeError(CodexModelException(messageText));
          }
          return;
        }
        final text = pending.finalText ?? pending.text.toString();
        final response = ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content: text,
            metadata: <String, Object?>{
              'provider': 'codex',
              'codexThreadId': pending.codexThreadId,
              'codexTurnId': pending.codexTurnId,
            },
          ),
          finishReason: ModelFinishReason.stop,
          usage: usage,
          toolCalls: pending.toolCalls,
        );
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.completed,
          <String, Object?>{
            'provider': 'codex',
            'codexMethod': method,
            'status': status,
            'text': text,
            'usage': usage.toJson(),
          },
        );
        _removePending(pending);
        if (!pending.completer.isCompleted) {
          pending.completer.complete(response);
        }
      default:
        await _emitPending(
          pending,
          HarnessEventType.agentChunk,
          EventLifecycle.delta,
          <String, Object?>{
            'provider': 'codex',
            'codexMethod': method,
            'params': params,
          },
        );
    }
  }

  _PendingCodexTurn? _pendingFor(Map<String, Object?> params) {
    final turnId = _readString(params, 'turnId');
    if (turnId != null) {
      final pending = _pendingByCodexTurn[turnId];
      if (pending != null) return pending;
    }
    final threadId = _readString(params, 'threadId');
    return threadId == null ? null : _pendingByCodexThread[threadId];
  }

  void _removePending(_PendingCodexTurn pending) {
    if (identical(_pendingByCodexThread[pending.codexThreadId], pending)) {
      _pendingByCodexThread.remove(pending.codexThreadId);
    }
    final turnId = pending.codexTurnId;
    if (turnId != null && identical(_pendingByCodexTurn[turnId], pending)) {
      _pendingByCodexTurn.remove(turnId);
    }
  }

  Future<void> _emitPending(
    _PendingCodexTurn pending,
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
      threadId: request.threadId ?? request.runId ?? 'local-thread',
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
    return '$scope:codex:$_eventCounter';
  }

  List<Map<String, Object?>> _turnInput(
    ModelRequest request,
    _CodexThreadState state,
  ) {
    final messages = providerSessionInput(
      request.messages,
      state.binding,
      hasStartedTurn: state.hasStartedTurn,
    ).where((m) => m.hasMedia || m.content.trim().isNotEmpty).toList();
    ModelCapabilityGate.validateMessages(
      messages: messages,
      capabilities: request.modelCapabilities,
    );
    final bareUser =
        state.binding == null &&
        state.hasStartedTurn &&
        messages.length == 1 &&
        messages.single.role == AgentMessageRole.user;
    return [
      for (final part in providerPromptParts(messages, bareUser: bareUser))
        switch (part) {
          TextContentPart() => {
            'type': 'text',
            'text': part.text,
            'textElements': [],
          },
          ImageContentPart() => {
            'type': 'image',
            'url': switch (part.source.kind) {
              MediaReferenceKind.base64 =>
                'data:${part.source.mimeType ?? 'image/jpeg'};base64,${part.source.value}',
              MediaReferenceKind.url
                  when part.source.value.startsWith('data:image/') =>
                part.source.value,
              _ => throw const ModelProviderCapabilityException(
                'Codex requires inline image data. Attach the image as base64 or an image data URL.',
              ),
            },
            'detail': ?part.detail,
          },
        },
    ];
  }

  List<Map<String, Object?>> _dynamicTools(List<ToolDefinition> tools) {
    final result = <Map<String, Object?>>[];
    final names = <String>{};
    for (final tool in tools) {
      if (!tool.available) continue;
      if (!names.add(tool.functionName)) {
        throw CodexModelException(
          'Codex dynamic tool names must be unique: ${tool.functionName}',
        );
      }
      result.add(<String, Object?>{
        'type': 'function',
        'name': tool.functionName,
        'description': tool.description,
        'inputSchema': tool.inputSchema.isEmpty
            ? <String, Object?>{
                'type': 'object',
                'properties': <String, Object?>{},
              }
            : tool.inputSchema,
      });
    }
    return result;
  }

  ToolDefinition? _findTool(List<ToolDefinition> tools, String functionName) {
    for (final tool in tools) {
      if (tool.available && tool.functionName == functionName) return tool;
    }
    return null;
  }

  Map<String, Object?> _failedToolResponse(String message) => <String, Object?>{
    'contentItems': <Map<String, Object?>>[
      <String, Object?>{'type': 'inputText', 'text': message},
    ],
    'success': false,
  };

  String _toolIdempotencyKey(ModelRequest request, String callId) =>
      '${request.idempotencyKey ?? request.runId ?? request.threadId ?? 'local'}:codex-tool:$callId';

  ModelUsage _usageFrom(
    Map<String, Object?> params,
    Map<String, Object?> turn,
  ) {
    final usage = _asObjectMap(params['usage'] ?? turn['usage']);
    final input =
        _readInt(usage, 'inputTokens') ?? _readInt(usage, 'input_tokens');
    final output =
        _readInt(usage, 'outputTokens') ?? _readInt(usage, 'output_tokens');
    return ModelUsage(
      inputTokens: input,
      outputTokens: output,
      totalTokens: input == null || output == null ? null : input + output,
    );
  }

  void _ensureOpen() {
    if (_closed) throw StateError('CodexModelExecutor is closed');
  }
}

/// Keeps user credentials in Dart while Codex and its relay use loopback routes.
final class _SharedCodexModelKit {
  final bool responses;
  final bool chat;
  final _secret = utf8.encode(NativeModelProxy.newRouteKey());
  final _relayRoute = NativeModelProxy.newRouteKey();
  final _active = <String, ({LLMConfig config, String? relayUrl})>{};
  final _routed = <ModelRequest, ({String route, ModelRequest request})>{};
  final _proxy = NativeModelProxy();

  _SharedCodexModelKit(this.responses, this.chat);

  Future<ModelRequest> attach(
    ModelRequest request,
    CodexRelaySupervisor? relay,
  ) async {
    final route = Hmac(
      sha256,
      _secret,
    ).convert(utf8.encode(request.threadId!)).toString();
    if (_active.containsKey(route)) {
      throw const CodexModelException('The shared Codex session is busy');
    }
    _active[route] = (config: request.llmConfig, relayUrl: null);
    try {
      final server = await _proxy.address(_forward);
      // The stock relay passes the model field to Chat Completions but does
      // not propagate arbitrary headers. Only the two loopback legs see the alias.
      if (relay != null) {
        final relayUrl = await relay.resolveResponsesBaseUrl(
          upstreamBaseUrl: '$server/$_relayRoute',
          apiKey: _relayRoute,
        );
        _active[route] = (config: request.llmConfig, relayUrl: relayUrl);
      }
      final url = '$server/$route';
      final options = request.llmConfig.providerOptions ?? const {};
      final routed = request.copyWith(
        llmConfig: request.llmConfig.copyWith(
          baseUrl: url,
          apiKey: '',
          providerOptions: {
            ...options,
            if (relay != null) 'modelKitEndpointProtocol': '/v1/responses',
            'codexConfig': {
              ..._asObjectMap(options['codexConfig']),
              'model_providers.agentos_modelkit': {
                'name': 'AgentOS ModelKit',
                'base_url': url,
                'wire_api': 'responses',
                'supports_websockets': false,
              },
            },
          },
        ),
      );
      _routed[request] = (route: route, request: routed);
      return routed;
    } catch (_) {
      _active.remove(route);
      rethrow;
    }
  }

  ModelRequest? requestFor(ModelRequest request) => _routed[request]?.request;

  void detach(ModelRequest request) {
    final routed = _routed.remove(request);
    if (routed != null) _active.remove(routed.route);
  }

  Future<void> _forward(HttpRequest request) async {
    final path = request.uri.pathSegments;
    if (request.method != 'POST' || path.length != 2 && path.length != 3) {
      return NativeModelProxy.reject(request, HttpStatus.notFound);
    }
    if (path.length == 3 &&
        path.first == _relayRoute &&
        path[1] == 'chat' &&
        path[2] == 'completions' &&
        request.headers.value(HttpHeaders.authorizationHeader) ==
            'Bearer $_relayRoute') {
      final body = await NativeModelProxy.readBody(request);
      final target = _active[body['model']];
      if (target?.relayUrl == null) {
        return NativeModelProxy.reject(request, HttpStatus.notFound);
      }
      body['model'] = target!.config.model;
      return _proxy.forward(
        request,
        target.config,
        'chat/completions',
        body: body,
      );
    }
    final target = path.length == 2 && path.last == 'responses'
        ? _active[path.first]
        : null;
    if (target == null) {
      return NativeModelProxy.reject(request, HttpStatus.notFound);
    }
    if (target.relayUrl case final relayUrl?) {
      final body = await NativeModelProxy.readBody(request);
      body['model'] = path.first;
      return _proxy.forward(
        request,
        LLMConfig(model: target.config.model, baseUrl: relayUrl),
        'responses',
        body: body,
        restoreModel: target.config.model,
      );
    }
    return _proxy.forward(request, target.config, 'responses');
  }

  Future<void> close() async {
    _active.clear();
    _routed.clear();
    await _proxy.close();
  }
}

final class _ResponsesWorker {
  final CodexModelExecutor executor;
  int users = 0;
  _ResponsesWorker(this.executor);
}

final class _CodexThreadState {
  String? codexThreadId;
  String? baseUrl;
  String? codexBaseUrl;
  Object? relayGeneration;
  String? credentialBinding;
  String? toolSignature;
  String? threadStartSignature;
  ProviderSessionBinding? binding;
  bool hasStartedTurn = false;
  Future<void>? startFuture;
}

final class _PendingCodexTurn {
  final ModelRequest request;
  final AgentEventSink events;
  final String harnessThreadId;
  final String codexThreadId;
  final StringBuffer text = StringBuffer();
  final Completer<ModelResponse> completer = Completer<ModelResponse>();
  final List<ToolCallRecord> toolCalls = <ToolCallRecord>[];
  String? codexTurnId;
  String? finalText;
  int toolCallCount = 0;

  _PendingCodexTurn({
    required this.request,
    required this.events,
    required this.harnessThreadId,
    required this.codexThreadId,
  });
}

String? _readString(Map<String, Object?> map, String key) {
  final value = map[key];
  return value is String ? value : null;
}

String? _readNestedString(Object? value, String outer, String inner) {
  final map = _asObjectMap(value);
  return _readString(_asObjectMap(map[outer]), inner);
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

String _jsonText(Object? value) {
  try {
    return jsonEncode(value);
  } catch (_) {
    return value.toString();
  }
}

String _currentDirectory() => Directory.current.path;

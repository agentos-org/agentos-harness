import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness/agentos_harness_server.dart';

/// Starts a Harness HTTP/SSE service by composing the native adapters with
/// the server edge.
///
/// Example:
///
///   OPENAI_BASE_URL=http://127.0.0.1:1234 \
///   OPENAI_MODEL=qwen3.5-4b \
///   dart run apps/harness_server/bin/server.dart
Future<void> main(List<String> arguments) async {
  final environment = Platform.environment;
  final serverConfig = HarnessServerConfig.fromEnvironment(
    environment: environment,
    arguments: arguments,
  );
  if (environment.containsKey('HARNESS_REMOTE_SOCKET') ||
      environment.containsKey('HARNESS_REMOTE_LEDGER_PATH') ||
      environment.containsKey('HARNESS_REMOTE_SIGNING_KEYS_FILE') ||
      environment.containsKey('HARNESS_REMOTE_IPC_KEY_FILE')) {
    throw StateError('Remote Harness requires the durable web/server host');
  }
  final backend = (environment['HARNESS_BACKEND'] ?? 'agentos')
      .trim()
      .toLowerCase();
  final usesAgentOsBackend = const <String>{
    'agentos',
    'dart',
    'openai',
    'openai-compatible',
  }.contains(backend);
  final isDeepSeek = backend == 'deepseek';
  final baseUrl = isDeepSeek
      ? (environment['DEEPSEEK_BASE_URL'] ?? '')
      : (environment['OPENAI_BASE_URL'] ?? 'https://api.openai.com/v1');
  final apiKey = isDeepSeek
      ? environment['DEEPSEEK_API_KEY']
      : environment['OPENAI_API_KEY'];
  final model = isDeepSeek
      ? (environment['DEEPSEEK_MODEL'] ?? 'deepseek-v4-flash')
      : (environment['OPENAI_MODEL'] ?? 'gpt-4o-mini');
  if (!isDeepSeek &&
      backend != 'codex' &&
      apiKey == null &&
      _isOpenAiCloudEndpoint(baseUrl)) {
    stderr.writeln(
      'OPENAI_API_KEY is required for the default OpenAI endpoint. '
      'Set OPENAI_BASE_URL for a local endpoint that does not require auth.',
    );
    exitCode = 2;
    return;
  }

  final agentosApiUrl =
      (environment['AGENTOS_API_URL'] ?? AgentOSToolkitClient.defaultBaseUrl)
          .replaceFirst(RegExp(r'/+$'), '');
  final agentosToolkit = AgentOSToolkitClient(
    baseUrl: agentosApiUrl,
    bundleId:
        environment['AGENTOS_BUNDLE_ID'] ??
        AgentOSToolkitClient.defaultBundleId,
    bearerToken: environment['AGENTOS_BEARER_TOKEN'],
    requestTimeout: Duration(
      milliseconds:
          int.tryParse(environment['AGENTOS_TOOLKIT_TIMEOUT_MS'] ?? '') ??
          5_000,
    ),
  );
  await agentosToolkit.initialize();
  if (agentosToolkit.lastError != null) {
    stderr.writeln(
      'AgentOS ToolKit catalog warning: '
      '${agentosToolkit.lastError}',
    );
  }

  final codexEnvironment = <String, String>{};
  if (apiKey != null && apiKey.isNotEmpty && backend == 'codex') {
    codexEnvironment['CODEX_API_KEY'] = apiKey;
  }
  final deepseekEnvironment = <String, String>{};
  if (apiKey != null && apiKey.isNotEmpty && isDeepSeek) {
    deepseekEnvironment['DEEPSEEK_API_KEY'] = apiKey;
  }
  if (baseUrl.isNotEmpty && isDeepSeek) {
    deepseekEnvironment['DEEPSEEK_BASE_URL'] = baseUrl;
  }
  final codexRelayOptions = backend == 'codex'
      ? CodexRelayOptions.fromEnvironment(
          defaultUpstreamBaseUrl: baseUrl,
          defaultApiKey: apiKey,
        )
      : null;
  final modelExecutor = _createModelExecutor(
    backend,
    apiKey: apiKey,
    codexEnvironment: codexEnvironment,
    codexRelayOptions: codexRelayOptions,
    deepseekEnvironment: deepseekEnvironment,
  );
  final decisionModelClient = usesAgentOsBackend
      ? SystemOneDecisionModelClient(
          baseUrl: '$agentosApiUrl/modelkit/decision',
          timeout: const Duration(milliseconds: 1500),
        )
      : null;
  final engine = InMemoryHarnessEngine(
    modelExecutor: modelExecutor,
    automaticSteeringEnabled: usesAgentOsBackend,
    toolCatalog: agentosToolkit,
    toolRouter: RuntimeToolRouter(agentosToolkit),
    toolSelector: decisionModelClient == null
        ? null
        : SystemOneToolSelector(
            decisionModel: decisionModelClient,
            timeout: const Duration(seconds: 5),
          ),
    modelCapabilityResolver: CallbackModelCapabilityResolver(
      _resolveConfiguredModelCapabilities,
    ),
  );
  if (modelExecutor is CodexModelExecutor) {
    // Use the same durable receipt/lease-aware coordinator that the Engine
    // passes to its AgentLoop for ordinary Harness tool calls.
    modelExecutor.attachToolRouter(engine.toolExecutionCoordinator);
  } else if (modelExecutor is DeepSeekModelExecutor) {
    // DeepSeek calls AgentOS tools through the request-scoped MCP bridge, but
    // execution still goes through the Engine's durable coordinator.
    modelExecutor.attachToolRouter(engine.toolExecutionCoordinator);
  }
  final server = HarnessHttpServer(
    engine: engine,
    serverConfig: serverConfig,
    bearerToken: environment['HARNESS_BEARER_TOKEN'],
  );

  try {
    await server.start();
    stdout.writeln(
      'Harness server listening on ${server.host}:${server.boundPort} '
      'with backend $backend and model $model.',
    );
    await waitForShutdownSignal();
  } finally {
    await server.close(force: true);
    await engine.dispose();
    if (modelExecutor is CodexModelExecutor) {
      await modelExecutor.close();
    }
    if (modelExecutor is DeepSeekModelExecutor) {
      await modelExecutor.close();
    }
    decisionModelClient?.close();
    agentosToolkit.close();
  }
}

ModelExecutor _createModelExecutor(
  String backend, {
  required String? apiKey,
  required Map<String, String> codexEnvironment,
  required CodexRelayOptions? codexRelayOptions,
  required Map<String, String> deepseekEnvironment,
}) {
  switch (backend) {
    case 'agentos':
    case 'dart':
    case 'openai':
    case 'openai-compatible':
      return DartOpenAIModelExecutor(
        transport: DartOpenAISdkTransport(apiKeyResolver: (_) => apiKey),
      );
    case 'codex':
      return CodexModelExecutor(
        options: CodexAppServerOptions.fromEnvironment(
          environmentOverrides: codexEnvironment,
        ),
        relayOptions: codexRelayOptions,
      );
    case 'deepseek':
      return DeepSeekModelExecutor(
        options: DeepSeekAcpOptions.fromEnvironment(
          environmentOverrides: deepseekEnvironment,
        ),
      );
    default:
      throw ArgumentError(
        'Unsupported HARNESS_BACKEND "$backend". '
        'Expected agentos, codex, or deepseek.',
      );
  }
}

bool _isOpenAiCloudEndpoint(String baseUrl) {
  final uri = Uri.tryParse(baseUrl);
  return uri?.host == 'api.openai.com';
}

Future<ModelCapabilities> _resolveConfiguredModelCapabilities(
  LLMConfig config,
) async {
  final providerOptions = config.providerOptions ?? const <String, Object?>{};
  final modelKitCapabilities = _asObjectMap(
    providerOptions['modelKitCapabilities'],
  );
  final contextWindowSize =
      _readInt(modelKitCapabilities['contextWindowSize']) ??
      config.contextWindowSize;
  if (contextWindowSize == null) {
    throw ModelCapabilityException(
      'Model ${config.model} must declare contextWindowSize in its Harness configuration',
    );
  }

  final supportsStreaming = providerOptions['stream'] is bool
      ? providerOptions['stream'] as bool
      : true;

  if (modelKitCapabilities.isNotEmpty) {
    return ModelCapabilities.fromJson(<String, Object?>{
      'inputModalities': modelKitCapabilities['input'],
      'supportsVision': modelKitCapabilities['vision'] == true,
      'supportsReasoning':
          modelKitCapabilities['reasoning'] ?? config.supportsReasoning,
      'supportsToolCall':
          modelKitCapabilities['toolCall'] ?? config.supportsToolCall,
      'supportsStreaming': modelKitCapabilities['stream'] ?? supportsStreaming,
      'contextWindowSize': contextWindowSize,
      'metadata': <String, Object?>{
        'source': 'agentos_modelkit',
        'provider': config.provider,
        'model': config.model,
      },
    });
  }

  return ModelCapabilities(
    supportsReasoning: config.supportsReasoning,
    supportsToolCall: config.supportsToolCall,
    supportsStreaming: supportsStreaming,
    contextWindowSize: contextWindowSize,
    metadata: <String, Object?>{
      'source': 'harness_llm_config',
      'provider': config.provider,
      'model': config.model,
    },
  );
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  return const {};
}

int? _readInt(Object? value) {
  if (value is num) return value.toInt();
  return value is String ? int.tryParse(value) : null;
}

import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';

import 'harness_backend.dart';

/// Builds the Web Host's bundled providers from host configuration.
///
/// This factory belongs to the composition root. [HarnessRuntimeManager]
/// receives only the backend contract and does not read process environment or
/// construct a provider implementation itself.
final class EnvironmentHarnessBackendFactory {
  final Map<String, String> environment;
  final ProviderSessionStore? sessionStore;
  final bool cloud;
  final DecisionModel Function()? createDecisionClient;

  EnvironmentHarnessBackendFactory({
    Map<String, String>? environment,
    this.sessionStore,
    this.cloud = false,
    this.createDecisionClient,
  }) : environment = Map.unmodifiable(environment ?? Platform.environment);

  Future<HarnessBackend> create(String requestedId) async {
    final id = normalizeHarnessBackendId(requestedId);
    final openAiBaseUrl =
        environment['OPENAI_BASE_URL'] ?? 'https://api.openai.com/v1';
    final openAiApiKey = cloud
        ? null
        : _nonEmpty(environment['OPENAI_API_KEY']);
    final nativeEnvironment = <String, String>{
      if (cloud) ...{
        for (final key in [
          'PATH',
          'HOME',
          'USERPROFILE',
          'SYSTEMROOT',
          'TEMP',
          'TMP',
          'TMPDIR',
          'LANG',
        ])
          if (environment[key] case final String value) key: value,
        'AGENTOS_HARNESS_CLOUD_NATIVE': '1',
      },
    };
    ModelExecutor? modelExecutor;
    DecisionModel? decisionModelClient;

    try {
      switch (id) {
        case 'agentos':
          final gateway = _nonEmpty(
            environment[cloud
                ? 'HARNESS_CLOUD_AGENTOS_SERVER_URL'
                : 'AGENTOS_API_URL'],
          )?.replaceFirst(RegExp(r'/+$'), '');
          modelExecutor = DartOpenAIModelExecutor(
            transport: DartOpenAISdkTransport(
              apiKeyResolver: (_) => openAiApiKey,
              trustedModelKitEndpoint: gateway == null
                  ? null
                  : Uri.tryParse('$gateway/modelkit/chat/v1/chat/completions'),
            ),
          );
          final agentosApiUrl =
              (_nonEmpty(environment['AGENTOS_API_URL']) ??
                      'http://127.0.0.1:8888')
                  .replaceFirst(RegExp(r'/+$'), '');
          final systemOneClient =
              createDecisionClient?.call() ??
              SystemOneDecisionModelClient(
                baseUrl: '$agentosApiUrl/modelkit/decision',
                timeout: const Duration(milliseconds: 1500),
              );
          decisionModelClient = systemOneClient;
          return HarnessBackend(
            id: id,
            modelExecutor: modelExecutor,
            noProgressPolicyFactory: (config) => SystemOneNoProgressPolicy(
              decisionModel: systemOneClient,
              config: config,
            ),
            steeringDecider: SystemOneSteeringDecider(
              decisionModel: systemOneClient,
            ),
            toolAuthorizationClassifier: SystemOneToolAuthorizationClassifier(
              decisionModel: systemOneClient,
            ),
            toolSelector: SystemOneToolSelector(
              decisionModel: systemOneClient,
              timeout: const Duration(seconds: 5),
            ),
            dispose: () => _dispose(modelExecutor, decisionModelClient),
          );
        case 'codex':
          final codexEnvironment = <String, String>{
            ...nativeEnvironment,
            if (openAiApiKey != null) 'CODEX_API_KEY': openAiApiKey,
          };
          final relayOptions = CodexRelayOptions.fromEnvironment(
            environment: cloud
                ? (Map.of(environment)
                    ..remove('CODEX_RELAY_BASE_URL')
                    ..remove('CODEX_RELAY_URL')
                    ..['CODEX_RELAY_AUTO_START'] = 'true'
                    ..['CODEX_RELAY_BIND'] = '127.0.0.1')
                : environment,
            environmentOverrides: codexEnvironment,
            defaultUpstreamBaseUrl: openAiBaseUrl,
            defaultApiKey: openAiApiKey,
          );
          final codex = CodexModelExecutor(
            options: CodexAppServerOptions.fromEnvironment(
              environment: environment,
              environmentOverrides: codexEnvironment,
            ),
            relayOptions: relayOptions,
            processRetention: CodexProcessRetention.fromEnvironment(
              environment,
            ),
            shareModelKitResponses: true,
            shareModelKitChat: true,
            ephemeralThreads: sessionStore == null,
            sessionStore: sessionStore,
          );
          modelExecutor = codex;
          if (!cloud) await codex.client.start();
          return HarnessBackend(
            id: id,
            modelExecutor: codex,
            onEngineCreated: (engine) async {
              if (engine is! InMemoryHarnessEngine) {
                throw StateError(
                  'Codex requires an InMemoryHarnessEngine tool coordinator',
                );
              }
              codex.attachToolRouter(engine.toolExecutionCoordinator);
            },
            dispose: () => _dispose(codex, null),
          );
        case 'deepseek':
          final deepseekBaseUrl = environment['DEEPSEEK_BASE_URL'] ?? '';
          final deepseekApiKey = cloud
              ? null
              : _nonEmpty(environment['DEEPSEEK_API_KEY']);
          final deepseekEnvironment = <String, String>{
            ...nativeEnvironment,
            if (deepseekApiKey != null) 'DEEPSEEK_API_KEY': deepseekApiKey,
            if (deepseekBaseUrl.trim().isNotEmpty)
              'DEEPSEEK_BASE_URL': deepseekBaseUrl,
          };
          final deepseek = DeepSeekModelExecutor(
            options: DeepSeekAcpOptions.fromEnvironment(
              environment: environment,
              environmentOverrides: deepseekEnvironment,
            ),
            sessionStore: sessionStore,
            shareModelKit: true,
          );
          modelExecutor = deepseek;
          // Request-level LLM configs can provide the AgentOS ModelKit
          // endpoint and bearer token. ACP fixes its API key and base URL at
          // startup, so only prewarm when process-level bindings are complete.
          if (deepseekApiKey != null && deepseekBaseUrl.trim().isNotEmpty) {
            await deepseek.client.start(
              apiKey: deepseekApiKey,
              environmentOverrides: deepseekEnvironment,
            );
          }
          return HarnessBackend(
            id: id,
            modelExecutor: deepseek,
            onEngineCreated: (engine) async {
              if (engine is! InMemoryHarnessEngine) {
                throw StateError(
                  'DeepSeek requires an InMemoryHarnessEngine tool coordinator',
                );
              }
              deepseek.attachToolRouter(engine.toolExecutionCoordinator);
            },
            dispose: () => _dispose(deepseek, null),
          );
        default:
          throw StateError('Unsupported Harness backend "$id"');
      }
    } catch (_) {
      try {
        await _dispose(modelExecutor, decisionModelClient);
      } catch (_) {
        // Preserve the backend initialization error during rollback.
      }
      rethrow;
    }
  }

  Future<void> _dispose(
    ModelExecutor? modelExecutor,
    DecisionModel? decisionModelClient,
  ) async {
    try {
      if (modelExecutor is CodexModelExecutor) {
        await modelExecutor.close();
      } else if (modelExecutor is DeepSeekModelExecutor) {
        await modelExecutor.close();
      }
    } finally {
      decisionModelClient?.close();
    }
  }

  String? _nonEmpty(String? value) {
    final normalized = value?.trim();
    return normalized == null || normalized.isEmpty ? null : normalized;
  }
}

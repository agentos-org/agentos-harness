import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:agentos_harness_web_host/skill_library.dart';
import 'package:agentos_harness_web_host/private_app_tools.dart';
import 'package:agentos_harness_web_host/desktop_panel_tools.dart';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:agentos_harness_web_host/harness_process_log.dart';
import 'package:agentos_harness_web_host/harness_runtime.dart';
import 'package:agentos_harness_web_host/default_execution_context.dart';
import 'package:agentos_harness_web_host/harness_storage.dart';
import 'package:agentos_harness_web_host/harness_storage_factory.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:agentos_harness_web_host/native_session_cleanup.dart';
import 'package:agentos_harness_web_host/harness_workspace_service.dart';
import 'package:agentos_harness_web_host/harness_app_scope.dart';
import 'package:agentos_harness_web_host/cloud_harness_host.dart';
import 'package:agentos_harness_web_host/workspace_instruction_maintenance.dart';
import 'package:path/path.dart' as path;

import 'package:agentos_harness_web_host/environment_harness_backend_factory.dart';

/// Durable Harness host for the local and signed remote listeners.
///
/// The browser still talks to Harness over the normal HTTP/SSE contract. The
/// difference from the repository demo server is that this composition root
/// restores Harness conversations from local JSONL journals.
Future<void> main(List<String> arguments) async {
  final environment = Platform.environment;
  final serverConfig = HarnessServerConfig.fromEnvironment(
    environment: environment,
    arguments: arguments,
  );
  final initialBackend = (environment['HARNESS_BACKEND'] ?? 'agentos')
      .trim()
      .toLowerCase();
  final openAiBaseUrl =
      environment['OPENAI_BASE_URL'] ?? 'https://api.openai.com/v1';
  final openAiApiKey = environment['OPENAI_API_KEY'];
  final cloud = CloudHarnessHost.fromEnvironment(environment, initialBackend);
  final remoteAccess = await RemoteHarnessAccess.fromEnvironment(environment);
  if (remoteAccess == null && environment.containsKey('HARNESS_REMOTE_PORT')) {
    throw StateError(
      'HARNESS_REMOTE_PORT requires remote Harness registration',
    );
  }
  final isAgentOsBackend = switch (initialBackend) {
    'agentos' || 'dart' || 'openai' || 'openai-compatible' => true,
    _ => false,
  };
  if (isAgentOsBackend &&
      cloud == null &&
      remoteAccess == null &&
      (openAiApiKey == null || openAiApiKey.trim().isEmpty) &&
      _isOpenAiCloudEndpoint(openAiBaseUrl)) {
    stderr.writeln(
      'OPENAI_API_KEY is required for the default OpenAI endpoint. '
      'Set OPENAI_BASE_URL for a local endpoint that does not require auth.',
    );
    exitCode = 2;
    return;
  }

  final storageConfig = HarnessStorageConfig.fromEnvironment(
    environment: environment,
  );
  final configuredToolSettingsPath = environment['HARNESS_ADMIN_SETTINGS_FILE']
      ?.trim();
  final toolSettingsPath = configuredToolSettingsPath?.isNotEmpty == true
      ? configuredToolSettingsPath!
      : '${resolveHarnessSqliteDatabasePath(storageConfig)}.harness-settings.json';
  final ossStorage = OssHarnessFileStorage.fromEnvironment(
    environment: environment,
    directoryPath: path.dirname(
      resolveHarnessSqliteDatabasePath(storageConfig),
    ),
    toolSettingsPath: toolSettingsPath,
  );
  final HarnessFileStorage fileStorage =
      ossStorage ?? const LocalHarnessFileStorage();
  if (ossStorage != null && storageConfig.includeSecrets) {
    throw StateError('Harness OSS storage requires redacted checkpoints');
  }
  final toolSettingsStore = await JsonFileHarnessToolSettingsStore.open(
    toolSettingsPath,
    fileStorage: fileStorage,
  );
  final skillLibrary = await LocalSkillLibrary.open(
    '$toolSettingsPath.skills.json',
    bundledOnly: cloud != null,
    fileStorage: fileStorage,
  );
  final currentAccountCapabilities =
      AgentOSCurrentAccountCapabilities.fromEnvironment(
        environment,
        remoteAccess,
      );
  await currentAccountCapabilities?.validateConfiguration();
  if (remoteAccess != null && storageConfig.includeSecrets) {
    throw StateError('remote Harness storage must not persist model secrets');
  }
  final localBearerToken = await _localBearerToken(environment);
  if (cloud != null &&
      (serverConfig.host != '127.0.0.1' ||
          serverConfig.staticPrefix != '/apps/harness/' ||
          localBearerToken == null ||
          localBearerToken.length < 32 ||
          remoteAccess != null ||
          storageConfig.includeSecrets)) {
    throw StateError(
      'Cloud Harness requires a protected local listener, packaged WebUI and redacted storage',
    );
  }

  HarnessServerConfig? remoteServerConfig;
  if (remoteAccess != null) {
    if (serverConfig.host != '127.0.0.1' &&
        serverConfig.host != '::1' &&
        serverConfig.host != 'localhost') {
      throw StateError('shared Harness local listener must bind loopback');
    }
    if (serverConfig.staticPrefix != '/apps/harness/' ||
        serverConfig.staticRoot == null ||
        !await File(
          path.join(serverConfig.staticRoot!, 'index.html'),
        ).exists()) {
      throw StateError(
        'shared Harness requires the local /apps/harness/ WebUI build',
      );
    }
    if (environment['HARNESS_BEARER_TOKEN_FILE'] == null ||
        localBearerToken == null) {
      throw StateError(
        'shared Harness local listener requires HARNESS_BEARER_TOKEN_FILE',
      );
    }
    if (localBearerToken.length < 32) {
      throw StateError(
        'shared Harness local bearer token must have at least 32 characters',
      );
    }
    final remotePort = int.tryParse(environment['HARNESS_REMOTE_PORT'] ?? '');
    if (remotePort == null ||
        remotePort <= 0 ||
        remotePort > 65535 ||
        remotePort == serverConfig.port) {
      throw StateError('HARNESS_REMOTE_PORT must be an explicit distinct port');
    }
    remoteServerConfig = HarnessServerConfig(
      host: '127.0.0.1',
      port: remotePort,
      staticRoot: serverConfig.staticRoot,
      staticPrefix: serverConfig.staticPrefix,
    );
  }
  final storage = await openHarnessStorage(
    storageConfig,
    fileStorage: fileStorage,
  );
  if (storage is! HarnessAppWorkspaceStore) {
    storage.close();
    throw StateError('Harness storage must support app-scoped workspaces');
  }
  final persistence = storage.persistence;
  final appScope = persistence is HarnessThreadCatalog
      ? HarnessAppScope.fromEntries(
          await (persistence as HarnessThreadCatalog).listThreadEntries(),
        )
      : HarnessAppScope(await persistence.loadCheckpoints());
  await (storage as HarnessAppWorkspaceStore).migrateAppWorkspaces(
    appScope.workspaceOwners,
  );
  final workspaceService = storage is HarnessWorkspaceStore
      ? HarnessWorkspaceService(storage as HarnessWorkspaceStore)
      : null;
  final workspaceMaintenance = workspaceService == null
      ? null
      : WorkspaceInstructionMaintenance(
          workspaceService,
          Directory(
            path.join(
              path.dirname(resolveHarnessSqliteDatabasePath(storageConfig)),
              'workspace-instruction-state',
            ),
          ),
        );
  final defaultWorkspaceContext = await resolveDefaultExecutionContext(
    environment: environment,
    storageDirectory: path.dirname(
      resolveHarnessSqliteDatabasePath(storageConfig),
    ),
    sharedHost: remoteAccess != null || cloud != null,
  );
  if (remoteAccess != null && storage is! HarnessCommandReceiptLookup) {
    storage.close();
    throw StateError('remote Harness requires durable command receipt lookup');
  }
  final toolkitEnabled =
      cloud == null &&
      (environment['HARNESS_TOOLKIT_ENABLED'] ?? 'true').trim().toLowerCase() !=
          'false';
  final backendFactory = EnvironmentHarnessBackendFactory(
    environment: environment,
    cloud: cloud != null,
    createDecisionClient: cloud?.createDecisionClient,
    sessionStore: storage is JsonlHarnessStorage
        ? storage.providerSessions
        : null,
  );
  final nativeSessionCleanup = storage is JsonlHarnessStorage
      ? NativeSessionCleanup(storage.providerSessions, environment)
      : null;
  final agentosToolkit = AgentOSToolkitClient(
    baseUrl:
        environment['AGENTOS_API_URL'] ?? AgentOSToolkitClient.defaultBaseUrl,
    bundleId: environment['AGENTOS_BUNDLE_ID'] ?? 'com.litevar.agentosHarness',
    bearerToken: environment['AGENTOS_BEARER_TOKEN'],
    requestTimeout: Duration(
      milliseconds:
          int.tryParse(environment['AGENTOS_TOOLKIT_TIMEOUT_MS'] ?? '') ??
          5_000,
    ),
    callTimeout: Duration(
      milliseconds:
          int.tryParse(environment['AGENTOS_TOOLKIT_CALL_TIMEOUT_MS'] ?? '') ??
          300_000,
    ),
  );

  final skillDecisionClient =
      cloud?.createDecisionClient() ??
      SystemOneDecisionModelClient(
        baseUrl:
            '${(environment['AGENTOS_API_URL'] ?? AgentOSToolkitClient.defaultBaseUrl).replaceFirst(RegExp(r'/+$'), '')}/modelkit/decision',
        timeout: const Duration(milliseconds: 1500),
      );

  try {
    if (toolkitEnabled) await agentosToolkit.initialize();
    if (toolkitEnabled && agentosToolkit.lastError != null) {
      stderr.writeln(
        'AgentOS ToolKit is unavailable; starting with an empty catalog: '
        '${agentosToolkit.lastError}',
      );
    }

    final CallbackToolProvider emptyToolProvider = CallbackToolProvider(
      const <CallbackTool>[],
    );
    final privateTools = PrivateAppTools(appScope.ownerForThread);
    final desktopPanels = DesktopPanelTools();
    final ToolCatalog systemToolCatalog =
        cloud?.toolCatalog ??
        (toolkitEnabled ? agentosToolkit : emptyToolProvider);
    final ToolRouter systemToolRouter =
        cloud?.toolRouter ??
        (toolkitEnabled
            ? RuntimeToolRouter(agentosToolkit)
            : emptyToolProvider);
    final ToolCatalog toolCatalog = CompositeToolCatalog([
      systemToolCatalog,
      if (cloud == null) ...[privateTools, desktopPanels],
    ]);
    final ToolRouter toolRouter = PrivateAppToolRouter(
      privateTools,
      systemToolRouter,
      localRouters: {DesktopPanelTools.toolId: desktopPanels.provider},
    );

    final runtime = HarnessRuntimeManager(
      storage: storage,
      verifyDeliverables:
          cloud == null && desktopDeliveryVerification(environment),
      automaticCompletionVerification:
          (environment['HARNESS_COMPLETION_VERIFICATION_ENABLED'] ?? '')
              .trim()
              .toLowerCase() ==
          'true',
      skillLibrary: skillLibrary,
      automaticSkillSelection: cloud == null,
      skillDecisionModelExecutor: SystemOneSkillRoutingExecutor(
        decisionModel: skillDecisionClient,
      ),
      skillRoutingModelExecutor: cloud == null
          ? DartOpenAIModelExecutor(
              transport: DartOpenAISdkTransport(
                apiKeyResolver: (config) => config.baseUrl.contains('deepseek')
                    ? environment['DEEPSEEK_API_KEY']
                    : openAiApiKey,
              ),
            )
          : null,
      toolCatalog: toolCatalog,
      toolRouter: cloud == null ? toolRouter : systemToolRouter,
      disabledToolIdsProvider: cloud == null
          ? () async => (await toolSettingsStore.read()).disabledToolIds
          : null,
      backendFactory: cloud == null
          ? backendFactory.create
          : (engine) async =>
                cloud.protect(await backendFactory.create(engine)),
      modelCapabilityResolver: CallbackModelCapabilityResolver(
        _resolveConfiguredModelCapabilities,
      ),
      remoteExecutionFence: remoteAccess == null
          ? null
          : RemoteExecutionFence(remoteAccess),
      currentAccountCapabilities: currentAccountCapabilities,
      appWorkspaceContextResolver: workspaceService == null
          ? null
          : (workspaceId, threadId) {
              final owner = appScope.ownerForThread(threadId);
              if (owner == null)
                throw StateError('Conversation owner is unknown');
              return workspaceService.resolve(workspaceId, appId: owner);
            },
      appDefaultWorkspaceContextResolver: (threadId) async {
        final owner = appScope.ownerForThread(threadId);
        if (owner == null) throw StateError('Conversation owner is unknown');
        if (owner == HarnessAppScope.hostAppId) return defaultWorkspaceContext;
        final root = Directory(
          path.join(
            path.dirname(resolveHarnessSqliteDatabasePath(storageConfig)),
            'app-data',
            sha256.convert(utf8.encode(owner)).toString(),
            'workspace',
          ),
        );
        await root.create(recursive: true);
        final canonical = await root.resolveSymbolicLinks();
        return WorkspaceExecutionContext(
          workspaceId: 'harness-app-default',
          workspaceRevision: 1,
          canonicalRoot: canonical,
          workingDirectory: canonical,
        );
      },
      onWorkspaceRunCompleted: workspaceMaintenance == null
          ? null
          : (workspace, threadId, runId) async {
              final owner = appScope.ownerForThread(threadId);
              if (owner != HarnessAppScope.hostAppId) return;
              final journal = storage.persistence;
              final events = journal is RunScopedEventJournal
                  ? await (journal as RunScopedEventJournal).readRunEvents(
                      threadId,
                      runId,
                    )
                  : const <HarnessEvent>[];
              await workspaceMaintenance.maintain(
                workspace,
                events: events,
                appId: owner,
              );
            },
      defaultWorkspaceContext: defaultWorkspaceContext,
      ownsSharedThread: cloud?.ownsThread,
      workerId:
          environment['HARNESS_WORKER_ID'] ??
          (cloud == null ? 'web-demo-host' : 'cloud-$initialBackend-$pid'),
      // Run / tool / model lifecycle lines on stdout (errors on stderr). The
      // AgentOS host stores them in its Harness server log folder.
      processLogSink: createHarnessProcessLogSink(),
    );
    try {
      cloud?.attachStorage(
        '${resolveHarnessSqliteDatabasePath(storageConfig)}.engine-routes.sqlite',
        () => runtime.engine as InMemoryHarnessEngine,
        (storage as JsonlHarnessStorage).control,
        skillLibrary,
      );
      await runtime.start(initialBackend);
      if (remoteAccess != null) {
        await remoteAccess.reconcilePending(
          (commandId) async =>
              (await (storage as HarnessCommandReceiptLookup)
                      .readCommandReceipt(commandId))
                  ?.toJson(),
        );
      }
      final threadMetadataStore = storage is HarnessThreadMetadataStore
          ? storage as HarnessThreadMetadataStore
          : null;
      final localServer = HarnessHttpServer(
        engine: runtime.engine,
        activeEngineProvider: () => runtime.engine,
        runtimeInfoProvider: runtime.info,
        skillCatalogProvider: () async => (await skillLibrary.snapshot()).skills
            .map(
              (s) => {
                'skillId': s.skillId,
                'name': s.name,
                'description': s.description,
                'version': s.version,
              },
            )
            .toList(),
        skillSettingsReader: skillLibrary.settings,
        skillSettingsWriter: cloud == null ? skillLibrary.replace : null,
        runtimeSwitchHandler: cloud == null ? runtime.switchEngine : null,
        actorIdResolver: (request) =>
            request.headers.value('x-agentos-app-bundle-id'),
        threadAccessChecker: appScope.allows,
        privateToolRegistration: (actor, threadId, data) => privateTools
            .register(actorId: actor, threadId: threadId, data: data),
        commandAccessChecker: appScope.allowsCommand,
        threadTitlesProvider: threadMetadataStore?.loadThreadTitles,
        threadRenameHandler: threadMetadataStore?.renameThread,
        threadDeleteHandler: threadMetadataStore == null
            ? null
            : (threadId) async {
                final threadManager = runtime.engine as HarnessThreadManager;
                await threadManager.deleteThread(threadId);
                await nativeSessionCleanup?.deleteThread(
                  threadId,
                  activeExecutor: runtime.activeModelExecutor,
                );
                await threadMetadataStore.deleteThread(threadId);
                privateTools.unregister(threadId);
              },
        appWorkspaceListProvider: workspaceService == null
            ? null
            : (actor, {required includeArchived}) => workspaceService.list(
                includeArchived: includeArchived,
                appId: appScope.appId(actor),
              ),
        appWorkspaceCreateHandler: workspaceService == null
            ? null
            : (actor, folderPaths, name) => workspaceService.registerFolders(
                folderPaths,
                name: name,
                appId: appScope.appId(actor),
              ),
        appWorkspaceUpdateHandler: workspaceService == null
            ? null
            : (actor, id, {name, rootPath, folderPaths, archived}) =>
                  workspaceService.update(
                    id,
                    name: name,
                    rootPath: rootPath,
                    folderPaths: folderPaths,
                    archived: archived,
                    appId: appScope.appId(actor),
                  ),
        appWorkspaceContextResolver: workspaceService == null
            ? null
            : (actor, id) =>
                  workspaceService.resolve(id, appId: appScope.appId(actor)),
        serverConfig: serverConfig,
        bearerToken: localBearerToken,
        sharedWriteAccess: remoteAccess,
        toolSettingsStore: toolSettingsStore,
        adminApiAuthorizer: _authorizeHarnessSettings,
      );
      final remoteServer = remoteServerConfig == null
          ? null
          : HarnessHttpServer(
              engine: runtime.engine,
              activeEngineProvider: () => runtime.engine,
              runtimeInfoProvider: runtime.info,
              skillCatalogProvider: () async => (await skillLibrary.snapshot())
                  .skills
                  .map(
                    (s) => {
                      'skillId': s.skillId,
                      'name': s.name,
                      'description': s.description,
                      'version': s.version,
                    },
                  )
                  .toList(),
              skillSettingsReader: skillLibrary.settings,
              skillSettingsWriter: skillLibrary.replace,
              runtimeSwitchHandler: runtime.switchEngine,
              serverConfig: remoteServerConfig,
              remoteAccess: remoteAccess,
              threadAccessChecker: appScope.allows,
              commandAccessChecker: appScope.allowsCommand,
              appWorkspaceMutationAuthorizer: (actor) =>
                  appScope.appId(actor) == HarnessAppScope.hostAppId,
              threadTitlesProvider: threadMetadataStore?.loadThreadTitles,
              threadRenameHandler: threadMetadataStore?.renameThread,
              currentAccountCapabilities: currentAccountCapabilities,
              remoteToolCatalog: agentosToolkit,
              toolSettingsStore: toolSettingsStore,
              adminApiAuthorizer: _authorizeHarnessSettings,
              appWorkspaceListProvider: workspaceService == null
                  ? null
                  : (actor, {required includeArchived}) =>
                        workspaceService.list(
                          includeArchived: includeArchived,
                          appId: appScope.appId(actor),
                        ),
              appWorkspaceCreateHandler: workspaceService == null
                  ? null
                  : (actor, folderPaths, name) =>
                        workspaceService.registerFolders(
                          folderPaths,
                          name: name,
                          appId: appScope.appId(actor),
                        ),
              appWorkspaceUpdateHandler: workspaceService == null
                  ? null
                  : (actor, id, {name, rootPath, folderPaths, archived}) =>
                        workspaceService.update(
                          id,
                          name: name,
                          rootPath: rootPath,
                          folderPaths: folderPaths,
                          archived: archived,
                          appId: appScope.appId(actor),
                        ),
              appWorkspaceContextResolver: workspaceService == null
                  ? null
                  : (actor, id) => workspaceService.resolve(
                      id,
                      appId: appScope.appId(actor),
                    ),
            );

      // Cloud workers share a receipt directory. Only its entry process sweeps it.
      final receiptStorage =
          storage is JsonlHarnessStorage && (cloud == null || isAgentOsBackend)
          ? storage
          : null;
      Timer? receiptCleanupTimer;
      Future<void>? receiptCleanup;
      void scheduleReceiptCleanup() {
        if (receiptStorage == null || receiptCleanup != null) return;
        final before = DateTime.now().toUtc().subtract(const Duration(days: 1));
        receiptCleanup = receiptStorage
            .purgeExpiredRunReceipts(before)
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace _) {
                stderr.writeln(
                  'Harness receipt cleanup failed: ${error.runtimeType}',
                );
              },
            )
            .whenComplete(() => receiptCleanup = null);
      }

      try {
        await remoteAccess?.start();
        await localServer.start();
        if (cloud != null) {
          await cloud.start(localServer.boundPort!, localBearerToken!);
        }
        await remoteServer?.start();
        stdout.writeln(
          'Harness host listening on ${localServer.host}:${localServer.boundPort} '
          'with ${runtime.activeEngine} engine and ${storageConfig.driver} storage '
          'at ${storageConfig.displayLocation}'
          '${ossStorage == null ? '.' : ' with OSS file storage.'}',
        );
        if (remoteServer != null) {
          stdout.writeln(
            'Remote Harness listening on ${remoteServer.host}:${remoteServer.boundPort}.',
          );
        }
        if (receiptStorage != null) {
          scheduleReceiptCleanup();
          receiptCleanupTimer = Timer.periodic(
            const Duration(days: 1),
            (_) => scheduleReceiptCleanup(),
          );
        }
        await waitForShutdownSignal();
      } finally {
        receiptCleanupTimer?.cancel();
        await receiptCleanup;
        await remoteServer?.close(force: true);
        await localServer.close(force: true);
        await remoteAccess?.close();
      }
    } finally {
      await runtime.close();
      await cloud?.close();
      privateTools.close();
    }
  } finally {
    skillDecisionClient.close();
    currentAccountCapabilities?.close();
    agentosToolkit.close();
    storage.close();
    ossStorage?.close();
  }
}

bool _authorizeHarnessSettings(HttpRequest request, RemoteIdentity? identity) =>
    request.headers.value('x-agentos-app-bundle-id') ==
    'com.litevar.agentosHarness';

Future<String?> _localBearerToken(Map<String, String> environment) async {
  final filePath = environment['HARNESS_BEARER_TOKEN_FILE'];
  if (filePath == null) return environment['HARNESS_BEARER_TOKEN'];
  if (!path.isAbsolute(filePath)) {
    throw StateError('HARNESS_BEARER_TOKEN_FILE must be absolute');
  }
  final file = File(filePath);
  final mode = (await file.stat()).mode & 0x1ff;
  if (mode != 0x180) {
    throw StateError('HARNESS_BEARER_TOKEN_FILE must be mode 0600');
  }
  final token = (await file.readAsString()).trim();
  if (token.isEmpty) throw StateError('HARNESS_BEARER_TOKEN_FILE is empty');
  return token;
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

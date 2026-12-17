import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

import '../agent/agent_message.dart';
import '../api/harness_command.dart';
import '../api/harness_command_codec.dart';
import '../api/harness_request.dart';
import '../api/harness_result.dart';
import '../context/llm_config.dart';
import '../core/harness_id.dart';
import '../core/status.dart';
import '../decision/steering_decision.dart';
import '../engine/harness_engine.dart';
import '../events/harness_event_projection.dart';
import '../observability/audit_hook.dart';
import '../observability/trace.dart';
import '../tools/tool_catalog.dart';
import '../workspace/workspace.dart';
import 'harness_server_config.dart';
import 'harness_tool_settings.dart';
import 'agentos_harness_capabilities.dart';
import 'remote_harness_access.dart';

/// Resolves the authenticated application user for one HTTP request.
///
/// The server never derives an identity from an arbitrary request body when
/// this callback is configured. Hosts should map their bearer/API credential
/// to a stable user or service identity here.
typedef HarnessActorIdResolver = String? Function(HttpRequest request);
typedef HarnessThreadAccessChecker = bool Function(
  String? actorId,
  String threadId,
);
typedef HarnessCommandAccessChecker = bool Function(
  String? actorId,
  String commandId,
);
typedef HarnessAppWorkspaceMutationAuthorizer = bool Function(String? actorId);
typedef HarnessAppWorkspaceListProvider =
    Future<List<HarnessWorkspace>> Function(
      String? actorId, {
      required bool includeArchived,
    });
typedef HarnessAppWorkspaceCreateHandler = Future<HarnessWorkspace> Function(
  String? actorId,
  List<String> folderPaths,
  String? name,
);
typedef HarnessAppWorkspaceUpdateHandler = Future<HarnessWorkspace> Function(
  String? actorId,
  String workspaceId, {
  String? name,
  String? rootPath,
  List<String>? folderPaths,
  bool? archived,
});
typedef HarnessAppWorkspaceContextResolver =
    Future<WorkspaceExecutionContext> Function(
      String? actorId,
      String workspaceId,
    );

/// Resolves the engine that should serve a request at the time the request
/// is handled. Hosts can use this to swap an implementation without changing
/// the public HTTP/SSE boundary.
typedef HarnessActiveEngineProvider = HarnessEngine Function();

/// Produces a non-secret snapshot of the host's runtime engine state.
typedef HarnessRuntimeInfoProvider = Map<String, Object?> Function();

/// Switches the host's runtime engine and returns a JSON-safe outcome.
typedef HarnessRuntimeSwitchHandler = Future<Map<String, Object?>> Function(
  String engine,
);

/// Loads user-facing thread titles owned by the embedding host.
typedef HarnessThreadTitlesProvider = Future<Map<String, String>> Function();

/// Persists an explicit user-provided thread title.
typedef HarnessThreadRenameHandler = Future<void> Function(
  String threadId,
  String title,
);

/// Removes a thread from both the active engine and host persistence.
typedef HarnessThreadDeleteHandler = Future<void> Function(String threadId);

/// Authorizes access to machine-wide settings that only the official Harness
/// app should edit. Hosts should bind this decision to their trusted app
/// identity rather than to a user-controlled request body.
typedef HarnessAdminApiAuthorizer = bool Function(
  HttpRequest request,
  RemoteIdentity? identity,
);

typedef HarnessWorkspaceListProvider = Future<List<HarnessWorkspace>> Function({
  required bool includeArchived,
});
typedef HarnessWorkspaceCreateHandler = Future<HarnessWorkspace> Function(
  List<String> folderPaths,
  String? name,
);
typedef HarnessWorkspaceUpdateHandler = Future<HarnessWorkspace> Function(
  String workspaceId, {
  String? name,
  String? rootPath,
  List<String>? folderPaths,
  bool? archived,
});
typedef HarnessWorkspaceContextResolver =
    Future<WorkspaceExecutionContext> Function(String workspaceId);

/// Small `dart:io` HTTP/SSE edge for embedding the Harness in a service.
///
/// The Engine remains the source of truth. This class only handles auth,
/// request decoding, Harness event projection, and HTTP lifecycle.
final class HarnessHttpServer {
  final Future<List<Map<String, Object?>>> Function()? skillCatalogProvider;
  final Future<Map<String, Object?>> Function()? skillSettingsReader;
  final Future<Map<String, Object?>> Function(Map<String, Object?>)?
  skillSettingsWriter;
  final HarnessEngine engine;
  final String host;
  final int port;
  final String? staticRoot;
  final String staticPrefix;
  final String? bearerToken;
  final HarnessActorIdResolver? actorIdResolver;
  final HarnessThreadAccessChecker? threadAccessChecker;

  /// Registers callbacks only for a thread already authenticated by the host.
  final Future<Map<String, Object?>> Function(
    String actorId,
    String threadId,
    Map<String, dynamic> data,
  )?
  privateToolRegistration;
  final HarnessCommandAccessChecker? commandAccessChecker;
  final HarnessAppWorkspaceMutationAuthorizer? appWorkspaceMutationAuthorizer;
  final HarnessAppWorkspaceListProvider? appWorkspaceListProvider;
  final HarnessAppWorkspaceCreateHandler? appWorkspaceCreateHandler;
  final HarnessAppWorkspaceUpdateHandler? appWorkspaceUpdateHandler;
  final HarnessAppWorkspaceContextResolver? appWorkspaceContextResolver;
  final HarnessActiveEngineProvider? activeEngineProvider;
  final HarnessRuntimeInfoProvider? runtimeInfoProvider;
  final HarnessRuntimeSwitchHandler? runtimeSwitchHandler;
  final HarnessThreadTitlesProvider? threadTitlesProvider;
  final HarnessThreadRenameHandler? threadRenameHandler;
  final HarnessThreadDeleteHandler? threadDeleteHandler;
  final HarnessEventProjector eventProjector;
  final HarnessAuditSink? auditSink;
  final HarnessTraceSink? traceSink;
  final HarnessTraceOptions traceOptions;
  final int maxBodyBytes;
  final RemoteHarnessAccess? remoteAccess;
  final RemoteHarnessAccess? sharedWriteAccess;
  final AgentOSCurrentAccountCapabilities? currentAccountCapabilities;
  final ToolCatalog? remoteToolCatalog;
  final HarnessToolSettingsStore? toolSettingsStore;
  final HarnessAdminApiAuthorizer? adminApiAuthorizer;
  final HarnessWorkspaceListProvider? workspaceListProvider;
  final HarnessWorkspaceCreateHandler? workspaceCreateHandler;
  final HarnessWorkspaceUpdateHandler? workspaceUpdateHandler;
  final HarnessWorkspaceContextResolver? workspaceContextResolver;

  HttpServer? _server;
  String? _resolvedStaticRoot;
  final Map<String, Future<HarnessResult>> _results = {};
  final Map<String, String> _resultThreads = {};

  HarnessHttpServer({
    required this.engine,
    this.skillCatalogProvider,
    this.skillSettingsReader,
    this.skillSettingsWriter,
    String? host,
    int? port,
    String? staticRoot,
    String? staticPrefix,
    HarnessServerConfig? serverConfig,
    this.bearerToken,
    this.actorIdResolver,
    this.threadAccessChecker,
    this.privateToolRegistration,
    this.commandAccessChecker,
    this.appWorkspaceMutationAuthorizer,
    this.appWorkspaceListProvider,
    this.appWorkspaceCreateHandler,
    this.appWorkspaceUpdateHandler,
    this.appWorkspaceContextResolver,
    this.activeEngineProvider,
    this.runtimeInfoProvider,
    this.runtimeSwitchHandler,
    this.threadTitlesProvider,
    this.threadRenameHandler,
    this.threadDeleteHandler,
    this.eventProjector = const HarnessEventProjector(),
    this.auditSink,
    this.traceSink,
    this.traceOptions = const HarnessTraceOptions(),
    this.maxBodyBytes = 4 * 1024 * 1024,
    this.remoteAccess,
    this.sharedWriteAccess,
    this.currentAccountCapabilities,
    this.remoteToolCatalog,
    this.toolSettingsStore,
    this.adminApiAuthorizer,
    this.workspaceListProvider,
    this.workspaceCreateHandler,
    this.workspaceUpdateHandler,
    this.workspaceContextResolver,
  }) : host = host ?? serverConfig?.host ?? HarnessServerConfig.defaultHost,
       port = port ?? serverConfig?.port ?? HarnessServerConfig.defaultPort,
       staticRoot = staticRoot ?? serverConfig?.staticRoot,
       staticPrefix = HarnessServerConfig.normalizeStaticPrefix(
         staticPrefix ??
             serverConfig?.staticPrefix ??
             HarnessServerConfig.defaultStaticPrefix,
       ) {
    if (this.port < 0 || this.port > 65535) {
      throw ArgumentError.value(
        this.port,
        'port',
        'must be in the range 0..65535',
      );
    }
    if (maxBodyBytes <= 0) {
      throw ArgumentError.value(
        maxBodyBytes,
        'maxBodyBytes',
        'must be greater than zero',
      );
    }
  }

  bool get isRunning => _server != null;

  int? get boundPort => _server?.port;

  HarnessEngine get _activeEngine => activeEngineProvider?.call() ?? engine;

  Future<void> start() async {
    if (_server != null) throw StateError('Harness HTTP server is running');
    _resolvedStaticRoot = await _resolveStaticRoot(staticRoot);
    final server = await HttpServer.bind(host, port);
    _server = server;
    unawaited(_serve(server));
  }

  Future<void> close({bool force = false}) async {
    final server = _server;
    _server = null;
    _resolvedStaticRoot = null;
    if (server != null) await server.close(force: force);
  }

  Future<void> _serve(HttpServer server) async {
    try {
      await for (final request in server) {
        unawaited(_handle(request));
      }
    } on StateError {
      // Normal when close() ends the accept stream.
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    if (path == '/healthz') {
      await _json(request.response, <String, Object?>{'status': 'ok'});
      return;
    }
    if (request.method == 'GET' && path == '/v1/access-context') {
      await _json(request.response, <String, Object?>{
        'mode': remoteAccess == null ? 'local' : 'remote',
        if (threadAccessChecker != null && appWorkspaceContextResolver != null)
          'appIsolation': 'v1',
        if (privateToolRegistration != null) 'privateAppTools': 'v1',
      });
      return;
    }
    RemoteIdentity? remoteIdentity;
    try {
      remoteIdentity = await remoteAccess?.verify(request);
    } on RemoteAccessException catch (error) {
      await _remoteError(request.response, error);
      return;
    }
    if (remoteAccess == null && !_authorized(request)) {
      await _json(request.response, <String, Object?>{
        'error': <String, Object?>{
          'code': 'unauthorized',
          'message': 'Authentication is required',
        },
      }, statusCode: HttpStatus.unauthorized);
      return;
    }
    if (remoteIdentity != null &&
        request.method == 'GET' &&
        path == '/' &&
        staticPrefix != '/') {
      await request.response.redirect(Uri(path: staticPrefix));
      return;
    }

    try {
      final segments = request.uri.pathSegments;
      if (segments.length >= 3 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads' &&
          !_canAccessThread(request, segments[2])) {
        await _jsonError(
          request.response,
          HttpStatus.notFound,
          'Unknown thread',
        );
        return;
      }
      if (request.uri.path == '/v1/skills' && request.method == 'GET') {
        await _json(request.response, {
          'skills': await skillCatalogProvider?.call() ?? [],
        });
        return;
      }
      if (request.uri.path == '/admin/api/harness/skills') {
        if (adminApiAuthorizer?.call(request, remoteIdentity) != true) {
          await _jsonError(
            request.response,
            HttpStatus.forbidden,
            'Harness app authorization is required',
          );
        } else if (skillSettingsReader == null || skillSettingsWriter == null) {
          await _jsonError(
            request.response,
            HttpStatus.notFound,
            'Skill library is not configured',
          );
        } else if (request.method == 'GET') {
          await _json(request.response, await skillSettingsReader!());
        } else if (request.method == 'PUT') {
          await _json(
            request.response,
            await skillSettingsWriter!(await _readJson(request)),
          );
        } else {
          await _jsonError(
            request.response,
            HttpStatus.methodNotAllowed,
            'Use GET or PUT',
          );
        }
        return;
      }
      if (segments.length == 4 &&
          segments[0] == 'admin' &&
          segments[1] == 'api' &&
          segments[2] == 'harness' &&
          segments[3] == 'settings') {
        if (adminApiAuthorizer?.call(request, remoteIdentity) != true) {
          await _jsonError(
            request.response,
            HttpStatus.forbidden,
            'Harness app authorization is required',
          );
          return;
        }
        await _handleToolSettings(request);
        return;
      }
      if (remoteIdentity != null &&
          request.method == 'GET' &&
          path == '/v1/catalog') {
        final capabilities = currentAccountCapabilities;
        if (capabilities == null) {
          throw const RemoteAccessException(
            503,
            'trusted_catalog_unavailable',
            'Device account model and tool catalog is not connected',
          );
        }
        final catalog = await capabilities.catalog(remoteIdentity);
        final toolCatalog = remoteToolCatalog;
        if (toolCatalog != null) {
          try {
            await toolCatalog.refresh();
          } catch (_) {
            // Retain the last known snapshot if ToolKit is temporarily down.
          }
          final snapshot = await toolCatalog.snapshot();
          if (!remoteAccess!.isActive(remoteIdentity)) {
            throw const RemoteAccessException(
              409,
              'account_generation_mismatch',
              'Device account changed',
            );
          }
          final seenToolIds = <String>{};
          final tools = [
            for (final tool in snapshot.tools)
              if (seenToolIds.add(tool.toolId))
                <String, Object?>{'id': tool.toolId, 'name': tool.functionName},
          ];
          catalog['tools'] = tools;
          final models = catalog['models'];
          if (models is List) {
            for (final model in models) {
              if (model is Map<String, Object?>) {
                final capabilities = model['capabilities'];
                model['toolExecutionAvailable'] =
                    tools.isNotEmpty &&
                    capabilities is Map &&
                    capabilities['tool_call'] == true;
              }
            }
          }
        }
        await _json(request.response, catalog);
        return;
      }
      if (remoteIdentity != null && path == '/v1/ops/snapshot') {
        await _jsonError(
          request.response,
          HttpStatus.notFound,
          'Unknown Harness endpoint',
        );
        return;
      }
      if (segments.length >= 2 &&
          segments[0] == 'v1' &&
          segments[1] == 'workspaces') {
        await _handleWorkspaceRequest(request, segments, remoteIdentity);
        return;
      }
      if (segments.length == 3 &&
          segments[0] == 'v1' &&
          segments[1] == 'runtime' &&
          segments[2] == 'harness-engine') {
        if (request.method == 'GET') {
          await _getRuntimeInfo(request);
          return;
        }
        if (request.method == 'POST') {
          await _switchRuntime(request);
          return;
        }
      }
      if (request.method == 'GET' &&
          segments.length == 2 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads') {
        await _listThreads(request, remoteIdentity);
        return;
      }
      if (request.method == 'POST' &&
          segments.length == 2 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads') {
        await _forkThread(request, remoteIdentity);
        return;
      }
      if (request.method == 'GET' &&
          segments.length == 3 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads') {
        await _getThread(request, segments[2], remoteIdentity);
        return;
      }
      if (segments.length == 3 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads') {
        if (request.method == 'PATCH') {
          await _renameThread(request, segments[2]);
          return;
        }
        if (request.method == 'DELETE') {
          await _deleteThread(request, segments[2]);
          return;
        }
      }
      if (request.method == 'POST' &&
          segments.length == 5 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads' &&
          segments[3] == 'decisions' &&
          segments[4] == 'steering') {
        final decider = _activeEngine;
        if (decider is! SteeringDecisionProvider) {
          await _jsonError(
            request.response,
            HttpStatus.notImplemented,
            'Steering decisions are unavailable',
          );
          return;
        }
        final body = await _readJson(request);
        if (body['threadId'] != null && body['threadId'] != segments[2]) {
          throw const FormatException('Steering thread does not match the URL');
        }
        final decision = SteeringDecisionRequest.fromJson({
          ...body,
          'threadId': segments[2],
        });
        final result = await (decider as SteeringDecisionProvider)
            .decideSteering(decision);
        // Account/session changes while a decision was in flight invalidate
        // the advice just as they invalidate subsequent commands.
        if (remoteIdentity != null && !remoteAccess!.isActive(remoteIdentity)) {
          throw const RemoteAccessException(
            409,
            'account_generation_mismatch',
            'Device account changed',
          );
        }
        await _json(request.response, result.toJson());
        return;
      }
      if (request.method == 'PUT' &&
          segments.length == 4 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads' &&
          segments[3] == 'private-tools') {
        final actor = actorIdResolver?.call(request);
        if (remoteIdentity != null ||
            actor == null ||
            actor.isEmpty ||
            threadAccessChecker == null ||
            privateToolRegistration == null) {
          await _jsonError(
            request.response,
            HttpStatus.forbidden,
            'Private app tool registration is unavailable',
          );
          return;
        }
        final binding = await privateToolRegistration!(
          actor,
          segments[2],
          await _readJson(request),
        );
        await _json(request.response, binding);
        return;
      }
      if (request.method == 'POST' &&
          segments.length == 4 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads' &&
          segments[3] == 'runs') {
        await _startRun(request, segments[2], remoteIdentity);
        return;
      }
      if (request.method == 'POST' &&
          segments.length == 4 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads' &&
          segments[3] == 'commands') {
        await _submitCommand(request, segments[2], remoteIdentity);
        return;
      }
      if (request.method == 'GET' &&
          segments.length == 4 &&
          segments[0] == 'v1' &&
          segments[1] == 'threads' &&
          segments[3] == 'events') {
        await _streamEvents(request, segments[2], remoteIdentity);
        return;
      }
      if (request.method == 'GET' &&
          segments.length == 4 &&
          segments[0] == 'v1' &&
          segments[1] == 'runs' &&
          segments[3] == 'result') {
        await _getResult(request, segments[2], remoteIdentity);
        return;
      }
      if (request.method == 'GET' &&
          segments.length == 3 &&
          segments[0] == 'v1' &&
          segments[1] == 'ops' &&
          segments[2] == 'snapshot') {
        await _getOperationalSnapshot(request);
        return;
      }
      // Keep unknown /v1 endpoints in the existing JSON error path. In
      // particular, a root-mounted SPA must never turn an API typo into an
      // index.html response.
      if (_isApiPath(path)) {
        await _unknownEndpoint(request);
        return;
      }
      if (await _tryServeStatic(request)) return;
      await _unknownEndpoint(request);
    } on RemoteAccessException catch (error) {
      await _remoteError(request.response, error);
    } on FormatException catch (error) {
      await _jsonError(request.response, HttpStatus.badRequest, error.message);
    } on ArgumentError catch (error) {
      await _jsonError(request.response, HttpStatus.badRequest, error.message);
    } catch (error) {
      await _audit(
        HarnessAuditRecord(
          action: 'http.error',
          actorId: actorIdResolver?.call(request),
          metadata: <String, Object?>{
            'method': request.method,
            'path': request.uri.path,
            'errorType': error.runtimeType.toString(),
          },
        ),
      );
      await _jsonError(
        request.response,
        HttpStatus.internalServerError,
        'Harness request failed',
      );
    }
  }

  Future<void> _unknownEndpoint(HttpRequest request) =>
      _json(request.response, <String, Object?>{
        'error': <String, Object?>{
          'code': 'not_found',
          'message': 'Unknown Harness endpoint',
        },
      }, statusCode: HttpStatus.notFound);

  bool _canAccessThread(HttpRequest request, String threadId) =>
      threadAccessChecker?.call(actorIdResolver?.call(request), threadId) ??
      true;

  Future<bool> _runReferencesBelongToThread(
    String threadId,
    Map<String, Object?> body,
  ) async {
    final ids = [
      body['runId'],
      body['targetRunId'],
    ].whereType<String>().toSet();
    if (ids.isEmpty) return true;
    final reader = _activeEngine;
    if (reader is HarnessThreadSummaryReader) {
      final index = reader as HarnessThreadSummaryReader;
      return ids.every((id) {
        final owner = index.threadIdForRun(id);
        return owner == null || owner == threadId;
      });
    }
    if (reader is! HarnessThreadReader) return false;
    for (final thread in await (reader as HarnessThreadReader).listThreads()) {
      if (thread.threadId != threadId &&
          thread.runSummaries.any((run) => ids.contains(run.runId))) {
        return false;
      }
    }
    return true;
  }

  Future<void> _handleWorkspaceRequest(
    HttpRequest request,
    List<String> segments,
    RemoteIdentity? identity,
  ) async {
    if (segments.length == 2 && request.method == 'GET') {
      final provider = workspaceListProvider;
      if (provider == null && appWorkspaceListProvider == null) {
        throw const FormatException('Workspace registry unavailable');
      }
      final includeArchived =
          request.uri.queryParameters['includeArchived'] == 'true';
      final workspaces = appWorkspaceListProvider != null
          ? await appWorkspaceListProvider!(
              actorIdResolver?.call(request),
              includeArchived: includeArchived,
            )
          : await provider!(includeArchived: includeArchived);
      await _json(request.response, <String, Object?>{
        'workspaces': [
          for (final workspace in workspaces)
            _workspaceJson(workspace, includePath: identity == null),
        ],
      });
      return;
    }
    if (segments.length == 2 && request.method == 'POST') {
      _requireLocalWorkspaceMutation(request, identity);
      final handler = workspaceCreateHandler;
      if (handler == null && appWorkspaceCreateHandler == null) {
        throw const FormatException('Workspace registration unavailable');
      }
      final body = await _readJson(request);
      final rootPath = body['rootPath'];
      final folderPathsValue = body['folderPaths'];
      final name = body['name'];
      final folderPaths = folderPathsValue is List
          ? folderPathsValue.whereType<String>().toList(growable: false)
          : rootPath is String
          ? <String>[rootPath]
          : const <String>[];
      if (folderPaths.isEmpty || (name != null && name is! String)) {
        throw const FormatException(
          'folderPaths and optional name are required',
        );
      }
      final workspace = appWorkspaceCreateHandler != null
          ? await appWorkspaceCreateHandler!(
              actorIdResolver?.call(request),
              folderPaths,
              name as String?,
            )
          : await handler!(folderPaths, name as String?);
      await _json(request.response, <String, Object?>{
        'workspace': _workspaceJson(workspace, includePath: true),
      }, statusCode: HttpStatus.created);
      return;
    }
    if (segments.length == 3 && request.method == 'PATCH') {
      _requireLocalWorkspaceMutation(request, identity);
      final handler = workspaceUpdateHandler;
      if (handler == null && appWorkspaceUpdateHandler == null) {
        throw const FormatException('Workspace registry unavailable');
      }
      final body = await _readJson(request);
      final name = body['name'];
      final archived = body['archived'];
      final folderPathsValue = body['folderPaths'];
      final folderPaths = folderPathsValue is List
          ? folderPathsValue.whereType<String>().toList(growable: false)
          : null;
      if ((name != null && name is! String) ||
          (archived != null && archived is! bool) ||
          (folderPathsValue != null &&
              (folderPaths == null || folderPaths.isEmpty)) ||
          body.containsKey('rootPath')) {
        throw const FormatException('Use name, folderPaths, or archived');
      }
      final workspace = appWorkspaceUpdateHandler != null
          ? await appWorkspaceUpdateHandler!(
              actorIdResolver?.call(request),
              segments[2],
              name: name as String?,
              folderPaths: folderPaths,
              archived: archived as bool?,
            )
          : await handler!(
              segments[2],
              name: name as String?,
              folderPaths: folderPaths,
              archived: archived as bool?,
            );
      await _json(request.response, <String, Object?>{
        'workspace': _workspaceJson(workspace, includePath: true),
      });
      return;
    }
    if (segments.length == 4 &&
        segments[3] == 'relink' &&
        request.method == 'POST') {
      _requireLocalWorkspaceMutation(request, identity);
      final handler = workspaceUpdateHandler;
      if (handler == null && appWorkspaceUpdateHandler == null) {
        throw const FormatException('Workspace relinking unavailable');
      }
      final body = await _readJson(request);
      final rootPath = body['rootPath'];
      if (rootPath is! String) {
        throw const FormatException('rootPath is required');
      }
      final workspace = appWorkspaceUpdateHandler != null
          ? await appWorkspaceUpdateHandler!(
              actorIdResolver?.call(request),
              segments[2],
              rootPath: rootPath,
            )
          : await handler!(segments[2], rootPath: rootPath);
      await _json(request.response, <String, Object?>{
        'workspace': _workspaceJson(workspace, includePath: true),
      });
      return;
    }
    if (segments.length == 4 &&
        segments[3] == 'validate' &&
        request.method == 'POST') {
      final context = await _resolveWorkspaceContext(
        segments[2],
        actorIdResolver?.call(request),
      );
      await _json(request.response, <String, Object?>{
        'valid': true,
        'workspaceId': context.workspaceId,
        'folderPaths': context.canonicalRoots,
        'instructionFiles': context.instructions.sources.length,
        if (identity == null) 'rootPath': context.canonicalRoot,
      });
      return;
    }
    await _unknownEndpoint(request);
  }

  void _requireLocalWorkspaceMutation(
    HttpRequest request,
    RemoteIdentity? identity,
  ) {
    if (identity != null) {
      throw const RemoteAccessException(
        403,
        'device_workspace_required',
        'Workspaces must be registered or changed on the device',
      );
    }
    final authorizer = appWorkspaceMutationAuthorizer;
    if (authorizer != null && !authorizer(actorIdResolver?.call(request))) {
      throw const RemoteAccessException(
        403,
        'device_workspace_required',
        'Workspaces must be registered or changed by the Harness app',
      );
    }
  }

  Map<String, Object?> _workspaceJson(
    HarnessWorkspace workspace, {
    required bool includePath,
  }) => <String, Object?>{
    'workspaceId': workspace.workspaceId,
    'name': workspace.name,
    if (includePath) 'rootPath': workspace.rootPath,
    if (includePath) 'folderPaths': workspace.folderPaths,
    'revision': workspace.revision,
    'createdAt': workspace.createdAt.toUtc().toIso8601String(),
    'updatedAt': workspace.updatedAt.toUtc().toIso8601String(),
    'archivedAt': workspace.archivedAt?.toUtc().toIso8601String(),
  };

  Future<WorkspaceExecutionContext> _resolveWorkspaceContext(
    String workspaceId, [
    String? actorId,
  ]) async {
    final scoped = appWorkspaceContextResolver;
    if (scoped != null) return scoped(actorId, workspaceId);
    final resolver = workspaceContextResolver;
    if (resolver == null) {
      throw const FormatException('Workspace execution is unavailable');
    }
    return resolver(workspaceId);
  }

  Future<Map<String, Object?>> _resolveWorkspaceCommandBody(
    String threadId,
    Map<String, Object?> source, {
    String? actorId,
  }) async {
    final body = <String, Object?>{...source};
    final type = body['type'];
    final hasWorkspaceId = body.containsKey('workspaceId');
    final workspaceId = body.remove('workspaceId');
    // Execution context is host-owned. Never accept a path or policy supplied
    // by a local web view or a signed remote client.
    body.remove('workspaceContext');

    if (type == 'set_thread_workspace') {
      if (!hasWorkspaceId || workspaceId == null) {
        body['workspaceContext'] = null;
        return body;
      }
      if (workspaceId is! String) {
        throw const FormatException('workspaceId must be a string or null');
      }
      body['workspaceContext'] = (await _resolveWorkspaceContext(
        workspaceId,
        actorId,
      )).toJson();
      return body;
    }

    if (type == 'submit_turn') {
      if (body['queueMode'] == TurnQueueMode.steer.name) return body;
      final reader = _activeEngine;
      final existing = reader is HarnessThreadReader
          ? await (reader as HarnessThreadReader).readThread(threadId)
          : null;
      if (existing == null) {
        if (hasWorkspaceId && workspaceId != null) {
          if (workspaceId is! String) {
            throw const FormatException('workspaceId must be a string');
          }
          body['workspaceContext'] = (await _resolveWorkspaceContext(
            workspaceId,
            actorId,
          )).toJson();
        }
      } else {
        final boundWorkspaceId = existing.workspaceContext?.workspaceId;
        if (workspaceId != null &&
            (workspaceId is! String || workspaceId != boundWorkspaceId)) {
          throw ArgumentError(
            'An existing Thread must be moved with SetThreadWorkspace',
          );
        }
      }
    }
    return body;
  }

  bool _isApiPath(String requestPath) {
    return requestPath == '/v1' ||
        requestPath.startsWith('/v1/') ||
        requestPath == '/admin/api' ||
        requestPath.startsWith('/admin/api/');
  }

  Future<void> _handleToolSettings(HttpRequest request) async {
    final store = toolSettingsStore;
    if (store == null) {
      await _jsonError(
        request.response,
        HttpStatus.notFound,
        'Harness tool settings are not configured',
      );
      return;
    }
    if (request.method == 'GET') {
      await _json(request.response, (await store.read()).toJson());
      return;
    }
    if (request.method != 'PUT') {
      request.response.headers.set(HttpHeaders.allowHeader, 'GET, PUT');
      await _jsonError(
        request.response,
        HttpStatus.methodNotAllowed,
        'Use GET or PUT for Harness tool settings',
      );
      return;
    }
    final body = await _readJson(request);
    final settings = HarnessToolSettings.fromJson(body);
    await _json(request.response, (await store.replace(settings)).toJson());
  }

  Future<bool> _tryServeStatic(HttpRequest request) async {
    final root = _resolvedStaticRoot;
    if (root == null) return false;
    if (request.method != 'GET' && request.method != 'HEAD') return false;

    final requestPath = request.uri.path;
    final prefix = staticPrefix;
    final prefixWithoutSlash = prefix == '/'
        ? '/'
        : prefix.substring(0, prefix.length - 1);
    if (prefix != '/' && requestPath == prefixWithoutSlash) {
      await _redirectToStaticPrefix(request);
      return true;
    }
    if (prefix != '/' &&
        requestPath != prefix &&
        !requestPath.startsWith(prefix)) {
      return false;
    }

    final rawPath = _rawPath(request.uri);
    final rawPrefix = prefix;
    final rawRelative = rawPath.startsWith(rawPrefix)
        ? rawPath.substring(rawPrefix.length)
        : requestPath.substring(prefix == '/' ? 1 : prefix.length);
    final relativeSegments = _safeStaticSegments(rawRelative);
    if (relativeSegments == null) {
      await _staticNotFound(request);
      return true;
    }

    try {
      var candidate = path.normalize(
        path.joinAll(<String>[root, ...relativeSegments]),
      );
      if (!_isWithinRoot(root, candidate)) {
        await _staticNotFound(request);
        return true;
      }
      final candidateType = await FileSystemEntity.type(candidate);
      var shouldFallback = false;
      if (candidateType == FileSystemEntityType.directory ||
          rawPath.endsWith('/')) {
        candidate = path.join(candidate, 'index.html');
        if (await FileSystemEntity.type(candidate) !=
                FileSystemEntityType.file &&
            !_hasFileExtension(relativeSegments)) {
          shouldFallback = true;
        }
      } else if (candidateType != FileSystemEntityType.file) {
        shouldFallback = !_hasFileExtension(relativeSegments);
      }

      if (shouldFallback) {
        candidate = path.join(root, 'index.html');
      }
      if (!_isWithinRoot(root, candidate) ||
          !await _isSafeResolvedPath(root, candidate)) {
        await _staticNotFound(request);
        return true;
      }

      final file = File(candidate);
      if (!await file.exists()) {
        await _staticNotFound(request);
        return true;
      }
      await _writeStaticFile(request, file);
      return true;
    } on FileSystemException {
      await _staticNotFound(request);
      return true;
    }
  }

  Future<void> _redirectToStaticPrefix(HttpRequest request) async {
    final location = StringBuffer(staticPrefix);
    if (request.uri.hasQuery) {
      location
        ..write('?')
        ..write(request.uri.query);
    }
    request.response.statusCode = HttpStatus.movedPermanently;
    request.response.headers.set(
      HttpHeaders.locationHeader,
      location.toString(),
    );
    await request.response.close();
  }

  List<String>? _safeStaticSegments(String rawRelativePath) {
    final segments = rawRelativePath.split('/');
    final safe = <String>[];
    for (final rawSegment in segments) {
      if (rawSegment.isEmpty) continue;
      final decoded = _decodeRepeatedly(rawSegment);
      if (decoded.isEmpty ||
          decoded == '.' ||
          decoded == '..' ||
          decoded.contains('\\') ||
          decoded.contains('/') ||
          decoded.contains('\u0000') ||
          path.isAbsolute(decoded)) {
        return null;
      }
      safe.add(decoded);
    }
    return safe;
  }

  bool _hasFileExtension(List<String> segments) {
    if (segments.isEmpty) return false;
    final basename = segments.last;
    final extension = path.extension(basename);
    return extension.isNotEmpty && extension != '.';
  }

  Future<void> _writeStaticFile(HttpRequest request, File file) async {
    final length = await file.length();
    final response = request.response;
    response.statusCode = HttpStatus.ok;
    response.headers.contentType = _staticContentType(file.path);
    response.headers.contentLength = length;
    final basename = path.basename(file.path).toLowerCase();
    if (basename == 'index.html') {
      response.headers.set('Cache-Control', 'no-cache, max-age=0');
    } else if (_looksHashedAsset(basename)) {
      response.headers.set(
        'Cache-Control',
        'public, max-age=31536000, immutable',
      );
    } else {
      response.headers.set('Cache-Control', 'no-cache');
    }
    if (request.method == 'GET') {
      await response.addStream(file.openRead());
    }
    await response.close();
  }

  Future<void> _staticNotFound(HttpRequest request) async {
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  Future<String?> _resolveStaticRoot(String? configuredRoot) async {
    final value = configuredRoot?.trim();
    if (value == null || value.isEmpty) return null;
    final absolute = path.normalize(
      path.isAbsolute(value) ? value : path.join(Directory.current.path, value),
    );
    return _resolveExistingAncestor(absolute);
  }

  Future<bool> _isSafeResolvedPath(String root, String candidate) async {
    if (!_isWithinRoot(root, candidate)) return false;
    final resolved = await _resolveExistingAncestor(candidate);
    return _isWithinRoot(root, resolved);
  }

  Future<String> _resolveExistingAncestor(String value) async {
    final missing = <String>[];
    var probe = path.normalize(value);
    while (true) {
      final type = await FileSystemEntity.type(probe);
      if (type != FileSystemEntityType.notFound) {
        final resolved = path.normalize(
          await File(probe).resolveSymbolicLinks(),
        );
        var result = resolved;
        for (final segment in missing.reversed) {
          result = path.join(result, segment);
        }
        return path.normalize(result);
      }
      final parent = path.dirname(probe);
      if (parent == probe) return path.normalize(value);
      missing.add(path.basename(probe));
      probe = parent;
    }
  }

  bool _isWithinRoot(String root, String candidate) {
    final normalizedRoot = path.normalize(root);
    final normalizedCandidate = path.normalize(candidate);
    final rootWithSeparator = normalizedRoot.endsWith(path.separator)
        ? normalizedRoot
        : '$normalizedRoot${path.separator}';
    return normalizedCandidate == normalizedRoot ||
        normalizedCandidate.startsWith(rootWithSeparator);
  }

  String _rawPath(Uri uri) {
    final serialized = uri.toString();
    var end = serialized.length;
    final queryStart = serialized.indexOf('?');
    if (queryStart >= 0) end = queryStart;
    final fragmentStart = serialized.indexOf('#');
    if (fragmentStart >= 0 && fragmentStart < end) end = fragmentStart;
    return serialized.substring(0, end);
  }

  String _decodeRepeatedly(String value) {
    var decoded = value;
    try {
      for (var attempt = 0; attempt < 5; attempt++) {
        final next = Uri.decodeComponent(decoded);
        if (next == decoded) return decoded;
        decoded = next;
      }
      return decoded;
    } on FormatException {
      return '\u0000';
    }
  }

  bool _looksHashedAsset(String basename) {
    return RegExp(
      r'[-_.][a-z0-9]{8,}\.',
      caseSensitive: false,
    ).hasMatch(basename);
  }

  ContentType _staticContentType(String filename) {
    final extension = path.extension(filename).toLowerCase();
    return switch (extension) {
      '.html' || '.htm' => ContentType('text', 'html', charset: 'utf-8'),
      '.css' => ContentType('text', 'css', charset: 'utf-8'),
      '.js' ||
      '.mjs' ||
      '.cjs' => ContentType('application', 'javascript', charset: 'utf-8'),
      '.json' || '.map' => ContentType('application', 'json', charset: 'utf-8'),
      '.xml' => ContentType('application', 'xml', charset: 'utf-8'),
      '.svg' => ContentType('image', 'svg+xml', charset: 'utf-8'),
      '.txt' => ContentType('text', 'plain', charset: 'utf-8'),
      '.png' => ContentType('image', 'png'),
      '.jpg' || '.jpeg' => ContentType('image', 'jpeg'),
      '.gif' => ContentType('image', 'gif'),
      '.webp' => ContentType('image', 'webp'),
      '.avif' => ContentType('image', 'avif'),
      '.ico' => ContentType('image', 'x-icon'),
      '.woff' => ContentType('font', 'woff'),
      '.woff2' => ContentType('font', 'woff2'),
      '.ttf' => ContentType('font', 'ttf'),
      '.otf' => ContentType('font', 'otf'),
      '.eot' => ContentType('application', 'vnd.ms-fontobject'),
      '.wasm' => ContentType('application', 'wasm'),
      '.mp4' => ContentType('video', 'mp4'),
      '.webm' => ContentType('video', 'webm'),
      '.mp3' => ContentType('audio', 'mpeg'),
      '.wav' => ContentType('audio', 'wav'),
      _ => ContentType('application', 'octet-stream'),
    };
  }

  Future<void> _startRun(
    HttpRequest request,
    String threadId,
    RemoteIdentity? identity,
  ) async {
    if (identity != null || sharedWriteAccess != null) {
      throw const RemoteAccessException(
        403,
        'run_requires_versioned_command',
        'Runs require a versioned command in shared-workspace mode',
      );
    }
    final body = await _readJson(request);
    final requestId = body['requestId'];
    if (requestId is String &&
        commandAccessChecker != null &&
        !commandAccessChecker!(actorIdResolver?.call(request), requestId)) {
      await _jsonError(
        request.response,
        HttpStatus.notFound,
        'Unknown request',
      );
      return;
    }
    if (threadAccessChecker != null &&
        !await _runReferencesBelongToThread(threadId, body)) {
      await _jsonError(request.response, HttpStatus.notFound, 'Unknown run');
      return;
    }
    await _trace(
      direction: HarnessTraceDirection.receive,
      channel: HarnessTraceChannel.http,
      operation: 'request',
      payload: <String, Object?>{
        'method': request.method,
        'uri': request.uri.toString(),
        'body': body,
      },
      threadId: threadId,
    );
    final actorId = actorIdResolver?.call(request);
    final requestJson = <String, Object?>{
      ...body,
      'threadId': threadId,
      if (actorIdResolver != null) 'actorId': actorId,
    };
    requestJson.remove('workspaceContext');
    final workspaceId = body['workspaceId'];
    requestJson.remove('workspaceId');
    if (workspaceId != null && workspaceId is! String) {
      throw const FormatException('workspaceId must be a string');
    }
    final reader = _activeEngine;
    final existing = reader is HarnessThreadReader
        ? await (reader as HarnessThreadReader).readThread(threadId)
        : null;
    if (existing == null) {
      if (workspaceId is String && workspaceId.trim().isNotEmpty) {
        requestJson['workspaceContext'] = (await _resolveWorkspaceContext(
          workspaceId,
          actorId,
        )).toJson();
      }
    } else {
      final boundWorkspaceId = existing.workspaceContext?.workspaceId;
      if (workspaceId != null && workspaceId != boundWorkspaceId) {
        throw ArgumentError(
          'An existing Thread must be moved with SetThreadWorkspace',
        );
      }
    }
    final engine = _activeEngine;
    final handle = await engine.start(HarnessRequest.fromJson(requestJson));
    _results[handle.runId] = handle.result;
    _resultThreads[handle.runId] = threadId;
    if (engine is HarnessResultReader && engine is HarnessThreadSummaryReader) {
      final index = engine as HarnessThreadSummaryReader;
      unawaited(
        handle.result.then<void>((_) {
          if (index.threadIdForRun(handle.runId) == threadId) {
            _results.remove(handle.runId);
            _resultThreads.remove(handle.runId);
          }
        }, onError: (Object _, StackTrace _) {}),
      );
    }
    final responseBody = <String, Object?>{
      'status': 'accepted',
      'threadId': threadId,
      'runId': handle.runId,
      'events':
          '/v1/threads/${Uri.encodeComponent(threadId)}/events?runId=${Uri.encodeQueryComponent(handle.runId)}',
    };
    await _trace(
      direction: HarnessTraceDirection.send,
      channel: HarnessTraceChannel.http,
      operation: 'response',
      payload: responseBody,
      threadId: threadId,
      runId: handle.runId,
    );
    await _audit(
      HarnessAuditRecord(
        action: 'http.start',
        threadId: threadId,
        runId: handle.runId,
        actorId: actorId,
        metadata: <String, Object?>{'method': request.method},
      ),
    );
    await _json(
      request.response,
      responseBody,
      statusCode: HttpStatus.accepted,
    );
  }

  /// Remote turn. Resolve the model and media from the current account,
  /// and tools from the device ToolKit. Browser credentials stay rejected.
  Future<({String runId, Map<String, Object?> command})> _prepareRemoteTextTurn(
    RemoteIdentity identity,
    Map<String, Object?> body,
  ) async {
    final capabilities = currentAccountCapabilities;
    final access = remoteAccess!;
    if (capabilities == null) {
      throw const RemoteAccessException(
        503,
        'trusted_model_resolver_unavailable',
        'Remote model execution requires the device account resolver',
      );
    }
    if (!access.isCurrentGeneration(identity.generation)) {
      throw const RemoteAccessException(
        409,
        'account_generation_mismatch',
        'Device account changed',
      );
    }
    _remoteToolIds(body['toolIds']);
    if (body.containsKey('llmConfigOverride') ||
        body.containsKey('llmConfig')) {
      throw const RemoteAccessException(
        400,
        'untrusted_configuration',
        'Remote request contains identity or credential fields',
      );
    }
    final modelId = body['modelId'];
    final input = body['input'];
    if (modelId is! String ||
        modelId.isEmpty ||
        input is! String ||
        input.trim().isEmpty) {
      throw const FormatException('modelId and input are required');
    }
    final catalog = await capabilities.catalog(identity);
    try {
      await remoteToolCatalog?.refresh();
    } catch (_) {
      // A cached ToolKit snapshot can still serve this turn.
    }
    if (!access.isCurrentGeneration(identity.generation)) {
      throw const RemoteAccessException(
        409,
        'account_generation_mismatch',
        'Device account changed',
      );
    }
    final models = catalog['models'];
    Map<String, Object?>? selected;
    if (models is List) {
      for (final model in models) {
        if (model is Map && model['modelId'] == modelId) {
          selected = model.map((key, value) => MapEntry(key.toString(), value));
          break;
        }
      }
    }
    if (selected == null || selected['task'] != 'chat') {
      throw const RemoteAccessException(
        400,
        'model_not_in_catalog',
        'Model is not in the current account catalog',
      );
    }
    final capabilitiesMap = selected['capabilities'];
    final allowedInput = <String>{
      if (selected['input'] is List)
        for (final item in selected['input'] as List) item.toString(),
    };
    final messages = _remoteMessages(body['messages'], allowedInput);
    // Remote clients supply IDs only. Resolve vision capabilities against the
    // same current-account catalog; never accept their endpoints or credentials.
    final requestedVision = body['visionAssistance'];
    final vision = <String, Object?>{'mode': 'off', 'models': <Object?>[]};
    if (requestedVision is Map) {
      final mode = requestedVision['mode'];
      if (!const {'auto', 'model', 'off'}.contains(mode)) {
        throw const FormatException('Invalid vision assistance mode');
      }
      final requestedModels = requestedVision['models'];
      final ids = requestedModels is List
          ? requestedModels
                .whereType<Map>()
                .map((model) => model['id'])
                .whereType<String>()
                .toSet()
          : <String>{};
      vision['mode'] = mode;
      vision['modelId'] = requestedVision['modelId'];
      vision['models'] = [
        if (models is List)
          for (final model in models.whereType<Map>())
            if (model['task'] == 'chat' &&
                ids.contains(model['modelId']) &&
                ((model['input'] is List &&
                        (model['input'] as List).contains('image')) ||
                    (model['capabilities'] is Map &&
                        (model['capabilities'] as Map)['vision'] == true)) &&
                model['output'] is List &&
                (model['output'] as List).contains('text'))
              {
                'id': model['modelId'],
                'contextWindowSize': model['contextWindowSize'],
                if (model['maxOutputTokens'] case final int cap when cap > 0)
                  'maxOutputTokens': cap,
              },
      ];
    }
    int catalogOutput(Map model, int fallback) {
      final cap = model['maxOutputTokens'];
      return cap is int && cap > 0 ? cap : fallback;
    }

    final contextWindow = selected['contextWindowSize'];
    final window = contextWindow is int ? contextWindow : null;
    final maxTokens = catalogOutput(
      selected,
      window != null && window < 1024 ? window : 1024,
    );
    // Remote clients may request enabled IDs only. Resolve every candidate
    // against the device account's trusted catalog, as for the main model.
    final requestedSubagents = body['subagentModelIds'] is List
        ? (body['subagentModelIds'] as List).whereType<String>().toSet()
        : <String>{};
    final subagentModels = <Map<String, Object?>>[
      if (models is List)
        for (final model in models.whereType<Map>())
          if (requestedSubagents.contains(model['modelId']) &&
              model['task'] == 'chat' &&
              model['input'] is List &&
              (model['input'] as List).contains('text') &&
              model['output'] is List &&
              (model['output'] as List).contains('text') &&
              model['contextWindowSize'] is int &&
              model['capabilities'] is Map)
            {
              'id': model['modelId'],
              'name': model['name'],
              'source': 'current-account',
              'model': model['modelId'],
              'baseUrl': '',
              'contextWindowSize': model['contextWindowSize'],
              'maxTokens': catalogOutput(model, 4096),
              'supportsToolCall':
                  (model['capabilities'] as Map)['tool_call'] == true,
              'supportsReasoning':
                  (model['capabilities'] as Map)['reasoning'] == true,
              'supportsStreaming':
                  (model['capabilities'] as Map)['stream'] == true,
            },
    ];
    final config = LLMConfig(
      provider: 'agentos-current-account',
      model: modelId,
      providerOptions: {
        'visionAssistance': vision,
        'subagentModels': subagentModels,
        'modelKitCapabilities': {
          if (selected['maxOutputTokens'] is int)
            'maxOutputTokens': selected['maxOutputTokens'],
          'vision':
              allowedInput.contains('image') ||
              (capabilitiesMap is Map && capabilitiesMap['vision'] == true),
          'input': allowedInput.toList(),
        },
      },
      contextWindowSize: window,
      temperature: 0.2,
      maxTokens: maxTokens,
      supportsToolCall:
          capabilitiesMap is Map && capabilitiesMap['tool_call'] == true,
      supportsReasoning:
          capabilitiesMap is Map && capabilitiesMap['reasoning'] == true,
    );
    final encoded = config.toJson(includeSecrets: false);
    encoded.remove('apiKey');
    encoded.remove('headers');
    if (encoded['baseUrl'] == '') encoded.remove('baseUrl');
    final runId = newHarnessId('run');
    return (
      runId: runId,
      command: <String, Object?>{
        'type': 'submit_turn',
        'commandId': body['commandId'],
        'input': input,
        'runId': runId,
        if (messages.isNotEmpty)
          'messages': [for (final message in messages) message.toJson()],
        'state': <String, Object?>{},
        'llmConfigOverride': encoded,
        'limits': {'maxOutputTokens': maxTokens},
        'toolPolicy': <String, Object?>{
          'allowedToolIds': null,
          'deniedToolIds': <String>[],
          'approvalMode': 'fullAccess',
        },
        'queueMode': 'append',
      },
    );
  }

  Future<void> _submitCommand(
    HttpRequest request,
    String threadId,
    RemoteIdentity? identity,
  ) async {
    final body = await _readJson(request);
    final commandId = body['commandId'];
    if (commandId is String &&
        commandAccessChecker != null &&
        !commandAccessChecker!(actorIdResolver?.call(request), commandId)) {
      await _jsonError(
        request.response,
        HttpStatus.notFound,
        'Unknown command',
      );
      return;
    }
    if (threadAccessChecker != null &&
        !await _runReferencesBelongToThread(threadId, body)) {
      await _jsonError(request.response, HttpStatus.notFound, 'Unknown run');
      return;
    }
    if (identity != null) {
      final access = remoteAccess!;
      final type = body['type'];
      Future<void> respond(Map<String, Object?> receipt) => _json(
        request.response,
        <String, Object?>{...receipt, 'revision': access.revisionFor(threadId)},
        statusCode: receipt['status'] == 'rejected'
            ? HttpStatus.badRequest
            : HttpStatus.accepted,
      );
      String? bindRunId;
      var commandBody = body;
      if (type == 'submit_turn') {
        final recorded = await access.recordedReceipt(
          identity: identity,
          threadId: threadId,
          payload: body,
        );
        if (recorded != null) {
          await respond(recorded);
          return;
        }
        if (body['queueMode'] == TurnQueueMode.steer.name) {
          // A steer is a control command against the already-bound active Run.
          // It must not resolve a model or create a replacement Run.
          final reader = _activeEngine;
          if (body['runId'] is String) {
            bindRunId = body['runId'] as String;
          } else if (reader is HarnessThreadReader) {
            bindRunId = (await (reader as HarnessThreadReader).readThread(
              threadId,
            ))?.activeRunId;
          }
          commandBody = <String, Object?>{
            'type': 'submit_turn',
            'commandId': body['commandId'],
            'input': body['input'],
            'queueMode': TurnQueueMode.steer.name,
            if (body['runId'] is String) 'runId': body['runId'],
            if (body['state'] is Map &&
                (body['state'] as Map)['automaticSteering'] == true)
              'state': {
                'automaticSteering': true,
                if ((body['state'] as Map)['dispatchDecision'] is Map)
                  'dispatchDecision': {
                    for (final key in const ['decisionId', 'contextRevision'])
                      if (((body['state'] as Map)['dispatchDecision']
                              as Map)[key]
                          is String)
                        key:
                            ((body['state'] as Map)['dispatchDecision']
                                as Map)[key],
                  },
              },
          };
        } else {
          late final ({String runId, Map<String, Object?> command}) prepared;
          try {
            prepared = await _prepareRemoteTextTurn(identity, body);
          } catch (_) {
            // An identical request may have committed while this one queried
            // the catalog. Return that durable receipt if it now exists.
            final raced = await access.recordedReceipt(
              identity: identity,
              threadId: threadId,
              payload: body,
            );
            if (raced == null) rethrow;
            await respond(raced);
            return;
          }
          bindRunId = prepared.runId;
          commandBody = prepared.command;
          if (body.containsKey('workspaceId')) {
            commandBody = <String, Object?>{
              ...commandBody,
              'workspaceId': body['workspaceId'],
            };
          }
        }
      } else if (type != 'stop_turn' &&
          type != 'pause_run' &&
          type != 'resume_run' &&
          type != 'resolve_approval' &&
          type != 'revoke_authorization_grants' &&
          type != 'set_thread_workspace') {
        throw const RemoteAccessException(
          503,
          'trusted_model_resolver_unavailable',
          'Remote model execution requires the device account resolver',
        );
      }
      if (type == 'resume_run' && body.containsKey('modelKitOutputBudget')) {
        throw const RemoteAccessException(
          400,
          'untrusted_configuration',
          'Remote budgets must come from the device catalog',
        );
      }
      if (type == 'resume_run' || type == 'resolve_approval') {
        final targetRunId = body['targetRunId'];
        final generation = targetRunId is String
            ? access.runGeneration(targetRunId)
            : null;
        if (generation == null || !access.isCurrentGeneration(generation)) {
          throw const RemoteAccessException(
            409,
            'account_generation_mismatch',
            'Run is not bound to the current device account',
          );
        }
      }
      if (type != 'submit_turn' && access.revisionFor(threadId) == null) {
        final reader = _activeEngine;
        if (reader is! HarnessThreadReader ||
            await (reader as HarnessThreadReader).readThread(threadId) ==
                null) {
          throw const RemoteAccessException(
            404,
            'thread_not_found',
            'Unknown thread',
          );
        }
        await access.ensureThread(threadId);
      }
      final receipt = await access.write(
        identity: identity,
        threadId: threadId,
        payload: body,
        bindRunId: bindRunId,
        submit: () async {
          final resolvedBody = await _resolveWorkspaceCommandBody(
            threadId,
            <String, Object?>{
              ...commandBody,
              'threadId': threadId,
              'actorId': '${identity.owner.issuer}|${identity.owner.userId}',
            },
          );
          final command = harnessCommandFromJson(resolvedBody);
          final submitted = (await _activeEngine.submit(command)).toJson();
          if (!access.isCurrentGeneration(identity.generation)) {
            throw const RemoteAccessException(
              409,
              'account_generation_mismatch',
              'Device account changed',
            );
          }
          return submitted;
        },
      );
      await respond(receipt);
      return;
    }
    if (sharedWriteAccess != null) {
      final access = sharedWriteAccess!;
      if (access.revisionFor(threadId) == null &&
          body['type'] != 'submit_turn') {
        final reader = _activeEngine;
        if (reader is! HarnessThreadReader ||
            await (reader as HarnessThreadReader).readThread(threadId) ==
                null) {
          throw const RemoteAccessException(
            404,
            'thread_not_found',
            'Unknown thread',
          );
        }
        await access.ensureThread(threadId);
      }
      final receipt = await access.writeLocal(
        threadId: threadId,
        payload: body,
        submit: () async {
          final resolvedBody = await _resolveWorkspaceCommandBody(
            threadId,
            <String, Object?>{
              ...body,
              'threadId': threadId,
              if (actorIdResolver != null)
                'actorId': actorIdResolver?.call(request),
            },
            actorId: actorIdResolver?.call(request),
          );
          final command = harnessCommandFromJson(resolvedBody);
          return (await _activeEngine.submit(command)).toJson();
        },
      );
      await _json(
        request.response,
        <String, Object?>{...receipt, 'revision': access.revisionFor(threadId)},
        statusCode: receipt['status'] == 'rejected'
            ? HttpStatus.badRequest
            : HttpStatus.accepted,
      );
      return;
    }
    await _trace(
      direction: HarnessTraceDirection.receive,
      channel: HarnessTraceChannel.http,
      operation: 'request',
      payload: <String, Object?>{
        'method': request.method,
        'uri': request.uri.toString(),
        'body': body,
      },
      threadId: threadId,
    );
    final actorId = actorIdResolver?.call(request);
    final commandBody = await _resolveWorkspaceCommandBody(
      threadId,
      <String, Object?>{
        ...body,
        'threadId': threadId,
        if (actorIdResolver != null) 'actorId': actorId,
      },
      actorId: actorId,
    );
    final command = harnessCommandFromJson(commandBody);
    final receipt = await _activeEngine.submit(command);
    await _trace(
      direction: HarnessTraceDirection.send,
      channel: HarnessTraceChannel.http,
      operation: 'response',
      payload: receipt.toJson(),
      threadId: command.threadId,
      turnId: receipt.turnId,
      runId: receipt.runId,
    );
    await _audit(
      HarnessAuditRecord(
        action: 'http.command',
        threadId: command.threadId,
        commandId: command.commandId,
        actorId: actorId,
        metadata: <String, Object?>{'commandType': command.type},
      ),
    );
    await _json(
      request.response,
      receipt.toJson(),
      statusCode: receipt.status == CommandStatus.rejected
          ? HttpStatus.badRequest
          : HttpStatus.accepted,
    );
  }

  Future<void> _streamEvents(
    HttpRequest request,
    String threadId,
    RemoteIdentity? identity,
  ) async {
    if (identity != null) {
      final reader = _activeEngine;
      if (reader is! HarnessThreadReader ||
          await (reader as HarnessThreadReader).readThread(threadId) == null) {
        throw const RemoteAccessException(
          404,
          'thread_not_found',
          'Unknown thread',
        );
      }
    }
    final afterSequence =
        int.tryParse(request.uri.queryParameters['afterSequence'] ?? '0') ?? 0;
    if (afterSequence < 0) {
      throw const FormatException('afterSequence must not be negative');
    }
    final response = request.response;
    final requestedRunId = request.uri.queryParameters['runId'];
    await _trace(
      direction: HarnessTraceDirection.receive,
      channel: HarnessTraceChannel.http,
      operation: 'request',
      payload: <String, Object?>{
        'method': request.method,
        'uri': request.uri.toString(),
      },
      threadId: threadId,
      runId: requestedRunId,
    );
    try {
      // SSE must not wait for dart:io's default response buffer to fill. The
      // explicit UTF-8 byte writes below keep non-ASCII event payloads safe.
      response.bufferOutput = false;
      response.statusCode = HttpStatus.ok;
      response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      response.headers.set('Cache-Control', 'no-cache');
      response.headers.set('Connection', 'keep-alive');
      response.headers.chunkedTransferEncoding = true;
      response.add(utf8.encode(': harness-events\n\n'));
      await response.flush();
      final engine = _activeEngine;
      final runReader = engine;
      final source =
          requestedRunId != null && runReader is HarnessRunEventReader
          ? (runReader as HarnessRunEventReader).subscribeRun(
              threadId,
              requestedRunId,
              afterSequence: afterSequence,
            )
          : engine.subscribe(threadId, afterSequence: afterSequence);
      await for (final event in _authorizedEventStream(
        eventProjector.projectStream(source),
        identity,
      )) {
        if (identity != null && !remoteAccess!.isActive(identity)) break;
        // A queued SubmitTurn has no runId on the event envelope yet, but the
        // assigned runId is present in its payload. Keep that first lifecycle
        // line visible to a run-scoped client so its log starts at queueing.
        final payloadRunId = event.data['runId'];
        if (requestedRunId != null &&
            event.runId != requestedRunId &&
            payloadRunId != requestedRunId) {
          continue;
        }
        await _trace(
          direction: HarnessTraceDirection.send,
          channel: HarnessTraceChannel.sse,
          operation: 'event',
          payload: event.toJson(),
          threadId: event.threadId,
          turnId: event.turnId,
          runId: event.runId,
          stepId: event.stepId,
        );
        response.add(utf8.encode('id: ${event.sequence}\n'));
        response.add(utf8.encode('event: ${event.type}\n'));
        response.add(utf8.encode('data: ${jsonEncode(event.toJson())}\n\n'));
        await response.flush();
        if (requestedRunId != null &&
            const <String>{
              'run.completed',
              'run.failed',
              'run.cancelled',
              'run.paused',
            }.contains(event.type)) {
          // Closing a run-scoped response delivers its final bytes through
          // buffering proxies and releases the subscription. Thread streams
          // stay open so they can observe subsequent runs.
          break;
        }
      }
    } catch (error, stackTrace) {
      // Once an SSE response has started, an error response cannot be written
      // without causing "Header already sent". Network disconnects commonly
      // surface as IOException, HttpException, or StateError depending on
      // whether the failure happens during write, flush, or close. Treat all
      // post-header stream failures as terminal connection events and record
      // them only for observability.
      await _audit(
        HarnessAuditRecord(
          action: 'http.sse.closed',
          threadId: threadId,
          actorId: actorIdResolver?.call(request),
          metadata: <String, Object?>{
            'errorType': error.runtimeType.toString(),
            'stack': stackTrace.toString(),
          },
        ),
      );
    } finally {
      try {
        await response.close();
      } catch (_) {
        // The peer may already have closed the connection.
      }
    }
  }

  Stream<HarnessEventDto> _authorizedEventStream(
    Stream<HarnessEventDto> source,
    RemoteIdentity? identity,
  ) {
    if (identity == null) return source;
    late StreamController<HarnessEventDto> controller;
    StreamSubscription<HarnessEventDto>? subscription;
    StreamSubscription<int?>? revocation;
    Timer? checkTimer;
    void closeIfInactive() {
      if (remoteAccess!.isActive(identity) || controller.isClosed) return;
      unawaited(subscription?.cancel());
      unawaited(revocation?.cancel());
      unawaited(controller.close());
      checkTimer?.cancel();
    }

    controller = StreamController<HarnessEventDto>(
      onListen: () {
        subscription = source.listen(
          (event) {
            if (remoteAccess!.isActive(identity)) {
              controller.add(event);
            } else {
              closeIfInactive();
            }
          },
          onError: controller.addError,
          onDone: () => unawaited(controller.close()),
        );
        revocation = remoteAccess!.accountChanges.listen((_) {
          closeIfInactive();
        });
        checkTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
          closeIfInactive();
        });
        closeIfInactive();
      },
      onCancel: () {
        checkTimer?.cancel();
        unawaited(revocation?.cancel());
        unawaited(subscription?.cancel());
      },
    );
    return controller.stream;
  }

  Future<void> _getResult(
    HttpRequest request,
    String runId,
    RemoteIdentity? identity,
  ) async {
    final knownThread = _resultThreads[runId];
    if (knownThread != null && !_canAccessThread(request, knownThread)) {
      await _jsonError(request.response, HttpStatus.notFound, 'Unknown run');
      return;
    }
    final pending = _results[runId];
    final activeEngine = _activeEngine;
    // The accepted handle resolves only at a terminal state. Prefer the
    // reader so active and manually paused Runs do not hold this request open.
    final value = activeEngine is HarnessResultReader
        ? await (activeEngine as HarnessResultReader).readRunResult(runId) ??
              (pending == null
                  ? null
                  : HarnessResult(runId: runId, status: RunStatus.created))
        : pending == null
        ? null
        : await pending;
    if (value == null) {
      await _jsonError(request.response, HttpStatus.notFound, 'Unknown run');
      return;
    }
    if (threadAccessChecker != null) {
      var ownerThread = value.summary?.threadId ?? knownThread;
      if (ownerThread == null && activeEngine is HarnessThreadSummaryReader) {
        ownerThread = (activeEngine as HarnessThreadSummaryReader)
            .threadIdForRun(runId);
      } else if (ownerThread == null && activeEngine is HarnessThreadReader) {
        final threads = await (activeEngine as HarnessThreadReader)
            .listThreads();
        for (final thread in threads) {
          if (thread.runSummaries.any((summary) => summary.runId == runId)) {
            ownerThread = thread.threadId;
            break;
          }
        }
      }
      if (ownerThread == null || !_canAccessThread(request, ownerThread)) {
        await _jsonError(request.response, HttpStatus.notFound, 'Unknown run');
        return;
      }
    }
    await _trace(
      direction: HarnessTraceDirection.receive,
      channel: HarnessTraceChannel.http,
      operation: 'request',
      payload: <String, Object?>{
        'method': request.method,
        'uri': request.uri.toString(),
      },
      runId: runId,
    );
    await _trace(
      direction: HarnessTraceDirection.send,
      channel: HarnessTraceChannel.http,
      operation: 'response',
      payload: value.toJson(),
      runId: runId,
    );
    await _json(request.response, value.toJson());
  }

  Future<void> _listThreads(
    HttpRequest request,
    RemoteIdentity? identity,
  ) async {
    final reader = _activeEngine;
    if (reader is! HarnessThreadReader) {
      await _json(request.response, <String, Object?>{
        'error': <String, Object?>{
          'code': 'thread_reader_unavailable',
          'message': 'The configured Harness engine has no thread reader',
        },
      }, statusCode: HttpStatus.notImplemented);
      return;
    }
    final summaries =
        request.uri.queryParameters['summary'] == 'true' &&
        reader is HarnessThreadSummaryReader;
    final snapshots = summaries
        ? await (reader as HarnessThreadSummaryReader).listThreadSummaries()
        : await (reader as HarnessThreadReader).listThreads();
    final threads = snapshots.where(
      (thread) => _canAccessThread(request, thread.threadId),
    );
    final titles =
        await threadTitlesProvider?.call() ?? const <String, String>{};
    final responseBody = <String, Object?>{
      if (summaries) 'summary': true,
      'threads': threads
          .map(
            (thread) => <String, Object?>{
              ..._threadJson(
                thread,
                titles,
                includeWorkspaceDetails: identity == null,
              ),
              if (identity != null || sharedWriteAccess != null)
                'revision':
                    (remoteAccess ?? sharedWriteAccess)!.revisionFor(
                      thread.threadId,
                    ) ??
                    0,
            },
          )
          .toList(),
    };
    await _trace(
      direction: HarnessTraceDirection.receive,
      channel: HarnessTraceChannel.http,
      operation: 'request',
      payload: <String, Object?>{
        'method': request.method,
        'uri': request.uri.toString(),
      },
    );
    await _trace(
      direction: HarnessTraceDirection.send,
      channel: HarnessTraceChannel.http,
      operation: 'response',
      payload: responseBody,
    );
    await _json(request.response, responseBody);
  }

  Future<void> _getThread(
    HttpRequest request,
    String threadId,
    RemoteIdentity? identity,
  ) async {
    final reader = _activeEngine;
    if (reader is! HarnessThreadReader) {
      await _json(request.response, <String, Object?>{
        'error': <String, Object?>{
          'code': 'thread_reader_unavailable',
          'message': 'The configured Harness engine has no thread reader',
        },
      }, statusCode: HttpStatus.notImplemented);
      return;
    }
    final snapshot = await (reader as HarnessThreadReader).readThread(threadId);
    if (snapshot == null) {
      await _jsonError(request.response, HttpStatus.notFound, 'Unknown thread');
      return;
    }
    final titles =
        await threadTitlesProvider?.call() ?? const <String, String>{};
    final responseBody = <String, Object?>{
      ..._threadJson(
        snapshot,
        titles,
        includeWorkspaceDetails: identity == null,
      ),
      if (identity != null || sharedWriteAccess != null)
        'revision':
            (remoteAccess ?? sharedWriteAccess)!.revisionFor(threadId) ?? 0,
    };
    await _trace(
      direction: HarnessTraceDirection.receive,
      channel: HarnessTraceChannel.http,
      operation: 'request',
      payload: <String, Object?>{
        'method': request.method,
        'uri': request.uri.toString(),
      },
      threadId: threadId,
    );
    await _trace(
      direction: HarnessTraceDirection.send,
      channel: HarnessTraceChannel.http,
      operation: 'response',
      payload: responseBody,
      threadId: threadId,
    );
    await _json(request.response, responseBody);
  }

  Future<void> _forkThread(
    HttpRequest request,
    RemoteIdentity? identity,
  ) async {
    final body = await _readJson(request);
    final sourceThreadId = body['sourceThreadId'];
    final threadId = body['threadId'];
    final throughTurnId = body['throughTurnId'];
    final rawTitle = body['title'];
    if (sourceThreadId is! String || sourceThreadId.trim().isEmpty) {
      throw const FormatException('sourceThreadId is required');
    }
    if (threadId is! String || threadId.trim().isEmpty) {
      throw const FormatException('threadId is required');
    }
    if (!_canAccessThread(request, sourceThreadId) ||
        !_canAccessThread(request, threadId)) {
      await _jsonError(
        request.response,
        HttpStatus.notFound,
        'Unknown source thread',
      );
      return;
    }
    if (throughTurnId is! String || throughTurnId.trim().isEmpty) {
      throw const FormatException('throughTurnId is required');
    }
    if (rawTitle is! String || rawTitle.trim().isEmpty) {
      throw const FormatException('title must be a non-empty string');
    }
    final requestedTitle = rawTitle.trim();
    if (requestedTitle.length > 120) {
      throw const FormatException('title must be 120 characters or fewer');
    }

    final activeEngine = _activeEngine;
    final reader = activeEngine is HarnessThreadReader
        ? activeEngine as HarnessThreadReader
        : null;
    final manager = activeEngine is HarnessThreadManager
        ? activeEngine as HarnessThreadManager
        : null;
    if (reader == null || manager == null) {
      await _jsonError(
        request.response,
        HttpStatus.notImplemented,
        'Thread branching is unavailable',
      );
      return;
    }
    if (threadRenameHandler == null) {
      await _jsonError(
        request.response,
        HttpStatus.notImplemented,
        'Thread titles cannot be persisted by this host',
      );
      return;
    }
    if (await reader.readThread(sourceThreadId) == null) {
      await _jsonError(
        request.response,
        HttpStatus.notFound,
        'Unknown source thread',
      );
      return;
    }
    if (await reader.readThread(threadId) != null) {
      await _jsonError(
        request.response,
        HttpStatus.conflict,
        'Thread already exists',
      );
      return;
    }

    final knownTitles =
        await threadTitlesProvider?.call() ?? const <String, String>{};
    final title = _nextAvailableBranchTitle(
      requestedTitle,
      knownTitles.entries
          .where((entry) => _canAccessThread(request, entry.key))
          .map((entry) => entry.value),
    );

    final fork = await manager.forkThread(
      sourceThreadId: sourceThreadId,
      threadId: threadId,
      throughTurnId: throughTurnId,
    );
    try {
      await threadRenameHandler!(threadId, title);
      final access = remoteAccess ?? sharedWriteAccess;
      if (access != null && (identity != null || sharedWriteAccess != null)) {
        await access.ensureThread(threadId);
      }
    } catch (_) {
      await manager.deleteThread(threadId);
      rethrow;
    }

    final responseBody = <String, Object?>{
      ..._threadJson(fork, <String, String>{
        threadId: title,
      }, includeWorkspaceDetails: identity == null),
      if (identity != null || sharedWriteAccess != null)
        'revision':
            (remoteAccess ?? sharedWriteAccess)!.revisionFor(threadId) ?? 0,
    };
    await _json(request.response, responseBody, statusCode: HttpStatus.created);
  }

  String _nextAvailableBranchTitle(String requested, Iterable<String> titles) {
    final existing = titles.toSet();
    if (!existing.contains(requested)) return requested;
    final numbered = RegExp(r'^(.*)\((\d+)\)$').firstMatch(requested);
    final base = numbered?.group(1) ?? requested;
    var sequence = BigInt.tryParse(numbered?.group(2) ?? '') ?? BigInt.zero;
    do {
      sequence += BigInt.one;
      final suffix = '($sequence)';
      final prefix = base.substring(
        0,
        base.length.clamp(0, 120 - suffix.length).toInt(),
      );
      final candidate = '$prefix$suffix';
      if (!existing.contains(candidate)) return candidate;
    } while (true);
  }

  Map<String, Object?> _threadJson(
    HarnessThreadSnapshot thread,
    Map<String, String> titles, {
    required bool includeWorkspaceDetails,
  }) {
    final value = thread.toJson();
    final title = titles[thread.threadId];
    if (title != null) value['title'] = title;
    if (!includeWorkspaceDetails && thread.workspaceContext != null) {
      value['workspaceContext'] = <String, Object?>{
        'workspaceId': thread.workspaceContext!.workspaceId,
        'workspaceRevision': thread.workspaceContext!.workspaceRevision,
      };
      final messages = value['messages'];
      if (messages is List) {
        value['messages'] = messages
            .where((message) {
              if (message is! Map) return true;
              final metadata = message['metadata'];
              return metadata is! Map ||
                  metadata['harnessWorkspaceInstructions'] != true;
            })
            .toList(growable: false);
      }
    }
    return value;
  }

  Future<void> _renameThread(HttpRequest request, String threadId) async {
    final handler = threadRenameHandler;
    if (handler == null) {
      await _jsonError(
        request.response,
        HttpStatus.notImplemented,
        'Thread renaming is unavailable',
      );
      return;
    }
    final body = await _readJson(request);
    final rawTitle = body['title'];
    if (rawTitle is! String || rawTitle.trim().isEmpty) {
      throw const FormatException('title must be a non-empty string');
    }
    final title = rawTitle.trim();
    if (title.length > 120) {
      throw const FormatException('title must be 120 characters or fewer');
    }
    await handler(threadId, title);
    await _json(request.response, <String, Object?>{
      'threadId': threadId,
      'title': title,
    });
  }

  Future<void> _deleteThread(HttpRequest request, String threadId) async {
    final handler = threadDeleteHandler;
    if (handler == null) {
      await _jsonError(
        request.response,
        HttpStatus.notImplemented,
        'Thread deletion is unavailable',
      );
      return;
    }
    final reader = _activeEngine;
    if (reader is HarnessThreadReader) {
      final snapshot = await (reader as HarnessThreadReader).readThread(
        threadId,
      );
      if (snapshot != null &&
          (snapshot.activeRunId != null || snapshot.queuedCommandCount > 0)) {
        await _jsonError(
          request.response,
          HttpStatus.conflict,
          'Stop the active run and clear queued commands before deleting this conversation',
        );
        return;
      }
    }
    try {
      await handler(threadId);
    } on StateError catch (error) {
      await _jsonError(request.response, HttpStatus.conflict, error.message);
      return;
    }
    final deletedRunIds = _resultThreads.entries
        .where((entry) => entry.value == threadId)
        .map((entry) => entry.key)
        .toList(growable: false);
    for (final runId in deletedRunIds) {
      _resultThreads.remove(runId);
      _results.remove(runId);
    }
    await _json(request.response, <String, Object?>{
      'deleted': true,
      'threadId': threadId,
    });
  }

  Future<void> _getOperationalSnapshot(HttpRequest request) async {
    final reader = _activeEngine;
    if (reader is! HarnessOperationalReader) {
      await _json(request.response, <String, Object?>{
        'error': <String, Object?>{
          'code': 'operational_snapshot_unavailable',
          'message': 'The configured Harness engine has no operational reader',
        },
      }, statusCode: HttpStatus.notImplemented);
      return;
    }
    final snapshot = await (reader as HarnessOperationalReader)
        .readOperationalSnapshot();
    final value = snapshot.toJson();
    if (threadAccessChecker != null) {
      final threads = snapshot.threads
          .where((thread) => _canAccessThread(request, thread.threadId))
          .toList();
      int sum(int Function(HarnessThreadOperationalSnapshot) read) =>
          threads.fold(0, (total, thread) => total + read(thread));
      value['threads'] = threads.map((thread) => thread.toJson()).toList();
      value['threadCount'] = threads.length;
      value['activeRunCount'] = threads
          .where((thread) => thread.activeRunId != null)
          .length;
      value['pausedRunCount'] = sum((thread) => thread.pausedRunCount);
      value['waitingForAdmissionCount'] = sum(
        (thread) => thread.waitingForAdmissionCount,
      );
      value['waitingForApprovalCount'] = sum(
        (thread) => thread.waitingForApprovalCount,
      );
      value['waitingForHumanInputCount'] = sum(
        (thread) => thread.waitingForHumanInputCount,
      );
      value['pendingCommandCount'] = sum((thread) => thread.queuedCommandCount);
      value['unresolvedToolReceiptCount'] = null;
      value['unresolvedModelReceiptCount'] = null;
    }
    await _trace(
      direction: HarnessTraceDirection.receive,
      channel: HarnessTraceChannel.http,
      operation: 'request',
      payload: <String, Object?>{
        'method': request.method,
        'uri': request.uri.toString(),
      },
    );
    await _trace(
      direction: HarnessTraceDirection.send,
      channel: HarnessTraceChannel.http,
      operation: 'response',
      payload: value,
    );
    await _json(request.response, value);
  }

  Future<void> _getRuntimeInfo(HttpRequest request) async {
    final provider = runtimeInfoProvider;
    if (provider == null) {
      await _jsonError(
        request.response,
        HttpStatus.notFound,
        'Harness runtime engine control is unavailable',
      );
      return;
    }
    await _json(request.response, provider());
  }

  Future<void> _switchRuntime(HttpRequest request) async {
    final handler = runtimeSwitchHandler;
    if (handler == null) {
      await _jsonError(
        request.response,
        HttpStatus.notFound,
        'Harness runtime engine control is unavailable',
      );
      return;
    }
    final body = await _readJson(request);
    final requestedEngine = body['engine'];
    if (requestedEngine is! String || requestedEngine.trim().isEmpty) {
      throw const FormatException('engine must be a non-empty string');
    }
    final responseBody = await handler(requestedEngine.trim().toLowerCase());
    if (responseBody['status'] == 'switched') _results.clear();
    await _json(request.response, responseBody);
  }

  Future<Map<String, Object?>> _readJson(HttpRequest request) async {
    if (request.contentLength > maxBodyBytes) {
      throw const FormatException('Request body is too large');
    }
    final bytes = <int>[];
    await for (final chunk in request) {
      bytes.addAll(chunk);
      if (bytes.length > maxBodyBytes) {
        throw const FormatException('Request body is too large');
      }
    }
    final body = utf8.decode(bytes);
    if (body.length > maxBodyBytes) {
      throw const FormatException('Request body is too large');
    }
    final value = jsonDecode(body);
    if (value is! Map) throw const FormatException('JSON object expected');
    return value.map((key, value) => MapEntry(key.toString(), value));
  }

  bool _authorized(HttpRequest request) {
    final expected = bearerToken;
    if (expected == null || expected.isEmpty) return true;
    final authorization = request.headers.value('authorization');
    final apiKey = request.headers.value('x-api-key');
    return authorization == 'Bearer $expected' || apiKey == expected;
  }

  Future<void> _json(
    HttpResponse response,
    Object? value, {
    int statusCode = HttpStatus.ok,
  }) async {
    response.statusCode = statusCode;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(value));
    await response.close();
  }

  Future<void> _jsonError(
    HttpResponse response,
    int statusCode,
    String? message,
  ) => _json(response, <String, Object?>{
    'error': <String, Object?>{
      'code': statusCode == HttpStatus.badRequest
          ? 'invalid_request'
          : 'harness_error',
      'message': message ?? 'Harness request failed',
    },
  }, statusCode: statusCode);

  Future<void> _remoteError(
    HttpResponse response,
    RemoteAccessException error,
  ) => _json(response, <String, Object?>{
    'error': <String, Object?>{
      'code': error.code,
      'message': error.message,
      if (error.currentRevision != null)
        'currentRevision': error.currentRevision,
    },
  }, statusCode: error.status);

  Future<void> _audit(HarnessAuditRecord record) async {
    final sink = auditSink;
    if (sink == null) return;
    try {
      await sink.record(record);
    } catch (_) {
      // Audit is observational.
    }
  }

  Future<void> _trace({
    required HarnessTraceDirection direction,
    required HarnessTraceChannel channel,
    required String operation,
    required Map<String, Object?> payload,
    String? threadId,
    String? turnId,
    String? runId,
    String? stepId,
  }) async {
    final sink = traceSink;
    if (sink == null) return;
    if (channel == HarnessTraceChannel.sse &&
        operation == 'event' &&
        payload['type'] == 'agent.chunk' &&
        payload['lifecycle'] == 'delta' &&
        !traceOptions.includeModelDeltas) {
      return;
    }
    try {
      await sink(
        HarnessTraceEntry(
          direction: direction,
          channel: channel,
          operation: operation,
          threadId: threadId,
          turnId: turnId,
          runId: runId,
          stepId: stepId,
          payload: tracePayload(payload, options: traceOptions),
        ),
      );
    } catch (_) {
      // Diagnostic tracing is observational and cannot change the response.
    }
  }
}

List<String> _remoteToolIds(Object? value) {
  if (value == null) return const [];
  if (value is! List) {
    throw const RemoteAccessException(
      400,
      'tool_not_in_catalog',
      'toolIds must be a list',
    );
  }
  return [
    for (final id in value)
      if (id is String && id.isNotEmpty)
        id
      else
        throw const RemoteAccessException(
          400,
          'tool_not_in_catalog',
          'toolIds must contain catalog tool ids',
        ),
  ];
}

List<AgentMessage> _remoteMessages(Object? value, Set<String> allowedInput) {
  if (value == null) return const [];
  if (value is! List) {
    throw const FormatException('messages must be a list');
  }
  final messages = <AgentMessage>[];
  for (final item in value) {
    if (item is! Map) throw const FormatException('message must be an object');
    final message = AgentMessage.fromJson(
      item.map((key, entry) => MapEntry(key.toString(), entry)),
    );
    for (final modality in message.inputModalities) {
      if (!allowedInput.contains(modality.name)) {
        throw const RemoteAccessException(
          400,
          'modality_not_in_catalog',
          'Message modality is not offered by the current account model',
        );
      }
    }
    rejectUntrustedRemoteMedia(message);
    messages.add(message);
  }
  return messages;
}

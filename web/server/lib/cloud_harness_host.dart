import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:opentool_dart/opentool_client.dart';

import 'cloud_harness_router.dart';
import 'harness_backend.dart';
import 'skill_library.dart';
import 'sqlite_harness_store.dart';

/**
 * Receives authenticated cloud traffic and scopes it to the existing Harness runtime.
 *
 * @author uncle
 * @since 2026/12/9 09:38
 */
// ignore: slash_for_doc_comments
final class CloudHarnessHost {
  final String _serviceToken;
  final String _gatewayBase;
  final String _engine;
  final Map<String, Uri> _workers;
  CloudHarnessRouter? _router;
  late final SqliteHarnessStore _preferences;
  late final LocalSkillLibrary _skills;
  late final InMemoryHarnessEngine Function() _runtimeEngine;
  final String _host;
  final int _port;
  final _http = HttpClient();
  final _gatewayHttp = http.Client();
  final _credentials = <String, _CloudCredential>{};
  late final _CloudToolkit _toolkit = _CloudToolkit(
    _activeCredential,
    (actor) => _preferences.readCloudDisabledToolIds(actor),
  );

  _CloudCredential? _activeCredential(String threadId, String runId) {
    final config = _runtimeEngine().activeRunModelConfig(threadId, runId);
    final credential =
        _credentials[config?.providerOptions?['cloudCredentialRef']];
    return credential != null && credential.expires.isAfter(DateTime.now())
        ? credential
        : null;
  }

  DecisionModel createDecisionClient() => SystemOneDecisionModelClient(
    baseUrl: '$_gatewayBase/modelkit/decision',
    timeout: const Duration(milliseconds: 1500),
    httpClient: _RunAuthenticatedHttpClient(_gatewayHttp, () {
      final threadId = DecisionCoordinator.currentThreadId;
      final runId = DecisionCoordinator.currentRunId;
      return threadId == null || runId == null
          ? null
          : _activeCredential(threadId, runId)?.token;
    }),
  );
  HttpServer? _server;

  ToolCatalog get toolCatalog => _toolkit;
  ToolRouter get toolRouter => RuntimeToolRouter(_toolkit);

  CloudHarnessHost._(
    this._serviceToken,
    this._gatewayBase,
    this._engine,
    this._workers,
    this._host,
    this._port,
  );

  static CloudHarnessHost? fromEnvironment(
    Map<String, String> environment,
    String backend,
  ) {
    final port = environment['HARNESS_CLOUD_PORT'];
    if (port == null) return null;
    final token = environment['HARNESS_CLOUD_SERVICE_TOKEN'];
    final gatewayBase = Uri.tryParse(
      environment['HARNESS_CLOUD_AGENTOS_SERVER_URL'] ?? '',
    );
    if (token == null ||
        token.length < 32 ||
        gatewayBase == null ||
        !{'http', 'https'}.contains(gatewayBase.scheme) ||
        gatewayBase.host.isEmpty ||
        gatewayBase.userInfo.isNotEmpty ||
        gatewayBase.hasQuery ||
        gatewayBase.hasFragment) {
      throw StateError(
        'Cloud Harness requires a service token and a valid HARNESS_CLOUD_AGENTOS_SERVER_URL',
      );
    }
    final engine = normalizeHarnessBackendId(backend);
    return CloudHarnessHost._(
      token,
      gatewayBase.toString().replaceFirst(RegExp(r'/+$'), ''),
      engine,
      CloudHarnessRouter.workerUrls(environment, engine),
      environment['HARNESS_CLOUD_HOST'] ?? '127.0.0.1',
      int.parse(port),
    );
  }

  HarnessBackend protect(HarnessBackend backend) => HarnessBackend(
    id: backend.id,
    modelExecutor: _CloudModelExecutor(
      backend.modelExecutor,
      _credentials,
      _activeCredential,
    ),
    toolSelector: backend.toolSelector,
    toolAuthorizationClassifier: backend.toolAuthorizationClassifier,
    steeringDecider: backend.steeringDecider,
    noProgressPolicyFactory: backend.noProgressPolicyFactory,
    onEngineCreated: backend.onEngineCreated,
    dispose: backend.dispose,
  );

  void attachStorage(
    String routeDatabasePath,
    InMemoryHarnessEngine Function() runtimeEngine,
    SqliteHarnessStore preferences,
    LocalSkillLibrary skills,
  ) {
    _preferences = preferences;
    _skills = skills;
    _router = CloudHarnessRouter({..._workers}, _engine, routeDatabasePath);
    _runtimeEngine = runtimeEngine;
  }

  bool ownsThread(String threadId) => _router!.ownsThread(threadId);

  Future<int> start(int runtimePort, String runtimeToken) async {
    if (_workers.isNotEmpty && _engine != 'agentos') {
      throw StateError(
        'Cloud routing must be configured on the AgentOS worker',
      );
    }
    final server = await HttpServer.bind(_host, _port);
    _server = server;
    final self = switch (server.address.address) {
      '0.0.0.0' => '127.0.0.1',
      '::' => '127.0.0.1',
      final address => address,
    };
    _router!.registerLocalWorker(
      Uri(scheme: 'http', host: self, port: server.port),
    );
    server.listen((request) {
      unawaited(_serve(request, runtimePort, runtimeToken));
    });
    return server.port;
  }

  Future<void> close() async {
    await _server?.close(force: true);
    _router?.close();
    _http.close(force: true);
    _gatewayHttp.close();
    _credentials.clear();
  }

  Future<void> _serve(
    HttpRequest request,
    int runtimePort,
    String runtimeToken,
  ) async {
    try {
      if (request.headers.value(HttpHeaders.authorizationHeader) !=
          'Bearer $_serviceToken') {
        return await _reject(
          request,
          HttpStatus.unauthorized,
          'Authentication is required',
        );
      }
      final path = request.uri.path;
      final method = request.method;
      final staticRequest =
          {'GET', 'HEAD'}.contains(method) && path.startsWith('/apps/harness/');
      String? actor;
      String? prefix;
      if (!staticRequest) {
        final appId = request.headers.value('x-agentos-app-id');
        final user = request.headers.value('x-agentos-user-id');
        if (appId == null || appId.isEmpty || user == null || user.isEmpty) {
          return await _reject(
            request,
            HttpStatus.unauthorized,
            'App and user identity are required',
          );
        }
        actor =
            'cloud.${sha256.convert(utf8.encode(jsonEncode([appId, user])))}';
        prefix = CloudHarnessRouter.scopePrefix(actor);
      }

      final segments = [...request.uri.pathSegments];
      if (!staticRequest && !_allows(method, segments)) {
        return await _reject(
          request,
          HttpStatus.notFound,
          'Cloud Harness route unavailable',
        );
      }
      if (segments.any(
        (part) => part == '.' || part == '..' || part.contains(r'\'),
      )) {
        return await _reject(request, HttpStatus.badRequest, 'Invalid path');
      }
      Map<String, dynamic>? body;
      if (prefix != null && {'POST', 'PATCH'}.contains(method)) {
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in request) {
          if (bytes.length + chunk.length > 30 * 1024 * 1024) {
            return await _reject(
              request,
              HttpStatus.requestEntityTooLarge,
              'Request body exceeds the limit',
            );
          }
          bytes.add(chunk);
        }
        body =
            jsonDecode(utf8.decode(bytes.takeBytes())) as Map<String, dynamic>;
      }
      if (actor != null) {
        if (path == '/v1/preferences/appearance') {
          return await _appearance(request, actor, body);
        }
        if (path == '/v1/preferences/runtime') {
          return await _runtimeSettings(request, actor, body);
        }
        if (path == '/v1/preferences/tools') {
          return await _toolSettings(request, actor, body);
        }
        if (path == '/v1/preferences/skills' || path == '/v1/skills') {
          return await _skillSettings(request, actor, body);
        }
        final worker = request.headers.value(CloudHarnessRouter.workerHeader);
        if (worker != null && worker != _engine) {
          return await _reject(
            request,
            HttpStatus.badGateway,
            'Unexpected Harness engine',
          );
        }
        if (worker == null &&
            _router != null &&
            segments.length >= 2 &&
            {'threads', 'runs', 'runtime'}.contains(segments[1])) {
          if (_workers.isEmpty && _engine != 'agentos') {
            return await _reject(
              request,
              HttpStatus.forbidden,
              'Use the cloud Harness entry point',
            );
          }
          return await _router!.serve(request, actor, body);
        }
        if (method == 'GET' &&
            segments.length == 4 &&
            segments.last == 'engine') {
          final storageId =
              '${CloudHarnessRouter.scopePrefix(actor)}${_encode(segments[2])}';
          if (worker == null || !ownsThread(storageId)) {
            return await _reject(
              request,
              HttpStatus.notFound,
              'Unknown conversation',
            );
          }
          final idle = await _runtimeEngine().canReleaseSharedThread(storageId);
          request.response.statusCode = switch (idle) {
            true => HttpStatus.ok,
            false => HttpStatus.conflict,
            null => HttpStatus.notFound,
          };
          await request.response.close();
          return;
        }
        if (worker != null && {'POST', 'PATCH', 'DELETE'}.contains(method)) {
          final threadId = segments.length > 2
              ? segments[2]
              : body?['threadId'];
          if (threadId is String &&
              !ownsThread(
                '${CloudHarnessRouter.scopePrefix(actor)}${_encode(threadId)}',
              )) {
            return await _reject(
              request,
              HttpStatus.conflict,
              'Conversation is assigned to another engine',
            );
          }
        }
        if (method == 'GET' && segments.length == 4 && segments[1] == 'runs') {
          final engine = _runtimeEngine();
          await engine.refreshSharedThreadCatalog();
          // A non-owner would read the shared checkpoint as a paused recovery.
          final threadId = engine.threadIdForRun(segments[2]);
          if (threadId == null || !ownsThread(threadId)) {
            return await _reject(request, HttpStatus.notFound, 'Unknown run');
          }
        }
        if (method == 'GET' && path == '/v1/runtime/harness-engine') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'status': 'ready',
              'engine': _engine,
              'availableEngines': [_engine],
              'switching': false,
            }),
          );
          await request.response.close();
          return;
        }
      }
      if (prefix != null && segments.length > 2 && segments[1] == 'threads') {
        segments[2] = '$prefix${_encode(segments[2])}';
      }
      if (prefix != null && body != null) {
        final requested = body.remove('harnessEngine');
        if (requested != null && requested != _engine) {
          return await _reject(
            request,
            HttpStatus.badRequest,
            'Harness engine is unavailable',
          );
        }
        for (final key in [
          'threadId',
          'sourceThreadId',
          'commandId',
          'requestId',
        ]) {
          final id = body[key];
          if (id is String) body[key] = '$prefix${_encode(id)}';
        }
        final command = body['type'];
        if (segments.last == 'commands') {
          if (!{
            'submit_turn',
            'stop_turn',
            'pause_run',
            'resume_run',
            'edit_and_resend',
            'edit_latest_and_resend',
            'resolve_approval',
          }.contains(command)) {
            return await _reject(
              request,
              HttpStatus.forbidden,
              'Command is unavailable in Cloud Harness',
            );
          }
          if (body['workspaceId'] != null || body['workspaceContext'] != null) {
            return await _reject(
              request,
              HttpStatus.forbidden,
              'Local workspaces are unavailable in Cloud Harness',
            );
          }
          body.remove('routingPolicy');
          final requestedDecision = body.remove('decisionModelConfigOverride');
          if ({
            'submit_turn',
            'edit_and_resend',
            'edit_latest_and_resend',
          }.contains(command)) {
            final account = actor!;
            final runtimePreferences = _preferences.readCloudRuntimePreferences(
              account,
            );
            if (body['queueMode'] != 'steer') {
              final policy = body['toolPolicy'] as Map<String, Object?>?;
              body['toolPolicy'] = {
                ...?policy,
                'approvalMode': runtimePreferences.approvalMode,
              };
              if (_engine == 'agentos' &&
                  runtimePreferences.decisionModelId.isNotEmpty) {
                final contextWindow =
                    requestedDecision is Map &&
                        requestedDecision['modelId'] ==
                            runtimePreferences.decisionModelId
                    ? requestedDecision['contextWindowSize']
                    : null;
                body['decisionModelConfigOverride'] = {
                  'modelId': runtimePreferences.decisionModelId,
                  'toolSelectionEnabled':
                      runtimePreferences.systemOneToolSelectionEnabled,
                  if (contextWindow is int && contextWindow > 0)
                    'contextWindowSize': contextWindow,
                };
              }
            }
            final preferences = _preferences.readCloudPreferences(account);
            final selection = body['skillSelection'] as Map<String, Object?>?;
            final disabled = preferences.disabledSkillIds.toSet();
            final spec = SkillSelectionSpec.fromJson(selection ?? const {});
            body['skillSelection'] = SkillSelectionSpec(
              required: spec.required
                  .where((skill) => !disabled.contains(skill.skillId))
                  .toList(),
              preferred: spec.preferred
                  .where((skill) => !disabled.contains(skill.skillId))
                  .toList(),
              excludedSkillIds: {...spec.excludedSkillIds, ...disabled},
              autoSelect:
                  preferences.automatic &&
                  (selection?['autoSelect'] as bool? ?? true),
              maxActiveSkills: spec.maxActiveSkills,
              maxInstructionTokens: spec.maxInstructionTokens,
            ).toJson();
          }
        }
        if (body['llmConfigOverride'] != null ||
            command == 'submit_turn' && body['queueMode'] != 'steer') {
          final selected = body['llmConfigOverride'];
          final model = selected is Map ? selected['model'] : null;
          final contextWindow = selected is Map
              ? selected['contextWindowSize']
              : null;
          final token = request.headers.value('x-agentos-user-token');
          if (model is! String || model.isEmpty || token == null) {
            return await _reject(
              request,
              HttpStatus.badRequest,
              'A user model is required',
            );
          }
          final expires = _expiration(token);
          final now = DateTime.now();
          if (!expires.isAfter(now)) {
            return await _reject(
              request,
              HttpStatus.unauthorized,
              'User access token has expired',
            );
          }
          _credentials.removeWhere(
            (_, credential) => !credential.expires.isAfter(now),
          );
          // Reuse a reference for this actor and token while it is valid.
          // Refreshes keep the old reference usable for in-flight work.
          final ref = Hmac(
            sha256,
            utf8.encode(_serviceToken),
          ).convert(utf8.encode(jsonEncode([actor, token]))).toString();
          final options = selected is Map ? selected['providerOptions'] : null;
          final stream = options is Map ? options['stream'] : null;
          final vision = _engine == 'agentos'
              ? _visionOptions(
                  actor!,
                  options is Map ? options['visionAssistance'] : null,
                )
              : const {'mode': 'off', 'allowLocalPaths': false};
          final responses =
              _engine == 'codex' &&
              options is Map &&
              options['modelKitEndpointProtocol'] == '/v1/responses';
          // Codex app-server appends /responses to the base; Chat and ACP use
          // the existing Chat Completions gateway base.
          final base = responses
              ? '$_gatewayBase/modelkit'
              : '$_gatewayBase/modelkit/chat/v1';
          final maxTokens = selected is Map ? selected['maxTokens'] : null;
          final capabilities = options is Map
              ? options['modelKitCapabilities']
              : null;
          final input = capabilities is Map ? capabilities['input'] : null;
          final inputModalities = input is List
              ? input
                    .where((value) => value == 'text' || value == 'image')
                    .toList()
              : const ['text'];
          final maxOutput = capabilities is Map
              ? capabilities['maxOutputTokens']
              : null;
          final supportsToolCall = selected is Map
              ? selected['supportsToolCall']
              : null;
          final supportsReasoning = selected is Map
              ? selected['supportsReasoning']
              : null;
          _credentials.putIfAbsent(
            ref,
            () => (
              token: token,
              expires: expires,
              actor: actor!,
              toolkit: AgentOSToolkitClient(
                baseUrl: _gatewayBase,
                bearerToken: token,
                httpClient: _gatewayHttp,
              ),
            ),
          );
          body['llmConfigOverride'] = {
            'model': model,
            'provider': 'agentos',
            'baseUrl': base,
            'contextWindowSize': contextWindow is int && contextWindow > 0
                ? contextWindow
                : 8192,
            if (maxTokens is int && maxTokens > 0) 'maxTokens': maxTokens,
            if (supportsToolCall is bool) 'supportsToolCall': supportsToolCall,
            if (supportsReasoning is bool)
              'supportsReasoning': supportsReasoning,
            'providerOptions': {
              'cloudCredentialRef': ref,
              'visionAssistance': vision,
              if (stream is bool) 'stream': stream,
              if (responses) 'modelKitEndpointProtocol': '/v1/responses',
              if (_engine != 'agentos') 'cloudNative': true,
              if (options is Map && options['enableReasoning'] is bool)
                'enableReasoning': options['enableReasoning'],
              if (capabilities is Map)
                'modelKitCapabilities': {
                  'input': inputModalities.isEmpty
                      ? const ['text']
                      : inputModalities,
                  'vision': capabilities['vision'] == true,
                  if (maxOutput is int && maxOutput > 0)
                    'maxOutputTokens': maxOutput,
                },
            },
          };
        }
      }
      final upstream = await _http.openUrl(
        method,
        Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: runtimePort,
          pathSegments: segments,
          query: request.uri.hasQuery ? request.uri.query : null,
        ),
      );
      upstream.followRedirects = false;
      upstream.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer $runtimeToken',
      );
      // The local Runtime scopes its requests through the existing AppKit
      // protocol. It receives the derived cloud actor as the scope key.
      if (actor != null) upstream.headers.set('x-agentos-app-bundle-id', actor);
      for (final header in [HttpHeaders.acceptHeader, 'last-event-id']) {
        final value = request.headers.value(header);
        if (value != null) upstream.headers.set(header, value);
      }
      if (body != null) {
        upstream.headers.contentType = ContentType.json;
        upstream.write(jsonEncode(body));
      }
      final result = await upstream.close();
      final response = request.response..statusCode = result.statusCode;
      if (result.headers.contentType case final contentType?) {
        response.headers.contentType = contentType;
      }
      if (prefix != null &&
          result.headers.contentType?.mimeType == 'application/json') {
        final source = await utf8.decoder.bind(result).join();
        response.write(jsonEncode(_project(jsonDecode(source), prefix)));
      } else if (prefix != null &&
          result.headers.contentType?.mimeType == 'text/event-stream') {
        response.bufferOutput = false;
        await for (final line
            in utf8.decoder.bind(result).transform(const LineSplitter())) {
          if (line.startsWith('data: {')) {
            response.write(
              'data: ${jsonEncode(_project(jsonDecode(line.substring(6)), prefix))}\n',
            );
          } else {
            response.write('$line\n');
          }
          await response.flush();
        }
      } else {
        await response.addStream(result);
      }
      await response.close();
    } on FormatException {
      await _reject(request, HttpStatus.badRequest, 'Invalid Harness request');
    } on TypeError {
      await _reject(request, HttpStatus.badRequest, 'Invalid Harness request');
    } on IOException {
      await _reject(
        request,
        HttpStatus.badGateway,
        'Harness runtime unavailable',
      );
    }
  }

  Future<void> _appearance(
    HttpRequest request,
    String actor,
    Map<String, Object?>? update,
  ) async {
    if (update != null) {
      final language = update['language'];
      final theme = update['theme'];
      if (update.keys.any((key) => !{'language', 'theme'}.contains(key)) ||
          (update.containsKey('language') &&
              !{'system', 'en', 'zh'}.contains(language)) ||
          (update.containsKey('theme') &&
              !{'system', 'light', 'dark'}.contains(theme))) {
        return await _reject(
          request,
          HttpStatus.badRequest,
          'Invalid appearance settings',
        );
      }
      _preferences.updateCloudPreferences(
        actor,
        language: language as String?,
        theme: theme as String?,
      );
    }
    final settings = _preferences.readCloudPreferences(actor);
    await _writePreferences(request, {
      'language': settings.language,
      'theme': settings.theme,
    });
  }

  Future<void> _skillSettings(
    HttpRequest request,
    String actor,
    Map<String, Object?>? update,
  ) async {
    final library = await _skills.settings();
    final skills = (library['skills'] as List).cast<Map<String, Object?>>();
    if (update != null) {
      final automatic = update['automatic'];
      final disabled = update['disabledSkillIds'];
      final knownIds = skills.map((skill) => skill['skillId']).toSet();
      if (update.keys.any(
            (key) => !{'automatic', 'disabledSkillIds'}.contains(key),
          ) ||
          (update.containsKey('automatic') && automatic is! bool) ||
          (update.containsKey('disabledSkillIds') &&
              (disabled is! List ||
                  disabled.any((id) => !knownIds.contains(id))))) {
        return await _reject(
          request,
          HttpStatus.badRequest,
          'Invalid skill preferences',
        );
      }
      _preferences.updateCloudPreferences(
        actor,
        automatic: automatic as bool?,
        disabledSkillIds: (disabled as List?)?.cast<String>().toSet().toList(),
      );
    }
    final settings = _preferences.readCloudPreferences(actor);
    final disabledIds = settings.disabledSkillIds.toSet();
    if (request.uri.path == '/v1/skills') {
      return await _writePreferences(request, {
        'skills': skills
            .where((skill) => !disabledIds.contains(skill['skillId']))
            .toList(),
      });
    }
    await _writePreferences(request, {
      ...library,
      'automatic': settings.automatic,
      'disabledSkillIds': settings.disabledSkillIds,
      'skills': [
        for (final skill in skills)
          {...skill, 'enabled': !disabledIds.contains(skill['skillId'])},
      ],
    });
  }

  Future<void> _toolSettings(
    HttpRequest request,
    String actor,
    Map<String, Object?>? update,
  ) async {
    if (update != null) {
      final disabled = update['disabledToolIds'];
      if (update.length != 1 ||
          disabled is! List ||
          disabled.any((id) => id is! String || id.trim().isEmpty)) {
        return await _reject(
          request,
          HttpStatus.badRequest,
          'Invalid tool preferences',
        );
      }
      _preferences.writeCloudDisabledToolIds(
        actor,
        disabled.cast<String>().toSet(),
      );
    }
    await _writePreferences(request, {
      'disabledToolIds': _preferences.readCloudDisabledToolIds(actor).toList()
        ..sort(),
    });
  }

  Map<String, Object?> _visionOptions(String actor, Object? requested) {
    final preferences = _preferences.readCloudRuntimePreferences(actor);
    final candidates = requested is Map ? requested['models'] : null;
    return {
      'mode': preferences.visionMode,
      'modelId': preferences.visionModelId,
      'allowLocalPaths': false,
      'models': [
        if (preferences.visionMode != 'off' && candidates is List)
          for (final candidate in candidates.whereType<Map>())
            if (candidate['id'] case final String id when id.trim().isNotEmpty)
              {
                'id': id.trim(),
                if (candidate['contextWindowSize'] case final int size
                    when size > 0)
                  'contextWindowSize': size,
                if (candidate['maxOutputTokens'] case final int cap
                    when cap > 0)
                  'maxOutputTokens': cap,
              },
      ],
    };
  }

  Future<void> _runtimeSettings(
    HttpRequest request,
    String actor,
    Map<String, Object?>? update,
  ) async {
    if (update != null) {
      final mode = update['approvalMode'];
      final modelId = update['decisionModelId'];
      final toolSelection = update['systemOneToolSelectionEnabled'];
      final visionMode = update['visionMode'];
      final visionModelId = update['visionModelId'];
      final updateVision =
          update.containsKey('visionMode') ||
          update.containsKey('visionModelId');
      if (update.keys.any(
            (key) => !{
              'approvalMode',
              'decisionModelId',
              'systemOneToolSelectionEnabled',
              'visionMode',
              'visionModelId',
            }.contains(key),
          ) ||
          (update.containsKey('approvalMode') &&
              !{'ask', 'onRisk'}.contains(mode)) ||
          (update.containsKey('decisionModelId') && modelId is! String) ||
          (update.containsKey('systemOneToolSelectionEnabled') &&
              toolSelection is! bool) ||
          (updateVision &&
              (!{'auto', 'model', 'off'}.contains(visionMode) ||
                  visionModelId is! String ||
                  (visionMode == 'model' && visionModelId.trim().isEmpty)))) {
        return await _reject(
          request,
          HttpStatus.badRequest,
          'Invalid runtime preferences',
        );
      }
      _preferences.writeCloudRuntimePreferences(
        actor,
        approvalMode: mode as String?,
        decisionModelId: (modelId as String?)?.trim(),
        systemOneToolSelectionEnabled: toolSelection as bool?,
        visionMode: visionMode as String?,
        visionModelId: (visionModelId as String?)?.trim(),
      );
    }
    final preferences = _preferences.readCloudRuntimePreferences(actor);
    await _writePreferences(request, {
      'approvalMode': preferences.approvalMode,
      'decisionModelId': preferences.decisionModelId,
      'systemOneToolSelectionEnabled':
          preferences.systemOneToolSelectionEnabled,
      'visionMode': preferences.visionMode,
      'visionModelId': preferences.visionModelId,
    });
  }

  Future<void> _writePreferences(
    HttpRequest request,
    Map<String, Object?> value,
  ) async {
    request.response.headers
      ..contentType = ContentType.json
      ..set(HttpHeaders.cacheControlHeader, 'no-store');
    request.response.write(jsonEncode(value));
    await request.response.close();
  }

  bool _allows(String method, List<String> segments) {
    final path = segments.join('/');
    if ({
      'v1/preferences/appearance',
      'v1/preferences/skills',
      'v1/preferences/tools',
      'v1/preferences/runtime',
    }.contains(path)) {
      return {'GET', 'PATCH'}.contains(method);
    }
    if (method == 'GET' &&
        {
          'healthz',
          'v1/access-context',
          'v1/skills',
          'v1/runtime/harness-engine',
          'v1/threads',
        }.contains(path)) {
      return true;
    }
    return RegExp(r'^v1/threads/[^/]+/engine$').hasMatch(path) &&
            {'GET', 'PATCH'}.contains(method) ||
        RegExp(r'^v1/threads/[^/]+$').hasMatch(path) &&
            {'GET', 'PATCH', 'DELETE'}.contains(method) ||
        method == 'POST' &&
            (path == 'v1/threads' ||
                RegExp(r'^v1/threads/[^/]+/commands$').hasMatch(path)) ||
        method == 'GET' &&
            RegExp(
              r'^v1/(threads/[^/]+/events|runs/[^/]+/result)$',
            ).hasMatch(path);
  }

  Object? _project(Object? value, String prefix) => switch (value) {
    List() => value.map((entry) => _project(entry, prefix)).toList(),
    Map() => {
      if (value['threadId'] is String && value['updatedAt'] is String)
        'harnessEngine': _engine,
      for (final entry in value.entries)
        if (entry.key != 'actorId' &&
            entry.key != 'cloudCredentialRef' &&
            entry.key != 'workspaceContext')
          entry.key: switch (entry.value) {
            final String id
                when const {
                      'threadId',
                      'sourceThreadId',
                      'commandId',
                      'requestId',
                    }.contains(entry.key) &&
                    id.startsWith(prefix) =>
              utf8.decode(
                base64Url.decode(
                  base64Url.normalize(id.substring(prefix.length)),
                ),
              ),
            final String eventId
                when entry.key == 'eventId' && eventId.startsWith(prefix) =>
              _projectEventId(eventId, prefix),
            final String events when entry.key == 'events' => _projectEventPath(
              events,
              prefix,
            ),
            _ => _project(entry.value, prefix),
          },
    },
    _ => value,
  };

  String _projectEventId(String eventId, String prefix) {
    final suffix = eventId.indexOf(':event:', prefix.length);
    if (suffix == -1) return eventId;
    final thread = eventId.substring(prefix.length, suffix);
    final publicThread = utf8.decode(
      base64Url.decode(base64Url.normalize(thread)),
    );
    return '$publicThread${eventId.substring(suffix)}';
  }

  String _projectEventPath(String value, String prefix) {
    final uri = Uri.tryParse(value);
    if (uri == null || uri.pathSegments.length != 4) return value;
    final segments = [...uri.pathSegments];
    if (segments[0] != 'v1' ||
        segments[1] != 'threads' ||
        segments[3] != 'events' ||
        !segments[2].startsWith(prefix))
      return value;
    segments[2] = utf8.decode(
      base64Url.decode(
        base64Url.normalize(segments[2].substring(prefix.length)),
      ),
    );
    return uri.replace(pathSegments: ['', ...segments]).toString();
  }

  DateTime _expiration(String token) {
    final parts = token.split('.');
    if (parts.length != 3) throw const FormatException('Invalid access token');
    final payload = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    final expiration = payload is Map ? payload['exp'] : null;
    if (expiration is! int)
      throw const FormatException('Missing token expiration');
    return DateTime.fromMillisecondsSinceEpoch(expiration * 1000, isUtc: true);
  }

  static String _encode(String value) =>
      base64Url.encode(utf8.encode(value)).replaceAll('=', '');

  static Future<void> _reject(
    HttpRequest request,
    int status,
    String message,
  ) async {
    try {
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'error': {'message': message},
        }),
      );
    } on StateError {
      // An SSE connection may already have sent its headers.
    }
    try {
      await request.response.close();
    } on IOException {
      // The consumer can close an SSE connection before upstream finishes.
    }
  }
}

/**
 * Resolves an in-memory request credential immediately before model execution.
 *
 * @author uncle
 * @since 2026/12/9 09:38
 */
// ignore: slash_for_doc_comments
final class _CloudModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final ModelExecutor _delegate;
  final Map<String, _CloudCredential> _credentials;
  final _active = <ModelRequest, ModelRequest>{};

  final _CloudCredential? Function(String threadId, String runId)
  _activeCredential;

  _CloudModelExecutor(
    this._delegate,
    this._credentials,
    this._activeCredential,
  );

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final options = request.llmConfig.providerOptions;
    final threadId = request.threadId;
    final runId = request.runId;
    // Auxiliary vision rebuilds provider options to remove the main model's
    // capabilities. Its credential comes from the same active run.
    final credential =
        request.routingBindingKey == 'vision' &&
            threadId != null &&
            runId != null
        ? _activeCredential(threadId, runId)
        : _credentials[options?['cloudCredentialRef']];
    if (credential == null || !credential.expires.isAfter(DateTime.now())) {
      throw StateError(
        'An active Harness user token is required to call ModelKit',
      );
    }
    final routed = request.copyWith(
      llmConfig: request.llmConfig.copyWith(apiKey: credential.token),
    );
    _active[request] = routed;
    try {
      return await _delegate.complete(routed, events: events);
    } finally {
      _active.remove(request);
    }
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    final routed = _active[request];
    if (routed != null && _delegate is CancellableModelExecutor) {
      await (_delegate as CancellableModelExecutor).cancel(routed);
    }
  }
}

typedef _CloudCredential = ({
  String token,
  DateTime expires,
  String actor,
  AgentOSToolkitClient toolkit,
});

/**
 * Resolves the active run's authenticated ToolKit catalog and calls.
 *
 * @author uncle
 * @since 2026/12/11 17:48
 */
// ignore: slash_for_doc_comments
final class _CloudToolkit
    implements ToolCatalog, ToolRuntime, WorkspaceAwareToolRuntime {
  final _CloudCredential? Function(String threadId, String runId) _lookup;
  final Set<String> Function(String actor) _disabledToolIds;

  const _CloudToolkit(this._lookup, this._disabledToolIds);

  _CloudCredential? _runCredential(String? threadId, String? runId) =>
      threadId == null || runId == null ? null : _lookup(threadId, runId);

  _CloudCredential? get _scopedCredential => _runCredential(
    DecisionCoordinator.currentThreadId,
    DecisionCoordinator.currentRunId,
  );

  @override
  Future<void> refresh() async {
    await _scopedCredential?.toolkit.refresh();
  }

  @override
  Future<ToolCatalogSnapshot> snapshot() async {
    final credential = _scopedCredential;
    if (credential == null) {
      return ToolCatalogSnapshot(
        tools: const [],
        createdAt: DateTime.now().toUtc(),
      );
    }
    final catalog = await credential.toolkit.snapshot();
    final disabled = _disabledToolIds(credential.actor);
    if (disabled.isEmpty) return catalog;
    return ToolCatalogSnapshot(
      tools: catalog.tools
          .where(
            (tool) =>
                !disabled.contains(tool.toolId) &&
                !disabled.contains(tool.preferenceId),
          )
          .toList(),
      createdAt: catalog.createdAt,
    );
  }

  @override
  Future<ToolReturn> callWithExecutionContext(
    String toolId,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  }) async {
    final credential = _runCredential(context.threadId, context.runId);
    if (credential == null) {
      throw StateError(
        'An active Harness user token is required to call ToolKit',
      );
    }
    final disabled = _disabledToolIds(credential.actor);
    final catalog = await credential.toolkit.snapshot();
    if (disabled.contains(toolId) ||
        !catalog.tools.any(
          (tool) =>
              tool.toolId == toolId &&
              tool.available &&
              tool.targetFunctionName == functionCall.name &&
              !disabled.contains(tool.preferenceId),
        )) {
      throw StateError('Tool function is not available for this Harness run');
    }
    return credential.toolkit.callWithExecutionContext(
      toolId,
      functionCall,
      context: context,
    );
  }

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async =>
      throw StateError('A Harness run is required to call ToolKit');

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async => throw StateError('A Harness run is required to call ToolKit');
}

/**
 * Adds the active run's user credential to the System One HTTP transport.
 *
 * @author uncle
 * @since 2026/12/11 18:04
 */
// ignore: slash_for_doc_comments
final class _RunAuthenticatedHttpClient extends http.BaseClient {
  final http.Client _delegate;
  final String? Function() _token;

  _RunAuthenticatedHttpClient(this._delegate, this._token);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final token = _token();
    if (token == null) {
      throw StateError(
        'An active Harness user token is required to call ModelKit',
      );
    }
    request.headers[HttpHeaders.authorizationHeader] = 'Bearer $token';
    request.followRedirects = false;
    return _delegate.send(request);
  }
}

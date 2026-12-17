import 'dart:convert';
import 'dart:io';

import 'package:opentool_dart/opentool_client.dart';

import '../agent/content_part.dart';
import '../agent/model_executor.dart';
import '../agent/model_rate.dart';
import 'remote_harness_access.dart';

/// Client for the full AgentOS edition's private current-account model API.
/// It never accepts a browser-supplied URL or credential.
final class AgentOSCurrentAccountCapabilities {
  static const _path = '/admin/internal/harness-capabilities/v1';

  final Uri baseUri;
  final File keyFile;
  final RemoteHarnessAccess access;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);

  AgentOSCurrentAccountCapabilities({
    required Uri baseUri,
    required this.keyFile,
    required this.access,
  }) : baseUri = baseUri {
    if (baseUri.scheme != 'http' ||
        !const {'127.0.0.1', '::1', 'localhost'}.contains(baseUri.host) ||
        baseUri.port == 0 ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.path != '' && baseUri.path != '/' ||
        baseUri.hasQuery ||
        baseUri.hasFragment) {
      throw ArgumentError.value(
        baseUri,
        'baseUri',
        'loopback HTTP origin required',
      );
    }
    if (!keyFile.isAbsolute) {
      throw ArgumentError.value(
        keyFile.path,
        'keyFile',
        'absolute path required',
      );
    }
  }

  static AgentOSCurrentAccountCapabilities? fromEnvironment(
    Map<String, String> environment,
    RemoteHarnessAccess? access,
  ) {
    final base = environment['AGENTOS_ADMIN_URL'];
    final key = environment['HARNESS_CAPABILITY_KEY_FILE'];
    if (base == null && key == null) return null;
    if (access == null || base == null || key == null) {
      throw StateError(
        'current-account capabilities require remote Harness, '
        'AGENTOS_ADMIN_URL and HARNESS_CAPABILITY_KEY_FILE',
      );
    }
    return AgentOSCurrentAccountCapabilities(
      baseUri: Uri.parse(base),
      keyFile: File(key),
      access: access,
    );
  }

  Future<Map<String, Object?>> catalog(RemoteIdentity identity) async {
    if (!access.isActive(identity)) {
      throw const RemoteAccessException(
        403,
        'remote_session_inactive',
        'Remote session inactive',
      );
    }
    final result = await _request('GET', 'catalog');
    final owner = result['owner'];
    final models = result['models'];
    final tools = result['tools'];
    if (result['version'] != 1 ||
        result['deviceId'] != identity.deviceId ||
        result['generation'] != identity.generation ||
        owner is! Map ||
        owner['issuer'] != identity.owner.issuer ||
        owner['userId'] != identity.owner.userId ||
        models is! List ||
        tools is! List ||
        models.any((model) => !_trustedCatalogModel(model)) ||
        tools.any((tool) => !_trustedCatalogTool(tool)) ||
        !access.isActive(identity)) {
      throw const RemoteAccessException(
        503,
        'trusted_catalog_mismatch',
        'Current-account catalog does not match the active device session',
      );
    }
    // Remote account runs use the device's private chat capability.
    const chatEndpoint = '/v1/chat/completions';
    final chatModels = <Map<String, Object?>>[];
    for (final model in models.cast<Map<String, dynamic>>()) {
      final endpoints = model['modelEndpoints'];
      final legacyEndpoint = model['endpointProtocol'];
      final supportsChat = endpoints is List
          ? endpoints.contains(chatEndpoint)
          : endpoints == null &&
                (legacyEndpoint == null || legacyEndpoint == chatEndpoint);
      if (supportsChat) {
        chatModels.add(
          {
            ...model,
            'modelEndpoints': const [chatEndpoint],
          }..remove('endpointProtocol'),
        );
      }
    }
    result['models'] = chatModels;
    return result;
  }

  /// A bound Run may continue after its browser session closes. Its durable
  /// generation, rather than a browser credential, authorizes this call.
  Future<Map<String, Object?>> chat({
    required int expectedGeneration,
    required String modelId,
    required List<Map<String, Object?>> messages,
    List<Map<String, Object?>> tools = const [],
    double? temperature,
    int? maxTokens,
  }) async {
    if (!access.isCurrentGeneration(expectedGeneration)) {
      throw const RemoteAccessException(
        409,
        'account_generation_mismatch',
        'Device account changed',
      );
    }
    final result = await _request(
      'POST',
      'chat',
      body: {
        'version': 1,
        'expectedGeneration': expectedGeneration,
        'modelId': modelId,
        'messages': messages,
        if (tools.isNotEmpty) 'tools': tools,
        if (temperature != null) 'temperature': temperature,
        if (maxTokens != null) 'maxTokens': maxTokens,
      },
    );
    if (result['version'] != 1 ||
        result['generation'] != expectedGeneration ||
        result['modelId'] != modelId ||
        result['result'] is! Map ||
        !access.isCurrentGeneration(expectedGeneration)) {
      throw const RemoteAccessException(
        409,
        'account_generation_mismatch',
        'Model response no longer belongs to the current device account',
      );
    }
    return (result['result'] as Map).map(
      (key, value) => MapEntry(key.toString(), value),
    );
  }

  Future<Map<String, Object?>> _request(
    String method,
    String route, {
    Map<String, Object?>? body,
  }) async {
    try {
      final key = await _readKey();
      final uri = baseUri.replace(path: '$_path/$route');
      final request = await _client
          .openUrl(method, uri)
          .timeout(const Duration(seconds: 5));
      request.followRedirects = false;
      request.headers.set('X-Harness-Capability-Key', key);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.add(utf8.encode(jsonEncode(body)));
      }
      final response = await request.close().timeout(
        const Duration(seconds: 95),
      );
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 95))) {
        if (bytes.length + chunk.length > 4 * 1024 * 1024) {
          throw const RemoteAccessException(
            502,
            'capability_response_too_large',
            'Device capability response exceeded its limit',
          );
        }
        bytes.addAll(chunk);
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) {
        throw const RemoteAccessException(
          502,
          'invalid_capability_response',
          'Device capability returned invalid JSON',
        );
      }
      final value = decoded.map(
        (key, value) => MapEntry(key.toString(), value),
      );
      if (response.statusCode != 200) {
        throw RemoteAccessException(
          response.statusCode,
          value['error']?.toString() ?? 'capability_request_failed',
          'Device current-account capability request failed',
        );
      }
      return value;
    } on RemoteAccessException {
      rethrow;
    } catch (_) {
      throw const RemoteAccessException(
        503,
        'trusted_capability_unavailable',
        'Device current-account capability is unavailable',
      );
    }
  }

  Future<void> validateConfiguration() async => _readKey();

  Future<String> _readKey() async {
    final stat = await keyFile.stat();
    if ((stat.mode & 0x1ff) != 0x180) {
      throw StateError('HARNESS_CAPABILITY_KEY_FILE must be mode 0600');
    }
    final key = (await keyFile.readAsString()).trim();
    if (!RegExp(r'^[0-9a-fA-F]{64,}$').hasMatch(key) || key.length.isOdd) {
      throw StateError('HARNESS_CAPABILITY_KEY_FILE must contain hex key');
    }
    return key;
  }

  void close() => _client.close(force: true);
}

bool _trustedCatalogModel(Object? model) {
  if (model is! Map ||
      model['modelId'] is! String ||
      (model['modelId'] as String).isEmpty ||
      model['name'] is! String ||
      model['task'] != 'chat' ||
      model['contextWindowSize'] is! int ||
      (model['contextWindowSize'] as int) <= 0 ||
      model['input'] is! List ||
      !(model['input'] as List).contains('text') ||
      model['output'] is! List ||
      !(model['output'] as List).contains('text') ||
      model['toolExecutionAvailable'] is! bool ||
      model['capabilities'] is! Map) {
    return false;
  }
  final capabilities = model['capabilities'] as Map;
  return const {
    'vision',
    'tool_call',
    'stream',
    'reasoning',
  }.every((key) => capabilities[key] is bool);
}

bool _trustedCatalogTool(Object? tool) {
  if (tool is! Map || _containsSecretKey(tool)) return false;
  final id = tool['id'] ?? tool['toolId'];
  return id is String && id.isNotEmpty;
}

bool _containsSecretKey(Object? value) {
  if (value is Map) {
    for (final entry in value.entries) {
      final key = entry.key.toString().toLowerCase();
      if (key == 'apikey' ||
          key == 'baseurl' ||
          key == 'credential' ||
          key == 'credentialref' ||
          key == 'accesstoken' ||
          key == 'refreshtoken' ||
          key == 'authorization') {
        return true;
      }
      if (_containsSecretKey(entry.value)) return true;
    }
  } else if (value is List) {
    return value.any(_containsSecretKey);
  }
  return false;
}

Map<String, Object?> _capabilityMessage(AgentMessage message) {
  rejectUntrustedRemoteMedia(message);
  final rawCalls = message.role == AgentMessageRole.assistant
      ? message.metadata['functionCalls'] ?? message.metadata['toolCalls']
      : null;
  final toolCalls = rawCalls is List
      ? [
          for (final rawCall in rawCalls)
            () {
              if (rawCall is! Map) {
                throw const FormatException(
                  'Assistant function call must be an object',
                );
              }
              final call = FunctionCall.fromJson(
                rawCall.map((key, value) => MapEntry(key.toString(), value)),
              );
              return <String, Object?>{
                'id': call.id,
                'type': 'function',
                'function': {
                  'name': call.name,
                  'arguments': jsonEncode(call.arguments),
                },
              };
            }(),
        ]
      : const <Map<String, Object?>>[];
  if (!message.hasMedia) {
    return {
      'role': message.role.name,
      'content': message.content,
      if (message.toolCallId != null) 'tool_call_id': message.toolCallId,
      if (toolCalls.isNotEmpty) 'tool_calls': toolCalls,
    };
  }
  return {
    'role': message.role.name,
    'content': [for (final part in message.contentParts) _capabilityPart(part)],
    if (message.toolCallId != null) 'tool_call_id': message.toolCallId,
    if (toolCalls.isNotEmpty) 'tool_calls': toolCalls,
  };
}

Map<String, Object?> _capabilityPart(AgentContentPart part) => switch (part) {
  TextContentPart(:final text) => {'type': 'text', 'text': text},
  ImageContentPart(:final source) => {
    'type': 'image',
    'source': {
      'kind': source.kind.name,
      'value': source.value,
      if (source.mimeType != null) 'mimeType': source.mimeType,
    },
  },
};

/// Remote media may be an HTTPS or loopback URL, or inline bytes.
/// A file URL would let a remote session read the device filesystem.
void rejectUntrustedRemoteMedia(AgentMessage message) {
  for (final part in message.contentParts) {
    if (part is! ImageContentPart) continue;
    final source = part.source;
    if (source.kind != MediaReferenceKind.url) continue;
    final uri = Uri.tryParse(source.value);
    final host = uri?.host.toLowerCase();
    final allowed =
        uri != null &&
        (uri.scheme == 'https' ||
            (uri.scheme == 'http' &&
                (host == '127.0.0.1' || host == 'localhost')));
    if (!allowed) {
      throw const RemoteAccessException(
        400,
        'untrusted_media',
        'Remote media must be HTTPS, loopback HTTP, or inline bytes',
      );
    }
  }
}

List<FunctionCall> _trustedFunctionCalls(Object? value, Set<String> allowed) {
  if (value == null) return const [];
  if (value is! List || allowed.isEmpty) {
    throw const RemoteAccessException(
      400,
      'tool_not_in_catalog',
      'Model returned a tool call outside the current account catalog',
    );
  }
  return [
    for (final call in value)
      () {
        if (call is! Map) {
          throw const FormatException('Tool call must be an object');
        }
        final function = call['function'];
        if (function is! Map || function['name'] is! String) {
          throw const FormatException('Tool call is missing a function name');
        }
        final name = function['name'] as String;
        if (!allowed.contains(name)) {
          throw const RemoteAccessException(
            400,
            'tool_not_in_catalog',
            'Model returned a tool call outside the current account catalog',
          );
        }
        final id = call['id'];
        final arguments = function['arguments'];
        final decoded = arguments is Map
            ? arguments.map((key, value) => MapEntry(key.toString(), value))
            : arguments is String && arguments.isNotEmpty
            ? jsonDecode(arguments)
            : <String, Object?>{};
        if (decoded is! Map) {
          throw const FormatException('Tool call arguments must be an object');
        }
        return FunctionCall(
          id: id is String && id.isNotEmpty ? id : 'call',
          name: name,
          arguments: decoded.map(
            (key, value) => MapEntry(key.toString(), value),
          ),
        );
      }(),
  ];
}

/// Model adapter for a Run already bound to the current device account.
/// The provider owns the key and endpoint; no credential enters LLMConfig.
final class AgentOSCurrentAccountModelExecutor implements ModelExecutor {
  final AgentOSCurrentAccountCapabilities capabilities;
  final RemoteHarnessAccess access;

  const AgentOSCurrentAccountModelExecutor(this.capabilities, this.access);

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final generation = access.runGeneration(request.runId);
    if (generation == null || !access.isCurrentGeneration(generation)) {
      throw const RemoteAccessException(
        409,
        'account_generation_mismatch',
        'Run is not bound to the current device account',
      );
    }
    final allowedNames = request.llmConfig.supportsToolCall
        ? request.tools.map((tool) => tool.functionName).toSet()
        : <String>{};
    final result = await capabilities.chat(
      expectedGeneration: generation,
      modelId: request.llmConfig.model,
      messages: [
        for (final message in request.messages)
          if (!message.isEmptyAssistant) _capabilityMessage(message),
      ],
      tools: [
        if (request.llmConfig.supportsToolCall)
          for (final tool in request.tools) tool.toModelSchema(),
      ],
      temperature: request.llmConfig.temperature,
      maxTokens: request.llmConfig.maxTokens,
    );
    final choices = result['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw const FormatException(
        'Current-account model response has no choice',
      );
    }
    final choice = choices.first as Map;
    final message = choice['message'];
    if (message is! Map) {
      throw const FormatException(
        'Current-account model response has unsupported content',
      );
    }
    final functionCalls = _trustedFunctionCalls(
      message['tool_calls'],
      allowedNames,
    );
    final content = message['content'];
    if (content is! String && functionCalls.isEmpty) {
      throw const FormatException(
        'Current-account model response has unsupported content',
      );
    }
    final usage = result['usage'];
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: content is String ? content : '',
      ),
      functionCalls: functionCalls,
      finishReason: switch (choice['finish_reason']) {
        'stop' => ModelFinishReason.stop,
        'tool_calls' => ModelFinishReason.toolCall,
        'length' => ModelFinishReason.length,
        'content_filter' => ModelFinishReason.contentFilter,
        _ => ModelFinishReason.unknown,
      },
      usage: usage is Map
          ? ModelUsage(
              inputTokens: (usage['prompt_tokens'] as num?)?.toInt(),
              outputTokens: (usage['completion_tokens'] as num?)?.toInt(),
              totalTokens: (usage['total_tokens'] as num?)?.toInt(),
            )
          : const ModelUsage(),
    );
  }
}

/// Selects the private current-account provider only for durably bound remote
/// Runs. A missing provider fails closed instead of falling back to local keys.
final class RemoteAwareModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final ModelExecutor local;
  final AgentOSCurrentAccountModelExecutor? remote;
  final RemoteHarnessAccess access;

  const RemoteAwareModelExecutor(this.local, this.remote, this.access);

  ModelExecutor _delegate(ModelRequest request) {
    if (access.runGeneration(request.runId) == null) return local;
    final current = remote;
    if (current == null) {
      throw const RemoteAccessException(
        503,
        'trusted_capability_unavailable',
        'Device current-account model provider is unavailable',
      );
    }
    return current;
  }

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    try {
      return await _delegate(request).complete(request, events: events);
    } on RemoteAccessException catch (error) {
      throw ModelProviderFailure(
        kind: ModelProviderFailureKind.unknown,
        scope: ModelProviderFailureScope.account,
        message: switch (error.code.toLowerCase()) {
          'account_generation_mismatch' =>
            'The device account changed during this run. Select a model for '
                'the current account and retry.',
          'trusted_model_failed' =>
            'The selected model request failed on the device. Retry; if it '
                'persists, check the current account model endpoint and tool '
                'support.',
          _ => '${error.message}. Check the device model service and retry.',
        },
        details: <String, Object?>{
          'capabilityCode': error.code,
          'capabilityStatus': error.status,
        },
      );
    }
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    final delegate = _delegate(request);
    if (delegate is CancellableModelExecutor) {
      await (delegate as CancellableModelExecutor).cancel(request);
    }
  }
}

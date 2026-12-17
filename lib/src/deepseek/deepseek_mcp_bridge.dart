import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../tools/tool_catalog.dart';

final _tokenRandom = Random.secure();

/// Executes one raw MCP tool name on behalf of the DeepSeek ACP session.
typedef DeepSeekMcpToolCall =
    Future<DeepSeekMcpToolResult> Function(
      String rawName,
      Map<String, Object?> arguments,
    );

/// The provider-neutral result returned by an AgentOS MCP tool bridge.
final class DeepSeekMcpToolResult {
  final Map<String, Object?> result;
  final bool isError;

  const DeepSeekMcpToolResult({required this.result, this.isError = false});
}

/// One request-scoped registration mounted into DeepSeek Harness.
final class DeepSeekMcpRegistration {
  final String token;
  final Uri endpoint;

  const DeepSeekMcpRegistration({required this.token, required this.endpoint});
}

/// A loopback Streamable HTTP MCP server used by DeepSeek ACP sessions.
///
/// DSH's ACP profile consumes MCP servers through its own Node MCP client. A
/// registration is request-scoped, so the HTTP endpoint can safely close when
/// the corresponding Harness model call completes. Only loopback clients that
/// know the opaque registration token can reach the selected tool set.
final class DeepSeekMcpBridge {
  final InternetAddress bindAddress;
  final Map<String, _DeepSeekMcpMount> _mounts = <String, _DeepSeekMcpMount>{};

  HttpServer? _server;
  Future<HttpServer>? _startFuture;
  bool _closed = false;

  DeepSeekMcpBridge({InternetAddress? bindAddress})
    : bindAddress = bindAddress ?? InternetAddress.loopbackIPv4;

  bool get isStarted => _server != null && !_closed;

  /// Starts the loopback endpoint if it is not already running.
  Future<void> start() async {
    if (_closed) throw StateError('DeepSeekMcpBridge is closed');
    if (_server != null) return;
    final inFlight = _startFuture;
    if (inFlight != null) {
      await inFlight;
      return;
    }
    final operation = HttpServer.bind(bindAddress, 0);
    _startFuture = operation;
    try {
      final server = await operation;
      if (_closed) {
        await server.close(force: true);
        throw StateError('DeepSeekMcpBridge is closed');
      }
      _server = server;
      server.listen(_handleRequest);
    } finally {
      if (identical(_startFuture, operation)) _startFuture = null;
    }
  }

  /// Registers an immutable tool view and returns its private MCP endpoint.
  Future<DeepSeekMcpRegistration> register({
    required List<ToolDefinition> tools,
    required DeepSeekMcpToolCall call,
  }) async {
    await start();
    final server = _server;
    if (server == null) throw StateError('DeepSeek MCP server did not start');
    final token = _newToken();
    _mounts[token] = _DeepSeekMcpMount(
      tools: List.unmodifiable(tools),
      call: call,
    );
    return DeepSeekMcpRegistration(
      token: token,
      endpoint: Uri(
        scheme: 'http',
        host: InternetAddress.loopbackIPv4.address,
        port: server.port,
        path: '/mcp/$token',
      ),
    );
  }

  /// Removes a request-scoped mount. Existing HTTP calls may finish normally.
  void unregister(DeepSeekMcpRegistration registration) {
    _mounts.remove(registration.token);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _mounts.clear();
    final server = _server;
    _server = null;
    if (server != null) await server.close(force: true);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    if (request.method != 'POST') {
      response.statusCode = HttpStatus.methodNotAllowed;
      response.headers.set(HttpHeaders.allowHeader, 'POST');
      await response.close();
      return;
    }

    final token = _tokenFromPath(request.uri.path);
    final mount = token == null ? null : _mounts[token];
    if (mount == null || _closed) {
      await _writeJson(response, <String, Object?>{
        'jsonrpc': '2.0',
        'id': null,
        'error': <String, Object?>{
          'code': -32001,
          'message': 'Unknown AgentOS MCP registration',
        },
      }, statusCode: HttpStatus.notFound);
      return;
    }
    final activeToken = token!;

    Object? decoded;
    try {
      decoded = jsonDecode(await utf8.decoder.bind(request).join());
    } catch (error) {
      await _writeJson(
        response,
        _errorResponse(null, -32700, 'Invalid JSON: $error'),
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    if (decoded is! Map) {
      await _writeJson(
        response,
        _errorResponse(null, -32600, 'MCP request must be a JSON object'),
        statusCode: HttpStatus.badRequest,
      );
      return;
    }

    final message = _asObjectMap(decoded);
    final id = message['id'];
    final method = message['method'];
    final params = _asObjectMap(message['params']);
    if (method is! String || method.trim().isEmpty) {
      await _writeJson(
        response,
        _errorResponse(id, -32600, 'MCP request has no method'),
        statusCode: HttpStatus.badRequest,
      );
      return;
    }
    if (!message.containsKey('id')) {
      await _handleNotification(method, params);
      response.statusCode = HttpStatus.accepted;
      await response.close();
      return;
    }

    try {
      final result = await _dispatch(mount, method, params);
      response.headers.set('Mcp-Session-Id', activeToken);
      await _writeJson(response, <String, Object?>{
        'jsonrpc': '2.0',
        'id': id,
        'result': result,
      });
    } on _DeepSeekMcpRpcError catch (error) {
      await _writeJson(
        response,
        _errorResponse(id, error.code, error.message),
        statusCode: HttpStatus.ok,
      );
    } catch (error) {
      await _writeJson(
        response,
        _errorResponse(id, -32603, 'AgentOS MCP bridge failed: $error'),
        statusCode: HttpStatus.ok,
      );
    }
  }

  Future<void> _handleNotification(
    String method,
    Map<String, Object?> params,
  ) async {
    // Streamable HTTP clients send these notifications after initialization
    // and when an in-flight request is cancelled. The bridge itself has no
    // independent MCP request registry, so both are intentionally idempotent.
    switch (method) {
      case 'notifications/initialized':
      case 'notifications/cancelled':
        return;
      default:
        return;
    }
  }

  Future<Object?> _dispatch(
    _DeepSeekMcpMount mount,
    String method,
    Map<String, Object?> params,
  ) async {
    switch (method) {
      case 'initialize':
        final requested = params['protocolVersion'];
        return <String, Object?>{
          'protocolVersion': requested is String ? requested : '2025-06-18',
          'capabilities': <String, Object?>{'tools': <String, Object?>{}},
          'serverInfo': <String, Object?>{
            'name': 'agentos-harness',
            'version': '0.1.0',
          },
        };
      case 'ping':
        return const <String, Object?>{};
      case 'tools/list':
        return <String, Object?>{
          'tools': mount.tools.map(_toolSchema).toList(growable: false),
        };
      case 'tools/call':
        final name = params['name'];
        if (name is! String || name.trim().isEmpty) {
          throw const _DeepSeekMcpRpcError(-32602, 'tools/call requires name');
        }
        final argumentsValue = params['arguments'];
        if (argumentsValue != null && argumentsValue is! Map) {
          throw const _DeepSeekMcpRpcError(
            -32602,
            'tools/call arguments must be an object',
          );
        }
        final arguments = _asObjectMap(argumentsValue);
        if (!mount.tools.any((tool) => tool.functionName == name)) {
          throw _DeepSeekMcpRpcError(-32602, 'Unknown MCP tool: $name');
        }
        final result = await mount.call(name, arguments);
        final text = _jsonText(result.result);
        return <String, Object?>{
          'content': <Map<String, Object?>>[
            <String, Object?>{'type': 'text', 'text': text},
          ],
          'structuredContent': result.result,
          if (result.isError) 'isError': true,
        };
      default:
        throw _DeepSeekMcpRpcError(-32601, 'Unsupported MCP method: $method');
    }
  }

  Map<String, Object?> _toolSchema(ToolDefinition tool) => <String, Object?>{
    'name': tool.functionName,
    'description': tool.description,
    'inputSchema': tool.inputSchema.isEmpty
        ? <String, Object?>{'type': 'object', 'properties': <String, Object?>{}}
        : tool.inputSchema,
  };

  String _newToken() {
    String token;
    do {
      token = base64UrlEncode(
        List<int>.generate(18, (_) => _tokenRandom.nextInt(256)),
      ).replaceAll('=', '');
    } while (_mounts.containsKey(token));
    return token;
  }
}

final class _DeepSeekMcpMount {
  final List<ToolDefinition> tools;
  final DeepSeekMcpToolCall call;

  const _DeepSeekMcpMount({required this.tools, required this.call});
}

final class _DeepSeekMcpRpcError implements Exception {
  final int code;
  final String message;

  const _DeepSeekMcpRpcError(this.code, this.message);
}

Future<void> _writeJson(
  HttpResponse response,
  Object? body, {
  int statusCode = HttpStatus.ok,
}) async {
  response.statusCode = statusCode;
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(body));
  await response.close();
}

Map<String, Object?> _errorResponse(Object? id, int code, String message) =>
    <String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'error': <String, Object?>{'code': code, 'message': message},
    };

String? _tokenFromPath(String value) {
  final match = RegExp(r'^/mcp/([A-Za-z0-9_-]+)$').firstMatch(value);
  return match?.group(1);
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

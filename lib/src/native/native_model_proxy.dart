import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../context/llm_config.dart';

// ignore: slash_for_doc_comments
/**
 * Forwards model requests from native engines to the active invocation's upstream.
 *
 * @author uncle
 * @since 2026/12/8 18:49
 */
final class NativeModelProxy {
  final _client = HttpClient();
  Future<HttpServer>? _server;
  bool _closed = false;

  static String newRouteKey() {
    final random = Random.secure();
    return List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<String> address(Future<void> Function(HttpRequest) handler) async {
    if (_closed) throw StateError('The native model proxy is closed');
    final starting = _server ??=
        HttpServer.bind(InternetAddress.loopbackIPv4, 0).then((server) {
          server.listen((request) => unawaited(_handle(request, handler)));
          return server;
        });
    try {
      final server = await starting;
      if (_closed) throw StateError('The native model proxy is closed');
      return 'http://127.0.0.1:${server.port}';
    } catch (_) {
      if (identical(_server, starting)) _server = null;
      rethrow;
    }
  }

  Future<void> _handle(
    HttpRequest request,
    Future<void> Function(HttpRequest) handler,
  ) async {
    try {
      await handler(request);
    } on FormatException {
      await reject(request, HttpStatus.badRequest);
    } catch (_) {
      await reject(request, HttpStatus.badGateway);
    }
  }

  static Future<void> reject(HttpRequest request, int status) async {
    try {
      request.response.statusCode = status;
    } on StateError {
      // The connection may have failed after sending upstream response headers.
    }
    try {
      await request.response.close();
    } on IOException {
      // The native client may have disconnected while cancelling its turn.
    }
  }

  static Future<Map<String, Object?>> readBody(HttpRequest request) async {
    final value = jsonDecode(await utf8.decoder.bind(request).join());
    if (value is! Map<String, Object?>) {
      throw const FormatException('Expected a JSON model request');
    }
    return value;
  }

  Future<void> forward(
    HttpRequest request,
    LLMConfig config,
    String suffix, {
    Map<String, Object?>? body,
    String? restoreModel,
  }) async {
    final cloud = config.providerOptions?['cloudNative'] == true;
    if (cloud) {
      body ??= await readBody(request);
      body
        ..remove('tools')
        ..remove('tool_choice')
        ..remove('parallel_tool_calls');
    }
    final upstream = Uri.parse(config.baseUrl);
    final destination = upstream.replace(
      path: '${upstream.path.replaceFirst(RegExp(r'/+$'), '')}/$suffix',
    );
    final out = await _client.postUrl(destination);
    out.followRedirects = false;
    out.headers.contentType = ContentType.json;
    out.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
    for (final header in (config.headers ?? const <String, String>{}).entries) {
      if (!const {
        'authorization',
        'host',
        'content-length',
        'connection',
        'transfer-encoding',
      }.contains(header.key.toLowerCase())) {
        out.headers.set(header.key, header.value);
      }
    }
    if (config.apiKey case final key? when key.isNotEmpty) {
      out.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
    }
    if (body == null) {
      await out.addStream(request);
    } else {
      out.add(utf8.encode(jsonEncode(body)));
    }
    final result = await out.close();
    final response = request.response
      ..statusCode = result.statusCode
      ..bufferOutput = false;
    if (result.headers.contentType case final type?) {
      response.headers.contentType = type;
    }
    if ((restoreModel != null || cloud) &&
        result.headers.contentType?.mimeType == 'text/event-stream') {
      // The relay repeats its input model in Responses metadata. Restore the
      // business model there without rewriting generated text or tool arguments.
      final lines = utf8.decoder.bind(result).transform(const LineSplitter());
      await response.addStream(
        lines.map((line) {
          if (line.startsWith('data: {')) {
            final value = jsonDecode(line.substring(6));
            if (value is Map<String, Object?>) {
              if (cloud) _checkCloudOutput(value);
              if (restoreModel != null) {
                if (value['model'] is String) value['model'] = restoreModel;
                if (value['response'] case final Map<String, Object?> item
                    when item['model'] is String) {
                  item['model'] = restoreModel;
                }
              }
              line = 'data: ${jsonEncode(value)}';
            }
          }
          return utf8.encode('$line\n');
        }),
      );
    } else if (cloud &&
        result.headers.contentType?.mimeType == 'application/json') {
      final source = await utf8.decoder.bind(result).join();
      final value = jsonDecode(source);
      if (value is Map<String, Object?>) _checkCloudOutput(value);
      response.write(source);
    } else {
      await response.addStream(result);
    }
    await response.close();
  }

  static void _checkCloudOutput(Map<String, Object?> payload) {
    const blockedTypes = {
      'function_call',
      'custom_tool_call',
      'mcp_call',
      'local_shell_call',
      'shell_call',
      'apply_patch_call',
      'computer_call',
      'web_search_call',
    };
    bool toolItem(Object? item) =>
        item is Map && blockedTypes.contains(item['type']);
    final type = payload['type'];
    final response = payload['response'];
    final output = response is Map ? response['output'] : payload['output'];
    final choices = payload['choices'];
    if (toolItem(payload['item']) ||
        (type is String &&
            (type.startsWith('response.function_call_') ||
                type.startsWith('response.custom_tool_call_'))) ||
        (output is List && output.any(toolItem)) ||
        (choices is List &&
            choices.whereType<Map>().any((choice) {
              final value = choice['delta'] ?? choice['message'];
              return value is Map &&
                  (value['tool_calls'] is List &&
                          (value['tool_calls'] as List).isNotEmpty ||
                      value['function_call'] != null);
            }))) {
      throw const HttpException(
        'Native tool calls are unavailable in Cloud Harness',
      );
    }
  }

  Future<void> close() async {
    _closed = true;
    _client.close(force: true);
    final server = _server;
    if (server != null) {
      try {
        await (await server).close(force: true);
      } on IOException {
        // A failing bind has no server to release.
      }
    }
  }
}

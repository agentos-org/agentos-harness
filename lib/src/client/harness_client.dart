import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../api/harness_command.dart';
import '../api/harness_command_codec.dart';
import '../api/harness_request.dart';
import '../api/harness_result.dart';
import '../events/harness_event_projection.dart';
import '../engine/harness_engine.dart';
import '../observability/process_log.dart';
import '../observability/trace.dart';
import '../core/status.dart';
import 'remote_thread.dart';
import '../decision/steering_decision.dart';

/// A remote Harness run accepted by the HTTP edge.
final class HarnessRunAccepted {
  final String threadId;
  final String runId;
  final String? eventsPath;

  const HarnessRunAccepted({
    required this.threadId,
    required this.runId,
    this.eventsPath,
  });

  factory HarnessRunAccepted.fromJson(Map<String, Object?> json) {
    return HarnessRunAccepted(
      threadId: json['threadId'] as String? ?? '',
      runId: json['runId'] as String? ?? '',
      eventsPath: json['events'] as String?,
    );
  }
}

/// Error returned by the remote Harness HTTP edge.
final class HarnessClientException implements Exception {
  final Uri uri;
  final int statusCode;
  final String code;
  final String message;
  final Map<String, Object?> details;

  HarnessClientException({
    required this.uri,
    required this.statusCode,
    required this.code,
    required this.message,
    Map<String, Object?> details = const {},
  }) : details = Map.unmodifiable(details);

  factory HarnessClientException.fromResponse(
    Uri uri,
    int statusCode,
    String body,
  ) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final rawError = decoded['error'];
        if (rawError is Map) {
          final error = rawError.map(
            (key, value) => MapEntry(key.toString(), value),
          );
          return HarnessClientException(
            uri: uri,
            statusCode: statusCode,
            code: error['code'] as String? ?? 'http_error',
            message: error['message'] as String? ?? 'Harness request failed',
            details: error['details'] is Map
                ? (error['details'] as Map).map(
                    (key, value) => MapEntry(key.toString(), value),
                  )
                : const {},
          );
        }
      }
    } on FormatException {
      // Fall through to a stable error for non-JSON responses.
    }
    return HarnessClientException(
      uri: uri,
      statusCode: statusCode,
      code: 'http_error',
      message: body.trim().isEmpty ? 'Harness request failed' : body.trim(),
    );
  }

  @override
  String toString() =>
      'HarnessClientException($statusCode, $code): $message ($uri)';
}

/// HTTP/SSE client for a remotely hosted Harness.
///
/// The client only knows the Harness wire boundary. It does not instantiate
/// an AgentLoop, model executor, or OpenTool runtime locally. SSE streams are
/// resumable by passing the last received sequence as [afterSequence].
final class HarnessClient {
  final Uri baseUrl;
  final String? bearerToken;
  final String? apiKey;
  final Map<String, String> headers;
  final Duration requestTimeout;
  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final HarnessTraceSink? traceSink;
  final HarnessTraceOptions traceOptions;

  HarnessClient({
    required Uri baseUrl,
    this.bearerToken,
    this.apiKey,
    Map<String, String> headers = const {},
    this.requestTimeout = const Duration(seconds: 30),
    http.Client? httpClient,
    this.traceSink,
    this.traceOptions = const HarnessTraceOptions(),
  }) : headers = Map.unmodifiable(headers),
       baseUrl = _normalizeBaseUrl(baseUrl),
       _httpClient = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null {
    if (requestTimeout <= Duration.zero) {
      throw ArgumentError.value(requestTimeout, 'requestTimeout');
    }
  }

  /// Starts a run on [threadId] using the supplied Harness request.
  Future<HarnessRunAccepted> startRun({
    required String threadId,
    required HarnessRequest request,
  }) async {
    _requireSegment(threadId, 'threadId');
    final payload = request.toJson();
    payload['threadId'] = threadId;
    final response = await _sendJson(
      'POST',
      _path('/v1/threads/${Uri.encodeComponent(threadId)}/runs'),
      payload,
    );
    final accepted = HarnessRunAccepted.fromJson(response);
    if (accepted.runId.isEmpty) {
      throw HarnessClientException(
        uri: _path('/v1/threads/${Uri.encodeComponent(threadId)}/runs'),
        statusCode: 200,
        code: 'invalid_response',
        message: 'Harness response did not contain a runId',
      );
    }
    return accepted;
  }

  /// Submits any Harness control or work command.
  Future<CommandReceipt> submitCommand(HarnessCommand command) async {
    _requireSegment(command.threadId, 'command.threadId');
    final uri = _path(
      '/v1/threads/${Uri.encodeComponent(command.threadId)}/commands',
    );
    final response = await _send(
      'POST',
      uri,
      body: jsonEncode(harnessCommandToJson(command)),
    );
    final decoded = _decodeObject(response.body, uri);
    final hasReceipt =
        decoded['commandId'] != null && decoded['status'] != null;
    if (hasReceipt) {
      return CommandReceipt.fromJson(decoded);
    }
    _throwForResponse(response, uri);
    throw StateError('unreachable');
  }

  /// Retrieves the terminal or current result for a run.
  Future<HarnessResult> getResult(String runId) async {
    _requireSegment(runId, 'runId');
    final uri = _path('/v1/runs/${Uri.encodeComponent(runId)}/result');
    final response = await _send('GET', uri);
    _throwForResponse(response, uri);
    return HarnessResult.fromJson(_decodeObject(response.body, uri));
  }

  /// Retrieves a non-secret operational snapshot from the remote Harness.
  Future<HarnessOperationalSnapshot> getOperationalSnapshot() async {
    final uri = _path('/v1/ops/snapshot');
    final response = await _send('GET', uri);
    _throwForResponse(response, uri);
    return HarnessOperationalSnapshot.fromJson(
      _decodeObject(response.body, uri),
    );
  }

  /// Requests a recommendation from the server's authoritative Run context.
  /// This method never submits a steering command itself.
  Future<SteeringDecisionResponse> decideSteering(
    SteeringDecisionRequest request,
  ) async {
    _requireSegment(request.threadId, 'threadId');
    return SteeringDecisionResponse.fromJson(
      await _sendJson(
        'POST',
        _path(
          '/v1/threads/${Uri.encodeComponent(request.threadId)}/decisions/steering',
        ),
        request.toJson(),
      ),
    );
  }

  /// Lists durable conversations visible to this client's identity.
  Future<List<HarnessRemoteThread>> listThreads() async {
    final uri = _path('/v1/threads');
    final response = await _send('GET', uri);
    _throwForResponse(response, uri);
    final value = _decodeObject(response.body, uri)['threads'];
    if (value is! List) throw const FormatException('Expected threads array');
    return List.unmodifiable(
      value.map(
        (item) => HarnessRemoteThread.fromJson(
          Map<String, Object?>.from(item as Map),
        ),
      ),
    );
  }

  Future<HarnessRemoteThread> readThread(String threadId) async {
    _requireSegment(threadId, 'threadId');
    final uri = _path('/v1/threads/${Uri.encodeComponent(threadId)}');
    final response = await _send('GET', uri);
    _throwForResponse(response, uri);
    return HarnessRemoteThread.fromJson(_decodeObject(response.body, uri));
  }

  Future<HarnessRemoteThread> forkThread({
    required String sourceThreadId,
    required String threadId,
    required String throughTurnId,
    required String title,
  }) async {
    _requireSegment(sourceThreadId, 'sourceThreadId');
    _requireSegment(threadId, 'threadId');
    _requireSegment(throughTurnId, 'throughTurnId');
    _requireSegment(title, 'title');
    return HarnessRemoteThread.fromJson(
      await _sendJson('POST', _path('/v1/threads'), {
        'sourceThreadId': sourceThreadId,
        'threadId': threadId,
        'throughTurnId': throughTurnId,
        'title': title,
      }),
    );
  }

  Future<void> renameThread(String threadId, String title) async {
    _requireSegment(threadId, 'threadId');
    _requireSegment(title, 'title');
    await _sendJson(
      'PATCH',
      _path('/v1/threads/${Uri.encodeComponent(threadId)}'),
      {'title': title},
    );
  }

  Future<void> deleteThread(String threadId) async {
    _requireSegment(threadId, 'threadId');
    final uri = _path('/v1/threads/${Uri.encodeComponent(threadId)}');
    final response = await _send('DELETE', uri);
    _throwForResponse(response, uri);
  }

  /// Watches current Run state across SSE reconnects. A state snapshot is
  /// emitted initially and after every disconnected stream; events are only
  /// an activity feed and are not used to reconstruct an authoritative result.
  /// Paused and terminal Runs finish the stream. Call again after resuming.
  /// Transient transport failures use bounded reconnects; authentication and
  /// malformed responses fail immediately. Cancelling this stream stops reads.
  Stream<HarnessRunUpdate> watchRun({
    required String threadId,
    required String runId,
    int afterSequence = 0,
    int maxReconnects = 5,
    Duration reconnectDelay = const Duration(milliseconds: 250),
    Duration idleTimeout = const Duration(seconds: 30),
  }) async* {
    if (maxReconnects < 0 ||
        afterSequence < 0 ||
        reconnectDelay.isNegative ||
        idleTimeout <= Duration.zero) {
      throw ArgumentError('Invalid watchRun reconnect policy');
    }
    var cursor = afterSequence;
    var reconnects = 0;
    while (true) {
      try {
        HarnessResult? result;
        try {
          result = await getResult(runId);
        } on HarnessClientException catch (error) {
          // SubmitTurn assigns a stable Run ID while queued. Its state may
          // not exist yet; the authorized Thread stream can observe creation.
          if (error.statusCode != 404) rethrow;
        }
        if (result != null) {
          yield HarnessRunUpdate(result: result, afterSequence: cursor);
          if (_watchSettled(result.status)) return;
        }
        await for (final event in events(
          threadId,
          runId: runId,
          afterSequence: cursor,
        ).timeout(idleTimeout)) {
          if (event.sequence <= cursor) continue;
          cursor = event.sequence;
          yield HarnessRunUpdate(event: event, afterSequence: cursor);
          if (const {
            'run.completed',
            'run.failed',
            'run.cancelled',
            'run.paused',
          }.contains(event.type)) {
            final result = await getResult(runId);
            yield HarnessRunUpdate(result: result, afterSequence: cursor);
            if (_watchSettled(result.status)) return;
          }
        }
      } on HarnessClientException catch (error) {
        if (error.statusCode < 500 &&
            error.statusCode != 408 &&
            error.statusCode != 429) {
          rethrow;
        }
        if (reconnects >= maxReconnects) rethrow;
      } on http.ClientException {
        if (reconnects >= maxReconnects) rethrow;
      } on TimeoutException {
        if (reconnects >= maxReconnects) rethrow;
      }
      if (reconnects++ >= maxReconnects) {
        throw StateError('Harness event stream ended before the Run settled');
      }
      await Future<void>.delayed(reconnectDelay);
    }
  }

  /// Subscribes to Harness events for a Thread.
  ///
  /// The stream intentionally exposes the server's current connection. If a
  /// connection is interrupted, call this method again with the last event's
  /// [HarnessEventDto.sequence] as [afterSequence].
  Stream<HarnessEventDto> events(
    String threadId, {
    int afterSequence = 0,
    String? runId,
  }) async* {
    _requireSegment(threadId, 'threadId');
    if (afterSequence < 0) {
      throw ArgumentError.value(
        afterSequence,
        'afterSequence',
        'must not be negative',
      );
    }
    final query = <String, String>{
      'afterSequence': afterSequence.toString(),
      if (runId != null) 'runId': runId,
    };
    final uri = _path(
      '/v1/threads/${Uri.encodeComponent(threadId)}/events',
      queryParameters: query,
    );
    final request = http.Request('GET', uri)..headers.addAll(_headers());
    await _trace(
      direction: HarnessTraceDirection.send,
      channel: HarnessTraceChannel.http,
      operation: 'request',
      payload: <String, Object?>{'method': 'GET', 'uri': uri.toString()},
      threadId: threadId,
      runId: runId,
    );
    final response = await _httpClient.send(request).timeout(requestTimeout);
    await _trace(
      direction: HarnessTraceDirection.receive,
      channel: HarnessTraceChannel.http,
      operation: 'response',
      payload: <String, Object?>{
        'statusCode': response.statusCode,
        'contentType': response.headers['content-type'],
      },
      threadId: threadId,
      runId: runId,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final body = await response.stream.bytesToString();
      throw HarnessClientException.fromResponse(uri, response.statusCode, body);
    }
    await for (final event in _decodeEvents(response.stream)) {
      await _trace(
        direction: HarnessTraceDirection.receive,
        channel: HarnessTraceChannel.sse,
        operation: 'event',
        payload: event.toJson(),
        threadId: event.threadId,
        turnId: event.turnId,
        runId: event.runId,
        stepId: event.stepId,
      );
      yield event;
    }
  }

  /// Subscribes to the same remote SSE stream as [events], projected into
  /// concise human-readable process log entries.
  ///
  /// This method is a client-side display projection and is resumable with
  /// [afterSequence].
  Stream<HarnessProcessLogEntry> processLogs(
    String threadId, {
    int afterSequence = 0,
    String? runId,
    HarnessProcessLogFormatter formatter = const HarnessProcessLogFormatter(),
  }) {
    return events(
      threadId,
      afterSequence: afterSequence,
      runId: runId,
    ).asHarnessProcessLogs(formatter: formatter);
  }

  /// Calls the unauthenticated health endpoint.
  Future<Map<String, Object?>> health() async {
    final uri = _path('/healthz');
    final response = await _send('GET', uri);
    _throwForResponse(response, uri);
    return _decodeObject(response.body, uri);
  }

  /// Closes the internally created HTTP client. Injected clients remain owned
  /// by the caller.
  Future<void> close() async {
    if (_ownsHttpClient) _httpClient.close();
  }

  Future<Map<String, Object?>> _sendJson(
    String method,
    Uri uri,
    Map<String, Object?> body,
  ) async {
    final response = await _send(method, uri, body: jsonEncode(body));
    _throwForResponse(response, uri);
    return _decodeObject(response.body, uri);
  }

  Future<http.Response> _send(String method, Uri uri, {String? body}) async {
    final request = http.Request(method, uri)
      ..headers.addAll(<String, String>{
        ..._headers(),
        if (body != null) 'content-type': 'application/json',
      });
    if (body != null) request.body = body;
    await _trace(
      direction: HarnessTraceDirection.send,
      channel: HarnessTraceChannel.http,
      operation: 'request',
      payload: <String, Object?>{
        'method': method,
        'uri': uri.toString(),
        if (body != null) ..._traceBody(body),
      },
    );
    final response = await http.Response.fromStream(
      await _httpClient.send(request).timeout(requestTimeout),
    ).timeout(requestTimeout);
    await _trace(
      direction: HarnessTraceDirection.receive,
      channel: HarnessTraceChannel.http,
      operation: 'response',
      payload: <String, Object?>{
        'statusCode': response.statusCode,
        ..._traceBody(response.body),
      },
    );
    return response;
  }

  Map<String, String> _headers() => <String, String>{
    ...headers,
    if (bearerToken != null && bearerToken!.isNotEmpty)
      'authorization': 'Bearer $bearerToken',
    if (apiKey != null && apiKey!.isNotEmpty) 'x-api-key': apiKey!,
  };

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
      // Diagnostic tracing is observational and cannot change the request.
    }
  }

  Stream<HarnessEventDto> _decodeEvents(Stream<List<int>> bytes) async* {
    var eventName = '';
    final dataLines = <String>[];
    final lines = bytes.transform(utf8.decoder).transform(const LineSplitter());
    await for (final line in lines) {
      if (line.isEmpty) {
        final event = _decodeSseEvent(eventName, dataLines);
        if (event != null) yield event;
        eventName = '';
        dataLines.clear();
        continue;
      }
      if (line.startsWith(':')) continue;
      final separator = line.indexOf(':');
      final field = separator < 0 ? line : line.substring(0, separator);
      var value = separator < 0 ? '' : line.substring(separator + 1);
      if (value.startsWith(' ')) value = value.substring(1);
      switch (field) {
        case 'event':
          eventName = value;
        case 'data':
          dataLines.add(value);
        default:
          break;
      }
    }
    final event = _decodeSseEvent(eventName, dataLines);
    if (event != null) yield event;
  }

  HarnessEventDto? _decodeSseEvent(String eventName, List<String> dataLines) {
    if (dataLines.isEmpty) return null;
    final value = jsonDecode(dataLines.join('\n'));
    if (value is! Map) {
      throw const FormatException('SSE data must be a JSON object');
    }
    final json = value.map((key, value) => MapEntry(key.toString(), value));
    if (json['type'] == null && eventName.isNotEmpty) {
      json['type'] = eventName;
    }
    return HarnessEventDto.fromJson(json);
  }

  Map<String, Object?> _decodeObject(String body, Uri uri) {
    try {
      final value = jsonDecode(body);
      if (value is Map) {
        return value.map((key, value) => MapEntry(key.toString(), value));
      }
    } on FormatException {
      // Normalize malformed server responses below.
    }
    throw HarnessClientException(
      uri: uri,
      statusCode: 200,
      code: 'invalid_response',
      message: 'Harness response must be a JSON object',
    );
  }

  void _throwForResponse(http.Response response, Uri uri) {
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HarnessClientException.fromResponse(
        uri,
        response.statusCode,
        response.body,
      );
    }
  }

  Uri _path(String path, {Map<String, String>? queryParameters}) {
    final basePath = baseUrl.path == '/' ? '' : baseUrl.path;
    final normalizedPath = '$basePath${path.startsWith('/') ? path : '/$path'}';
    final uri = baseUrl.replace(path: normalizedPath);
    if (queryParameters == null || queryParameters.isEmpty) return uri;
    return uri.replace(queryParameters: queryParameters);
  }

  static Uri _normalizeBaseUrl(Uri value) {
    if (value.scheme != 'http' && value.scheme != 'https') {
      throw ArgumentError.value(
        value,
        'baseUrl',
        'must use the http or https scheme',
      );
    }
    if (value.host.isEmpty) {
      throw ArgumentError.value(value, 'baseUrl', 'must include a host');
    }
    // Rebuild the URI instead of passing empty query/fragment values to
    // Uri.replace. Dart preserves those explicit empty components as `?#`,
    // which would make every traced request look like it has a query.
    return Uri(
      scheme: value.scheme,
      userInfo: value.userInfo,
      host: value.host,
      port: value.hasPort ? value.port : null,
      path: value.path,
    );
  }

  void _requireSegment(String value, String name) {
    if (value.trim().isEmpty) {
      throw ArgumentError.value(value, name, 'must not be empty');
    }
  }
}

Map<String, Object?> _traceBody(String body) {
  try {
    return <String, Object?>{'body': jsonDecode(body)};
  } on FormatException {
    return <String, Object?>{'body': body};
  }
}

/// One current-state snapshot or activity event from [HarnessClient.watchRun].
final class HarnessRunUpdate {
  final HarnessResult? result;
  final HarnessEventDto? event;
  final int afterSequence;

  const HarnessRunUpdate({this.result, this.event, required this.afterSequence})
    : assert((result == null) != (event == null));
}

bool _watchSettled(RunStatus status) => const {
  RunStatus.completed,
  RunStatus.failed,
  RunStatus.cancelled,
  RunStatus.paused,
}.contains(status);

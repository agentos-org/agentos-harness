import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'harness_runtime.dart';

/**
 * Routes cloud conversations to fixed-engine Harness workers.
 *
 * @author uncle
 * @since 2026/12/9 10:15
 */
// ignore: slash_for_doc_comments
final class CloudHarnessRouter {
  static const workerHeader = 'x-agentos-harness-worker';
  final Map<String, Uri> _workers;
  final String _localEngine;
  final Database _database;
  final _mutations = <String, Future<void>>{};
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 5);

  CloudHarnessRouter(this._workers, this._localEngine, String databasePath)
    : _database = sqlite3.open(databasePath) {
    _database.execute('PRAGMA busy_timeout = 5000');
    _database.execute('''
      CREATE TABLE IF NOT EXISTS harness_cloud_engine_route (
        actor_id TEXT NOT NULL,
        thread_id TEXT NOT NULL,
        engine TEXT NOT NULL,
        storage_thread_id TEXT NOT NULL UNIQUE,
        PRIMARY KEY (actor_id, thread_id)
      )
    ''');
  }

  static String encode(String value) =>
      base64Url.encode(utf8.encode(value)).replaceAll('=', '');

  static String scopePrefix(String actor) =>
      '__agentos_bundle_${encode(actor)}_';

  bool ownsThread(String storageThreadId) => _database.select(
    'SELECT 1 FROM harness_cloud_engine_route WHERE storage_thread_id = ? AND engine = ?',
    [storageThreadId, _localEngine],
  ).isNotEmpty;

  void registerLocalWorker(Uri uri) => _workers[_localEngine] = uri;

  static Map<String, Uri> workerUrls(
    Map<String, String> environment,
    String localEngine,
  ) => {
    for (final engine in supportedHarnessEngines)
      if (engine != localEngine)
        if (environment['HARNESS_CLOUD_${engine.toUpperCase()}_URL']
            case final String url)
          engine: _workerUrl(url),
  };

  static Uri _workerUrl(String value) {
    final url = Uri.parse(value);
    if (!{'http', 'https'}.contains(url.scheme) ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        url.hasQuery ||
        url.hasFragment ||
        (url.path.isNotEmpty && url.path != '/')) {
      throw ArgumentError('Invalid cloud Harness worker URL');
    }
    return url;
  }

  void close() {
    _http.close(force: true);
    _database.close();
  }

  Future<void> serve(
    HttpRequest request,
    String actor,
    Map<String, dynamic>? body,
  ) async {
    final path = request.uri.pathSegments;
    final method = request.method;
    final response = request.response;
    final pathKey = path.join('/');
    if (method == 'GET' && pathKey == 'v1/runtime/harness-engine') {
      return _json(response, HttpStatus.ok, {
        'status': 'ready',
        'engine': _localEngine,
        'activeEngine': _localEngine,
        'availableEngines': _workers.keys.toList(),
        'switching': false,
      });
    }
    if (method == 'GET' && pathKey == 'v1/threads') {
      final upstream = await _send(_localEngine, request, path, 'GET');
      if (upstream.statusCode != HttpStatus.ok) {
        await upstream.drain<void>();
        throw const HttpException('Harness worker could not list threads');
      }
      final result = await _read(upstream);
      final threads = [
        for (final thread in result['threads'] as List)
          {
            ...Map<String, Object?>.from(thread as Map),
            'harnessEngine':
                _engineFor(actor, thread['threadId'] as String) ?? _localEngine,
          },
      ];
      return _json(response, HttpStatus.ok, {
        if (request.uri.queryParameters['summary'] == 'true') 'summary': true,
        'threads': threads,
      });
    }
    if (method == 'GET' && path.length == 4 && path[1] == 'runs') {
      final results = await Future.wait(
        _workers.keys.map((engine) async {
          try {
            final upstream = await _send(engine, request, path, 'GET');
            if (upstream.statusCode == HttpStatus.ok) {
              return (
                status: upstream.statusCode,
                payload: await _read(upstream),
              );
            }
            await upstream.drain<void>();
            return (status: upstream.statusCode, payload: <String, dynamic>{});
          } on IOException {
            return (
              status: HttpStatus.badGateway,
              payload: <String, dynamic>{},
            );
          }
        }),
      );
      for (final result in results) {
        if (result.status == HttpStatus.ok) {
          return _json(response, result.status, result.payload);
        }
      }
      final unavailable = results.any(
        (result) => result.status != HttpStatus.notFound,
      );
      return _error(
        response,
        unavailable ? HttpStatus.badGateway : HttpStatus.notFound,
        unavailable ? 'Harness worker unavailable' : 'Unknown run',
      );
    }
    final isFork = method == 'POST' && pathKey == 'v1/threads';
    final threadId = isFork ? (body?['sourceThreadId']) : path[2];
    if (threadId is! String || threadId.isEmpty) {
      return _error(response, HttpStatus.badRequest, 'A thread ID is required');
    }
    if (method == 'GET') {
      return _serveThread(request, actor, threadId, body, isFork);
    }

    final target = isFork ? (body?['threadId']) : null;
    final keys = {
      '${scopePrefix(actor)}${encode(threadId)}',
      if (target is String) '${scopePrefix(actor)}${encode(target)}',
    };
    while (true) {
      final pending = keys
          .map((key) => _mutations[key])
          .whereType<Future<void>>()
          .toList();
      if (pending.isEmpty) break;
      await Future.wait(pending);
    }
    final settled = Completer<void>();
    for (final key in keys) {
      _mutations[key] = settled.future;
    }
    try {
      await _serveThread(request, actor, threadId, body, isFork);
    } finally {
      for (final key in keys) {
        _mutations.remove(key);
      }
      settled.complete();
    }
  }

  Future<void> _serveThread(
    HttpRequest request,
    String actor,
    String threadId,
    Map<String, dynamic>? body,
    bool isFork,
  ) async {
    final path = request.uri.pathSegments;
    final method = request.method;
    final response = request.response;
    var engine = _engineFor(actor, threadId);
    final requested = body?.remove('harnessEngine');
    if (method == 'PATCH' && path.length == 4 && path.last == 'engine') {
      if (requested is! String || !_workers.containsKey(requested)) {
        return _error(
          response,
          HttpStatus.badRequest,
          'Harness engine is unavailable',
        );
      }
      if (engine == null) {
        return _error(response, HttpStatus.notFound, 'Unknown conversation');
      }
      if (requested != engine) {
        final ready = await _send(
          engine,
          request,
          path,
          'GET',
          copyQuery: false,
        );
        final status = ready.statusCode;
        await ready.drain<void>();
        if (status != HttpStatus.ok) {
          return _error(
            response,
            status,
            status == HttpStatus.conflict
                ? 'Finish or stop the active run before switching engines'
                : 'Could not switch this conversation',
          );
        }
        _database.execute(
          'UPDATE harness_cloud_engine_route SET engine = ? WHERE actor_id = ? AND thread_id = ?',
          [requested, actor, threadId],
        );
      }
      return _json(response, HttpStatus.ok, {'harnessEngine': requested});
    }
    final startsThread =
        path.last == 'commands' &&
        body?['type'] == 'submit_turn' &&
        body?['queueMode'] != 'steer';
    if (requested != null && !_workers.containsKey(requested)) {
      return _error(
        response,
        HttpStatus.badRequest,
        'Harness engine is unavailable',
      );
    }
    if (engine == null && startsThread) {
      engine = _bindThread(
        actor,
        threadId,
        (requested as String?) ?? _localEngine,
      );
    }
    engine ??= _localEngine;
    if (requested != null && requested != engine) {
      return _error(
        response,
        HttpStatus.conflict,
        'This conversation is bound to a different Harness engine',
      );
    }
    if (!_workers.containsKey(engine)) {
      return _error(
        response,
        HttpStatus.badGateway,
        'The conversation engine is unavailable',
      );
    }
    if (isFork) {
      final target = body?['threadId'];
      if (target is! String || target.isEmpty) {
        return _error(
          response,
          HttpStatus.badRequest,
          'A target thread ID is required',
        );
      }
      if (_bindThread(actor, target, engine) != engine) {
        return _error(
          response,
          HttpStatus.conflict,
          'The target conversation already uses a different engine',
        );
      }
    }
    final upstream = await _send(engine, request, path, method, body: body);
    response.statusCode = upstream.statusCode;
    if (method == 'DELETE' && upstream.statusCode < 300) {
      _database.execute(
        'DELETE FROM harness_cloud_engine_route WHERE actor_id = ? AND thread_id = ?',
        [actor, threadId],
      );
    }
    if (upstream.headers.contentType case final contentType?) {
      response.headers.contentType = contentType;
    }
    if (upstream.headers.contentType?.mimeType == 'text/event-stream') {
      response.bufferOutput = false;
      await response.flush();
      await for (final chunk in upstream) {
        response.add(chunk);
        await response.flush();
      }
    } else {
      await response.addStream(upstream);
    }
    await response.close();
  }

  String? _engineFor(String actor, String thread) {
    final rows = _database.select(
      'SELECT engine FROM harness_cloud_engine_route WHERE actor_id = ? AND thread_id = ?',
      [actor, thread],
    );
    return rows.isEmpty ? null : rows.single['engine'] as String;
  }

  String _bindThread(String actor, String thread, String engine) {
    _database.execute(
      'INSERT OR IGNORE INTO harness_cloud_engine_route '
      '(actor_id, thread_id, engine, storage_thread_id) VALUES (?, ?, ?, ?)',
      [actor, thread, engine, '${scopePrefix(actor)}${encode(thread)}'],
    );
    return _engineFor(actor, thread)!;
  }

  Future<HttpClientResponse> _send(
    String engine,
    HttpRequest original,
    List<String> path,
    String method, {
    Map<String, dynamic>? body,
    bool copyQuery = true,
  }) async {
    final uri = _workers[engine]!.replace(
      pathSegments: ['', ...path],
      query: copyQuery && original.uri.hasQuery ? original.uri.query : null,
    );
    final request = await _http.openUrl(method, uri);
    request.followRedirects = false;
    for (final header in [
      HttpHeaders.authorizationHeader,
      HttpHeaders.acceptHeader,
      'last-event-id',
      'x-agentos-app-id',
      'x-agentos-user-id',
      'x-agentos-user-token',
    ]) {
      final value = original.headers.value(header);
      if (value != null) request.headers.set(header, value);
    }
    request.headers.set(workerHeader, engine);
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    return request.close();
  }

  static Future<Map<String, dynamic>> _read(
    HttpClientResponse response,
  ) async =>
      jsonDecode(await utf8.decoder.bind(response).join())
          as Map<String, dynamic>;

  static Future<void> _error(
    HttpResponse response,
    int status,
    String message,
  ) => _json(response, status, {
    'error': {'message': message},
  });

  static Future<void> _json(
    HttpResponse response,
    int status,
    Object payload,
  ) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(payload));
    await response.close();
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:test/test.dart';

void main() {
  group('HarnessHttpServer static hosting', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('harness-static-test-');
      await File(
        '${root.path}/index.html',
      ).writeAsString('<!doctype html><title>Harness</title>');
      await Directory('${root.path}/assets').create(recursive: true);
      await File(
        '${root.path}/assets/app-12345678.js',
      ).writeAsString('console.log("ok")');
      await File('${root.path}/assets/style.css').writeAsString('body {}');
      await File('${root.path}/assets/icon.svg').writeAsString('<svg />');
      await File('${root.path}/assets/font.woff2').writeAsBytes(<int>[1, 2, 3]);
      await File('${root.path}/assets/image.png').writeAsBytes(<int>[4, 5, 6]);
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('keeps API-only mode when staticRoot is empty', () async {
      final server = HarnessHttpServer(
        engine: _StubEngine(),
        port: 0,
        staticRoot: '',
      );
      try {
        await server.start();
        final response = await _request(server, '/');
        expect(response.statusCode, HttpStatus.notFound);
        expect(response.body, contains('Unknown Harness endpoint'));
      } finally {
        await server.close(force: true);
      }
    });

    test('port zero binds and exposes the operating system port', () async {
      final server = HarnessHttpServer(
        engine: _StubEngine(),
        serverConfig: HarnessServerConfig(port: 0),
      );
      try {
        await server.start();
        expect(server.boundPort, isNotNull);
        expect(server.boundPort, isNot(0));
      } finally {
        await server.close(force: true);
      }
    });

    test(
      'run-scoped SSE flushes its terminal event and closes the response',
      () async {
        for (final terminal in <HarnessEventType>[
          HarnessEventType.runCompleted,
          HarnessEventType.runFailed,
          HarnessEventType.runCancelled,
          HarnessEventType.runPaused,
        ]) {
          final server = HarnessHttpServer(
            engine: _StubEngine(
              events: [
                HarnessEvent(
                  eventId: 'terminal-event',
                  threadId: 'thread-1',
                  runId: 'run-1',
                  sequence: 1,
                  timestamp: DateTime.utc(2026, 10, 26),
                  type: terminal,
                  lifecycle: EventLifecycle.completed,
                  payload: const {},
                ),
              ],
            ),
            port: 0,
          );
          try {
            await server.start();
            final response = await _request(
              server,
              '/v1/threads/thread-1/events?runId=run-1',
            ).timeout(const Duration(seconds: 2));
            expect(response.statusCode, HttpStatus.ok);
            expect(response.body, contains('event: ${terminal.wireName}\n'));
            expect(response.body, endsWith('\n\n'));
          } finally {
            await server.close(force: true);
          }
        }
      },
    );

    test('serves root index, assets, SPA routes, and HEAD requests', () async {
      final server = HarnessHttpServer(
        engine: _StubEngine(),
        port: 0,
        staticRoot: root.path,
      );
      try {
        await server.start();

        final index = await _request(server, '/');
        expect(index.statusCode, HttpStatus.ok);
        expect(index.body, contains('<title>Harness</title>'));
        expect(index.contentType, startsWith('text/html'));
        expect(index.headers['cache-control'], contains('no-cache'));

        final js = await _request(server, '/assets/app-12345678.js');
        expect(js.statusCode, HttpStatus.ok);
        expect(js.contentType, startsWith('application/javascript'));
        expect(js.headers['cache-control'], contains('31536000'));

        for (final asset in <String>[
          '/assets/style.css',
          '/assets/icon.svg',
          '/assets/font.woff2',
          '/assets/image.png',
        ]) {
          expect((await _request(server, asset)).statusCode, HttpStatus.ok);
        }

        final route = await _request(server, '/sessions/thread-1');
        expect(route.statusCode, HttpStatus.ok);
        expect(route.body, contains('<title>Harness</title>'));

        final routeWithSlash = await _request(server, '/sessions/thread-1/');
        expect(routeWithSlash.statusCode, HttpStatus.ok);
        expect(routeWithSlash.body, contains('<title>Harness</title>'));

        final head = await _request(
          server,
          '/assets/style.css',
          method: 'HEAD',
        );
        expect(head.statusCode, HttpStatus.ok);
        expect(head.body, isEmpty);
        expect(head.headers['content-length'], isNotNull);

        for (final missingResource in <String>[
          '/assets/missing.js',
          '/assets/missing.css',
          '/assets/missing.json',
          '/assets/missing.png',
        ]) {
          expect(
            (await _request(server, missingResource)).statusCode,
            HttpStatus.notFound,
          );
        }

        final api = await _request(server, '/v1/not-an-endpoint');
        expect(api.statusCode, HttpStatus.notFound);
        expect(api.body, contains('Unknown Harness endpoint'));
      } finally {
        await server.close(force: true);
      }
    });

    test(
      'serves a configured subpath and redirects its missing slash',
      () async {
        final server = HarnessHttpServer(
          engine: _StubEngine(),
          port: 0,
          staticRoot: root.path,
          staticPrefix: '/apps/harness',
        );
        try {
          await server.start();
          final redirect = await _request(server, '/apps/harness');
          expect(redirect.statusCode, HttpStatus.movedPermanently);
          expect(redirect.headers['location'], '/apps/harness/');

          final index = await _request(server, '/apps/harness/');
          expect(index.statusCode, HttpStatus.ok);
          expect(index.body, contains('<title>Harness</title>'));

          final asset = await _request(
            server,
            '/apps/harness/assets/style.css',
          );
          expect(asset.statusCode, HttpStatus.ok);
        } finally {
          await server.close(force: true);
        }
      },
    );

    test('rejects lexical, encoded, absolute, and symlink traversal', () async {
      final outside = await Directory.systemTemp.createTemp(
        'harness-static-outside-',
      );
      try {
        await File('${outside.path}/secret.txt').writeAsString('secret');
        final link = Link('${root.path}/assets/outside');
        await link.create(outside.path);

        final server = HarnessHttpServer(
          engine: _StubEngine(),
          port: 0,
          staticRoot: root.path,
        );
        try {
          await server.start();
          for (final target in <String>[
            '/../secret.txt',
            '/%2e%2e/secret.txt',
            '/%252e%252e/secret.txt',
            '//${outside.path.substring(1)}/secret.txt',
            '/assets/outside/secret.txt',
          ]) {
            expect(
              (await _request(server, target)).statusCode,
              HttpStatus.notFound,
            );
          }
        } finally {
          await server.close(force: true);
        }
      } finally {
        await outside.delete(recursive: true);
      }
    });
  });
}

Future<_HttpResult> _request(
  HarnessHttpServer server,
  String target, {
  String method = 'GET',
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${server.boundPort}$target'),
    );
    request.followRedirects = false;
    final response = await request.close();
    final bytes = await response.fold<List<int>>(
      <int>[],
      (buffer, chunk) => buffer..addAll(chunk),
    );
    return _HttpResult(
      statusCode: response.statusCode,
      body: utf8.decode(bytes),
      contentType: response.headers.contentType?.toString() ?? '',
      headers: <String, String>{
        for (final name in <String>[
          'cache-control',
          'content-length',
          'location',
        ])
          if (response.headers.value(name) != null)
            name: response.headers.value(name)!,
      },
    );
  } finally {
    client.close(force: true);
  }
}

final class _HttpResult {
  final int statusCode;
  final String body;
  final String contentType;
  final Map<String, String> headers;

  const _HttpResult({
    required this.statusCode,
    required this.body,
    required this.contentType,
    required this.headers,
  });
}

final class _StubEngine implements HarnessEngine {
  final List<HarnessEvent> events;

  _StubEngine({this.events = const []});

  @override
  Future<HarnessRunHandle> start(HarnessRequest request) async {
    throw UnimplementedError();
  }

  @override
  Future<CommandReceipt> submit(HarnessCommand command) async {
    throw UnimplementedError();
  }

  @override
  Stream<HarnessEvent> subscribe(String threadId, {int afterSequence = 0}) {
    if (events.isEmpty) return const Stream<HarnessEvent>.empty();
    final controller = StreamController<HarnessEvent>();
    controller.onListen = () {
      for (final event in events) {
        controller.add(event);
      }
      // The engine stream deliberately stays open after its terminal event.
    };
    return controller.stream;
  }
}

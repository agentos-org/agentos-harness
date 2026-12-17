import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  test(
    'stock relays reuse a credential and evict only after its last turn',
    () async {
      final binary = File('vendor/codex-relay/target/debug/codex-relay');
      if (!binary.existsSync()) {
        markTestSkipped('Build codex-relay first');
        return;
      }
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = <({String path, String? auth, String body})>[];
      upstream.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        requests.add((
          path: request.uri.path,
          auth: request.headers.value('authorization'),
          body: body,
        ));
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'id': 'chat',
            'choices': [
              {
                'index': 0,
                'finish_reason': 'stop',
                'message': {'role': 'assistant', 'content': 'ok'},
              },
            ],
          }),
        );
        await request.response.close();
      });
      final supervisor = CodexRelaySupervisor(
        options: CodexRelayOptions(executable: binary.absolute.path),
        retention: CodexProcessRetention(maxIdle: 0),
      );
      final http = HttpClient();
      addTearDown(() async {
        http.close(force: true);
        await supervisor.close();
        await upstream.close(force: true);
      });
      final root = 'http://127.0.0.1:${upstream.port}';
      final leases = await Future.wait([
        supervisor.acquire(upstreamBaseUrl: '$root/a', apiKey: 'one-key'),
        supervisor.acquire(upstreamBaseUrl: '$root/a', apiKey: 'two-key'),
        supervisor.acquire(upstreamBaseUrl: '$root/a', apiKey: 'one-key'),
      ]);
      addTearDown(() {
        for (final lease in leases) {
          lease.release();
        }
      });
      expect(
        leases.map((l) => Uri.parse(l.baseUrl).authority).toSet(),
        hasLength(2),
      );
      expect(leases[0].baseUrl, leases[2].baseUrl);
      Future<({int status, String body})> send(
        int index,
        String input, [
        String? previous,
      ]) async {
        final request = await http.postUrl(
          Uri.parse('${leases[index].baseUrl}/responses'),
        );
        request.headers.contentType = ContentType.json;
        request.write(
          jsonEncode({
            'input': input,
            'model': 'mock',
            'stream': false,
            if (previous != null) 'previous_response_id': previous,
          }),
        );
        final response = await request.close();
        return (
          status: response.statusCode,
          body: await utf8.decoder.bind(response).join(),
        );
      }

      final first = await Future.wait([
        send(0, 'private-a'),
        send(1, 'private-b'),
      ]);
      expect(first.map((r) => r.status), everyElement(200));
      final posts = requests.where((r) => r.path == '/a/chat/completions');
      expect(
        posts.map((r) => r.auth),
        unorderedEquals(['Bearer one-key', 'Bearer two-key']),
      );
      final id = jsonDecode(first.first.body)['id'] as String;
      leases.first.release();
      expect((await send(2, 'continue', id)).status, 200);
      expect(posts.last.body, contains('private-a'));
      expect(posts.last.body, isNot(contains('private-b')));
      leases[2].release();
      await supervisor.retention.waitForClosing();
      await expectLater(send(2, 'closed'), throwsA(isA<IOException>()));
      expect((await send(1, 'still active')).status, 200);
    },
  );

  test('forwards relay shaping environment to an auto-started child', () {
    final options = CodexRelayOptions.fromEnvironment(
      environment: const <String, String>{
        'CODEX_RELAY_MODEL_MAP': 'DSv4F:联通DSv4F',
        'CODEX_RELAY_DISABLE_QUIRKS': 'missing_done',
      },
    );

    expect(
      options.environment,
      containsPair('CODEX_RELAY_MODEL_MAP', 'DSv4F:联通DSv4F'),
    );
    expect(
      options.environment,
      containsPair('CODEX_RELAY_DISABLE_QUIRKS', 'missing_done'),
    );
  });

  test(
    'Codex relay supervisor starts and reuses runtime relay processes',
    () async {
      final supervisor = CodexRelaySupervisor(
        options: CodexRelayOptions(
          executable: Platform.resolvedExecutable,
          arguments: [
            path.join(
              Directory.current.path,
              'test',
              'fixtures',
              'fake_codex_relay.dart',
            ),
          ],
          startupTimeout: const Duration(seconds: 5),
        ),
      );

      try {
        final first = await supervisor.resolveResponsesBaseUrl(
          upstreamBaseUrl: 'http://chat-a.test/v1',
          apiKey: 'key-a',
        );
        final reused = await supervisor.resolveResponsesBaseUrl(
          upstreamBaseUrl: 'http://chat-a.test/v1',
          apiKey: 'key-a',
        );
        final isolated = await supervisor.resolveResponsesBaseUrl(
          upstreamBaseUrl: 'http://chat-b.test/v1',
          apiKey: 'key-b',
        );

        expect(Uri.parse(first).path, '/v1');
        expect(reused, first);
        expect(isolated, isNot(first));
      } finally {
        await supervisor.close();
      }
    },
  );

  test(
    'an idle relay releases its fixed port and a new generation can reuse it',
    () async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      final supervisor = CodexRelaySupervisor(
        options: CodexRelayOptions(
          executable: Platform.resolvedExecutable,
          arguments: ['test/fixtures/fake_codex_relay.dart'],
          port: port,
        ),
        retention: CodexProcessRetention(
          idleTimeout: const Duration(milliseconds: 50),
        ),
      );
      addTearDown(supervisor.close);
      Future<CodexRelayLease> acquire() =>
          supervisor.acquire(upstreamBaseUrl: 'http://example.invalid/v1');
      final first = await acquire();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final second = await acquire();
      expect(second.generation, same(first.generation));
      first.release();
      second.release();
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (true) {
        try {
          final connection = await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
          );
          connection.destroy();
        } on SocketException {
          break;
        }
        expect(
          DateTime.now().isBefore(deadline),
          isTrue,
          reason: 'Idle relay is still listening',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await supervisor.retention.waitForClosing();
      final next = await acquire();
      expect(next.baseUrl, first.baseUrl);
      expect(next.generation, isNot(same(first.generation)));
      next.release();
    },
  );

  test('an external relay URL does not start a child process', () async {
    final supervisor = CodexRelaySupervisor(
      options: CodexRelayOptions(
        executable: '/does/not/exist',
        baseUrl: 'http://relay.test/v1/',
      ),
    );
    try {
      expect(
        await supervisor.resolveResponsesBaseUrl(
          upstreamBaseUrl: 'http://chat.test/v1',
        ),
        'http://relay.test/v1',
      );
    } finally {
      await supervisor.close();
    }
  });

  test(
    'the vendored relay binary starts through the runtime supervisor',
    () async {
      final executable = path.join(
        Directory.current.path,
        'vendor',
        'codex-relay',
        'target',
        'debug',
        'codex-relay',
      );
      if (!File(executable).existsSync()) {
        markTestSkipped(
          'build vendor/codex-relay before running this smoke test',
        );
        return;
      }
      final supervisor = CodexRelaySupervisor(
        options: CodexRelayOptions(
          executable: executable,
          startupTimeout: const Duration(seconds: 5),
        ),
      );
      try {
        final responsesBaseUrl = await supervisor.resolveResponsesBaseUrl(
          upstreamBaseUrl: 'http://127.0.0.1:1/v1',
        );
        expect(Uri.parse(responsesBaseUrl).path, '/v1');
      } finally {
        await supervisor.close();
      }
    },
  );

  test(
    'the vendored relay translates a Responses request to Chat Completions',
    () async {
      final relayExecutable = path.join(
        Directory.current.path,
        'vendor',
        'codex-relay',
        'target',
        'debug',
        'codex-relay',
      );
      if (!File(relayExecutable).existsSync()) {
        markTestSkipped(
          'build vendor/codex-relay before running this smoke test',
        );
        return;
      }

      var sawChatRequest = false;
      String? forwardedModel;
      final upstream = await HttpServer.bind('127.0.0.1', 0);
      final upstreamSubscription = upstream.listen((request) async {
        if (request.method == 'GET' && request.uri.path == '/v1/models') {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(<String, Object?>{
                'data': [
                  <String, Object?>{'id': 'mock-model'},
                ],
              }),
            );
          await request.response.close();
          return;
        }
        if (request.method == 'POST' &&
            request.uri.path == '/v1/chat/completions') {
          final body = await utf8.decoder.bind(request).join();
          final decoded = jsonDecode(body) as Map<String, Object?>;
          sawChatRequest = true;
          forwardedModel = decoded['model'] as String?;
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(<String, Object?>{
                'id': 'chatcmpl-test',
                'object': 'chat.completion',
                'choices': [
                  <String, Object?>{
                    'index': 0,
                    'message': <String, Object?>{
                      'role': 'assistant',
                      'content': 'relay-ok',
                    },
                    'finish_reason': 'stop',
                  },
                ],
                'usage': <String, Object?>{
                  'prompt_tokens': 1,
                  'completion_tokens': 1,
                  'total_tokens': 2,
                },
              }),
            );
          await request.response.close();
          return;
        }
        request.response
          ..statusCode = HttpStatus.notFound
          ..write('not found');
        await request.response.close();
      });

      final supervisor = CodexRelaySupervisor(
        options: CodexRelayOptions(
          executable: relayExecutable,
          startupTimeout: const Duration(seconds: 5),
        ),
      );
      final client = HttpClient();
      try {
        final relayBaseUrl = await supervisor.resolveResponsesBaseUrl(
          upstreamBaseUrl: 'http://127.0.0.1:${upstream.port}/v1',
        );
        final request = await client.postUrl(
          Uri.parse('$relayBaseUrl/responses'),
        );
        request.headers.contentType = ContentType.json;
        request.add(
          utf8.encode(
            jsonEncode(<String, Object?>{
              'model': 'mock-model',
              'input': 'hello',
              'stream': false,
            }),
          ),
        );
        final response = await request.close();
        final body = jsonDecode(
          await utf8.decoder.bind(response).join(),
        ) as Map<String, Object?>;

        expect(response.statusCode, HttpStatus.ok);
        expect(sawChatRequest, isTrue);
        expect(forwardedModel, 'mock-model');
        expect(body['output'], isA<List>());
        expect(jsonEncode(body['output']), contains('relay-ok'));
      } finally {
        client.close(force: true);
        await supervisor.close();
        await upstreamSubscription.cancel();
        await upstream.close(force: true);
      }
    },
  );
}

import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  final binary = File(
    'vendor/codex/codex-rs/target/release/codex-app-server${Platform.isWindows ? '.exe' : ''}',
  ).absolute;
  final relay = File(
    'vendor/codex-relay/target/debug/codex-relay${Platform.isWindows ? '.exe' : ''}',
  ).absolute;
  test(
    'native Codex shares Chat relay credentials per request, including token rotation',
    () async {
      final home = await Directory.systemTemp.createTemp('codex-chat-');
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final calls = <String, List<String>>{};
      var active = 0;
      var peak = 0;
      upstream.listen((request) async {
        if (request.method == 'GET') {
          request.response.headers.contentType = ContentType.json;
          request.response.write('{"data":[]}');
          await request.response.close();
          return;
        }
        final auth = request.headers.value(HttpHeaders.authorizationHeader)!;
        final body = await utf8.decoder.bind(request).join();
        calls.putIfAbsent(auth, () => []).add(body);
        active++;
        if (peak < active) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 400));
        final response = request.response
          ..headers.contentType = ContentType('text', 'event-stream');
        void chunk(Map<String, Object?> delta, [String? finish]) {
          response.write(
            'data: ${jsonEncode({
              'id': 'chatcmpl-test',
              'object': 'chat.completion.chunk',
              'model': 'chat-test',
              'choices': [
                {'index': 0, 'delta': delta, 'finish_reason': finish},
              ],
            })}\n\n',
          );
        }

        chunk({'role': 'assistant', 'content': 'chat-ok'});
        chunk({}, 'stop');
        response.write('data: [DONE]\n\n');
        await response.close();
        active--;
      });
      final executor = CodexModelExecutor(
        options: CodexAppServerOptions(
          executable: binary.path,
          environment: {'CODEX_HOME': home.path},
          requestTimeout: const Duration(seconds: 8),
        ),
        relayOptions: CodexRelayOptions(executable: relay.path),
        shareModelKitChat: true,
        processRetention: CodexProcessRetention(maxIdle: 0),
        sessionStore: JsonFileProviderSessionStore(home.path),
        ephemeralThreads: false,
      );
      addTearDown(() async {
        await executor.close();
        await upstream.close(force: true);
        await home.delete(recursive: true);
      });
      Future<String> chat(
        String user,
        List<AgentMessage> messages, {
        String? key,
      }) async {
        final result = await executor
            .complete(
              ModelRequest(
                threadId: user,
                messages: messages,
                llmConfig: LLMConfig(
                  provider: 'agentos',
                  model: 'chat-test',
                  apiKey: key ?? user,
                  baseUrl: 'http://127.0.0.1:${upstream.port}/v1',
                  providerOptions: {
                    'modelKitEndpointProtocol': '/v1/chat/completions',
                    'codexCwd': home.path,
                  },
                ),
              ),
              events: (_) async {},
            )
            .timeout(const Duration(seconds: 20));
        return result.message!.content;
      }

      final a = AgentMessage(
        role: AgentMessageRole.user,
        content: 'private question A',
      );
      final b = AgentMessage(
        role: AgentMessageRole.user,
        content: 'private question B',
      );
      expect(
        await Future.wait([
          chat('alice', [a]),
          chat('bob', [b]),
        ]),
        everyElement('chat-ok'),
      );
      expect(peak, 2);
      await chat('alice', [
        a,
        AgentMessage(role: AgentMessageRole.assistant, content: 'chat-ok'),
        AgentMessage(
          role: AgentMessageRole.user,
          content: 'follow up after relay exit',
        ),
      ]);
      await chat('alice', [
        a,
        AgentMessage(role: AgentMessageRole.assistant, content: 'chat-ok'),
        AgentMessage(
          role: AgentMessageRole.user,
          content: 'rotated credential',
        ),
      ], key: 'new-alice');
      expect(calls['Bearer new-alice']!.single, contains('rotated credential'));
      expect(calls['Bearer bob']!.single, contains('private question B'));
      expect(
        calls['Bearer bob']!.single,
        isNot(contains('private question A')),
      );
      expect(calls['Bearer alice'], hasLength(2));
      expect(calls['Bearer alice']!.last, contains('private question A'));
      expect(
        calls['Bearer alice']!.last,
        contains('follow up after relay exit'),
      );
      expect(
        calls['Bearer alice']!.join(),
        isNot(contains('private question B')),
      );
    },
    skip: binary.existsSync() && relay.existsSync()
        ? false
        : 'Build native Codex and relay to run this integration test.',
  );
  test(
    'native Codex uses one authenticated HTTP Responses request without a relay',
    () async {
      final home = await Directory.systemTemp.createTemp('harness-responses-');
      final personalConfig = File(
        path.join(home.path, '.codex', 'config.toml'),
      );
      const personalSettings = 'model = "personal-default"\n';
      await personalConfig.create(recursive: true);
      await personalConfig.writeAsString(personalSettings);
      final harnessHome = Directory(
        path.join(home.path, '.agentos-harness-codex'),
      );
      final options = CodexAppServerOptions.fromEnvironment(
        environment: {
          'HOME': home.path,
          'USERPROFILE': home.path,
          'CODEX_HOME': personalConfig.parent.path,
          'CODEX_APP_SERVER_BIN': binary.path,
        },
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final paths = <String>[];
      Map<String, dynamic>? payload;
      final authorizations = <String?>[];
      server.listen((request) async {
        paths.add('${request.method} ${request.uri.path}');
        if (request.method != 'POST') {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        payload = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        authorizations.add(
          request.headers.value(HttpHeaders.authorizationHeader),
        );
        final response = request.response
          ..headers.contentType = ContentType('text', 'event-stream');
        void event(String type, Map<String, Object?> data) {
          response.write(
            'event: $type\ndata: ${jsonEncode({'type': type, ...data})}\n\n',
          );
        }

        final message = {
          'id': 'msg_1',
          'type': 'message',
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': 'hello', 'annotations': []},
          ],
        };
        final result = {'id': 'resp_1', 'object': 'response'};
        event('response.created', {
          'response': {...result, 'status': 'in_progress', 'output': []},
        });
        event('response.output_item.added', {
          'output_index': 0,
          'item': {...message, 'content': []},
        });
        event('response.output_text.delta', {
          'item_id': 'msg_1',
          'output_index': 0,
          'content_index': 0,
          'delta': 'hello',
        });
        event('response.output_item.done', {
          'output_index': 0,
          'item': message,
        });
        event('response.completed', {
          'response': {
            ...result,
            'status': 'completed',
            'output': [message],
          },
        });
        await response.close();
      });
      final executor = CodexModelExecutor(
        options: options,
        relayOptions: CodexRelayOptions(
          executable: '${home.path}/absent-relay',
        ),
      );
      try {
        final result = await executor
            .complete(
              ModelRequest(
                threadId: 'native-test',
                messages: [
                  AgentMessage(
                    role: AgentMessageRole.user,
                    content: 'Describe this image',
                    contentParts: [
                      ImageContentPart(
                        source: MediaReference.base64(
                          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC',
                          mimeType: 'image/png',
                        ),
                        detail: 'auto',
                      ),
                    ],
                  ),
                ],
                modelCapabilities: ModelCapabilities.fromJson({
                  'inputModalities': ['text', 'image'],
                  'contextWindowSize': 8192,
                }),
                llmConfig: LLMConfig(
                  provider: 'agentos',
                  baseUrl: 'http://127.0.0.1:${server.port}/modelkit/chat/v1',
                  model: 'registered-id',
                  apiKey: 'test-token',
                  providerOptions: {
                    'modelKitEndpointProtocol': '/v1/responses',
                    'codexCwd': home.path,
                  },
                ),
              ),
              events: (_) async {},
            )
            .timeout(const Duration(seconds: 25));
        expect(paths, ['POST /modelkit/chat/v1/responses']);
        expect(authorizations, ['Bearer test-token']);
        expect(payload?['model'], 'registered-id');
        expect(payload?['stream'], true);
        final images = (payload!['input'] as List)
            .where((item) => item['role'] == 'user')
            .expand((item) => item['content'] as List)
            .where((part) => part['type'] == 'input_image');
        expect(images.single['image_url'], startsWith('data:image/'));
        expect(result.message?.content, contains('hello'));
        final shared = CodexModelExecutor(
          options: options,
          shareModelKitResponses: true,
        );
        try {
          Future<ModelResponse> prompt(String thread, String token) => shared
              .complete(
                ModelRequest(
                  threadId: thread,
                  messages: [
                    AgentMessage(role: AgentMessageRole.user, content: 'hello'),
                  ],
                  llmConfig: LLMConfig(
                    provider: 'agentos',
                    baseUrl: 'http://127.0.0.1:${server.port}/modelkit/chat/v1',
                    model: 'registered-id',
                    apiKey: token,
                    providerOptions: {
                      'modelKitEndpointProtocol': '/v1/responses',
                      'codexCwd': home.path,
                    },
                  ),
                ),
                events: (_) async {},
              )
              .timeout(const Duration(seconds: 20));
          final replies = await Future.wait([
            prompt('alice', 'alice-key'),
            prompt('bob', 'bob-key'),
          ]);
          expect(
            replies.map((reply) => reply.message?.content),
            everyElement(contains('hello')),
          );
          expect(shared.client.isInitialized, isTrue);
          await prompt('alice', 'alice-refreshed');
          expect(
            authorizations.skip(1),
            unorderedEquals([
              'Bearer alice-key',
              'Bearer bob-key',
              'Bearer alice-refreshed',
            ]),
          );
          expect(
            paths.skip(1),
            everyElement('POST /modelkit/chat/v1/responses'),
          );
        } finally {
          await shared.close();
        }

        expect(await harnessHome.exists(), isTrue);
        expect(await personalConfig.readAsString(), personalSettings);

        final harnessConfig = File(path.join(harnessHome.path, 'config.toml'));
        await harnessConfig.writeAsString('model = "harness-default"\n');
        final client = CodexAppServerClient(options: options);
        try {
          final result = await client.request('config/read', {
            'includeLayers': false,
          }) as Map;
          expect(client.codexHome, await harnessHome.resolveSymbolicLinks());
          expect(result['config']['model'], 'harness-default');
        } finally {
          await client.close();
        }
      } finally {
        await executor.close();
        await server.close(force: true);
        await home.delete(recursive: true);
      }
    },
    skip: binary.existsSync() ? false : 'Build the vendored Codex app-server to run the native integration test.',
  );
}

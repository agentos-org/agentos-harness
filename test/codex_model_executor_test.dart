import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  for (final persistent in [false, true]) {
    test('Codex preserves images across engine switches and follow-ups '
        '(persistent=$persistent)', () async {
      final dir = await Directory.systemTemp.createTemp('codex-images-');
      addTearDown(() => dir.delete(recursive: true));
      final executor = CodexModelExecutor(
        options: CodexAppServerOptions(
          executable: Platform.resolvedExecutable,
          arguments: [
            path.absolute('test/fixtures/fake_codex_app_server.dart'),
          ],
        ),
        ephemeralThreads: !persistent,
        sessionStore: persistent
            ? JsonFileProviderSessionStore(dir.path)
            : null,
      );
      addTearDown(executor.close);
      final config = LLMConfig(
        model: 'inspect-input',
        baseUrl: 'http://llm.test/v1',
      );
      Future<ModelResponse> run(List<AgentMessage> messages) =>
          executor.complete(
            ModelRequest(
              threadId: 'images',
              messages: messages,
              llmConfig: config,
              modelCapabilities: ModelCapabilities.fromJson({
                'inputModalities': ['text', 'image'],
                'contextWindowSize': 8192,
              }),
            ),
            events: (_) async {},
          );
      Map<String, Object?> text(String value) => {
        'type': 'text',
        'text': value,
        'textElements': [],
      };
      final history = [
        AgentMessage(
          role: AgentMessageRole.user,
          contentParts: [
            const TextContentPart('before'),
            ImageContentPart(
              source: MediaReference.base64('YQ==', mimeType: 'image/png'),
              detail: 'auto',
            ),
            const TextContentPart('after'),
          ],
        ),
        AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'other engine answer',
        ),
        AgentMessage(role: AgentMessageRole.user, content: 'follow-up'),
      ];
      final first = (await run(history)).message!;
      expect(jsonDecode(first.content), [
        text('[user]\nbefore'),
        {
          'type': 'image',
          'url': 'data:image/png;base64,YQ==',
          'detail': 'auto',
        },
        text('after\n\n[assistant]\nother engine answer\n\n[user]\nfollow-up'),
      ]);
      final imageOnly = AgentMessage(
        role: AgentMessageRole.user,
        contentParts: [
          ImageContentPart(
            source: MediaReference.url('data:image/webp;base64,Yg=='),
          ),
        ],
      );
      // Callers may supply only the new message when resuming a native session.
      final second = (await run([imageOnly])).message!;
      expect(jsonDecode(second.content), [
        if (persistent) text('[user]\n'),
        {'type': 'image', 'url': 'data:image/webp;base64,Yg=='},
      ]);
      final third = (await run([
        ...history,
        first,
        imageOnly,
        second,
        AgentMessage(role: AgentMessageRole.user, content: 'next'),
      ])).message!;
      expect(jsonDecode(third.content), [
        text(persistent ? '[user]\nnext' : 'next'),
      ]);
    });
  }

  test(
    'Codex app-server adapter streams a turn and executes dynamic tools',
    () async {
      final client = CodexAppServerClient(
        options: CodexAppServerOptions(
          executable: Platform.resolvedExecutable,
          arguments: [
            path.join(
              Directory.current.path,
              'test',
              'fixtures',
              'fake_codex_app_server.dart',
            ),
          ],
          requestTimeout: const Duration(seconds: 10),
        ),
      );
      final router = _FakeToolRouter();
      final executor = CodexModelExecutor(client: client, toolRouter: router);
      final events = <HarnessEvent>[];
      final echoTool = _echoTool();

      try {
        final response = await executor.complete(
          ModelRequest(
            threadId: 'harness-thread-codex',
            turnId: 'harness-turn-codex',
            runId: 'harness-run-codex',
            idempotencyKey: 'model-call-codex',
            messages: [
              AgentMessage(
                role: AgentMessageRole.user,
                content: 'USE_FAKE_TOOL',
              ),
            ],
            llmConfig: LLMConfig(
              provider: 'codex',
              baseUrl: 'http://llm.test/v1',
              model: 'model-a',
            ),
            toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
            tools: [echoTool],
          ),
          events: (event) async => events.add(event),
        );

        expect(response.message?.content, contains('from-codex'));
        expect(response.toolCalls, hasLength(1));
        expect(response.toolCalls.single.status, 'completed');
        expect(
          events.where((event) => event.type == HarnessEventType.toolStarted),
          hasLength(1),
        );
        expect(
          events.where((event) => event.type == HarnessEventType.toolCompleted),
          hasLength(1),
        );
        expect(
          events.where((event) => event.type == HarnessEventType.agentChunk),
          isNotEmpty,
        );

        final switchedModelResponse = await executor.complete(
          ModelRequest(
            threadId: 'harness-thread-codex',
            turnId: 'harness-turn-codex-2',
            runId: 'harness-run-codex',
            idempotencyKey: 'model-call-codex-2',
            messages: [
              AgentMessage(role: AgentMessageRole.user, content: 'SECOND_TURN'),
            ],
            llmConfig: LLMConfig(
              provider: 'codex',
              baseUrl: 'http://llm.test/v1',
              model: 'model-b',
            ),
            toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
            tools: [echoTool],
          ),
          events: (event) async => events.add(event),
        );
        expect(
          switchedModelResponse.message?.content,
          contains('model=model-b'),
        );
      } finally {
        await executor.close();
        await client.close();
      }
    },
  );

  test(
    'Codex receives changed skill context on reused sessions and new tool sets',
    () async {
      final client = CodexAppServerClient(
        options: CodexAppServerOptions(
          executable: Platform.resolvedExecutable,
          arguments: [
            path.join(
              Directory.current.path,
              'test/fixtures/fake_codex_app_server.dart',
            ),
          ],
        ),
      );
      final executor = CodexModelExecutor(client: client);
      final providerThreads = <Object?>{};
      try {
        for (var index = 0; index < 3; index++) {
          final response = await executor.complete(
            ModelRequest(
              threadId: 'skills',
              runId: 'run',
              messages: [
                AgentMessage(
                  role: AgentMessageRole.system,
                  content: 'ACTIVE_SKILL_$index',
                  metadata: {'source': 'skill'},
                ),
                AgentMessage(
                  role: AgentMessageRole.user,
                  content: 'RECORD_PROMPT',
                ),
              ],
              llmConfig: LLMConfig(
                model: 'test',
                baseUrl: 'http://llm.test/v1',
              ),
              tools: index == 2 ? [_echoTool()] : [],
            ),
            events: (_) async {},
          );
          expect(response.message!.content, contains('ACTIVE_SKILL_$index'));
          providerThreads.add(response.message!.metadata['codexThreadId']);
        }
        expect(providerThreads, hasLength(3));
      } finally {
        await executor.close();
        await client.close();
      }
    },
  );

  test('Codex dynamic tool calls honor the Harness approval policy', () async {
    final client = CodexAppServerClient(
      options: CodexAppServerOptions(
        executable: Platform.resolvedExecutable,
        arguments: [
          path.join(
            Directory.current.path,
            'test',
            'fixtures',
            'fake_codex_app_server.dart',
          ),
        ],
        requestTimeout: const Duration(seconds: 10),
      ),
    );
    final router = _FakeToolRouter();
    final executor = CodexModelExecutor(client: client, toolRouter: router);
    final events = <HarnessEvent>[];

    try {
      final response = await executor.complete(
        ModelRequest(
          threadId: 'harness-thread-codex-approval',
          turnId: 'harness-turn-codex-approval',
          runId: 'harness-run-codex-approval',
          idempotencyKey: 'model-call-codex-approval',
          messages: [
            AgentMessage(role: AgentMessageRole.user, content: 'USE_FAKE_TOOL'),
          ],
          llmConfig: LLMConfig(
            provider: 'codex',
            baseUrl: 'http://llm.test/v1',
            model: 'model-a',
          ),
          tools: [_echoTool(sideEffect: true)],
        ),
        events: (event) async => events.add(event),
      );

      expect(response.message?.content, contains('approval handler'));
      expect(router.calls, 0);
      expect(response.toolCalls, hasLength(1));
      expect(response.toolCalls.single.status, 'blocked');
      expect(
        events.where(
          (event) => event.type == HarnessEventType.approvalRequired,
        ),
        hasLength(1),
      );
      expect(
        events.where(
          (event) => event.type == HarnessEventType.approvalResolved,
        ),
        hasLength(1),
      );
      expect(
        events.where((event) => event.type == HarnessEventType.toolFailed),
        hasLength(1),
      );
    } finally {
      await executor.close();
      await client.close();
    }
  });

  test(
    'Codex routes Responses directly and starts the relay only for Chat',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'agentos-codex-relay-test-',
      );
      final capturedKey = File(path.join(tempDir.path, 'relay-api-key.txt'));
      final client = CodexAppServerClient(
        options: CodexAppServerOptions(
          executable: Platform.resolvedExecutable,
          arguments: [
            path.join(
              Directory.current.path,
              'test',
              'fixtures',
              'fake_codex_app_server.dart',
            ),
          ],
          requestTimeout: const Duration(seconds: 10),
        ),
      );
      final relay = CodexRelaySupervisor(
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
          environment: <String, String>{
            'CODEX_RELAY_TEST_CAPTURE': capturedKey.path,
          },
          startupTimeout: const Duration(seconds: 5),
        ),
      );
      final executor = CodexModelExecutor(
        client: client,
        relaySupervisor: relay,
      );

      try {
        Future<ModelResponse> run(String protocol, String key) =>
            executor.complete(
              ModelRequest(
                threadId: 'harness-thread-codex-agentos-auth',
                messages: [
                  AgentMessage(
                    role: AgentMessageRole.user,
                    content: 'RECORD_BASE_URL',
                  ),
                ],
                llmConfig: LLMConfig(
                  provider: 'agentos',
                  baseUrl: 'http://agentos.test/modelkit/chat/v1',
                  apiKey: key,
                  model: 'agentos-model',
                  providerOptions: {'modelKitEndpointProtocol': protocol},
                ),
              ),
              events: (_) async {},
            );

        final native = await run('/v1/responses', 'bundle-a');
        expect(
          native.message?.content,
          contains(
            'base=http://agentos.test/modelkit/chat/v1;compression=false',
          ),
        );
        expect(await capturedKey.exists(), isFalse);

        final chat = await run('/v1/chat/completions', 'bundle-a');
        expect(
          chat.message?.content,
          isNot(contains('base=http://agentos.test')),
        );
        expect(await capturedKey.readAsString(), 'bundle-a');

        final rotated = await run('/v1/responses', 'bundle-b');
        expect(
          rotated.message?.content,
          contains('base=http://agentos.test/modelkit/chat/v1'),
        );
        expect(await capturedKey.readAsString(), 'bundle-a');
      } finally {
        await executor.close();
        await relay.close();
        await client.close();
        await tempDir.delete(recursive: true);
      }
    },
  );

  test(
    'Codex configures the relay as an uncompressed HTTP Responses provider',
    () async {
      final client = CodexAppServerClient(
        options: CodexAppServerOptions(
          executable: Platform.resolvedExecutable,
          arguments: [
            path.join(
              Directory.current.path,
              'test',
              'fixtures',
              'fake_codex_app_server.dart',
            ),
          ],
          requestTimeout: const Duration(seconds: 10),
        ),
      );
      final relay = CodexRelaySupervisor(
        options: CodexRelayOptions(
          executable: '/does/not/exist',
          baseUrl: 'http://relay.test/v1/',
        ),
      );
      final executor = CodexModelExecutor(
        client: client,
        relaySupervisor: relay,
      );

      try {
        final response = await executor.complete(
          ModelRequest(
            threadId: 'harness-thread-codex-relay',
            turnId: 'harness-turn-codex-relay',
            runId: 'harness-run-codex-relay',
            messages: [
              AgentMessage(
                role: AgentMessageRole.user,
                content: 'RECORD_HTTP_PROVIDER',
              ),
            ],
            llmConfig: LLMConfig(
              provider: 'agentos',
              baseUrl: 'http://agentos.test/modelkit/chat/v1',
              apiKey: 'agentos-key',
              model: 'agentos-model',
              providerOptions: <String, Object?>{
                'codexConfig': <String, Object?>{
                  'features.enable_request_compression': true,
                },
              },
            ),
          ),
          events: (_) async {},
        );

        expect(
          response.message?.content,
          'base=http://relay.test/v1;wire=responses;websockets=false;compression=false',
        );
      } finally {
        await executor.close();
        await relay.close();
        await client.close();
      }
    },
  );

  test('Codex app-server honors explicit binary, timeout and session home', () {
    final options = CodexAppServerOptions.fromEnvironment(
      environment: const <String, String>{
        'CODEX_APP_SERVER_BIN': '/custom/codex-app-server',
        'CODEX_APP_SERVER_TIMEOUT_MS': '1500',
      },
      environmentOverrides: const <String, String>{'CODEX_HOME': '/tmp/codex'},
    );

    expect(options.executable, '/custom/codex-app-server');
    expect(options.requestTimeout, const Duration(milliseconds: 1500));
    expect(options.environment['CODEX_HOME'], '/tmp/codex');
    expect(options.createCodexHome, isFalse);
  });

  test('Harness Codex home is independent of an inherited CODEX_HOME', () {
    final userDirectory = Directory.systemTemp.path;
    final options = CodexAppServerOptions.fromEnvironment(
      environment: {
        'HOME': userDirectory,
        'USERPROFILE': userDirectory,
        'CODEX_HOME': path.join(userDirectory, '.codex'),
      },
    );
    expect(
      options.environment['CODEX_HOME'],
      path.join(userDirectory, '.agentos-harness-codex'),
    );
    expect(options.createCodexHome, isTrue);
  });

  test('HARNESS_CODEX_HOME overrides the dedicated default', () {
    final configured = path.join(Directory.systemTemp.path, 'harness-codex');
    final options = CodexAppServerOptions.fromEnvironment(
      environment: {
        'CODEX_HOME': path.join(Directory.systemTemp.path, '.codex'),
        'HARNESS_CODEX_HOME': configured,
      },
    );
    expect(options.environment['CODEX_HOME'], configured);
    expect(options.createCodexHome, isTrue);
  });
}

ToolDefinition _echoTool({bool sideEffect = false}) => ToolDefinition(
  toolId: 'echo-tool',
  functionName: 'echo',
  description: 'Echo a value',
  sideEffect: sideEffect,
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'value': <String, Object?>{'type': 'string'},
    },
    'required': ['value'],
  },
);

final class _FakeToolRouter implements ToolRouter {
  int calls = 0;

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) async {
    calls++;
    return ToolReturn(
      id: functionCall.id,
      result: <String, dynamic>{
        'toolId': route.toolId,
        'value': functionCall.arguments['value'],
      },
    );
  }
}

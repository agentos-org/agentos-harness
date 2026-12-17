import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  final sharedTestBin = Platform.environment['HARNESS_TEST_DSH_BIN'];
  test(
    'shared ACP registers a new model during an active turn and isolates token refresh',
    () async {
      final home = await Directory.systemTemp.createTemp('dsh-shared-test-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var active = 0;
      var peak = 0;
      final tokens = <String?>[];
      final models = <Object?>[];
      final aliceStreaming = Completer<void>();
      final finishAlice = Completer<void>();
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(request.uri.path, '/modelkit/chat/v1/chat/completions');
        expect(body, isNot(contains('prompt_cache_key')));
        expect(body, isNot(contains('prompt_cache_retention')));
        final token = request.headers.value(HttpHeaders.authorizationHeader);
        tokens.add(token);
        models.add(body['model']);
        active++;
        if (peak < active) peak = active;
        final response = request.response
          ..bufferOutput = false
          ..headers.contentType = ContentType('text', 'event-stream');
        void writeChunk(Map<String, Object?> delta, String? reason) {
          response.write(
            'data: ${jsonEncode({
              'id': 'chatcmpl-test',
              'object': 'chat.completion.chunk',
              'model': body['model'],
              'choices': [
                {'index': 0, 'delta': delta, 'finish_reason': reason},
              ],
            })}\n\n',
          );
        }

        writeChunk({'role': 'assistant', 'content': 'reply '}, null);
        if (token == 'Bearer alice-old') {
          await response.flush();
          aliceStreaming.complete();
          await finishAlice.future;
        }
        writeChunk({'content': '$token'}, null);
        writeChunk({}, 'stop');
        response.write('data: [DONE]\n\n');
        await response.close();
        active--;
      });
      final pidLog = File(path.join(home.path, 'pids.txt'));
      final entryPoint = File(path.join(home.path, 'acp.mjs'));
      await entryPoint.writeAsString(
        'import { appendFileSync } from "node:fs";\n'
        'appendFileSync(${jsonEncode(pidLog.path)}, String(process.pid) + "\\n");\n',
      );
      final executor = DeepSeekModelExecutor(
        options: DeepSeekAcpOptions(
          executable: Platform.environment['HARNESS_TEST_NODE'] ?? 'node',
          arguments: [
            '--import',
            entryPoint.uri.toString(),
            sharedTestBin!,
            '--profile',
            'acp',
          ],
          environment: {'HOME': home.path, 'DSH_TELEMETRY': '0'},
          workingDirectory: home.path,
          homeDirectory: home.path,
        ),
        sessionStore: JsonFileProviderSessionStore(home.path),
        shareModelKit: true,
      );
      addTearDown(() async {
        if (!finishAlice.isCompleted) finishAlice.complete();
        await executor.close();
        await server.close(force: true);
        await home.delete(recursive: true);
      });
      Future<ModelResponse> send(String thread, String token, String model) =>
          executor.complete(
            ModelRequest(
              threadId: thread,
              messages: [
                AgentMessage(
                  role: AgentMessageRole.user,
                  content: 'Reply once',
                ),
              ],
              llmConfig: LLMConfig(
                provider: 'agentos',
                model: model,
                baseUrl: 'http://127.0.0.1:${server.port}/modelkit/chat/v1',
                apiKey: token,
              ),
            ),
            events: (_) async {},
          );
      final alice = send('alice', 'alice-old', 'first-model');
      var aliceFinished = false;
      unawaited(
        alice.then<void>(
          (_) => aliceFinished = true,
          onError: (Object _, StackTrace _) => aliceFinished = true,
        ),
      );
      try {
        await aliceStreaming.future.timeout(const Duration(seconds: 10));
        final bob = await send(
          'bob',
          'bob-same',
          'second-model',
        ).timeout(const Duration(seconds: 10));
        expect(bob.message?.content, 'reply Bearer bob-same');
        expect(aliceFinished, isFalse);
        expect(peak, 2);
      } finally {
        finishAlice.complete();
      }
      expect((await alice).message?.content, 'reply Bearer alice-old');
      final processes = await pidLog.readAsLines();
      expect(processes, hasLength(1));
      final second = await Future.wait([
        send('alice', 'alice-new', 'first-model'),
        send('bob', 'bob-same', 'second-model'),
      ]);
      expect(second[0].message?.content, 'reply Bearer alice-new');
      expect(second[1].message?.content, 'reply Bearer bob-same');
      expect(
        tokens,
        unorderedEquals([
          'Bearer alice-old',
          'Bearer alice-new',
          'Bearer bob-same',
          'Bearer bob-same',
        ]),
      );
      expect(
        models,
        unorderedEquals([
          'first-model',
          'first-model',
          'second-model',
          'second-model',
        ]),
      );
      expect(await pidLog.readAsLines(), processes);
    },
    skip: sharedTestBin == null
        ? 'Set HARNESS_TEST_DSH_BIN to the real ACP entry point.'
        : false,
  );

  test('DSH negotiates vision for the selected model and preserves image history on cutover', () async {
    final directory = await Directory.systemTemp.createTemp('dsh-images-');
    addTearDown(() => directory.delete(recursive: true));
    final executor = DeepSeekModelExecutor(
      options: DeepSeekAcpOptions(
        executable: Platform.resolvedExecutable,
        arguments: [path.absolute('test/fixtures/fake_deepseek_acp.dart')],
      ),
      sessionStore: JsonFileProviderSessionStore(directory.path),
    );
    addTearDown(executor.close);
    Future<ModelResponse> run(
      List<AgentMessage> messages, {
      bool vision = true,
      String provider = 'agentos',
    }) => executor.complete(
      ModelRequest(
        threadId: 'images',
        llmConfig: LLMConfig(
          provider: provider,
          model: provider == 'agentos' ? 'inspect-input' : 'test-model',
          baseUrl: 'http://gateway.invalid/v1',
          apiKey: 'test-key',
        ),
        modelCapabilities: ModelCapabilities.fromJson({
          'inputModalities': ['text', if (vision) 'image'],
          'contextWindowSize': 8192,
        }),
        messages: messages,
      ),
      events: (_) async {},
    );
    final photo = AgentMessage(
      role: AgentMessageRole.user,
      contentParts: [
        const TextContentPart('first picture'),
        ImageContentPart(
          source: MediaReference.base64('YQ==', mimeType: 'image/png'),
        ),
        const TextContentPart('second picture'),
        ImageContentPart(
          source: MediaReference.url('data:image/webp;base64,Yg=='),
        ),
      ],
    );
    final question = AgentMessage(
      role: AgentMessageRole.user,
      content: 'follow-up',
    );
    final history = [
      photo,
      AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'other engine answer',
      ),
      question,
    ];
    final answer = (await run(history)).message!;
    expect(jsonDecode(answer.content), [
      {'type': 'text', 'text': '[user]\nfirst picture'},
      {'type': 'image', 'mimeType': 'image/png', 'data': 'YQ=='},
      {'type': 'text', 'text': 'second picture'},
      {'type': 'image', 'mimeType': 'image/webp', 'data': 'Yg=='},
      {
        'type': 'text',
        'text': '[assistant]\nother engine answer\n\n[user]\nfollow-up',
      },
    ]);
    final imageOnly = AgentMessage(
      role: AgentMessageRole.user,
      contentParts: [photo.contentParts.last],
    );
    final next = (await run([...history, answer, imageOnly])).message!;
    expect(jsonDecode(next.content), [
      {'type': 'text', 'text': '[user]\n'},
      {'type': 'image', 'mimeType': 'image/webp', 'data': 'Yg=='},
    ]);
    final textOnly = (await run([
      ...history,
      answer,
      imageOnly,
      next,
      question,
    ], vision: false)).message!;
    final projected = jsonDecode(textOnly.content) as List;
    expect(
      projected.single['text'],
      contains(ModelCapabilityGate.omittedImagePlaceholder),
    );
    expect(projected.single['text'], contains('follow-up'));
    await expectLater(
      run([imageOnly], vision: false),
      throwsA(isA<ModelCapabilityException>()),
    );
    // A custom ACP runtime can decline images even for a vision model.
    expect(
      (await run(history, provider: 'deepseek-official')).message,
      isNotNull,
    );
    await expectLater(
      run([imageOnly], provider: 'deepseek-official'),
      throwsA(isA<ModelProviderCapabilityException>()),
    );
  });

  test(
    'ACP includes every visible delta before reporting an output limit',
    () async {
      final executor = DeepSeekModelExecutor(
        options: DeepSeekAcpOptions(
          executable: Platform.resolvedExecutable,
          arguments: [path.absolute('test/fixtures/fake_deepseek_acp.dart')],
        ),
      );
      addTearDown(executor.close);
      final result = await executor.complete(
        ModelRequest(
          llmConfig: LLMConfig(
            provider: 'deepseek-official',
            model: 'test-model',
            apiKey: 'test-key',
          ),
          messages: [
            AgentMessage(
              role: AgentMessageRole.user,
              content: 'COALESCED_OUTPUT_LIMIT',
            ),
          ],
        ),
        events: (_) async {},
      );
      expect(result.finishReason, ModelFinishReason.length);
      expect(
        result.message?.content,
        [for (var i = 0; i < 12; i++) 'part-$i.'].join(),
      );
    },
  );

  test('DeepSeek ACP adapter streams a turn and executes MCP tools', () async {
    final client = DeepSeekAcpClient(
      options: DeepSeekAcpOptions(
        executable: Platform.resolvedExecutable,
        arguments: [
          path.join(
            Directory.current.path,
            'test',
            'fixtures',
            'fake_deepseek_acp.dart',
          ),
        ],
        environment: const <String, String>{'DEEPSEEK_API_KEY': 'test-key'},
        workingDirectory: Directory.current.path,
        requestTimeout: const Duration(seconds: 10),
        ephemeralHome: false,
      ),
    );
    final executor = DeepSeekModelExecutor(
      client: client,
      toolRouter: _FakeToolRouter(),
    );
    final events = <HarnessEvent>[];

    try {
      final response = await executor.complete(
        ModelRequest(
          threadId: 'harness-thread-deepseek',
          turnId: 'harness-turn-deepseek',
          runId: 'harness-run-deepseek',
          idempotencyKey: 'model-call-deepseek',
          messages: [
            AgentMessage(role: AgentMessageRole.user, content: 'USE_FAKE_TOOL'),
          ],
          llmConfig: LLMConfig(
            provider: 'deepseek-official',
            model: 'test-model',
            apiKey: 'test-key',
          ),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
          tools: [_echoTool()],
        ),
        events: (event) async => events.add(event),
      );

      expect(response.message?.content, contains('from-deepseek'));
      expect(response.toolCalls, hasLength(1));
      expect(response.toolCalls.single.functionName, 'echo');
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
    } finally {
      await executor.close();
      await client.close();
    }
  });

  test(
    'DeepSeek ACP passes the persistent Harness home to the child',
    () async {
      final userDirectory = await Directory.systemTemp.createTemp(
        'harness-dsh-',
      );
      addTearDown(() => userDirectory.delete(recursive: true));
      final expectedHome = path.join(
        userDirectory.path,
        '.agentos-harness-dsh',
      );
      final options = DeepSeekAcpOptions.fromEnvironment(
        environment: {
          'HOME': userDirectory.path,
          'USERPROFILE': userDirectory.path,
          'DEEPSEEK_HARNESS_BIN': Platform.resolvedExecutable,
          'DEEPSEEK_HARNESS_ARGS': jsonEncode([
            path.absolute('test', 'fixtures', 'fake_deepseek_acp.dart'),
          ]),
        },
        environmentOverrides: const <String, String>{'DEEPSEEK_API_KEY': 'key'},
      );

      expect(options.ephemeralHome, isFalse);
      expect(options.homeDirectory, expectedHome);
      expect(options.environment['DEEPSEEK_API_KEY'], 'key');
      final client = DeepSeekAcpClient(options: options);
      addTearDown(client.close);
      expect(await client.request('test/runtime_home'), expectedHome);
    },
  );

  test('DeepSeek ACP honors explicit homes and temporary mode', () {
    final customHome = path.join(Directory.systemTemp.path, 'custom-dsh');
    final overrides = [
      {'DSH_HOME': customHome},
      {'DEEPSEEK_HARNESS_HOME': customHome},
    ];
    for (final environment in overrides) {
      final options = DeepSeekAcpOptions.fromEnvironment(
        environment: environment,
      );
      expect(options.homeDirectory, customHome);
      expect(options.arguments, contains('acp'));
    }
    final temporary = DeepSeekAcpOptions.fromEnvironment(
      environment: {'DEEPSEEK_HARNESS_EPHEMERAL': 'true'},
    );
    expect(temporary.ephemeralHome, isTrue);
    expect(temporary.homeDirectory, isNull);
  });

  test(
    'DeepSeek reuses only idle ACP workers with the same ModelKit binding',
    () async {
      final executor = DeepSeekModelExecutor(
        options: DeepSeekAcpOptions(
          executable: Platform.resolvedExecutable,
          arguments: [path.join('test', 'fixtures', 'fake_deepseek_acp.dart')],
          requestTimeout: const Duration(seconds: 10),
        ),
      );
      addTearDown(executor.close);
      Future<int> run({
        String model = 'modelkit-one',
        String apiKey = 'test-key',
        String endpoint = 'http://gateway.invalid/modelkit/chat/v1',
        bool exitOnClose = false,
      }) async {
        final response = await executor.complete(
          ModelRequest(
            threadId: 'same-thread',
            messages: [
              AgentMessage(
                role: AgentMessageRole.user,
                content: exitOnClose
                    ? 'RECORD_PROCESS EXIT_ON_CLOSE'
                    : 'RECORD_PROCESS',
              ),
            ],
            llmConfig: LLMConfig(
              provider: 'agentos',
              baseUrl: endpoint,
              model: model,
              apiKey: apiKey,
            ),
          ),
          events: (_) async {},
        );
        final parts = response.message!.content.split(';pid=');
        expect(parts.first, 'model=["agentos-modelkit","$model"]');
        return int.parse(parts.last);
      }

      final first = await run();
      expect(await run(), first);
      final rotated = await run(apiKey: 'rotated-test-key');
      expect(rotated, isNot(first));
      expect(
        await run(endpoint: 'http://other-gateway.invalid/v1'),
        isNot(first),
      );
      expect(await run(model: 'modelkit-two'), isNot(first));
      expect(await run(), first);
      await run(model: 'modelkit-three');
      expect(await run(apiKey: 'rotated-test-key'), isNot(rotated));
      final exiting = await run(exitOnClose: true);
      expect(await run(), isNot(exiting));
    },
  );
}

ToolDefinition _echoTool() => ToolDefinition(
  toolId: 'echo-tool',
  functionName: 'echo',
  description: 'Echo a value',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'value': <String, Object?>{'type': 'string'},
    },
    'required': ['value'],
  },
);

final class _FakeToolRouter implements ToolRouter {
  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) async {
    return ToolReturn(
      id: functionCall.id,
      result: <String, dynamic>{
        'toolId': route.toolId,
        'value': functionCall.arguments['value'],
      },
    );
  }
}

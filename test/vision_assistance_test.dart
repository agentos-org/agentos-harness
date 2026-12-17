import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/src/agent/dart_openai_model_executor.dart';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/src/agent/vision_assistance.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as image;
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

final pixels = base64Encode(List<int>.generate(90000, (i) => i % 251));
LLMConfig config({
  String mode = 'auto',
  bool models = true,
  bool vision = false,
  bool allowLocalPaths = true,
  int? visionOutput,
  int visionWindow = 32000,
}) => LLMConfig(
  provider: 'agentos',
  model: 'main',
  contextWindowSize: 64000,
  providerOptions: {
    'modelKitCapabilities': {
      'vision': vision,
      'input': ['text', if (vision) 'image'],
    },
    'visionAssistance': {
      'mode': mode,
      'allowLocalPaths': allowLocalPaths,
      'modelId': 'reader',
      'models': [
        if (models)
          {
            'id': 'reader',
            'contextWindowSize': visionWindow,
            if (visionOutput != null) 'maxOutputTokens': visionOutput,
          },
      ],
    },
  },
);
void main() {
  test(
    'inspection uses its own catalog ceiling, window and run limit',
    () async {
      for (final (cap, limit, expected) in [
        (16000, 24000, 16000),
        (16000, 3000, 3000),
        (1200, 16000, 1200),
        (null, 16000, const RunLimits().maxOutputTokens),
      ]) {
        final model = _Model();
        await _run(
          model,
          config(visionOutput: cap),
          limits: RunLimits(maxOutputTokens: limit),
        );
        final request = model.requests.singleWhere(
          (r) => r.routingBindingKey == 'vision',
        );
        expect(request.llmConfig.maxTokens, expected);
        expect(request.limits.maxOutputTokens, expected);
      }
      final small = _Model();
      await _run(small, config(visionOutput: 16000, visionWindow: 1024));
      final req = small.requests.singleWhere(
        (r) => r.routingBindingKey == 'vision',
      );
      expect(req.llmConfig.maxTokens, inExclusiveRange(0, 1024));
      final noRoom = _Model(unavailable: true);
      final result = await _run(noRoom, config(visionWindow: 128));
      expect(noRoom.auxiliaryCalls, 0);
      expect(result.toolCalls.last.error?.code, 'vision_context_limit');
    },
  );

  for (final (reason, text, calls, code) in [
    ('stop', 'Visible text: Hello', false, null),
    ('length', '', false, 'vision_output_limit'),
    ('stop', '   ', false, 'vision_response_invalid'),
    ('content_filter', 'withheld', false, 'vision_content_filtered'),
    ('tool_calls', 'invalid', true, 'vision_unexpected_tool_call'),
    ('stop', 'invalid', true, 'vision_unexpected_tool_call'),
    ('length', 'invalid', true, 'vision_unexpected_tool_call'),
    ('error', 'invalid', false, 'vision_response_error'),
    ('length', 'Visible text: Hel', false, null),
  ]) {
    test(
      'vision $reason, calls=$calls, code=$code, visible=${text.trim().length}',
      () async {
        final events = <HarnessEvent>[];
        final trace = <HarnessTraceEntry>[];
        final usage = <ModelUsage>[];
        final receipts = InMemoryModelCallReceiptStore();
        var dispatches = 0;
        const private = 'synthetic-private-reasoning';
        const secret = 'synthetic-api-secret';
        final client = MockClient((request) async {
          dispatches++;
          final body = jsonDecode(request.body) as Map;
          expect(body['max_completion_tokens'], 2048);
          expect(body['enable_thinking'], false);
          expect(body['reasoning_effort'], 'none');
          expect(body['tools'], isNull);
          return http.Response(
            jsonEncode({
              'id': 'fixture',
              'created': 1,
              'model': 'reader',
              'choices': [
                {
                  'index': 0,
                  'finish_reason': reason,
                  'message': {
                    'role': 'assistant',
                    'content': text,
                    'reasoning_content': private.padRight(8154, 'x'),
                    if (calls)
                      'tool_calls': [
                        {
                          'id': 'ignored',
                          'type': 'function',
                          'function': {
                            'name': 'ignored',
                            'arguments': 'invalid-tool-secret',
                          },
                        },
                      ],
                  },
                },
              ],
              'usage': {
                'prompt_tokens': 766,
                'completion_tokens': 2048,
                'total_tokens': 2814,
              },
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        });
        final reader = ModelExecutionCoordinator(
          DartOpenAIModelExecutor(
            transport: DartOpenAISdkTransport(httpClient: client),
          ),
          store: receipts,
        );
        final settings = config(visionOutput: 16000)
            .copyWith(baseUrl: 'http://model.invalid/v1', apiKey: secret);
        for (var attempt = 0; attempt < 2; attempt++) {
          final model = _Model(reader: reader, unavailable: true);
          final result = await _run(
            model,
            settings,
            usage: usage,
            events: events,
            trace: trace,
            limits: const RunLimits(maxOutputTokens: 2048),
          );
          expect(result.exitReason, AgentLoopExitReason.completed);
          expect(model.auxiliaryCalls, 1);
          final record = result.toolCalls.last;
          expect(record.error?.code, code);
          expect(record.receiptStatus, code == null ? 'completed' : 'failed');
          final message = model.requests.last.messages.singleWhere(
            (m) => m.toolCallId == 'inspect-1',
          );
          final wire = jsonDecode(message.content) as Map;
          final details = code == null ? wire : wire['details'] as Map;
          expect(
            details['finishReason'],
            reason == 'content_filter'
                ? 'contentFilter'
                : reason == 'tool_calls'
                ? 'toolCall'
                : reason,
          );
          expect(details['truncated'], reason == 'length');
          expect(details['reasoningChars'], 8154);
          expect(details['contentChars'], text.trim().length);
          expect(details['maxOutputTokens'], 2048);
          expect(details['usage']['inputTokens'], 766);
          expect(details['usage']['outputTokens'], 2048);
          if (code == null) {
            expect(wire['observation'], text);
            if (reason == 'length') {
              expect(wire['warning'], contains('Partial'));
            }
          } else {
            expect(wire['code'], code);
            expect(wire['retryable'], false);
            expect(wire, isNot(contains('observation')));
            if (code == 'vision_output_limit') {
              expect(wire['message'], contains('one specific region'));
            }
          }
          if (attempt == 0 && code == 'vision_output_limit') {
            final req = model.requests.singleWhere(
              (r) => r.routingBindingKey == 'vision',
            );
            await expectLater(
              reader.complete(req.copyWith(messages: []), events: (_) async {}),
              throwsA(isA<ModelReceiptReconciliationRequired>()),
            );
          }
        }
        final receipt = (await receipts.listModelReceipts()).single;
        expect(receipt.status, ModelReceiptStatus.completed);
        expect(receipt.idempotencyKey, endsWith(':vision'));
        expect(usage.where((v) => v.outputTokens == 2048), hasLength(1));
        expect(dispatches, 1);
        final logs = jsonEncode([
          for (final event in events) event.payload,
          for (final entry in trace) entry.payload,
          receipt.toJson(),
        ]);
        for (final sentinel in [
          private,
          pixels.substring(0, 80),
          secret,
          'invalid-tool-secret',
        ]) {
          expect(logs.contains(sentinel), isFalse);
        }
      },
    );
  }

  test('denying the inspection never dispatches a vision request', () async {
    final model = _Model(unavailable: true);
    final approvals = <String>[];
    final result = await _run(
      model,
      config(),
      approve: (tool, call) async {
        approvals.add(call.id);
        return tool.toolId != visionToolId;
      },
    );
    expect(approvals, ['capture-1', 'inspect-1']);
    expect(model.auxiliaryCalls, 0);
    expect(result.toolCalls.last.error?.code, 'approval_denied');
    expect(result.toolCalls.last.receiptStatus, 'not_attempted');
  });

  test(
    'vision tool deadline cancels one dispatch and ignores late completion',
    () async {
      final clock = ManualHarnessClock();
      final model = _Model(stall: true, unavailable: true);
      final events = <HarnessEvent>[];
      final receipts = InMemoryModelCallReceiptStore();
      final pending = _run(
        model,
        config(),
        clock: clock,
        events: events,
        receipts: receipts,
        limits: const RunLimits(toolTimeout: Duration(seconds: 1)),
      );
      await model.auxiliaryStarted.future;
      clock.advance(const Duration(seconds: 1));
      final result = await pending.timeout(const Duration(seconds: 3));
      model.lateReply.complete(
        ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content: 'late-answer',
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(result.toolCalls.last.error?.code, 'tool_timeout');
      expect(result.toolCalls.last.error?.retryable, isFalse);
      final receipt = (await receipts.listModelReceipts()).singleWhere(
        (r) => r.model == 'reader',
      );
      expect(receipt.status, ModelReceiptStatus.unknown);
      expect(receipt.response, isNull);
      expect(model.auxiliaryCalls, 1);
      expect(model.cancelledModel, 'reader');
      expect(
        model.requests.last.messages.any(
          (m) => m.content.contains('late-answer'),
        ),
        isFalse,
      );
      expect(
        events.where(
          (e) =>
              e.callId == 'inspect-1' &&
              e.type == HarnessEventType.toolCompleted,
        ),
        isEmpty,
      );
    },
  );

  test(
    'fixed vision overrides capable main and local images obey workspace scope',
    () async {
      final root = Directory.systemTemp.createTempSync('vision-read-');
      addTearDown(() => root.deleteSync(recursive: true));
      final file = File('${root.path}/sample.png');
      file.writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a1XcAAAAASUVORK5CYII=',
        ),
      );
      final vision = VisionAssistance(
        config(mode: 'model', vision: true),
        [],
        null,
      );
      expect(vision.directImages, isFalse);
      expect(vision.inspectionConfig().model, 'reader');
      final workspace = WorkspaceExecutionContext(
        workspaceId: 'test',
        workspaceRevision: 1,
        canonicalRoot: root.resolveSymbolicLinksSync(),
        workingDirectory: root.path,
      );
      final id = await vision.resolveSource(
        {'path': 'sample.png'},
        workspace,
        'file',
      );
      expect(
        vision.imagePart(id).source.value,
        base64Encode(file.readAsBytesSync()),
      );
      expect(vision.imageInfo(id)['mimeType'], 'image/png');
      final restored = VisionAssistance(config(mode: 'model'), [
        AgentMessage(
          role: AgentMessageRole.tool,
          content: '',
          metadata: {
            imageResourcesKey: vision.capture({
              'images': [vision.imageResource(id)],
            }, 'file').resources,
          },
        ),
      ], null);
      expect(
        restored.imagePart(id).source.value,
        vision.imagePart(id).source.value,
      );
      await expectLater(
        vision.resolveSource({'path': file.path}, null, 'no-host'),
        throwsFormatException,
      );
      final cloud = VisionAssistance(
        config(mode: 'model', allowLocalPaths: false),
        [],
        null,
      );
      expect(
        cloud.definition.inputSchema['properties'],
        isNot(contains('path')),
      );
      expect(cloud.instructions, isNot(contains('local image')));
      await expectLater(
        cloud.resolveSource({'path': file.path}, workspace, 'cloud-path'),
        throwsFormatException,
      );
      final captured = cloud.capture({
        'images': [
          {
            'mime_type': 'image/png',
            'data_base64': base64Encode(file.readAsBytesSync()),
          },
        ],
      }, 'tool');
      final cloudImage = captured.resources.single['imageId'] as String;
      expect(
        await cloud.resolveSource({'imageId': cloudImage}, null, 'cloud-image'),
        cloudImage,
      );
      final restricted = WorkspaceExecutionContext(
        workspaceId: 'test',
        workspaceRevision: 1,
        canonicalRoot: '${root.path}/other',
        workingDirectory: root.path,
      );
      await expectLater(
        vision.resolveSource({'path': file.path}, restricted, 'outside'),
        throwsFormatException,
      );
      await expectLater(
        vision.resolveSource(
          {'path': file.path, 'imageId': id},
          workspace,
          'both',
        ),
        throwsFormatException,
      );
    },
  );

  test('large CUA images survive checkpoint JSON outside tool text', () {
    final assistance = VisionAssistance(config(), [], null);
    final original = {
      'images': [
        {'mime_type': 'image/png', 'data_base64': pixels},
      ],
      'structured_content': {
        'screenshot_width': 1400,
        'screenshot_height': 900,
      },
    };
    final captured = assistance.capture(original, 'capture');
    expect(jsonEncode(captured.result).length, lessThan(1000));
    expect(
      captured.result['structured_content'],
      original['structured_content'],
    );
    expect((original['images'] as List).first['data_base64'], pixels);
    final message = AgentMessage(
      role: AgentMessageRole.tool,
      toolCallId: 'capture',
      content: jsonEncode(captured.result),
      metadata: {imageResourcesKey: captured.resources},
    );
    final restored = AgentMessage.fromJson(
      jsonDecode(jsonEncode(message.toJson())) as Map<String, Object?>,
    );
    expect(
      VisionAssistance(config(), [
        restored,
      ], null).imagePart('image:capture:0').source.value,
      pixels,
    );
    expect(
      () => VisionAssistance(config(), [], null).imagePart('image:capture:0'),
      throwsFormatException,
    );
  });
  test('PNG dimensions accompany resource IDs for coordinate interpretation', () {
    const png =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l9sAAAAASUVORK5CYII=';
    final vision = VisionAssistance(config(), [], null);
    final result = vision.capture({
      'images': [
        {'mime_type': 'image/png', 'data_base64': png},
      ],
    }, 'pixel');
    expect(result.result['imageResources'], [
      {
        'imageId': 'image:pixel:0',
        'mimeType': 'image/png',
        'width': 1,
        'height': 1,
      },
    ]);
    expect(vision.imageInfo('image:pixel:0')['width'], 1);
  });

  test('MCP copies deduplicate; unavailable fixed model never falls back', () {
    final block = {'type': 'image', 'mimeType': 'image/png', 'data': pixels};
    final captured = VisionAssistance(config(), [], null).capture({
      'content': [block],
      'structured': block,
    }, 'mcp');
    expect(captured.resources, hasLength(1));
    expect(jsonEncode(captured.result), isNot(contains(pixels)));
    final fixed = config().copyWith(
      providerOptions: {
        'visionAssistance': {
          'mode': 'model',
          'modelId': 'missing',
          'models': [
            {'id': 'reader'},
          ],
        },
      },
    );
    expect(
      () => VisionAssistance(fixed, [], null).inspectionConfig(),
      throwsFormatException,
    );
    expect(VisionAssistance(config(mode: 'off'), [], null).enabled, isFalse);
  });
  for (final direct in [false, true]) {
    test(
      '${direct ? 'vision main receives image' : 'text main delegates image'} without base64 text',
      () async {
        final model = _Model(direct: direct);
        final usage = <ModelUsage>[],
            prepared = <String>[],
            events = <HarnessEvent>[];
        final result = await _run(
          model,
          config(vision: direct),
          usage: usage,
          prepared: prepared,
          events: events,
        );
        expect(
          result.exitReason,
          AgentLoopExitReason.completed,
          reason: result.error?.toJson().toString(),
        );
        expect(result.error, isNull);
        expect(model.auxiliaryCalls, direct ? 0 : 1);
        expect(
          prepared,
          direct ? ['main', 'main'] : ['main', 'main', 'reader', 'main'],
        );
        expect(usage.length, direct ? 2 : 4);
        expect(
          events
              .where((e) => e.type == HarnessEventType.toolCompleted)
              .every((e) => !jsonEncode(e.payload).contains(pixels)),
          isTrue,
        );
        if (!direct) {
          expect(
            events
                .where((e) => e.type == HarnessEventType.toolStarted)
                .any((e) => e.payload['modelId'] == 'reader'),
            isTrue,
          );
        }
      },
    );
  }
  test(
    'SDK sends auxiliary image as image_url, with complete original bytes',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final received = Completer<Map>();
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        received.complete(body);
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'id': 'vision-response',
            'object': 'chat.completion',
            'created': 1,
            'model': 'reader',
            'choices': [
              {
                'index': 0,
                'finish_reason': 'stop',
                'message': {
                  'role': 'assistant',
                  'content': 'Visible text: Hello',
                },
              },
            ],
            'usage': {
              'prompt_tokens': 10,
              'completion_tokens': 5,
              'total_tokens': 15,
            },
          }),
        );
        await request.response.close();
      });
      try {
        final model = _Model(
          reader: DartOpenAIModelExecutor(
            transport: const DartOpenAISdkTransport(),
          ),
        );
        final result = await _run(
          model,
          config().copyWith(
            baseUrl: 'http://127.0.0.1:${server.port}/v1',
            apiKey: 'local-test-key',
          ),
        );
        expect(result.error, isNull);
        final body = await received.future.timeout(const Duration(seconds: 2));
        expect(body['model'], 'reader');
        expect(body['tools'], isNull);
        final parts = (body['messages'] as List).last['content'] as List;
        expect(
          parts.singleWhere(
            (part) => part['type'] == 'image_url',
          )['image_url']['url'],
          'data:image/png;base64,$pixels',
        );
      } finally {
        await server.close(force: true);
      }
    },
  );

  test(
    'stored image can be inspected after yielding and resuming the loop',
    () async {
      final model = _Model();
      final first = await _run(
        model,
        config(),
        limits: const RunLimits(continuous: true, maxAgentTurns: 1),
      );
      expect(first.exitReason, AgentLoopExitReason.yielded);
      final result = await _run(model, config(), resume: first);
      expect(
        result.exitReason,
        AgentLoopExitReason.completed,
        reason: result.error?.message,
      );
      expect(model.auxiliaryCalls, 1);
    },
  );

  test('steering during auxiliary vision reaches the main model', () async {
    final model = _Model(stall: true, unavailable: true),
        control = ExecutionControl();
    final pending = _run(model, config(), control: control);
    await model.auxiliaryStarted.future;
    control.requestSteer(
      AgentMessage(role: AgentMessageRole.user, content: 'New direction'),
    );
    final result = await pending.timeout(const Duration(seconds: 3));
    expect(
      result.exitReason,
      AgentLoopExitReason.completed,
      reason: result.error?.message,
    );
    expect(model.cancelledModel, 'reader');
    expect(
      model.requests.last.messages.any(
        (message) => message.content == 'New direction',
      ),
      isTrue,
    );
  });

  test(
    'batched screenshots keep all tool results before image messages',
    () async {
      final model = _Model(direct: true, batch: true);
      final result = await _run(model, config(vision: true));
      expect(
        result.exitReason,
        AgentLoopExitReason.completed,
        reason: result.error?.message,
      );
      final messages = model.requests.last.messages;
      final lastTool = messages.lastIndexWhere(
        (message) => message.role == AgentMessageRole.tool,
      );
      final firstImage = messages.indexWhere((message) => message.hasMedia);
      expect(firstImage, greaterThan(lastTool));
    },
  );

  test('missing vision model returns explicit tool error', () async {
    final model = _Model(unavailable: true);
    final result = await _run(model, config(models: false));
    expect(
      result.exitReason,
      AgentLoopExitReason.completed,
      reason: result.error?.toJson().toString(),
    );
    expect(model.auxiliaryCalls, 0);
    expect(
      model.requests.last.messages.any(
        (m) => m.content.contains('vision_model_unavailable'),
      ),
      isTrue,
    );
  });
  test('an empty auxiliary response remains a visible error', () async {
    final model = _Model(reader: _EmptyReader(), unavailable: true);
    final result = await _run(model, config());
    expect(result.exitReason, AgentLoopExitReason.completed);
    expect(model.auxiliaryCalls, 1);
    expect(
      model.requests.last.messages.any(
        (message) => message.content.contains('vision_response_invalid'),
      ),
      isTrue,
    );
  });

  test('a large file reaches the vision model and tool result with processed coordinates', () async {
    final root = Directory.systemTemp.createTempSync('vision-loop-');
    addTearDown(() => root.deleteSync(recursive: true));
    final file = File('${root.path}/large.png')
      ..writeAsBytesSync(
        image.encodePng(
          image.Image(width: 3000, height: 2500, numChannels: 3),
          level: 0,
        ),
      );
    expect(file.lengthSync(), greaterThan(20 * 1024 * 1024));
    final model = _LargeFileModel();
    final tools = CallbackToolProvider([]);
    final result = await const HarnessAgentLoop().run(
      AgentLoopRequest(
        goal: 'Inspect the test image',
        messages: [],
        llmConfig: config(),
        workspaceContext: WorkspaceExecutionContext(
          workspaceId: 'test',
          workspaceRevision: 1,
          canonicalRoot: root.resolveSymbolicLinksSync(),
          workingDirectory: root.path,
        ),
        modelCapabilities: ModelCapabilities(
          supportsReasoning: false,
          supportsToolCall: true,
          supportsStreaming: false,
          contextWindowSize: 64000,
        ),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
      ),
      contextManager: const BudgetedContextManager(),
      modelExecutor: model,
      toolCatalog: tools,
      toolRouter: tools,
      toolSelector: const BudgetedToolSelector(),
      events: (_) async {},
    );
    expect(
      result.exitReason,
      AgentLoopExitReason.completed,
      reason: result.error?.message,
    );
    expect(model.checkedImage, true);
    expect(model.checkedResult, true);
  }, timeout: const Timeout(Duration(minutes: 2)));
  test('cancel during vision cancels auxiliary provider', () async {
    final model = _Model(stall: true), control = ExecutionControl();
    final receipts = InMemoryModelCallReceiptStore();
    final pending = _run(model, config(), control: control, receipts: receipts);
    await model.auxiliaryStarted.future;
    control.requestCancel();
    expect(
      (await pending.timeout(const Duration(seconds: 3))).exitReason,
      AgentLoopExitReason.cancelled,
    );
    expect(model.cancelledModel, 'reader');
    expect(model.auxiliaryCalls, 1);
    expect(model.mainCalls, 2);
    model.lateReply.complete(ModelResponse());
    await Future<void>.delayed(Duration.zero);
    final receipt = (await receipts.listModelReceipts()).singleWhere(
      (r) => r.model == 'reader',
    );
    expect(receipt.status, ModelReceiptStatus.unknown);
    expect(receipt.response, isNull);
  });
  test('off and denied vision tools are never exposed', () async {
    for (final off in [true, false]) {
      final model = _Model(stopAfterCapture: true);
      await _run(
        model,
        config(mode: off ? 'off' : 'auto'),
        denied: off ? {} : {visionToolId},
      );
      expect(
        model.requests.every(
          (r) => r.tools.every((t) => t.toolId != visionToolId),
        ),
        isTrue,
      );
    }
  });
}

final class _EmptyReader implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(role: AgentMessageRole.assistant, content: '  '),
  );
}

final class _LargeFileModel implements ModelExecutor {
  int calls = 0;
  bool checkedImage = false;
  bool checkedResult = false;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (request.llmConfig.model == 'reader') {
      final part = request.messages.last.contentParts
          .whereType<ImageContentPart>()
          .single;
      final decoded = image.decodePng(base64Decode(part.source.value))!;
      expect(decoded.width, 1600);
      expect(decoded.height, 1333);
      expect(request.messages.last.content, contains('processed_image_pixels'));
      checkedImage = true;
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'Synthetic observation',
        ),
      );
    }
    if (calls++ == 0) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'inspect-large',
            name: visionFunctionName,
            arguments: {'path': 'large.png', 'question': 'What is visible?'},
          ),
        ],
      );
    }
    final result = request.messages.firstWhere(
      (message) => message.toolCallId == 'inspect-large',
    );
    expect(result.content, contains('processed_image_pixels'));
    expect(result.content, contains('originalWidth'));
    checkedResult = true;
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
    );
  }
}

Future<AgentLoopResult> _run(
  _Model model,
  LLMConfig config, {
  List<ModelUsage>? usage,
  List<String>? prepared,
  List<HarnessEvent>? events,
  List<HarnessTraceEntry>? trace,
  HarnessClock clock = const SystemHarnessClock(),
  ToolApprovalHandler? approve,
  InMemoryModelCallReceiptStore? receipts,
  ExecutionControl? control,
  Set<String> denied = const {},
  AgentLoopResult? resume,
  RunLimits limits = const RunLimits(),
}) => const HarnessAgentLoop().run(
  AgentLoopRequest(
    goal: 'Inspect screenshot',
    clock: clock,
    traceSink: trace?.add,
    messages: resume?.messages ?? [],
    initialTurnCount: resume?.turns ?? 0,
    initialSequence: resume?.lastSequence ?? 0,
    initialToolCalls: resume?.toolCalls ?? [],
    initialSegmentToolCallCount: resume?.toolCalls.length ?? 0,
    limits: limits,
    llmConfig: config,
    modelCapabilities: ModelCapabilities(
      inputModalities: {
        AgentInputModality.text,
        if (model.direct) AgentInputModality.image,
      },
      supportsReasoning: false,
      supportsToolCall: true,
      supportsStreaming: false,
      contextWindowSize: 64000,
    ),
    toolDiscoveryPolicy: const ToolDiscoveryPolicy(enabled: false),
    toolPolicy: ToolPolicy(
      approvalMode: approve == null
          ? ToolApprovalMode.fullAccess
          : ToolApprovalMode.ask,
      deniedToolIds: denied,
    ),
    onModelUsage: (v) async {
      usage?.add(v);
    },
    prepareModelRequest: (r) async {
      prepared?.add(r.llmConfig.model);
      return r;
    },
  ),
  contextManager: const BudgetedContextManager(),
  modelExecutor: receipts == null
      ? model
      : ModelExecutionCoordinator(model, store: receipts),
  toolCatalog: InMemoryToolCatalog([
    ToolDefinition(
      toolId: 'capture',
      functionName: 'screenshot',
      description: 'Inspect screenshot',
      riskLevel: ToolRiskLevel.safe,
      inputSchema: const {'type': 'object', 'properties': {}},
    ),
  ]),
  toolSelector: const BudgetedToolSelector(),
  toolRouter: _Router(),
  approveToolCall: approve,
  control: control,
  events: (e) async {
    events?.add(e);
  },
);

final class _Router implements ToolRouter {
  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall call) async =>
      ToolReturn(
        id: call.id,
        result: {
          'images': [
            {'mime_type': 'image/png', 'data_base64': pixels},
          ],
          'text': 'Screenshot captured',
          'structured_content': {'screenshot_width': 1400},
        },
      );
}

final class _Model implements ModelExecutor, CancellableModelExecutor {
  final ModelExecutor? reader;
  final bool direct, unavailable, stall, stopAfterCapture, batch;
  final requests = <ModelRequest>[];
  final auxiliaryStarted = Completer<void>();
  final lateReply = Completer<ModelResponse>();
  int mainCalls = 0, auxiliaryCalls = 0;
  String? cancelledModel;
  _Model({
    this.reader,
    this.batch = false,
    this.direct = false,
    this.unavailable = false,
    this.stall = false,
    this.stopAfterCapture = false,
  });
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    const usage = ModelUsage(inputTokens: 10, outputTokens: 5, totalTokens: 15);
    if (request.llmConfig.model == 'reader') {
      auxiliaryCalls++;
      expect(request.tools, isEmpty);
      expect(
        request.messages.last.contentParts
            .whereType<ImageContentPart>()
            .single
            .source
            .value,
        pixels,
      );
      expect(request.llmConfig.providerOptions?['enableReasoning'], isFalse);
      expect(request.modelCapabilities!.supportsVision, isTrue);
      if (stall) {
        auxiliaryStarted.complete();
        return lateReply.future;
      }
      if (reader != null) return reader!.complete(request, events: events);
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'Visible text: Hello',
        ),
        usage: usage,
      );
    }
    mainCalls++;
    if (direct) {
      expect(request.tools.any((tool) => tool.toolId == visionToolId), isTrue);
    }
    expect(request.messages.every((m) => !m.content.contains(pixels)), isTrue);
    if (mainCalls == 1) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'capture-1', name: 'screenshot', arguments: {}),
          if (batch)
            FunctionCall(id: 'capture-2', name: 'screenshot', arguments: {}),
        ],
        usage: usage,
      );
    }
    if (mainCalls == 2 && !stopAfterCapture) {
      if (direct) {
        final images = request.messages
            .expand((m) => m.contentParts)
            .whereType<ImageContentPart>()
            .toList();
        expect(images, hasLength(batch ? 2 : 1));
        expect(images.every((image) => image.source.value == pixels), isTrue);
      } else {
        expect(request.messages.every((m) => !m.hasMedia), isTrue);
        return ModelResponse(
          functionCalls: [
            FunctionCall(
              id: 'inspect-1',
              name: visionFunctionName,
              arguments: {
                'imageId': 'image:capture-1:0',
                'question': 'What text is visible?',
              },
            ),
          ],
          usage: usage,
        );
      }
    }
    if (!direct && !unavailable && !stopAfterCapture) {
      expect(
        request.messages.any((m) => m.content.contains('Visible text: Hello')),
        isTrue,
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
      finishReason: ModelFinishReason.stop,
      usage: usage,
    );
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    cancelledModel = request.llmConfig.model;
  }
}

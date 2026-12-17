import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('uses the OpenTool Hub namespace for Skill dependencies', () {
    expect(SkillToolDependency.metadataKey, 'com.opentool-hub.dependencies');
  });

  test('AgentMessage preserves multimodal content over JSON', () {
    final message = AgentMessage(
      role: AgentMessageRole.user,
      contentParts: [
        const TextContentPart('Describe this image.'),
        ImageContentPart(
          source: MediaReference.url(
            'https://example.test/image.png',
            mimeType: 'image/png',
          ),
          detail: 'high',
        ),
      ],
    );

    final restored = AgentMessage.fromJson(message.toJson());
    expect(restored.content, 'Describe this image.');
    expect(restored.hasMedia, isTrue);
    expect(restored.inputModalities, {
      AgentInputModality.text,
      AgentInputModality.image,
    });
    expect(restored.contentParts, hasLength(2));
    expect((restored.contentParts[1] as ImageContentPart).detail, 'high');
  });

  test('model capabilities gate image and reasoning input', () {
    final imageMessage = AgentMessage(
      role: AgentMessageRole.user,
      contentParts: [
        ImageContentPart(source: MediaReference.base64('ZmFrZQ==')),
      ],
    );
    final textOnly = ModelCapabilities(
      supportsReasoning: false,
      supportsToolCall: true,
      supportsStreaming: true,
      contextWindowSize: 4096,
    );
    final visionReasoning = ModelCapabilities(
      inputModalities: {AgentInputModality.text, AgentInputModality.image},
      supportsReasoning: true,
      supportsToolCall: true,
      supportsStreaming: true,
      contextWindowSize: 32768,
    );

    expect(
      () => ModelCapabilityGate.validateMessages(
        messages: [imageMessage],
        capabilities: textOnly,
      ),
      throwsA(isA<ModelCapabilityException>()),
    );
    expect(
      () => ModelCapabilityGate.validateMessages(
        messages: [imageMessage],
        capabilities: visionReasoning,
      ),
      returnsNormally,
    );
    expect(
      () => ModelCapabilityGate.validateReasoning(
        providerOptions: const {'reasoningEffort': 'medium'},
        capabilities: textOnly,
      ),
      throwsA(isA<ModelCapabilityException>()),
    );
    expect(
      () => ModelCapabilityGate.validateReasoning(
        providerOptions: const {'reasoningEffort': 'medium'},
        capabilities: visionReasoning,
      ),
      returnsNormally,
    );
  });

  group('history images and a text-only model', () {
    final textOnly = ModelCapabilities(
      supportsReasoning: false,
      supportsToolCall: true,
      supportsStreaming: true,
      contextWindowSize: 4096,
    );
    final visionModel = ModelCapabilities(
      inputModalities: {AgentInputModality.text, AgentInputModality.image},
      supportsReasoning: false,
      supportsToolCall: true,
      supportsStreaming: true,
      contextWindowSize: 4096,
    );
    AgentMessage imageMessage(String text, {String data = 'ZmFrZQ=='}) =>
        AgentMessage(
          role: AgentMessageRole.user,
          metadata: const {'turnId': 'turn-1'},
          contentParts: [
            TextContentPart(text),
            ImageContentPart(source: MediaReference.base64(data)),
          ],
        );
    final textUser = AgentMessage(
      role: AgentMessageRole.user,
      content: 'McDonald\'s',
    );

    test('messagesForModel replaces images before the latest user message', () {
      final history = imageMessage('How many calories?');
      final answer = AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'About 250 kcal.',
      );
      final messages = [history, answer, textUser];

      final projected = ModelCapabilityGate.messagesForModel(
        messages: messages,
        capabilities: textOnly,
      );

      expect(projected, hasLength(3));
      expect(projected[0].hasMedia, isFalse);
      expect(
        projected[0].content,
        'How many calories?\n${ModelCapabilityGate.omittedImagePlaceholder}',
      );
      expect(projected[0].role, AgentMessageRole.user);
      expect(projected[0].metadata['turnId'], 'turn-1');
      expect(identical(projected[1], answer), isTrue);
      expect(identical(projected[2], textUser), isTrue);
      expect(
        () => ModelCapabilityGate.validateMessages(
          messages: projected,
          capabilities: textOnly,
        ),
        returnsNormally,
      );
      // The stored history is not rewritten.
      expect(messages[0].hasMedia, isTrue);
    });

    test('messagesForModel keeps the latest user image so it is rejected', () {
      final messages = [textUser, imageMessage('Describe this')];

      final projected = ModelCapabilityGate.messagesForModel(
        messages: messages,
        capabilities: textOnly,
      );

      expect(identical(projected, messages), isTrue);
      expect(
        () => ModelCapabilityGate.validateMessages(
          messages: projected,
          capabilities: textOnly,
        ),
        throwsA(isA<ModelCapabilityException>()),
      );
    });

    test('messagesForModel leaves vision and unresolved models untouched', () {
      final messages = [imageMessage('Look'), textUser];

      expect(
        identical(
          ModelCapabilityGate.messagesForModel(
            messages: messages,
            capabilities: visionModel,
          ),
          messages,
        ),
        isTrue,
      );
      expect(
        identical(
          ModelCapabilityGate.messagesForModel(
            messages: messages,
            capabilities: null,
          ),
          messages,
        ),
        isTrue,
      );
    });

    test('messagesForModel keeps text order around placeholders', () {
      final history = AgentMessage(
        role: AgentMessageRole.user,
        contentParts: [
          ImageContentPart(source: MediaReference.base64('ZmFrZQ==')),
          ImageContentPart(source: MediaReference.base64('ZmFrZTI=')),
          const TextContentPart('Compare them'),
        ],
      );

      final projected = ModelCapabilityGate.messagesForModel(
        messages: [history, textUser],
        capabilities: textOnly,
      );

      expect(
        projected.first.content,
        '${ModelCapabilityGate.omittedImagePlaceholder}\n'
        '${ModelCapabilityGate.omittedImagePlaceholder}\n'
        'Compare them',
      );
    });

    test('loop continues a thread after switching to a text-only model', () async {
      final model = _CaptureModelExecutor();
      final history = imageMessage('How many calories?');
      final messages = [
        history,
        AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'About 250 kcal.',
        ),
        textUser,
      ];

      final result = await _runLoop(
        model: model,
        capabilities: textOnly,
        messages: messages,
      );

      expect(result.exitReason, AgentLoopExitReason.completed);
      expect(result.error, isNull);
      final sent = model.requests.single.messages;
      expect(sent.any((message) => message.hasMedia), isFalse);
      expect(
        sent.any(
          (message) => message.content.contains(
            ModelCapabilityGate.omittedImagePlaceholder,
          ),
        ),
        isTrue,
      );
      // The returned history, which is persisted, still holds the image.
      expect(
        result.messages.any(
          (message) => message.contentParts.any(
            (part) => part is ImageContentPart,
          ),
        ),
        isTrue,
      );
    });

    test('loop still rejects an image in the current input', () async {
      final model = _CaptureModelExecutor();

      final result = await _runLoop(
        model: model,
        capabilities: textOnly,
        messages: [imageMessage('Describe this')],
        goal: 'Describe this',
      );

      expect(result.exitReason, AgentLoopExitReason.failed);
      expect(result.error?.code, 'model_capability_violation');
      expect(result.error?.message, contains('image input is not supported'));
      expect(model.requests, isEmpty);
    });

    test('loop sends history images unchanged to a vision model', () async {
      final model = _CaptureModelExecutor();

      final result = await _runLoop(
        model: model,
        capabilities: visionModel,
        messages: [
          imageMessage('How many calories?'),
          AgentMessage(
            role: AgentMessageRole.assistant,
            content: 'About 250 kcal.',
          ),
          textUser,
        ],
      );

      expect(result.exitReason, AgentLoopExitReason.completed);
      expect(
        model.requests.single.messages.any((message) => message.hasMedia),
        isTrue,
      );
    });
  });

  test(
    'engine binds the resolved context window to the model request',
    () async {
      final model = _CaptureModelExecutor();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        modelCapabilityResolver: CallbackModelCapabilityResolver((
          config,
        ) async {
          expect(config.model, 'resolved-model');
          return ModelCapabilities(
            supportsReasoning: false,
            supportsToolCall: true,
            supportsStreaming: true,
            contextWindowSize: 2048,
          );
        }),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'capability-engine-request',
          goal: 'Say hello',
          llmConfig: LLMConfig(
            model: 'resolved-model',
            contextWindowSize: 999,
            maxTokens: 64,
          ),
        ),
      );
      final result = await handle.result;

      expect(result.status, RunStatus.completed);
      expect(result.modelCapabilities?.contextWindowSize, 2048);
      expect(model.requests.single.llmConfig.contextWindowSize, 2048);
      expect(model.requests.single.modelCapabilities?.contextWindowSize, 2048);
      await engine.dispose();
    },
  );

  test('FileSystemSkillCatalog reads namespaced OpenTool metadata', () async {
    final root = await Directory.systemTemp.createTemp('harness-skill-');
    addTearDown(() => root.delete(recursive: true));
    final skillDirectory = Directory('${root.path}/describe-image')
      ..createSync();
    await File('${skillDirectory.path}/SKILL.md').writeAsString('''
---
name: describe-image
description: Describe an image
metadata:
  com.opentool-hub.dependencies: '[{"toolId":"vision-tool","functions":["describe"],"required":true,"autoStart":false}]'
---

Describe images with the vision tool.
''');

    final catalog = FileSystemSkillCatalog([root.path]);
    final definition = (await catalog.snapshot()).skills.single;
    expect(
      definition.metadata[SkillToolDependency.metadataKey],
      contains('vision-tool'),
    );
    expect(definition.toolDependencies, hasLength(1));
    expect(definition.toolDependencies.single.toolId, 'vision-tool');
    expect(definition.toolDependencies.single.functions, {'describe'});
  });

  test(
    'required OpenTool Skill dependency can start through the external port',
    () async {
      final toolCatalog = InMemoryToolCatalog(const []);
      final controlPlane = _FakeOpenToolControlPlane(
        onStart: () {
          toolCatalog.replace([
            ToolDefinition(
              toolId: 'vision-tool',
              functionName: 'describe',
              description: 'Describe an image',
            ),
          ]);
        },
      );
      final skillCatalog = InMemorySkillCatalog([
        SkillDefinition(
          skillId: 'image.skill',
          name: 'Image skill',
          version: '1.0.0',
          description: 'Uses a vision tool',
          inlineInstructions: 'Use the vision tool.',
          toolDependencies: [
            SkillToolDependency(toolId: 'vision-tool', functions: {'describe'}),
          ],
        ),
      ]);
      final coordinator = DefaultSkillCoordinator(
        catalog: skillCatalog,
        loader: const InlineSkillLoader(),
      );

      final activation = await coordinator.resolve(
        SkillResolutionRequest(
          goal: 'describe image',
          llmConfig: LLMConfig(model: 'test-model'),
          selection: const SkillSelectionSpec(
            required: [SkillReference(skillId: 'image.skill')],
          ),
          policy: SkillPolicy(),
          catalog: await coordinator.snapshot(),
          toolCatalog: await toolCatalog.snapshot(),
          toolCatalogRef: toolCatalog,
          openToolControlPlane: controlPlane,
          toolPolicy: ToolPolicy(),
          limits: const RunLimits(),
        ),
      );

      expect(controlPlane.startedToolIds, ['vision-tool']);
      expect(activation.requiredToolIds, contains('vision-tool'));
    },
  );
}

Future<AgentLoopResult> _runLoop({
  required ModelExecutor model,
  required ModelCapabilities capabilities,
  required List<AgentMessage> messages,
  String goal = 'McDonald\'s',
}) => const HarnessAgentLoop().run(
  AgentLoopRequest(
    goal: goal,
    messages: messages,
    llmConfig: LLMConfig(
      model: 'qwen-test',
      contextWindowSize: capabilities.contextWindowSize,
      maxTokens: 64,
    ),
    modelCapabilities: capabilities,
    toolDiscoveryPolicy: const ToolDiscoveryPolicy(enabled: false),
    toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
  ),
  contextManager: const BudgetedContextManager(),
  modelExecutor: model,
  toolCatalog: InMemoryToolCatalog(const []),
  toolSelector: const BudgetedToolSelector(),
  toolRouter: RuntimeToolRouter(_NoopRuntime()),
  events: (_) async {},
);

final class _FakeOpenToolControlPlane implements OpenToolControlPlane {
  final void Function() onStart;
  final List<String> startedToolIds = [];

  _FakeOpenToolControlPlane({required this.onStart});

  @override
  Future<List<OpenToolSummary>> list({bool includeStopped = false}) async =>
      const [];

  @override
  Future<OpenToolInspection?> inspect(String toolId) async => null;

  @override
  Future<OpenToolHandle> start(OpenToolStartRequest request) async {
    startedToolIds.add(request.toolId);
    onStart();
    return OpenToolHandle(toolId: request.toolId);
  }

  @override
  Future<void> stop(String toolId) async {}
}

final class _CaptureModelExecutor implements ModelExecutor {
  final List<ModelRequest> requests = [];

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'hello'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async =>
      ToolReturn(id: functionCall.id, result: const {});

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

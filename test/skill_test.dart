import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('Skill selection uses native Harness request and command fields', () {
    const selection = SkillSelectionSpec(
      required: [SkillReference(skillId: 'research.web', version: '1.0.0')],
      maxActiveSkills: 2,
      maxInstructionTokens: 500,
    );
    final request = HarnessRequest(
      requestId: 'skill-protocol-request',
      goal: 'research',
      llmConfig: LLMConfig(model: 'test-model'),
      skillSelection: selection,
      skillPolicy: SkillPolicy(allowedSkillIds: {'research.web'}),
    );
    final restoredRequest = HarnessRequest.fromJson(request.toJson());
    expect(
      restoredRequest.skillSelection.required.single.skillId,
      'research.web',
    );
    expect(restoredRequest.skillSelection.maxActiveSkills, 2);
    expect(restoredRequest.skillPolicy.allowedSkillIds, {'research.web'});

    final command = SubmitTurn(
      commandId: 'skill-protocol-command',
      threadId: 'thread-1',
      input: 'research',
      skillSelection: selection,
      skillPolicy: SkillPolicy(allowedSkillIds: {'research.web'}),
    );
    final restoredCommand =
        harnessCommandFromJson(harnessCommandToJson(command)) as SubmitTurn;
    expect(
      restoredCommand.skillSelection?.required.single.skillId,
      'research.web',
    );
    expect(restoredCommand.skillPolicy?.allowedSkillIds, {'research.web'});
  });

  test('Skill activation metadata round-trips through a checkpoint', () {
    final activation = SkillActivation(
      records: const [
        SkillActivationRecord(
          skillId: 'research.web',
          version: '1.0.0',
          source: 'memory',
          contentHash: 'sha256:test',
          loadedResourceIds: ['rubric'],
        ),
      ],
    );
    final checkpoint = HarnessCheckpoint(
      threadId: 'skill-checkpoint-thread',
      defaultConfig: LLMConfig(model: 'test-model'),
      configVersion: 1,
      sequence: 0,
      turns: [
        HarnessTurnCheckpoint(
          turnId: 'skill-turn',
          threadId: 'skill-checkpoint-thread',
          input: 'research',
          status: TurnStatus.paused,
          config: LLMConfig(model: 'test-model'),
          configVersion: 1,
          skillSelection: const SkillSelectionSpec(
            required: [SkillReference(skillId: 'research.web')],
          ),
        ),
      ],
      runs: [
        HarnessRunCheckpoint(
          runId: 'skill-run',
          turnId: 'skill-turn',
          status: RunStatus.paused,
          config: LLMConfig(model: 'test-model'),
          configVersion: 1,
          skillActivation: activation,
        ),
      ],
    );

    final restored = HarnessCheckpoint.fromJson(checkpoint.toJson());
    expect(restored.runs.single.skillActivation?.selectedReferences, [
      const SkillReference(skillId: 'research.web', version: '1.0.0'),
    ]);
    expect(
      restored.runs.single.skillActivation?.records.single.contentHash,
      'sha256:test',
    );
  });

  test(
    'a required Skill is resolved, activated, and added to model context',
    () async {
      final model = _CaptureModelExecutor();
      final catalog = InMemorySkillCatalog([
        SkillDefinition(
          skillId: 'research.web',
          name: 'Web research',
          version: '1.0.0',
          description: 'Research facts on the web',
          inlineInstructions: 'Cite every factual claim.',
        ),
      ]);
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        skillCoordinator: DefaultSkillCoordinator(
          catalog: catalog,
          loader: const InlineSkillLoader(),
        ),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'skill-request-1',
          threadId: 'skill-thread-1',
          goal: 'Research this topic',
          llmConfig: LLMConfig(model: 'test-model'),
          skillSelection: const SkillSelectionSpec(
            required: [SkillReference(skillId: 'research.web')],
          ),
        ),
      );
      final result = await handle.result;
      final history = (engine.eventBus as InMemoryEventBus).history(
        'skill-thread-1',
      );

      expect(result.status, RunStatus.completed);
      expect(result.skillActivation?.selectedReferences, [
        const SkillReference(skillId: 'research.web', version: '1.0.0'),
      ]);
      expect(
        model.requests.single.messages.any(
          (message) =>
              message.role == AgentMessageRole.system &&
              message.metadata['contextContributionId'] ==
                  'skill:research.web@1.0.0' &&
              message.content.contains('Cite every factual claim.'),
        ),
        isTrue,
      );
      expect(
        history.map((event) => event.type),
        containsAllInOrder([
          HarnessEventType.skillResolutionStarted,
          HarnessEventType.skillSelected,
          HarnessEventType.skillLoaded,
          HarnessEventType.skillActivated,
        ]),
      );
      expect(result.toJson()['skillActivation'], isA<Map>());

      await engine.dispose();
    },
  );

  test(
    'an active Skill narrows model tools without bypassing ToolPolicy',
    () async {
      final model = _CaptureModelExecutor();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'search-tool',
            functionName: 'search',
            description: 'Search public documents',
          ),
          ToolDefinition(
            toolId: 'delete-tool',
            functionName: 'delete',
            description: 'Delete a document',
            sideEffect: true,
          ),
        ]),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        skillCoordinator: DefaultSkillCoordinator(
          catalog: InMemorySkillCatalog([
            SkillDefinition(
              skillId: 'safe.search',
              name: 'Safe search',
              version: '1.0.0',
              description: 'Search documents safely',
              inlineInstructions: 'Only search; never delete.',
              toolScope: SkillToolScope(
                allowedToolIds: {'search-tool'},
                requiredToolIds: {'search-tool'},
                deniedToolIds: {'delete-tool'},
              ),
            ),
          ]),
          loader: const InlineSkillLoader(),
        ),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'skill-request-2',
          threadId: 'skill-thread-2',
          goal: 'Search documents',
          llmConfig: LLMConfig(model: 'test-model'),
          skillSelection: const SkillSelectionSpec(
            required: [SkillReference(skillId: 'safe.search')],
          ),
          toolPolicy: ToolPolicy(deniedToolIds: {'delete-tool'}),
        ),
      );
      await handle.result;

      expect(model.requests.single.tools.map((tool) => tool.toolId), [
        'search-tool',
      ]);

      await engine.dispose();
    },
  );

  test(
    'FileSystemSkillCatalog parses SKILL.md and the loader keeps resources lazy',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'agentos-harness-skills-',
      );
      try {
        final skillDirectory = Directory('${root.path}/research');
        await skillDirectory.create(recursive: true);
        await File(
          '${skillDirectory.path}/rubric.md',
        ).writeAsString('Use primary sources.');
        await File('${skillDirectory.path}/SKILL.md').writeAsString('''
---
id: research.web
name: Web research
version: 2.0.0
description: Research from public sources
tags: [research, web]
tools: [search-tool]
requiredToolIds: [search-tool]
resources:
  - id: rubric
    name: Research rubric
    path: rubric.md
    required: true
---
Always cite the source.
''');

        final catalog = FileSystemSkillCatalog([root.path]);
        final snapshot = await catalog.snapshot();
        final definition = snapshot.find(
          const SkillReference(skillId: 'research.web', version: '2.0.0'),
        );
        expect(definition, isNotNull);
        expect(definition!.toolScope.requiredToolIds, {'search-tool'});
        expect(definition.resources.single.resourceId, 'rubric');

        final bundle = await FileSystemSkillLoader([
          root.path,
        ]).load(definition, resourceIds: {'rubric'});
        expect(bundle.instructions, contains('Always cite the source.'));
        expect(bundle.resources.single.content, 'Use primary sources.');
      } finally {
        await root.delete(recursive: true);
      }
    },
  );
}

final class _CaptureModelExecutor implements ModelExecutor {
  final requests = <ModelRequest>[];

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    return ToolReturn(id: functionCall.id, result: {'toolId': toolId});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

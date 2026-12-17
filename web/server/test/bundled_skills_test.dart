import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness_web_host/bundled_skills.dart';
import 'package:agentos_harness_web_host/harness_backend.dart';
import 'package:agentos_harness_web_host/harness_runtime.dart';
import 'package:agentos_harness_web_host/skill_library.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:test/test.dart';

void main() {
  test(
    'fresh hosts expose bundled skills without directories or downloads',
    () async {
      final dir = await Directory.systemTemp.createTemp('harness-bundled-');
      addTearDown(() => dir.delete(recursive: true));
      final file = '${dir.path}/settings.json';
      var library = await LocalSkillLibrary.open(file);
      final skills = (await library.snapshot()).skills;
      expect(skills.map((s) => s.skillId).toSet(), {
        'harness.research',
        'harness.writing',
        'harness.code-review',
        'harness.debugging',
        'harness.data-analysis',
      });
      expect(
        skills.every(
          (s) => s.inlineInstructions!.isNotEmpty && s.contentHash != null,
        ),
        isTrue,
      );
      expect(
        skills.every(
          (s) => s.instructionRef == null && s.toolDependencies.isEmpty,
        ),
        isTrue,
      );
      final settings = await library.settings();
      expect(settings['roots'], isEmpty);
      expect(settings['automatic'], true);
      expect(
        (settings['skills'] as List).every((s) => s['builtin'] == true),
        isTrue,
      );
      expect(await File(file).exists(), false);
      await library.replace({
        'roots': [],
        'disabledSkillIds': ['harness.research'],
        'automatic': false,
      });
      library = await LocalSkillLibrary.open(file);
      expect(
        (await library.snapshot()).skills.any(
          (s) => s.skillId == 'harness.research',
        ),
        isFalse,
      );
      expect((await library.settings())['automatic'], false);
      expect((await library.settings())['skills'], hasLength(5));
    },
  );

  test(
    'import cannot replace a bundled skill or reset user preferences',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'harness-bundled-import-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final root = Directory('${dir.path}/custom');
      await root.create();
      await File('${root.path}/SKILL.md').writeAsString(
        '---\nname: harness.research\nversion: 99.0.0\n---\nOverride',
      );
      final library = await LocalSkillLibrary.open('${dir.path}/settings.json');
      await library.replace({
        'roots': [],
        'disabledSkillIds': ['harness.writing'],
      });
      await expectLater(
        library.replace({
          'roots': [root.path],
        }),
        throwsArgumentError,
      );
      expect((await library.settings())['roots'], isEmpty);
      expect(
        (await library.snapshot()).skills.any(
          (s) => s.skillId == 'harness.writing',
        ),
        isFalse,
      );
    },
  );

  test('malformed imported files do not hide built-in workflows', () async {
    final dir = await Directory.systemTemp.createTemp(
      'harness-bundled-bad-file-',
    );
    addTearDown(() => dir.delete(recursive: true));
    final root = Directory('${dir.path}/custom');
    await root.create();
    final file = File('${root.path}/SKILL.md');
    await file.writeAsString('---\nname: custom\n---\nCustom instructions');
    final library = await LocalSkillLibrary.open('${dir.path}/settings.json');
    await library.replace({
      'roots': [root.path],
    });
    await file.writeAsString('---\nname: [broken\n---\nInvalid');
    expect(
      (await library.snapshot()).skills,
      hasLength(bundledHarnessSkills.length),
    );
    expect((await library.settings())['catalogError'], isNotNull);
  });

  for (final backend in supportedHarnessEngines) {
    test(
      '$backend automatically activates bundled research on first use',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'harness-bundled-$backend-',
        );
        final storage = await JsonlHarnessStorage.open(
          '${dir.path}/state.sqlite',
        );
        final library = await LocalSkillLibrary.open(
          '${dir.path}/settings.json',
        );
        final tools = CallbackToolProvider([]);
        final model = _Capture();
        final runtime = HarnessRuntimeManager(
          storage: storage,
          toolCatalog: tools,
          toolRouter: tools,
          skillLibrary: library,
          workerId: 'test',
          backendFactory: (id) async =>
              HarnessBackend(id: id, modelExecutor: model),
        );
        try {
          await runtime.start(backend);
          final handle = await runtime.engine.start(
            HarnessRequest(
              requestId: 'first',
              threadId: 'thread',
              goal: 'Research sources',
              llmConfig: LLMConfig(model: 'test'),
            ),
          );
          final result = await handle.result.timeout(
            const Duration(seconds: 5),
          );
          expect(result.status, RunStatus.completed);
          expect(
            result.skillActivation!.selectedReferences.map((s) => s.skillId),
            ['harness.research'],
          );
          expect(
            model.request!.messages.any(
              (m) =>
                  m.role == AgentMessageRole.system &&
                  m.content.contains('# Research and synthesis'),
            ),
            isTrue,
          );
          expect(
            (await storage.persistence.loadCheckpoint(
              'thread',
            ))!.runs.single.skillActivation!.records.single.contentHash,
            bundledHarnessSkills.first.contentHash,
          );
          final ordinary = await runtime.engine.start(
            HarnessRequest(
              requestId: 'ordinary',
              threadId: 'ordinary',
              goal: 'Implement a feature in code',
              llmConfig: LLMConfig(model: 'test'),
            ),
          );
          expect(
            (await ordinary.result).skillActivation!.selectedReferences,
            isEmpty,
          );
          final explicit = await runtime.engine.start(
            HarnessRequest(
              requestId: 'explicit',
              threadId: 'explicit',
              goal: 'Do this task',
              llmConfig: LLMConfig(model: 'test'),
              skillSelection: const SkillSelectionSpec(
                required: [SkillReference(skillId: 'harness.code-review')],
                autoSelect: true,
              ),
            ),
          );
          expect(
            (await explicit.result)
                .skillActivation!
                .selectedReferences
                .single
                .skillId,
            'harness.code-review',
          );
        } finally {
          await runtime.close();
          storage.close();
          await dir.delete(recursive: true);
        }
      },
    );
  }
}

class _Capture implements ModelExecutor {
  ModelRequest? request;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    this.request = request;
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

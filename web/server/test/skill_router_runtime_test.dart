import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness_web_host/harness_backend.dart';
import 'package:agentos_harness_web_host/harness_runtime.dart';
import 'package:agentos_harness_web_host/skill_library.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('disabled routing performs no model preflight', () async {
    final dir = await Directory.systemTemp.createTemp('skill-router-disabled-');
    final store = await JsonlHarnessStorage.open('${dir.path}/state.sqlite');
    final library = await LocalSkillLibrary.open('${dir.path}/skills.json');
    await library.replace({'roots': [], 'automatic': false});
    final router = _FixedRouter();
    final main = _PlainModel();
    final tools = CallbackToolProvider([]);
    final runtime = HarnessRuntimeManager(
      storage: store,
      toolCatalog: tools,
      toolRouter: tools,
      skillLibrary: library,
      skillRoutingModelExecutor: router,
      workerId: 'test',
      backendFactory: (id) async => HarnessBackend(id: id, modelExecutor: main),
    );
    try {
      await runtime.start('codex');
      final handle = await runtime.engine.start(
        HarnessRequest(
          requestId: 'disabled',
          threadId: 'disabled',
          goal: 'Research sources',
          llmConfig: LLMConfig(model: 'test', baseUrl: 'http://router.test/v1'),
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 5));
      expect(result.status, RunStatus.completed);
      expect(result.skillActivation!.selectedReferences, isEmpty);
      expect(router.calls, 0);
    } finally {
      await runtime.close();
      store.close();
      await dir.delete(recursive: true);
    }
  });

  test('routing model usage cannot bypass the run token ceiling', () async {
    final dir = await Directory.systemTemp.createTemp('skill-router-budget-');
    final store = await JsonlHarnessStorage.open('${dir.path}/state.sqlite');
    final library = await LocalSkillLibrary.open('${dir.path}/skills.json');
    final main = _PlainModel();
    final tools = CallbackToolProvider([]);
    final runtime = HarnessRuntimeManager(
      storage: store,
      toolCatalog: tools,
      toolRouter: tools,
      skillLibrary: library,
      skillRoutingModelExecutor: _FixedRouter(),
      workerId: 'test',
      backendFactory: (id) async => HarnessBackend(id: id, modelExecutor: main),
    );
    try {
      await runtime.start('deepseek');
      final handle = await runtime.engine.start(
        HarnessRequest(
          requestId: 'budget',
          threadId: 'budget',
          goal: 'continue',
          llmConfig: LLMConfig(model: 'test', baseUrl: 'http://router.test/v1'),
          limits: const RunLimits(maxTotalTokens: 1),
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 5));
      expect(result.status, RunStatus.failed);
      expect(result.error!.code, contains('budget'));
      expect(main.calls, 0);
    } finally {
      await runtime.close();
      store.close();
      await dir.delete(recursive: true);
    }
  });

  test(
    'pause interrupts a pending routing request before task inference',
    () async {
      final dir = await Directory.systemTemp.createTemp('skill-router-pause-');
      final store = await JsonlHarnessStorage.open('${dir.path}/state.sqlite');
      final library = await LocalSkillLibrary.open('${dir.path}/skills.json');
      final main = _PlainModel();
      final router = _BlockedRouter();
      final tools = CallbackToolProvider([]);
      final runtime = HarnessRuntimeManager(
        storage: store,
        toolCatalog: tools,
        toolRouter: tools,
        skillLibrary: library,
        skillRoutingModelExecutor: router,
        workerId: 'test',
        backendFactory: (id) async =>
            HarnessBackend(id: id, modelExecutor: main),
      );
      try {
        await runtime.start('agentos');
        final handle = await runtime.engine.start(
          HarnessRequest(
            requestId: 'pause',
            threadId: 'pause',
            goal: 'continue',
            llmConfig: LLMConfig(
              model: 'test',
              baseUrl: 'http://router.test/v1',
            ),
          ),
        );
        await router.started.future.timeout(const Duration(seconds: 3));
        final paused = runtime.engine
            .subscribe('pause')
            .firstWhere((event) => event.type == HarnessEventType.runPaused);
        await runtime.engine.submit(
          PauseRun(
            commandId: 'pause-routing',
            threadId: 'pause',
            targetRunId: handle.runId,
          ),
        );
        await paused.timeout(const Duration(seconds: 3));
        expect(main.calls, 0);
        expect(router.cancellations, 1);
      } finally {
        await runtime.close();
        store.close();
        await dir.delete(recursive: true);
      }
    },
  );

  for (final backend in supportedHarnessEngines) {
    test(
      '$backend routes from history, changes automatic skills at a tool boundary and retains pinned skills',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'skill-router-$backend-',
        );
        final store = await JsonlHarnessStorage.open(
          '${dir.path}/state.sqlite',
        );
        final library = await LocalSkillLibrary.open('${dir.path}/skills.json');
        final artifact = await store.contextArtifactStore.put(
          'ARTIFACT SUMMARY: login investigation',
          metadata: {'kind': 'context_summary'},
        );
        final main = _TaskModel();
        final router = _RoutingModel();
        final tools = CallbackToolProvider([
          CallbackTool(
            definition: ToolDefinition(
              toolId: 'next-step',
              functionName: 'next_step',
              description: 'Record the root cause and move to the report step',
              riskLevel: ToolRiskLevel.safe,
            ),
            handler: (_) => {
              'rootCause': 'Resolved login issue',
              'nextStep': 'Draft the requested report',
            },
          ),
        ]);
        final runtime = HarnessRuntimeManager(
          storage: store,
          toolCatalog: tools,
          toolRouter: tools,
          skillLibrary: library,
          skillRoutingModelExecutor: router,
          workerId: 'test',
          backendFactory: (id) async =>
              HarnessBackend(id: id, modelExecutor: main),
        );
        try {
          await runtime.start(backend);
          final handle = await runtime.engine.start(
            HarnessRequest(
              requestId: 'route',
              threadId: 'thread',
              goal: '继续',
              messages: [
                AgentMessage(
                  role: AgentMessageRole.user,
                  content: '定位登录异常，解决后写报告',
                ),
                AgentMessage(
                  role: AgentMessageRole.assistant,
                  content: '正在查登录日志',
                ),
              ],
              context: {
                'taskSummary': 'Investigate login, then produce a report',
                'contextArtifactIds': [artifact.artifactId],
              },
              skillSelection: const SkillSelectionSpec(
                required: [SkillReference(skillId: 'harness.research')],
                autoSelect: true,
              ),
              llmConfig: LLMConfig(
                model: 'selected-main-model',
                baseUrl: 'http://router.test/v1',
              ),
              toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
            ),
          );
          final result = await handle.result.timeout(
            const Duration(seconds: 10),
          );
          expect(
            result.error,
            isNull,
            reason: result.error?.toJson().toString(),
          );
          expect(result.status, RunStatus.completed);
          expect(router.requests, hasLength(2));
          expect(main.calls, 2);
          expect(main.verificationCalls, 0);
          expect(
            result.skillActivation!.selectedReferences.map((s) => s.skillId),
            unorderedEquals(['harness.research', 'harness.writing']),
          );
          expect(result.skillActivation!.routing['mode'], 'semantic');
          expect(result.summary!.modelInputTokens, 20);
          for (final request in router.requests) {
            expect(
              (await store.modelCallReceiptStore.loadModelReceipt(
                request.idempotencyKey!,
              ))!.status,
              ModelReceiptStatus.completed,
            );
          }
          final checkpoint = await store.persistence.loadCheckpoint('thread');
          expect(
            checkpoint!
                .runs
                .single
                .skillActivation!
                .routing['pinnedReferences'],
            hasLength(1),
          );
        } finally {
          await runtime.close();
          store.close();
          await dir.delete(recursive: true);
        }
      },
    );
  }
}

class _RoutingModel implements ModelExecutor {
  final requests = <ModelRequest>[];
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    expect(request.tools, isEmpty);
    expect(request.llmConfig.model, 'selected-main-model');
    final data = request.messages.map((m) => m.content).join();
    expect(data, contains('定位登录异常'));
    expect(data, contains('Investigate login, then produce a report'));
    expect(data, contains('ARTIFACT SUMMARY'));
    expect(data, isNot(contains('# Diagnose and fix problems')));
    expect(data, isNot(contains('# Writing and editing')));
    if (requests.length == 2) expect(data, contains('Resolved login issue'));
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: jsonEncode({
          'skillIds': [
            requests.length == 1 ? 'harness.debugging' : 'harness.writing',
          ],
          'reason': requests.length == 1
              ? 'Continue investigating the login failure'
              : 'The issue is resolved; draft the report',
        }),
      ),
      finishReason: ModelFinishReason.stop,
      usage: const ModelUsage(
        inputTokens: 10,
        outputTokens: 2,
        totalTokens: 12,
      ),
    );
  }
}

class _TaskModel implements ModelExecutor {
  int calls = 0;
  int verificationCalls = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (request.routingRole == ModelSelectionRole.verifier) {
      verificationCalls++;
      expect(request.tools, isEmpty);
      expect(
        request.messages.map((message) => message.content).join(),
        contains('Resolved login issue'),
      );
      return ModelResponse(
        finishReason: ModelFinishReason.stop,
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: jsonEncode({
            'status': 'pass',
            'checks': [
              {
                'id': 'login-resolved',
                'description': 'Login issue was resolved',
                'status': 'pass',
                'evidenceRefs': ['tool:next'],
              },
            ],
          }),
        ),
      );
    }
    calls++;
    final skills = request.messages
        .where((m) => m.metadata['source'] == 'skill')
        .map((m) => m.content)
        .join();
    expect(skills, contains('# Research and synthesis'));
    if (calls == 1) {
      expect(skills, contains('# Diagnose and fix problems'));
      expect(skills, isNot(contains('# Writing and editing')));
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'next', name: 'next_step', arguments: {}),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    expect(skills, contains('# Writing and editing'));
    expect(skills, isNot(contains('# Diagnose and fix problems')));
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'Report written',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

class _PlainModel implements ModelExecutor {
  int calls = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

class _FixedRouter implements ModelExecutor {
  int calls = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: '{"skillIds":[],"reason":"No workflow needed"}',
      ),
      finishReason: ModelFinishReason.stop,
      usage: const ModelUsage(
        inputTokens: 10,
        outputTokens: 2,
        totalTokens: 12,
      ),
    );
  }
}

class _BlockedRouter implements ModelExecutor, CancellableModelExecutor {
  final started = Completer<void>();
  final response = Completer<ModelResponse>();
  int cancellations = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) {
    started.complete();
    return response.future;
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    cancellations++;
    if (!response.isCompleted) response.completeError(const ExecutionPaused());
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_client.dart';
import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'default planner executes dependent agent steps and reports them',
    () async {
      final engine = InMemoryHarnessEngine(
        modelExecutor: _EchoModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'plan-request',
          threadId: 'plan-thread',
          goal: 'collect facts then summarize them',
          llmConfig: LLMConfig(model: 'planner-test'),
        ),
      );
      final result = await handle.result;
      final history = (engine.eventBus as InMemoryEventBus).history(
        'plan-thread',
      );

      expect(result.status, RunStatus.completed);
      expect(result.steps, hasLength(2));
      expect(
        result.steps.map((step) => step.status),
        everyElement(StepStatus.completed),
      );
      expect(result.output, 'done:summarize them');
      expect(
        history.map((event) => event.type),
        containsAllInOrder([
          HarnessEventType.planStarted,
          HarnessEventType.stepStarted,
          HarnessEventType.stepCompleted,
          HarnessEventType.planCompleted,
          HarnessEventType.runCompleted,
        ]),
      );
      expect(
        history.where((event) => event.type == HarnessEventType.stepCompleted),
        everyElement(predicate<HarnessEvent>((event) => event.stepId != null)),
      );

      await engine.dispose();
    },
  );

  test(
    'plan executor retries a failed step and resumes from completed steps',
    () async {
      var attempts = 0;
      final plan = HarnessPlan(
        planId: 'retry-plan',
        version: 1,
        steps: [
          PlanStepSpec(
            stepId: 'one',
            title: 'one',
            kind: PlanStepKind.agent,
            maxAttempts: 2,
          ),
          PlanStepSpec(
            stepId: 'two',
            title: 'two',
            kind: PlanStepKind.agent,
            dependsOn: const ['one'],
          ),
        ],
      );
      final executor = const DependencyPlanExecutor();
      final first = await executor.execute(
        PlanExecutionRequest(
          plan: plan,
          handler: (step, {required attempt}) async {
            if (step.stepId == 'one' && attempt == 1) {
              attempts++;
              return PlanStepExecution(
                status: StepStatus.failed,
                error: HarnessError(code: 'transient', message: 'try again'),
              );
            }
            attempts++;
            return PlanStepExecution(
              status: StepStatus.completed,
              output: step.stepId,
            );
          },
        ),
      );
      expect(first.completed, isTrue);
      expect(attempts, 3);

      final resumed = await executor.execute(
        PlanExecutionRequest(
          plan: plan,
          initialSteps: first.steps,
          handler: (step, {required attempt}) async {
            fail('completed plan steps should not execute again');
          },
        ),
      );
      expect(resumed.completed, isTrue);
    },
  );

  test('a plan tool step feeds its result into the next agent step', () async {
    final engine = InMemoryHarnessEngine(
      modelExecutor: _ToolAwareModelExecutor(),
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'tool-1',
          functionName: 'lookup',
          description: 'Lookup a value',
        ),
      ]),
      toolRouter: RuntimeToolRouter(_ResultRuntime()),
    );
    addTearDown(engine.dispose);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'tool-plan-request',
        threadId: 'tool-plan-thread',
        goal: 'execute plan',
        llmConfig: LLMConfig(model: 'tool-plan-model'),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        plan: HarnessPlan(
          planId: 'tool-plan',
          version: 1,
          steps: [
            PlanStepSpec(
              stepId: 'lookup',
              title: 'lookup',
              kind: PlanStepKind.tool,
              toolId: 'tool-1',
              functionName: 'lookup',
              arguments: {'key': 'value'},
            ),
            PlanStepSpec(
              stepId: 'answer',
              title: 'answer',
              kind: PlanStepKind.agent,
              dependsOn: const ['lookup'],
            ),
          ],
        ),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 3));
    expect(result.status, RunStatus.completed);
    expect(result.toolCalls.single.functionName, 'lookup');
    expect(result.toolCalls.single.status, 'completed');
    expect(result.steps.map((step) => step.stepId), ['lookup', 'answer']);
    expect(
      result.steps.map((step) => step.status),
      everyElement(StepStatus.completed),
    );
    expect(result.output, 'tool-result-visible');
  });

  test('artifact-backed context stores omitted messages and retrieves them explicitly', () async {
    final store = InMemoryContextArtifactStore();
    final manager = ArtifactBackedContextManager(store: store);
    final snapshot = await manager.build(
      ContextBuildRequest(
        goal: 'goal',
        llmConfig: LLMConfig(model: 'context-test'),
        messages: [
          AgentMessage(role: AgentMessageRole.system, content: 'policy'),
          AgentMessage(role: AgentMessageRole.user, content: 'goal'),
          AgentMessage(
            role: AgentMessageRole.assistant,
            content: 'old context ' * 60,
          ),
          AgentMessage(role: AgentMessageRole.assistant, content: 'latest'),
        ],
        limits: const RunLimits(maxContextTokens: 64),
      ),
    );

    expect(snapshot.compacted, isTrue);
    expect(snapshot.externalizedArtifactIds, hasLength(1));
    final artifactId = snapshot.externalizedArtifactIds.single;
    final artifact = (await store.get(artifactId))!;
    expect(artifact.mediaType, 'application/vnd.harness.messages+json');
    final storedMessages = jsonDecode(artifact.content) as List;
    expect(storedMessages, hasLength(snapshot.omittedMessageCount));
    final retrieved = await manager.build(
      ContextBuildRequest(
        goal: 'retrieve',
        llmConfig: LLMConfig(model: 'context-test'),
        state: <String, Object?>{
          'retrieveArtifactIds': [artifactId],
        },
        // Retrieval needs enough space for the full artifact plus runway;
        // otherwise the retrieved history is correctly compacted again.
        limits: const RunLimits(maxContextTokens: 512),
      ),
    );
    expect(retrieved.retrievedArtifactIds, [artifactId]);
    expect(retrieved.compacted, isFalse);
    expect(retrieved.externalizedArtifactIds, isEmpty);
    expect(
      retrieved.messages.map((message) => message.toJson()).toList(),
      storedMessages,
    );
    expect(
      retrieved.messages.any(
        (message) => message.content == 'old context ' * 60,
      ),
      isTrue,
    );
  });

  test('file persistence and command queue survive a new instance', () async {
    final directory = await Directory.systemTemp.createTemp(
      'harness-next-phase-',
    );
    try {
      final persistence = JsonFileHarnessPersistence(directory.path);
      final event = HarnessEvent(
        eventId: 'event-1',
        threadId: 'file-thread',
        sequence: 1,
        timestamp: DateTime.utc(2026, 1, 1),
        type: HarnessEventType.runStarted,
        lifecycle: EventLifecycle.started,
      );
      await persistence.appendEvent(event);
      await persistence.saveCheckpoint(
        HarnessCheckpoint(
          threadId: 'file-thread',
          defaultConfig: LLMConfig(model: 'file-model'),
          configVersion: 2,
          sequence: 1,
        ),
      );

      final restoredEvents = await persistence.readEvents('file-thread');
      final restoredCheckpoint = await persistence.loadCheckpoint(
        'file-thread',
      );
      expect(restoredEvents.single.eventId, 'event-1');
      expect(restoredCheckpoint?.configVersion, 2);

      final queue = await JsonFileCommandQueue.open(
        '${directory.path}/queue.json',
      );
      final receipt = await queue.enqueue(
        const SubmitTurn(
          commandId: 'queued-1',
          threadId: 'file-thread',
          input: 'queued input',
        ),
      );
      await queue.flush();
      expect(receipt.status, CommandStatus.queued);
      final restoredQueue = await JsonFileCommandQueue.open(
        '${directory.path}/queue.json',
      );
      expect(restoredQueue.pending('file-thread').single, isA<SubmitTurn>());
      expect(
        (await restoredQueue.enqueue(
          const SubmitTurn(
            commandId: 'queued-1',
            threadId: 'file-thread',
            input: 'queued input',
          ),
        )).status,
        CommandStatus.duplicate,
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });

  test('HTTP edge accepts a run and returns its JSON result', () async {
    final engine = InMemoryHarnessEngine(
      modelExecutor: _EchoModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    final server = HarnessHttpServer(
      engine: engine,
      port: 0,
      bearerToken: 'test-token',
    );
    final client = HttpClient();
    try {
      await server.start();
      final port = server.boundPort!;
      Uri base(String path) =>
          Uri(scheme: 'http', host: '127.0.0.1', port: port, path: path);

      final unauthorized = await client.getUrl(
        base('/v1/threads/http-thread/events'),
      );
      final unauthorizedResponse = await unauthorized.close();
      expect(unauthorizedResponse.statusCode, HttpStatus.unauthorized);
      await unauthorizedResponse.drain<void>();

      final request = await client.postUrl(
        base('/v1/threads/http-thread/runs'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer test-token')
        ..contentType = ContentType.json;
      request.add(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'requestId': 'http-request',
            'goal': 'hello over http',
            'llmConfig': {'model': 'http-model'},
          }),
        ),
      );
      final response = await request.close();
      final responseJson = jsonDecode(
        await response.transform(utf8.decoder).join(),
      );
      expect(response.statusCode, HttpStatus.accepted);
      final runId = responseJson['runId'] as String;

      final resultRequest = await client.getUrl(base('/v1/runs/$runId/result'));
      resultRequest.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer test-token',
      );
      final resultResponse = await resultRequest.close();
      final resultJson = jsonDecode(
        await resultResponse.transform(utf8.decoder).join(),
      );
      expect(resultResponse.statusCode, HttpStatus.ok);
      expect(resultJson['status'], RunStatus.completed.name);
      expect(resultJson['output'], 'done:hello over http');
    } finally {
      client.close(force: true);
      await server.close(force: true);
      await engine.dispose();
    }
  });

  test('HTTP client receives UTF-8 SSE process logs', () async {
    final engine = InMemoryHarnessEngine(
      modelExecutor: _EchoModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    final server = HarnessHttpServer(engine: engine, port: 0);
    HarnessClient? localClient;
    try {
      await server.start();
      localClient = HarnessClient(
        baseUrl: Uri.parse('http://127.0.0.1:${server.boundPort}'),
      );
      final accepted = await localClient.startRun(
        threadId: 'utf8-http-thread',
        request: HarnessRequest(
          requestId: 'utf8-http-request',
          goal: '你好，返回一句中文',
          llmConfig: LLMConfig(model: 'http-model'),
        ),
      );
      final logs = <HarnessProcessLogEntry>[];
      await for (final log
          in localClient
              .processLogs('utf8-http-thread', runId: accepted.runId)
              .timeout(const Duration(seconds: 5))) {
        logs.add(log);
        if (log.isTerminal) break;
      }

      expect(logs.first.type, 'command.queued');
      expect(logs.last.type, 'run.completed');
      expect(logs.last.message, contains('你好'));
      final result = await localClient.getResult(accepted.runId);
      expect(result.output, 'done:你好，返回一句中文');
    } finally {
      await localClient?.close();
      await server.close(force: true);
      await engine.dispose();
    }
  });

  test('usage hook reports model usage without embedding cost logic', () async {
    final samples = <HarnessUsageSample>[];
    final engine = InMemoryHarnessEngine(
      modelExecutor: _UsageModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      usageHook: _CollectingUsageHook(samples),
    );
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'usage-request',
        threadId: 'usage-thread',
        goal: 'measure',
        llmConfig: LLMConfig(model: 'usage-model'),
      ),
    );
    await handle.result;
    expect(samples, hasLength(1));
    expect(samples.single, isA<ModelUsageSample>());
    expect((samples.single as ModelUsageSample).usage.totalTokens, 12);
    await engine.dispose();
  });

  test('stop cancels a cooperative in-flight model request', () async {
    final model = _BlockingModelExecutor();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'cancel-request',
        threadId: 'cancel-thread',
        goal: 'cancel me',
        llmConfig: LLMConfig(model: 'cancel-model'),
      ),
    );
    await model.started.future;
    await handle.cancel();
    final result = await handle.result.timeout(const Duration(seconds: 2));
    expect(result.status, RunStatus.cancelled);
    model.release.complete();
    await engine.dispose();
  });
}

final class _EchoModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final goal = request.messages.lastWhere(
      (message) => message.role == AgentMessageRole.user,
      orElse: () => AgentMessage(role: AgentMessageRole.user, content: ''),
    );
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'done:${goal.content}',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _UsageModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(
      role: AgentMessageRole.assistant,
      content: 'measured',
    ),
    finishReason: ModelFinishReason.stop,
    usage: const ModelUsage(totalTokens: 12),
  );
}

final class _ToolAwareModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final hasToolMessage = request.messages.any(
      (message) => message.role == AgentMessageRole.tool,
    );
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: hasToolMessage ? 'tool-result-visible' : 'tool-result-missing',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _CollectingUsageHook implements HarnessUsageHook {
  final List<HarnessUsageSample> samples;

  const _CollectingUsageHook(this.samples);

  @override
  void onSample(HarnessUsageSample sample) => samples.add(sample);
}

final class _BlockingModelExecutor implements ModelExecutor {
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    started.complete();
    await release.future;
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'late'),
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

final class _ResultRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async =>
      ToolReturn(id: functionCall.id, result: {'value': 'from-tool'});

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

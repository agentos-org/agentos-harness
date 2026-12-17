import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'LLMPlanner parses a structured plan and validates its tool scope',
    () async {
      final model = _QueueModelExecutor([
        ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content: '''
{"plan":{"planId":"research","version":2,"steps":[
  {"stepId":"lookup","title":"Look up the value","kind":"tool",
   "toolId":"catalog","functionName":"lookup","arguments":{"key":"x"}},
  {"stepId":"answer","title":"Answer the user","kind":"agent",
   "dependsOn":["lookup"],"input":"Use the lookup result to answer."}
]}}
''',
          ),
          finishReason: ModelFinishReason.stop,
        ),
      ]);
      final planner = LLMPlanner(modelExecutor: model);

      final plan = await planner.plan(
        _planningRequest(
          catalog: ToolCatalogSnapshot(
            tools: [
              ToolDefinition(
                toolId: 'catalog',
                functionName: 'lookup',
                description: 'Look up a value',
                riskLevel: ToolRiskLevel.safe,
                inputSchema: {
                  'type': 'object',
                  'properties': {
                    'key': {'type': 'string'},
                  },
                  'required': ['key'],
                  'additionalProperties': false,
                },
              ),
            ],
            createdAt: DateTime.utc(2026, 1, 1),
          ),
        ),
      );

      expect(plan, isNotNull);
      expect(plan!.planId, 'research');
      expect(plan.version, 2);
      expect(plan.steps.map((step) => step.stepId), ['lookup', 'answer']);
      expect(plan.steps.first.toolId, 'catalog');
      expect(plan.steps.first.functionName, 'lookup');
      expect(plan.steps[1].dependsOn, ['lookup']);
      expect(model.requests.single.tools, isEmpty);
      expect(model.requests.single.limits.maxToolCalls, 0);
      expect(
        model.requests.single.llmConfig.providerOptions!['responseFormat'],
        {'type': 'json_object'},
      );
    },
  );

  test(
    'LLMPlanner fails closed when the model requests a denied tool',
    () async {
      final model = _QueueModelExecutor([
        ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content:
                '{"plan":{"steps":[{"stepId":"write","kind":"tool",'
                '"toolId":"write","functionName":"save","arguments":{}}]}}',
          ),
          finishReason: ModelFinishReason.stop,
        ),
      ]);

      expect(
        () => LLMPlanner(modelExecutor: model).plan(
          _planningRequest(
            catalog: ToolCatalogSnapshot(
              tools: [
                ToolDefinition(
                  toolId: 'write',
                  functionName: 'save',
                  description: 'Save a value',
                  sideEffect: true,
                ),
              ],
              createdAt: DateTime.utc(2026, 1, 1),
            ),
            toolPolicy: ToolPolicy(allowedToolIds: const {}),
          ),
        ),
        throwsA(isA<PlannerOutputException>()),
      );
    },
  );

  test('the engine can execute an LLMPlanner result before AgentLoop', () async {
    final model = _QueueModelExecutor([
      ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content:
              '{"plan":{"planId":"answer-plan","steps":[{"stepId":"answer",'
              '"title":"Answer","kind":"agent","input":"Answer concisely"}]}}',
        ),
        finishReason: ModelFinishReason.stop,
      ),
      ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'planned answer',
        ),
        finishReason: ModelFinishReason.stop,
      ),
    ]);
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      planner: LLMPlanner(modelExecutor: model),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'llm-plan-request',
        threadId: 'llm-plan-thread',
        goal: 'answer this with a plan',
        llmConfig: LLMConfig(model: 'planner-model'),
      ),
    );
    final result = await handle.result;

    expect(result.status, RunStatus.completed);
    expect(result.output, 'planned answer');
    expect(model.requests, hasLength(2));
    expect(model.requests.first.stepId, isNull);
    expect(model.requests[1].stepId, 'answer');
    final history = (engine.eventBus as InMemoryEventBus).history(
      'llm-plan-thread',
    );
    expect(
      history.map((event) => event.type),
      contains(HarnessEventType.planStarted),
    );

    await engine.dispose();
  });

  test(
    'adaptive LLMPlanner critiques and replans after a failed step',
    () async {
      final model = _QueueModelExecutor([
        ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content:
                '{"plan":{"planId":"initial","steps":[{"stepId":"lookup",'
                '"kind":"tool","toolId":"lookup-tool",'
                '"functionName":"lookup","arguments":{}}]}}',
          ),
          finishReason: ModelFinishReason.stop,
        ),
        ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content: '{"action":"accept","rationale":"Initial plan is safe"}',
          ),
          finishReason: ModelFinishReason.stop,
        ),
        ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content:
                '{"action":"replace","rationale":"The lookup failed; '
                'answer without the unavailable source",'
                '"plan":{"planId":"recovered","steps":[{"stepId":"answer",'
                '"kind":"agent","input":"Give a safe fallback answer"}]}}',
          ),
          finishReason: ModelFinishReason.stop,
        ),
        ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content: 'fallback answer',
          ),
          finishReason: ModelFinishReason.stop,
        ),
      ]);
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        planner: LLMPlanner(
          modelExecutor: model,
          adaptivePlanningEnabled: true,
        ),
        maxPlanRevisions: 1,
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'lookup-tool',
            functionName: 'lookup',
            description: 'Look up a value',
            riskLevel: ToolRiskLevel.safe,
          ),
        ]),
        toolRouter: RuntimeToolRouter(_FailingRuntime()),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'adaptive-plan-request',
          threadId: 'adaptive-plan-thread',
          goal: 'look up a value and answer',
          llmConfig: LLMConfig(model: 'adaptive-model'),
        ),
      );
      final result = await handle.result;

      expect(result.status, RunStatus.completed);
      expect(result.output, 'fallback answer');
      expect(result.toolCalls.single.status, 'failed');
      expect(model.requests, hasLength(4));
      expect(model.requests.map((request) => request.stepId), [
        null,
        null,
        null,
        'answer',
      ]);
      final history = (engine.eventBus as InMemoryEventBus).history(
        'adaptive-plan-thread',
      );
      expect(
        history.any(
          (event) => event.type == HarnessEventType.planCritiqueStarted,
        ),
        isTrue,
      );
      expect(
        history.any((event) => event.type == HarnessEventType.planCritiqued),
        isTrue,
      );
      expect(
        history.any((event) => event.type == HarnessEventType.planReplanning),
        isTrue,
      );
      final revisions = history.where(
        (event) => event.type == HarnessEventType.planRevised,
      );
      expect(revisions, hasLength(1));
      expect(revisions.single.payload['replanCount'], 1);
      expect(result.steps.single.stepId, 'answer');

      await engine.dispose();
    },
  );

  test(
    'adaptive planner fails closed when the revision budget is exhausted',
    () async {
      final model = _QueueModelExecutor([
        ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content:
                '{"plan":{"steps":[{"stepId":"lookup","kind":"tool",'
                '"toolId":"lookup-tool","functionName":"lookup",'
                '"arguments":{}}]}}',
          ),
          finishReason: ModelFinishReason.stop,
        ),
        ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content: '{"action":"accept"}',
          ),
          finishReason: ModelFinishReason.stop,
        ),
      ]);
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        planner: LLMPlanner(
          modelExecutor: model,
          adaptivePlanningEnabled: true,
        ),
        maxPlanRevisions: 0,
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'lookup-tool',
            functionName: 'lookup',
            description: 'Look up a value',
            riskLevel: ToolRiskLevel.safe,
          ),
        ]),
        toolRouter: RuntimeToolRouter(_FailingRuntime()),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'adaptive-budget-request',
          threadId: 'adaptive-budget-thread',
          goal: 'look up a value',
          llmConfig: LLMConfig(model: 'adaptive-model'),
        ),
      );
      final result = await handle.result;

      expect(result.status, RunStatus.failed);
      expect(result.error?.code, 'plan_replan_failed');
      expect(model.requests, hasLength(2));
      expect(
        (engine.eventBus as InMemoryEventBus)
            .history('adaptive-budget-thread')
            .any((event) => event.type == HarnessEventType.planReplanning),
        isTrue,
      );

      await engine.dispose();
    },
  );

  test(
    'cancelling a model call invokes the optional model abort hook',
    () async {
      final model = _BlockingCancellableModelExecutor();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'cancel-model-request',
          threadId: 'cancel-model-thread',
          goal: 'wait for a model response',
          llmConfig: LLMConfig(model: 'cancel-model'),
        ),
      );

      await model.started.future.timeout(const Duration(seconds: 2));
      await handle.cancel();
      final result = await handle.result.timeout(const Duration(seconds: 2));

      expect(result.status, RunStatus.cancelled);
      expect(model.cancelCalls, 1);
      expect(result.error!.details['sideEffectStatus'], 'not_observed');

      await engine.dispose();
    },
  );

  test(
    'cancelling an in-flight tool records unknown side-effect status',
    () async {
      final model = _ToolCallModelExecutor();
      final router = _BlockingCancellableRouter();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'lookup-tool',
            functionName: 'lookup',
            description:
                'Call a provider operation with unconfirmed side effects',
            sideEffect: true,
          ),
        ]),
        toolRouter: router,
      );
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'cancel-tool-request',
          threadId: 'cancel-tool-thread',
          goal: 'look up a value',
          // This fixture tests cancellation after an explicitly authorized dispatch.
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
          llmConfig: LLMConfig(model: 'cancel-tool-model'),
        ),
      );

      await router.started.future.timeout(const Duration(seconds: 2));
      await handle.cancel();
      final result = await handle.result.timeout(const Duration(seconds: 2));

      expect(result.status, RunStatus.cancelled);
      expect(router.cancelCalls, 1);
      expect(result.toolCalls, hasLength(1));
      expect(result.toolCalls.single.status, 'cancelled');
      expect(result.toolCalls.single.sideEffectStatus, 'unknown');
      expect(
        result.toolCalls.single.error!.details['sideEffectStatus'],
        'unknown',
      );
      expect(
        (engine.eventBus as InMemoryEventBus)
            .history('cancel-tool-thread')
            .any((event) => event.type == HarnessEventType.toolCancelled),
        isTrue,
      );

      await engine.dispose();
    },
  );
}

PlanningRequest _planningRequest({
  required ToolCatalogSnapshot catalog,
  ToolPolicy? toolPolicy,
}) {
  return PlanningRequest(
    threadId: 'planner-thread',
    turnId: 'planner-turn',
    runId: 'planner-run',
    goal: 'complete the task',
    llmConfig: LLMConfig(model: 'planner-model'),
    catalog: catalog,
    toolPolicy: toolPolicy,
  );
}

final class _QueueModelExecutor implements ModelExecutor {
  final List<ModelResponse> _responses;
  final requests = <ModelRequest>[];

  _QueueModelExecutor(Iterable<ModelResponse> responses)
    : _responses = List<ModelResponse>.from(responses);

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    if (_responses.isEmpty) {
      throw StateError('Unexpected model request');
    }
    return _responses.removeAt(0);
  }
}

final class _BlockingCancellableModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final started = Completer<void>();
  var cancelCalls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    started.complete();
    final blocked = Completer<ModelResponse>();
    return blocked.future;
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    cancelCalls++;
  }
}

final class _ToolCallModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    return ModelResponse(
      functionCalls: [
        FunctionCall(id: 'cancelled-call', name: 'lookup', arguments: const {}),
      ],
      finishReason: ModelFinishReason.toolCall,
    );
  }
}

final class _BlockingCancellableRouter
    implements ToolRouter, CancellableToolRouter {
  final started = Completer<void>();
  var cancelCalls = 0;

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) async {
    started.complete();
    final blocked = Completer<ToolReturn>();
    return blocked.future;
  }

  @override
  Future<void> cancel(ToolRoute route, FunctionCall functionCall) async {
    cancelCalls++;
  }
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    return ToolReturn(id: functionCall.id, result: const {});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

final class _FailingRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    throw StateError('lookup service unavailable');
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {
    throw StateError('lookup service unavailable');
  }
}

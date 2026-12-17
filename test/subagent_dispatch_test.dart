import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/src/agent/subagent.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('delegates with an enabled model and returns its tool-backed result to the unchanged main model', () async {
    final model = _DelegationModel();
    final engine = _engine(model);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'delegation',
        threadId: 'delegation-thread',
        goal: 'Private parent context: find the result',
        llmConfig: _config(),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 10));
    expect(
      result.status,
      RunStatus.completed,
      reason: '${result.error?.toJson()}',
    );
    expect(result.output, 'main answer from child evidence');
    expect(model.requests.map((r) => r.llmConfig.model), [
      'main',
      'child',
      'child',
      'main',
    ]);
    expect(
      model.requests.first.tools.map((t) => t.functionName),
      contains('harness_delegate_task'),
    );
    expect(
      model.requests[1].tools.map((t) => t.functionName),
      isNot(contains('harness_delegate_task')),
    );
    expect(
      model.requests[1].messages.map((m) => m.content).join(),
      isNot(contains('Private parent context')),
    );
    expect(
      model.requests.last.messages
          .where((m) => m.role == AgentMessageRole.tool)
          .map((m) => m.content)
          .join(),
      contains('child evidence'),
    );
    expect(
      result.toolCalls.map((t) => t.functionName),
      containsAll(['read_evidence', 'harness_delegate_task']),
    );
    expect(result.summary?.modelCalls, 4);
    final events = (engine.eventBus as InMemoryEventBus).history(
      'delegation-thread',
    );
    final selected = events.singleWhere(
      (event) =>
          event.type == HarnessEventType.modelSelected &&
          event.payload['subagent'] == true,
    );
    expect(selected.payload['modelId'], 'child');
    expect(selected.payload['reason'], 'Its context fits the investigation');
    expect(
      events.where(
        (event) =>
            event.type == HarnessEventType.agentMessage &&
            event.payload['content'] == 'child evidence',
      ),
      isEmpty,
    );
    await engine.dispose();
  });

  test('credential-bearing model configuration is redacted but survives trusted checkpoint encoding', () {
    final config = _config().copyWith(
      auxiliaryCredentials: {'account-model': 'test-secret'},
    );
    expect(jsonEncode(config.toRedactedMap()), isNot(contains('test-secret')));
    expect(
      jsonEncode(config.toJson(includeSecrets: false)),
      isNot(contains('test-secret')),
    );
    expect(LLMConfig.fromJson(config.toJson()).auxiliaryCredentials, {
      'account-model': 'test-secret',
    });
  });

  test('remote account bindings cannot fall back to a local provider', () {
    final config = _config().copyWith(
      providerOptions: {
        'subagentModels': [
          {
            'id': 'remote',
            'name': 'Remote',
            'source': 'current-account',
            'model': 'remote',
            'baseUrl': '',
            'contextWindowSize': 8192,
            'supportsToolCall': true,
          },
        ],
      },
    );
    expect(SubagentModel.fromConfig(config), isEmpty);
    expect(
      SubagentModel.fromConfig(
        config.copyWith(provider: 'agentos-current-account'),
      ),
      hasLength(1),
    );
  });

  test('all enabled compatible model profiles remain selectable', () {
    final profiles = List.generate(
      40,
      (index) => {
        'id': 'profile-$index',
        'model': 'model-$index',
        'source': 'manual',
        'baseUrl': 'http://localhost:1234/v1',
        'contextWindowSize': 32768,
        'supportsToolCall': true,
      },
    );
    final config = _config().copyWith(
      providerOptions: {'subagentModels': profiles},
    );
    final candidates = SubagentModel.fromConfig(config);
    expect(candidates, hasLength(40));
    expect(candidates.last.model, 'model-39');
  });

  test(
    'the parent cannot dispatch a model absent from the enabled pool',
    () async {
      final model = _DelegationModel(requestedModel: 'disabled-profile');
      final engine = _engine(model);
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'disabled-model',
          threadId: 'disabled-model-thread',
          goal: 'Delegate',
          llmConfig: _config(),
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 5));
      expect(result.status, RunStatus.completed);
      expect(model.requests.map((r) => r.llmConfig.model), ['main', 'main']);
      expect(result.toolCalls.single.status, 'rejected');
      expect(
        model.requests.last.messages
            .where((m) => m.role == AgentMessageRole.tool)
            .single
            .content,
        contains('subagent_dispatch_rejected'),
      );
      await engine.dispose();
    },
  );

  test('a text-only enabled model can run a delegated task without access to tools', () async {
    final model = _DelegationModel(textOnlyChild: true);
    final runtime = _Runtime();
    final engine = _engine(model, runtime: runtime);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'text-child',
        threadId: 'text-child',
        goal: 'Delegate text analysis',
        llmConfig: _config(supportsToolCall: false),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 5));
    expect(
      result.status,
      RunStatus.completed,
      reason: '${result.error?.toJson()}',
    );
    expect(model.requests.map((r) => r.llmConfig.model), [
      'main',
      'child',
      'main',
    ]);
    expect(model.requests[1].llmConfig.supportsToolCall, isFalse);
    expect(model.requests[1].tools, isEmpty);
    expect(runtime.calls, 0);
    await engine.dispose();
  });

  test('a stop interrupts a running child and stops the whole run', () async {
    final model = _DelegationModel(blockChild: true);
    final engine = _engine(model);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'cancel-child',
        threadId: 'cancel-child-thread',
        goal: 'Delegate',
        llmConfig: _config(),
      ),
    );
    await model.childStarted.future.timeout(const Duration(seconds: 5));
    await handle.cancel();
    final result = await handle.result.timeout(const Duration(seconds: 5));
    expect(result.status, RunStatus.cancelled);
    expect(
      model.requests.where((r) => r.llmConfig.model == 'main'),
      hasLength(1),
    );
    await engine.dispose();
  });

  test('child tool calls use the parent approval policy', () async {
    final model = _DelegationModel();
    final runtime = _Runtime();
    final engine = _engine(model, runtime: runtime);
    final approval = engine
        .subscribe('approval-child')
        .firstWhere((event) => event.type == HarnessEventType.approvalRequired);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'approval-child',
        threadId: 'approval-child',
        goal: 'Delegate',
        llmConfig: _config(),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
      ),
    );
    final event = await approval.timeout(const Duration(seconds: 5));
    expect(event.callId, 'read-1');
    expect(event.payload['subagentCallId'], 'delegate-1');
    expect(runtime.calls, 0);
    await engine.submit(
      ResolveApproval(
        commandId: 'allow-child',
        threadId: 'approval-child',
        targetRunId: handle.runId,
        callId: event.callId!,
        approved: true,
      ),
    );
    expect(
      (await handle.result.timeout(const Duration(seconds: 5))).status,
      RunStatus.completed,
    );
    expect(runtime.calls, 1);
    await engine.dispose();
  });

  test('pausing a child approval does not dispatch the child call from the main context on resume', () async {
    final model = _DelegationModel();
    final runtime = _Runtime();
    final engine = _engine(model, runtime: runtime);
    final approval = engine
        .subscribe('pause-child')
        .firstWhere((event) => event.type == HarnessEventType.approvalRequired);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'pause-child',
        threadId: 'pause-child',
        goal: 'Delegate',
        llmConfig: _config(),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
      ),
    );
    await approval.timeout(const Duration(seconds: 5));
    final paused = engine
        .subscribe('pause-child')
        .firstWhere((event) => event.type == HarnessEventType.runPaused);
    await engine.submit(
      PauseRun(
        commandId: 'pause-child-request',
        threadId: 'pause-child',
        targetRunId: handle.runId,
      ),
    );
    await paused.timeout(const Duration(seconds: 5));
    await engine.submit(
      ResumeRun(
        commandId: 'resume-child-request',
        threadId: 'pause-child',
        targetRunId: handle.runId,
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 5));
    expect(
      result.status,
      RunStatus.completed,
      reason: '${result.error?.toJson()}',
    );
    expect(runtime.calls, 0);
    expect(model.requests.last.llmConfig.model, 'main');
    await engine.dispose();
  });

  test(
    'recovery never runs a child approval in the main model context',
    () async {
      final model = _DelegationModel();
      final sourceStore = InMemoryHarnessPersistence();
      final original = _engine(model, persistence: sourceStore);
      final approval = original
          .subscribe('recover-child')
          .firstWhere(
            (event) => event.type == HarnessEventType.approvalRequired,
          );
      final handle = await original.start(
        HarnessRequest(
          requestId: 'recover-child',
          threadId: 'recover-child',
          goal: 'Delegate',
          llmConfig: _config(),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
        ),
      );
      await approval.timeout(const Duration(seconds: 5));
      HarnessCheckpoint? checkpoint;
      for (var i = 0; i < 100; i++) {
        final checkpoints = await sourceStore.loadCheckpoints();
        if (checkpoints.isNotEmpty &&
            checkpoints.single.runs.single.pendingApproval != null) {
          checkpoint = checkpoints.single;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(checkpoint, isNotNull);
      expect(
        checkpoint!.runs.single.pendingApproval?.parentCallId,
        'delegate-1',
      );
      final restoredStore = InMemoryHarnessPersistence();
      await restoredStore.saveCheckpoint(checkpoint);
      final runtime = _Runtime();
      final restored = await InMemoryHarnessEngine.restoreFrom(
        persistence: restoredStore,
        modelCallReceiptStore: sourceStore,
        toolReceiptStore: sourceStore,
        modelExecutor: model,
        toolCatalog: _catalog(),
        toolRouter: RuntimeToolRouter(runtime),
      );
      await restored.submit(
        ResolveApproval(
          commandId: 'resolve-recovered-child',
          threadId: 'recover-child',
          targetRunId: handle.runId,
          callId: 'read-1',
          approved: true,
        ),
      );
      final paused = restored
          .subscribe('recover-child', afterSequence: checkpoint.sequence)
          .firstWhere(
            (event) =>
                event.type == HarnessEventType.runPaused &&
                event.payload['error'] is Map &&
                (event.payload['error'] as Map)['code'] ==
                    'model_receipt_reconciliation_required',
          );
      await restored.submit(
        ResumeRun(
          commandId: 'resume-recovered-child',
          threadId: 'recover-child',
          targetRunId: handle.runId,
        ),
      );
      await paused.timeout(const Duration(seconds: 5));
      final recoveredRun =
          (await restoredStore.loadCheckpoints()).single.runs.single;
      expect(recoveredRun.status, RunStatus.paused);
      expect(recoveredRun.error?.code, 'model_receipt_reconciliation_required');
      expect(runtime.calls, 0);
      expect(model.requests.map((r) => r.llmConfig.model), ['main', 'child']);
      await restored.dispose();
      await original.dispose();
    },
  );
}

LLMConfig _config({bool supportsToolCall = true}) => LLMConfig(
  model: 'main',
  provider: 'openai-compatible',
  baseUrl: 'http://localhost:1234/v1',
  providerOptions: {
    'subagentModels': [
      {
        'id': 'child-profile',
        'name': 'Child model',
        'source': 'manual',
        'model': 'child',
        'baseUrl': 'http://localhost:1234/v1',
        'contextWindowSize': 32768,
        'maxTokens': 4096,
        'supportsToolCall': supportsToolCall,
        'supportsStreaming': false,
        'supportsReasoning': false,
      },
    ],
  },
);

InMemoryToolCatalog _catalog() => InMemoryToolCatalog([
  ToolDefinition(
    toolId: 'evidence',
    functionName: 'read_evidence',
    description: 'Read evidence for the task',
    riskLevel: ToolRiskLevel.safe,
    inputSchema: const {
      'type': 'object',
      'properties': {},
      'additionalProperties': false,
    },
  ),
]);

InMemoryHarnessEngine _engine(
  ModelExecutor model, {
  _Runtime? runtime,
  HarnessPersistence? persistence,
}) => InMemoryHarnessEngine(
  modelExecutor: model,
  persistence: persistence,
  toolCatalog: _catalog(),
  toolRouter: RuntimeToolRouter(runtime ?? _Runtime()),
);

final class _DelegationModel implements ModelExecutor {
  final bool blockChild;
  final bool textOnlyChild;
  final String requestedModel;
  final requests = <ModelRequest>[];
  final childStarted = Completer<void>();
  _DelegationModel({
    this.blockChild = false,
    this.textOnlyChild = false,
    this.requestedModel = 'child-profile',
  });

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    if (request.llmConfig.model == 'main') {
      if (requests.where((entry) => entry.llmConfig.model == 'main').length ==
          1) {
        return ModelResponse(
          functionCalls: [
            FunctionCall(
              id: 'delegate-1',
              name: 'harness_delegate_task',
              arguments: {
                'task': 'Read the evidence',
                'modelId': requestedModel,
                'reason': 'Its context fits the investigation',
              },
            ),
          ],
          finishReason: ModelFinishReason.toolCall,
          usage: const ModelUsage(inputTokens: 1, outputTokens: 1),
        );
      }
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'main answer from child evidence',
        ),
        finishReason: ModelFinishReason.stop,
        usage: const ModelUsage(inputTokens: 1, outputTokens: 1),
      );
    }
    if (!childStarted.isCompleted) childStarted.complete();
    if (blockChild) {
      await request.control!.whenCancelled;
      throw const ExecutionCancelled();
    }
    if (textOnlyChild) {
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'child evidence',
        ),
        finishReason: ModelFinishReason.stop,
        usage: const ModelUsage(inputTokens: 1, outputTokens: 1),
      );
    }
    if (requests.where((entry) => entry.llmConfig.model == 'child').length ==
        1) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'read-1', name: 'read_evidence', arguments: {}),
        ],
        finishReason: ModelFinishReason.toolCall,
        usage: const ModelUsage(inputTokens: 1, outputTokens: 1),
      );
    }
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'child evidence',
      ),
      finishReason: ModelFinishReason.stop,
      usage: const ModelUsage(inputTokens: 1, outputTokens: 1),
    );
  }
}

final class _Runtime implements ToolRuntime {
  int calls = 0;
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    calls++;
    return ToolReturn(id: functionCall.id, result: {'evidence': 'confirmed'});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

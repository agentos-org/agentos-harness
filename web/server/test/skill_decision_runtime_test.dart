import 'dart:convert';
import 'dart:io';
import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness_web_host/harness_backend.dart';
import 'package:agentos_harness_web_host/harness_runtime.dart';
import 'package:agentos_harness_web_host/skill_library.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:test/test.dart';

void main() {
  test(
    'edited resend inherits the decision model and uses it again for skill routing',
    () async {
      await scenario(resend: true);
    },
  );
  test(
    'empty decision is verified by the main model with both receipts accounted',
    () async {
      await scenario(empty: true);
    },
  );
  test('main model can confirm that no skills are needed', () async {
    await scenario(empty: true, mainEmpty: true);
  });
  for (final backend in supportedHarnessEngines) {
    test('$backend decision model scope is enforced by the runtime', () async {
      await scenario(backend: backend, configured: true);
    });
  }
  test(
    'AgentOS without a decision selection keeps main-model routing',
    () async {
      await scenario(configured: false);
    },
  );
  test(
    'AgentOS falls back on invalid decision output and accounts both responses',
    () async {
      await scenario(invalid: true);
    },
  );
  test('AgentOS falls back on unavailable decision service', () async {
    await scenario(unavailable: true);
  });
  test('invalid decision usage still enforces the hard run budget', () async {
    await scenario(invalid: true, tokenLimit: 1);
  });
}

Future<void> scenario({
  String backend = 'agentos',
  bool resend = false,
  bool configured = true,
  bool invalid = false,
  bool unavailable = false,
  bool empty = false,
  bool mainEmpty = false,
  int tokenLimit = 0,
}) async {
  final dir = await Directory.systemTemp.createTemp('skill-decision-');
  final store = await JsonlHarnessStorage.open('${dir.path}/state.sqlite');
  final library = await LocalSkillLibrary.open('${dir.path}/skills.json');
  final typed = _Decision(
    invalid: invalid,
    unavailable: unavailable,
    empty: empty,
  );
  final chat = _ChatRouter(empty: mainEmpty);
  final task = _Task();
  final tools = CallbackToolProvider([]);
  final runtime = HarnessRuntimeManager(
    storage: store,
    toolCatalog: tools,
    toolRouter: tools,
    skillLibrary: library,
    skillRoutingModelExecutor: chat,
    skillDecisionModelExecutor: SystemOneSkillRoutingExecutor(
      decisionModel: typed,
    ),
    workerId: 'test',
    backendFactory: (id) async => HarnessBackend(id: id, modelExecutor: task),
  );
  try {
    await runtime.start(backend);
    final handle = await runtime.engine.start(
      HarnessRequest(
        requestId: 'request',
        threadId: 'thread',
        goal: 'Research sources',
        limits: RunLimits(maxTotalTokens: tokenLimit),
        llmConfig: LLMConfig(model: 'main', baseUrl: 'http://model.test/v1'),
        decisionModelConfig: configured
            ? DecisionModelConfig(
                modelId: 'small-decision',
                contextWindowSize: 32768,
                toolSelectionEnabled: false,
              )
            : null,
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 5));
    if (tokenLimit > 0) {
      expect(result.status, RunStatus.failed);
      expect(result.error!.code, contains('budget'));
      expect(typed.calls, 1);
      expect(chat.requests, isEmpty);
      expect(task.calls, 0);
      return;
    }
    expect(result.error, isNull);
    expect(result.status, RunStatus.completed);
    final attemptedDecision = backend == 'agentos' && configured;
    final usedDecision =
        attemptedDecision && !invalid && !unavailable && !empty;
    expect(typed.calls, attemptedDecision ? 1 : 0);
    expect(chat.requests.length, usedDecision ? 0 : 1);
    expect(task.calls, 1);
    expect(
      result.skillActivation!.selectedReferences
          .map((skill) => skill.skillId)
          .toList(),
      mainEmpty ? [] : ['harness.research'],
    );
    expect(
      result.skillActivation!.routing['mode'],
      usedDecision ? 'decision_model' : 'semantic',
    );
    expect(
      result.summary!.modelInputTokens,
      (attemptedDecision && !unavailable ? 4 : 0) + (usedDecision ? 0 : 3),
    );
    if (attemptedDecision && !unavailable) {
      final fp = result.skillActivation!.routing['fingerprint'];
      final receipt = await store.modelCallReceiptStore.loadModelReceipt(
        '${handle.runId}:skill-route:decision:small-decision:$fp',
      );
      expect(receipt!.status, ModelReceiptStatus.completed);
      expect(receipt.model, 'small-decision');
    }
    if (chat.requests.isNotEmpty)
      expect(
        (await store.modelCallReceiptStore.loadModelReceipt(
          chat.requests.single.idempotencyKey!,
        ))!.status,
        ModelReceiptStatus.completed,
      );
    if (resend) {
      final completed = runtime.engine
          .subscribe('thread')
          .firstWhere(
            (event) =>
                event.type == HarnessEventType.runCompleted &&
                event.runId != handle.runId,
          );
      await runtime.engine.submit(
        EditLatestAndResend(
          commandId: 'edit',
          threadId: 'thread',
          newInput: 'Research updated sources',
        ),
      );
      final event = await completed.timeout(const Duration(seconds: 5));
      final replacement = await (runtime.engine as HarnessResultReader)
          .readRunResult(event.runId!);
      expect(replacement!.status, RunStatus.completed);
      expect(replacement.skillActivation!.routing['mode'], 'decision_model');
      expect(typed.calls, 2);
      expect(chat.requests, isEmpty);
    }
  } finally {
    await runtime.close();
    store.close();
    await dir.delete(recursive: true);
  }
}

class _Decision implements DecisionModel {
  int calls = 0;
  final bool invalid;
  final bool unavailable;
  final bool empty;
  _Decision({
    required this.invalid,
    required this.unavailable,
    this.empty = false,
  });
  @override
  Future<SystemOneResult> systemOne({
    required Object? state,
    required Map<String, SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) async {
    calls++;
    expect(model, 'small-decision');
    expect(jsonEncode(state), isNot(contains('# Research and synthesis')));
    if (unavailable) throw StateError('Service unavailable');
    final candidates = (state as Map)['candidates'] as List;
    return SystemOneResult(
      model: model!,
      usage: const SystemOneUsage(inputTokens: 4, outputTokens: 1),
      raw: {},
      answers: {
        if (!invalid)
          for (var index = 0; index < candidates.length; index++)
            'skill_$index': SystemOneScoreAnswer(
              score:
                  !empty &&
                      (candidates[index] as Map)['skillId'] ==
                          'harness.research'
                  ? 2
                  : 0,
              confidence: 1,
              legend: {},
              probabilities: {},
              raw: {},
            ),
      },
    );
  }

  @override
  void close() {}
}

class _ChatRouter implements ModelExecutor {
  final bool empty;
  _ChatRouter({this.empty = false});
  final requests = <ModelRequest>[];
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    expect(request.llmConfig.model, 'main');
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: empty
            ? '{"skillIds":[],"reason":"No workflow needed"}'
            : '{"skillIds":["harness.research"],"reason":"Research requested"}',
      ),
      finishReason: ModelFinishReason.stop,
      usage: const ModelUsage(inputTokens: 3, outputTokens: 1, totalTokens: 4),
    );
  }
}

class _Task implements ModelExecutor {
  int calls = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    expect(request.llmConfig.model, 'main');
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

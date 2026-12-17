import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:dart_openai_sdk/dart_openai_sdk.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'DNS access failure pauses and Resume continues without a user message',
    () async {
      final transport = _AccessTransport();
      final receipts = InMemoryModelCallReceiptStore();
      final engine = InMemoryHarnessEngine(
        modelExecutor: DartOpenAIModelExecutor(transport: transport),
        modelCallReceiptStore: receipts,
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: RuntimeToolRouter(_NoTools()),
      );
      addTearDown(engine.dispose);
      final handle = await engine.start(
        HarnessRequest(
          threadId: 'access',
          requestId: 'access',
          goal: 'answer',
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      await engine
          .subscribe('access')
          .firstWhere((e) => e.type == HarnessEventType.runPaused)
          .timeout(const Duration(seconds: 2));
      final paused = (await engine.readRunResult(handle.runId))!;
      expect(paused.status, RunStatus.paused);
      expect(paused.error?.code, 'model_provider_transient');
      expect(
        (await receipts.listModelReceipts(runId: handle.runId)).single.status,
        ModelReceiptStatus.retryable,
      );
      await engine.submit(
        ResumeRun(
          commandId: 'resume-access',
          threadId: 'access',
          targetRunId: handle.runId,
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 2));
      expect(result.status, RunStatus.completed);
      expect(result.output, 'Recovered');
      expect(transport.calls, 2);
    },
  );

  test(
    'a new turn uses its selected model after stopping the paused run',
    () async {
      final transport = _AccessTransport();
      final engine = InMemoryHarnessEngine(
        modelExecutor: DartOpenAIModelExecutor(transport: transport),
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: RuntimeToolRouter(_NoTools()),
      );
      addTearDown(engine.dispose);
      final oldRun = await engine.start(
        HarnessRequest(
          threadId: 'switch-model',
          requestId: 'switch-model',
          goal: 'original message',
          llmConfig: LLMConfig(model: 'doubao-web'),
        ),
      );
      await engine
          .subscribe('switch-model')
          .firstWhere((event) => event.type == HarnessEventType.runPaused)
          .timeout(const Duration(seconds: 2));
      final paused = (await engine.readRunSummary(oldRun.runId))!;
      expect(HarnessRunSummary.fromJson(paused.toJson()).modelId, 'doubao-web');
      await engine.submit(
        StopTurn(
          commandId: 'stop-original',
          threadId: 'switch-model',
          targetTurnId: paused.turnId!,
        ),
      );
      expect(
        (await oldRun.result.timeout(const Duration(seconds: 2))).status,
        RunStatus.cancelled,
      );

      final newRun = await engine.submit(
        SubmitTurn(
          commandId: 'send-with-deepseek',
          threadId: 'switch-model',
          input: 'new message',
          llmConfigOverride: LLMConfig(model: 'deepseek-web'),
        ),
      );
      expect(newRun.runId, isNot(oldRun.runId));
      await engine
          .subscribe('switch-model')
          .firstWhere((event) => event.type == HarnessEventType.runCompleted)
          .timeout(const Duration(seconds: 2));
      final thread = (await engine.readThread('switch-model'))!;
      expect(transport.models, ['doubao-web', 'deepseek-web']);
      expect(
        thread.runSummaries.map((summary) => summary.modelId),
        transport.models,
      );
      expect(
        thread.messages
            .where((message) => message.role == AgentMessageRole.user)
            .map((message) => message.content),
        ['original message', 'new message'],
      );
    },
  );

  for (final partial in [false, true]) {
    test(
      'ambiguous gateway error preserves reconciliation fence (partial=$partial)',
      () async {
        final transport = _AccessTransport(
          partial: partial,
          ambiguous: !partial,
        );
        final receipts = InMemoryModelCallReceiptStore();
        final executor = ModelExecutionCoordinator(
          DartOpenAIModelExecutor(transport: transport),
          store: receipts,
        );
        final request = ModelRequest(
          idempotencyKey: 'gateway',
          messages: [
            AgentMessage(role: AgentMessageRole.user, content: 'test'),
          ],
          llmConfig: LLMConfig(model: 'test'),
        );
        await expectLater(
          executor.complete(request, events: (_) async {}),
          throwsA(
            isA<ModelProviderFailure>().having(
              (e) => e.safeToFailover,
              'safeToFailover',
              false,
            ),
          ),
        );
        expect(
          (await receipts.loadModelReceipt('gateway'))!.status,
          ModelReceiptStatus.failed,
        );
        await expectLater(
          executor.complete(request, events: (_) async {}),
          throwsA(isA<ModelReceiptReconciliationRequired>()),
        );
      },
    );
  }

  test(
    'SDK omits legacy empty assistant messages but retains tool-only pairs',
    () async {
      final client = MockClient((request) async {
        final messages = (jsonDecode(request.body) as Map)['messages'] as List;
        expect(messages, hasLength(4));
        expect(messages[1]['tool_calls'], hasLength(1));
        expect(messages[2]['tool_call_id'], 'call-old');
        return http.Response(
          jsonEncode({
            'id': 'ok',
            'object': 'chat.completion',
            'created': 1,
            'model': 'test',
            'choices': [
              {
                'index': 0,
                'finish_reason': 'stop',
                'message': {'role': 'assistant', 'content': 'OK'},
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      await DartOpenAISdkTransport(httpClient: client).complete(
        ModelRequest(
          llmConfig: LLMConfig(
            model: 'test',
            baseUrl: 'http://model.test/v1',
            apiKey: 'test-key',
          ),
          messages: [
            AgentMessage(role: AgentMessageRole.user, content: 'task'),
            AgentMessage(
              role: AgentMessageRole.assistant,
              metadata: {'reasoningContent': 'private analysis'},
            ),
            AgentMessage(role: AgentMessageRole.assistant, content: '  '),
            AgentMessage(
              role: AgentMessageRole.assistant,
              metadata: {
                'functionCalls': [
                  FunctionCall(
                    id: 'call-old',
                    name: 'read',
                    arguments: {},
                  ).toJson(),
                ],
              },
            ),
            AgentMessage(
              role: AgentMessageRole.tool,
              toolCallId: 'call-old',
              content: 'result',
            ),
            AgentMessage(role: AgentMessageRole.user, content: 'continue'),
          ],
        ),
      );
    },
  );

  for (final answerOnRetry in [false, true]) {
    test(
      'reasoning-only output gets a bounded retry, never empty success ($answerOnRetry)',
      () async {
        final transport = _EmptyTransport(answerOnRetry);
        final result = await const HarnessAgentLoop().run(
          AgentLoopRequest(
            goal: 'answer',
            llmConfig: LLMConfig(model: 'test'),
            limits: const RunLimits(maxAgentTurns: 1),
          ),
          modelExecutor: DartOpenAIModelExecutor(transport: transport),
          contextManager: const BudgetedContextManager(),
          toolCatalog: InMemoryToolCatalog([]),
          toolSelector: const BudgetedToolSelector(),
          toolRouter: RuntimeToolRouter(_NoTools()),
          events: (_) async {},
        );
        expect(transport.calls, 2);
        expect(
          result.exitReason,
          answerOnRetry
              ? AgentLoopExitReason.completed
              : AgentLoopExitReason.paused,
        );
        expect(result.messages.where((m) => m.isEmptyAssistant), isEmpty);
        if (answerOnRetry) {
          expect(result.finalMessage?.content, 'Answer');
        } else {
          expect(result.error?.code, 'model_empty_response');
        }
      },
    );
  }
}

class _AccessTransport implements DartOpenAIChatTransport {
  final bool partial;
  final bool ambiguous;
  int calls = 0;
  final models = <String>[];
  _AccessTransport({this.partial = false, this.ambiguous = false});
  @override
  Future<ModelResponse> complete(ModelRequest request) =>
      throw UnimplementedError();
  @override
  Stream<DartOpenAIChatChunk> stream(ModelRequest request) async* {
    calls++;
    models.add(request.llmConfig.model);
    if (calls == 1) {
      if (partial) yield DartOpenAIChatChunk(text: 'partial');
      throw RequestFailedException(
        ambiguous
            ? 'Bad gateway'
            : 'SocketException: Failed host lookup: model.test',
        502,
      );
    }
    yield DartOpenAIChatChunk(text: 'Recovered', finishReason: 'stop');
  }
}

class _EmptyTransport implements DartOpenAIChatTransport {
  final bool answerOnRetry;
  int calls = 0;
  _EmptyTransport(this.answerOnRetry);
  @override
  Future<ModelResponse> complete(ModelRequest request) =>
      throw UnimplementedError();
  @override
  Stream<DartOpenAIChatChunk> stream(ModelRequest request) async* {
    calls++;
    yield DartOpenAIChatChunk(
      text: answerOnRetry && calls > 1 ? 'Answer' : '',
      reasoning: 'analysis only',
      finishReason: 'stop',
    );
  }
}

class _NoTools implements ToolRuntime {
  @override
  Future<ToolReturn> call(String id, FunctionCall call) =>
      throw UnimplementedError();
  @override
  Future<void> streamCall(
    String id,
    FunctionCall call,
    ToolStreamEventHandler handler,
  ) => throw UnimplementedError();
}

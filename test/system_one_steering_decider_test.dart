import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:test/test.dart';

void main() {
  SteeringDecisionRequest request([String text = '只看最近十条']) =>
      SteeringDecisionRequest(threadId: 't', runId: 'r', newMessage: text);
  SteeringRunContext context({
    bool allowed = true,
    String status = 'running',
    int window = 4096,
  }) => SteeringRunContext(
    threadId: 't',
    runId: 'r',
    contextRevision: '4',
    status: status,
    automaticSteeringAllowed: allowed,
    decisionModel: DecisionModelConfig(
      modelId: 'decision',
      contextWindowSize: window,
    ),
    originalRequest: '查看最近群聊',
    currentRequest: '不要发送消息',
    appliedSteers: ['不要发送消息'],
    messages: [
      AgentMessage(role: AgentMessageRole.user, content: '找群聊'),
      AgentMessage(role: AgentMessageRole.assistant, content: '已找到群聊'),
    ],
    process: [
      {'kind': 'reasoning', 'detail': 'PRIVATE_REASONING'},
      {
        'kind': 'toolResult',
        'detail': {
          'text': 'window not found',
          'images': ['PRIVATE_IMAGE'],
        },
      },
    ],
  );
  test(
    'headless policy packs bounded server history and omits reasoning/media',
    () {
      final decider = SystemOneSteeringDecider(decisionModel: _Model());
      final state = decider.buildState(request(), context());
      expect(state!['newMessage'], '只看最近十条');
      expect(state['recentConversation'], [
        {'user': '找群聊', 'assistant': '已找到群聊'},
      ]);
      expect(jsonEncode(state), contains('window not found'));
      expect(jsonEncode(state), isNot(contains('PRIVATE_')));
      expect(decider.buildState(request('新指令' * 2000), context()), isNull);
    },
  );
  test(
    'server permissions and target reject before contacting model',
    () async {
      final model = _Model();
      final decider = SystemOneSteeringDecider(decisionModel: model);
      expect(
        (await decider.decide(request(), context(allowed: false))).reason,
        'review_mode',
      );
      expect(
        (await decider.decide(request(), context(status: 'paused'))).reason,
        'not_running',
      );
      expect(
        (await decider.decide(
          SteeringDecisionRequest(
            threadId: 't',
            runId: 'other',
            newMessage: 'change',
          ),
          context(),
        )).reason,
        'target_changed',
      );
      expect(model.calls, 0);
    },
  );
  test(
    'choice thresholds, recorded outcomes and invalid output fail closed',
    () async {
      for (final item in [
        ('steer', 0.95, 'steer'),
        ('steer', 0.4, 'queue'),
        ('uncertain', 1.0, 'queue'),
        ('queue', 1.0, 'queue'),
        ('bogus', 1.0, 'queue'),
      ]) {
        final model = _Model(choice: item.$1, confidence: item.$2);
        final records = <DecisionRecord>[];
        final result = await DecisionCoordinator.withContext(
          DecisionContext(onRecord: records.add),
          () =>
              SystemOneSteeringDecider(decisionModel: model)
                  .decide(request(), context()),
        );
        expect(result.decision, item.$3);
        expect(records.single.outcome, item.$3);
        expect(result.record?.decisionId, records.single.decisionId);
        expect(records.single.inputTokens, 5);
      }
    },
  );
  test('cancellation returns queue and cancels the provider', () async {
    final cancel = Completer<void>();
    final dispatched = Completer<void>();
    final model = _Model(
      onCall: (cancellation) async {
        dispatched.complete();
        await cancellation;
      },
    );
    final result = DecisionCoordinator.withContext(
      DecisionContext(cancellation: cancel.future),
      () =>
          SystemOneSteeringDecider(decisionModel: model)
              .decide(request(), context()),
    );
    await dispatched.future;
    cancel.complete();
    expect((await result).decision, 'queue');
  });
}

final class _Model implements DecisionModel {
  final String choice;
  final double confidence;
  final Future<void> Function(Future<void> cancellation)? onCall;
  int calls = 0;
  _Model({this.choice = 'steer', this.confidence = 0.95, this.onCall});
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
    await onCall?.call(cancellation!);
    return SystemOneResult(
      model: model!,
      answers: {
        'dispatch': SystemOneChoiceAnswer(
          choice: choice,
          confidence: confidence,
          probabilities: const {},
          raw: const {},
        ),
      },
      usage: const SystemOneUsage(inputTokens: 5, outputTokens: 1),
      raw: const {},
    );
  }

  @override
  void close() {}
}

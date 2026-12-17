import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:test/test.dart';

ModelRequest request({int window = 32768}) => ModelRequest(
  llmConfig: LLMConfig(model: 'small-decision', contextWindowSize: window),
  messages: [
    AgentMessage(
      role: AgentMessageRole.user,
      content: jsonEncode({
        'currentRequest': '继续',
        'taskSummary': 'Research before writing',
        'recentConversation': [
          {'role': 'user', 'content': 'Research the sources'},
        ],
        'candidates': [
          for (final id in ['research', 'writing', 'debug', 'data'])
            {'skillId': id, 'name': id, 'description': 'Metadata for $id'},
        ],
        'maxSkills': 3,
      }),
    ),
  ],
);
void main() {
  test('one typed batch ranks candidates and preserves usage without chat instructions', () async {
    final model = _Decision({
      'research': 1.5,
      'writing': 0,
      'debug': 2,
      'data': 1,
    });
    final response = await SystemOneSkillRoutingExecutor(decisionModel: model)
        .complete(request(), events: (_) async {});
    expect(model.calls, 1);
    expect(model.modelId, 'small-decision');
    expect(model.questions, hasLength(4));
    expect(model.questions.values.every((q) => q.type == 'score'), true);
    expect(jsonEncode(model.state), contains('Research the sources'));
    expect(jsonDecode(response.message!.content)['skillIds'], [
      'debug',
      'research',
      'data',
    ]);
    expect(response.usage.totalTokens, 5);
    expect(response.message!.metadata['skillRoutingSource'], 'decision_model');
    expect(response.message!.metadata['skillRoutingNeedsVerification'], false);
  });
  test('valid zero scores request main-model verification', () async {
    final response = await SystemOneSkillRoutingExecutor(
      decisionModel: _Decision({}),
    ).complete(request(), events: (_) async {});
    expect(jsonDecode(response.message!.content)['skillIds'], isEmpty);
    expect(response.message!.metadata['skillRoutingNeedsVerification'], true);
    expect(response.message!.metadata['skillRoutingDecisionValid'], true);
  });
  test(
    'invalid answers preserve billable usage for the fallback ledger',
    () async {
      final response = await SystemOneSkillRoutingExecutor(
        decisionModel: _Decision({}, invalid: true),
      ).complete(request(), events: (_) async {});
      expect(response.message!.metadata['skillRoutingDecisionValid'], false);
      expect(response.usage.inputTokens, 4);
      expect(response.usage.outputTokens, 1);
    },
  );
  test('oversized framing skips the decision request', () async {
    final model = _Decision({});
    await expectLater(
      SystemOneSkillRoutingExecutor(decisionModel: model)
          .complete(request(window: 100), events: (_) async {}),
      throwsFormatException,
    );
    expect(model.calls, 0);
  });
  test('cancel reaches the typed decision transport', () async {
    final model = _Decision({}, blocked: true);
    final executor = SystemOneSkillRoutingExecutor(decisionModel: model);
    final req = request();
    final operation = executor.complete(req, events: (_) async {});
    await model.started.future;
    final settled = expectLater(operation, throwsStateError);
    await executor.cancel(req);
    await settled;
    expect(model.cancelled, true);
  });
}

class _Decision implements DecisionModel {
  final Map<String, double> scores;
  final bool invalid;
  final bool blocked;
  final started = Completer<void>();
  bool cancelled = false;
  int calls = 0;
  String? modelId;
  Object? state;
  Map<String, SystemOneQuestion> questions = {};
  _Decision(this.scores, {this.invalid = false, this.blocked = false});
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
    this.state = state;
    this.questions = questions;
    modelId = model;
    started.complete();
    if (blocked) {
      await cancellation;
      cancelled = true;
      throw StateError('aborted');
    }
    final candidates = (state as Map)['candidates'] as List;
    return SystemOneResult(
      model: model!,
      usage: const SystemOneUsage(inputTokens: 4, outputTokens: 1),
      raw: {},
      answers: {
        if (!invalid)
          for (var index = 0; index < candidates.length; index++)
            'skill_$index': SystemOneScoreAnswer(
              score: scores[(candidates[index] as Map)['skillId']] ?? 0,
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

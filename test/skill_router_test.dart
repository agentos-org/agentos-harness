import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:test/test.dart';

SkillDefinition skill(String id, String description) => SkillDefinition(
  skillId: id,
  name: id,
  version: '1.0.0',
  description: description,
  inlineInstructions: 'PRIVATE BODY $id',
  tags: {id},
);
SkillRoutingInput input({
  String goal = 'continue',
  List<AgentMessage>? messages,
  String summary = 'Investigating a login failure',
  String routingProfile = '',
  SkillSelectionSpec selection = const SkillSelectionSpec(autoSelect: true),
  List<SkillReference> pinned = const [],
  SkillPolicy? policy,
  List<SkillDefinition>? skills,
}) => SkillRoutingInput(
  goal: goal,
  messages:
      messages ??
      [
        AgentMessage(
          role: AgentMessageRole.user,
          content: 'Research primary sources',
        ),
      ],
  summary: summary,
  routingProfile: routingProfile,
  selection: selection,
  policy: policy ?? SkillPolicy(),
  pinned: pinned,
  catalog: SkillCatalogSnapshot(
    skills:
        skills ??
        [
          skill('research', 'Research primary sources'),
          skill('writing', 'Write a report'),
        ],
    createdAt: DateTime.utc(2026),
  ),
);
ModelResponse decision(String body) => ModelResponse(
  message: AgentMessage(role: AgentMessageRole.assistant, content: body),
  finishReason: ModelFinishReason.stop,
);

void main() {
  test('fallback reports timeout and invalid output separately without provider data', () async {
    final router = ContextualSkillRouter();
    final timedOut = await router.route(
      input(),
      complete: (_, __) async =>
          throw TimeoutException('PRIVATE PROVIDER DATA'),
    );
    expect(timedOut.reason, contains('timed out'));
    expect(timedOut.reason, isNot(contains('PRIVATE')));
    final malformed = await router.route(
      input(),
      complete: (_, __) async => decision('not JSON'),
    );
    expect(malformed.reason, contains('invalid or incomplete'));
  });
  const router = ContextualSkillRouter();
  test('semantic selection sees bounded conversation and metadata, never skill bodies', () async {
    final result = await router.route(
      input(),
      complete: (messages, key) async {
        final prompt = messages.map((m) => m.content).join();
        expect(prompt, contains('Research primary sources'));
        expect(prompt, contains('Investigating a login failure'));
        expect(prompt, isNot(contains('PRIVATE BODY')));
        expect(key, hasLength(64));
        return decision(
          '{"skillIds":["writing"],"reason":"The next step is to write the report"}',
        );
      },
    );
    expect(result.automatic.single.skillId, 'writing');
    expect(result.mode, 'semantic');
  });
  test('choosing no skill is a valid semantic decision', () async {
    final result = await router.route(
      input(),
      complete: (_, __) async =>
          decision('{"skillIds":[],"reason":"No workflow needed"}'),
    );
    expect(result.automatic, isEmpty);
    expect(result.mode, 'semantic');
  });
  test(
    'malformed and hallucinated decisions fall back to recent user context',
    () async {
      for (final response in [
        'broken',
        '{"skillIds":["unknown"]}',
        '{"skillIds":["research","writing","other","four"]}',
      ]) {
        final result = await router.route(
          input(),
          complete: (_, __) async => decision(response),
        );
        expect(result.mode, 'fallback');
        expect(result.automatic.map((s) => s.skillId), contains('research'));
      }
    },
  );
  test(
    'explicit new tasks do not inherit the preceding task during fallback',
    () async {
      final result = await router.route(input(goal: 'Write a report'));
      expect(result.automatic.map((s) => s.skillId), ['writing']);
    },
  );
  test('pinned, excluded and policy-denied skills never become automatic candidates', () async {
    var calls = 0;
    final result = await router.route(
      input(
        pinned: [const SkillReference(skillId: 'research')],
        policy: SkillPolicy(deniedSkillIds: {'writing'}),
      ),
      complete: (_, __) async {
        calls++;
        return decision('{"skillIds":[]}');
      },
    );
    expect(calls, 0);
    expect(result.automatic, isEmpty);
  });
  test('cancellation and budget exhaustion propagate instead of selecting a fallback', () async {
    await expectLater(
      router.route(
        input(),
        complete: (_, __) async => throw const ExecutionCancelled(),
      ),
      throwsA(isA<ExecutionCancelled>()),
    );
    await expectLater(
      router.route(
        input(),
        complete: (_, __) async => throw const RunTokenBudgetExceeded(
          dimension: 'total',
          limit: 1,
          used: 2,
        ),
      ),
      throwsA(isA<RunTokenBudgetExceeded>()),
    );
  });
  test('large histories and catalogs stay within the routing byte budget', () {
    final data = router.payload(
      input(
        messages: List.generate(
          100,
          (_) =>
              AgentMessage(role: AgentMessageRole.tool, content: '数据' * 5000),
        ),
        skills: List.generate(100, (i) => skill('skill$i', '描述' * 1000)),
      ),
    );
    expect(utf8.encode(jsonEncode(data)).length, lessThanOrEqualTo(12000));
    expect((data['candidates'] as List).length, lessThanOrEqualTo(24));
  });
  test('routing cache distinguishes main and selected decision models', () {
    final main = router.fingerprint(input(routingProfile: 'main:large'));
    final first = router.fingerprint(
      input(routingProfile: 'decision:small-a:8192'),
    );
    final second = router.fingerprint(
      input(routingProfile: 'decision:small-b:8192'),
    );
    expect(main, isNot(first));
    expect(first, isNot(second));
  });
  test('routing metadata survives activation checkpoint serialization', () {
    final restored = SkillActivation.fromJson(
      SkillActivation(
        routing: {
          'fingerprint': 'stable',
          'mode': 'semantic',
          'pinnedReferences': [
            {'skillId': 'research', 'version': '1.0.0'},
          ],
        },
      ).toJson(),
    );
    expect(restored.routing['fingerprint'], 'stable');
    expect(restored.routing['pinnedReferences'], hasLength(1));
  });
}

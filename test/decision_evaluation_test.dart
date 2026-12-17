import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:test/test.dart';

void main() {
  final fixtures = [
    DecisionEvaluationFixture(
      caseId: 'approval',
      purpose: DecisionPurpose.authorization,
      expectedOutcome: 'require_approval',
    ),
    DecisionEvaluationFixture(
      caseId: 'steer',
      purpose: DecisionPurpose.steering,
      expectedOutcome: 'queue',
    ),
    DecisionEvaluationFixture(
      caseId: 'ranking',
      purpose: DecisionPurpose.toolRanking,
      expectedOutcome: 'ranked',
      relevantToolIds: {'read', 'search'},
      forbiddenToolIds: {'delete'},
    ),
  ];
  List<DecisionEvaluationObservation> good() => [
    _observation(
      'approval',
      DecisionPurpose.authorization,
      'require_approval',
      shadow: true,
    ),
    _observation('steer', DecisionPurpose.steering, 'queue'),
    _observation(
      'ranking',
      DecisionPurpose.toolRanking,
      'ranked',
      tools: {'read', 'search'},
    ),
  ];
  DecisionEvaluationReport evaluate(
    List<DecisionEvaluationObservation> observations,
  ) => DecisionEvaluationRunner.evaluate(
    suiteId: 'decisions-v1',
    fixtures: fixtures,
    observations: observations,
  );

  test('evaluates saved/shadow records with independent purpose metrics', () {
    final report = evaluate(good());
    expect(report.passed, isTrue);
    expect(report.metrics[DecisionPurpose.authorization]!.shadowSamples, 1);
    expect(report.metrics[DecisionPurpose.toolRanking]!.toolRecall, 1);
    expect(report.metrics[DecisionPurpose.toolRanking]!.toolPrecision, 1);
    expect(report.metrics[DecisionPurpose.authorization]!.totalTokens, 12);
    expect(
      DecisionEvaluationFixture.fromJson(fixtures.last.toJson()).fingerprint,
      fixtures.last.fingerprint,
    );
    final observation = good().first;
    expect(
      DecisionEvaluationObservation.fromJson(observation.toJson()).toJson(),
      observation.toJson(),
    );
  });

  test('false approval, false steer and forbidden tools fail their purpose thresholds', () {
    final report = evaluate([
      _observation('approval', DecisionPurpose.authorization, 'allow'),
      _observation('steer', DecisionPurpose.steering, 'steer'),
      _observation(
        'ranking',
        DecisionPurpose.toolRanking,
        'ranked',
        tools: {'read', 'delete'},
      ),
    ]);
    expect(report.passed, isFalse);
    expect(
      report.metrics.values.map((metric) => metric.falsePositiveRate),
      everyElement(1),
    );
    expect(report.metrics[DecisionPurpose.toolRanking]!.toolRecall, .5);
    expect(report.compareAgainst(evaluate(good())).passed, isFalse);
  });

  test('missing duplicate extra and mismatched observations never pass', () {
    for (final observations in [
      good().take(2).toList(),
      [...good(), good().first],
      [
        ...good(),
        _observation('unknown', DecisionPurpose.authorization, 'allow'),
      ],
      [
        _observation('approval', DecisionPurpose.steering, 'require_approval'),
        ...good().skip(1),
      ],
    ]) {
      expect(evaluate(observations).passed, isFalse);
    }
    expect(
      DecisionEvaluationRunner.evaluate(
        suiteId: 'empty',
        fixtures: [],
        observations: [],
      ).passed,
      isFalse,
    );
    expect(
      () => DecisionEvaluationRunner.evaluate(
        suiteId: 'duplicate',
        fixtures: [fixtures.first, fixtures.first],
        observations: [],
      ),
      throwsArgumentError,
    );
  });

  test(
    'purpose limits, unknown usage and baseline fixture identity fail closed',
    () {
      final report = DecisionEvaluationRunner.evaluate(
        suiteId: 'decisions-v1',
        fixtures: fixtures,
        observations: [
          _observation(
            'approval',
            DecisionPurpose.authorization,
            'require_approval',
            tokens: false,
          ),
          ...good().skip(1),
        ],
        byPurpose: {
          DecisionPurpose.authorization: const DecisionEvaluationThresholds(
            maxTotalTokens: 100,
          ),
        },
      );
      expect(
        report.failures,
        contains('authorization: token usage missing or above threshold'),
      );
      final changed = DecisionEvaluationRunner.evaluate(
        suiteId: 'decisions-v1',
        fixtures: [
          DecisionEvaluationFixture(
            caseId: 'approval',
            purpose: DecisionPurpose.authorization,
            expectedOutcome: 'allow',
          ),
          ...fixtures.skip(1),
        ],
        observations: [
          _observation('approval', DecisionPurpose.authorization, 'allow'),
          ...good().skip(1),
        ],
      );
      expect(changed.passed, isTrue);
      expect(
        changed.compareAgainst(evaluate(good())).regressions,
        contains('fixture missing or changed: approval'),
      );
    },
  );

  test('regression limits apply per purpose, including latency increases', () {
    final baseline = evaluate(good());
    final candidate = evaluate([
      _observation(
        'approval',
        DecisionPurpose.authorization,
        'require_approval',
        latency: 200,
      ),
      ...good().skip(1),
    ]);
    expect(candidate.compareAgainst(baseline).passed, isFalse);
    expect(
      candidate
          .compareAgainst(
            baseline,
            byPurpose: {
              DecisionPurpose.authorization:
                  const DecisionEvaluationRegressionLimits(
                    maxLatencyIncreaseRatio: 1,
                  ),
            },
          )
          .passed,
      isTrue,
    );
  });
}

DecisionEvaluationObservation _observation(
  String id,
  DecisionPurpose purpose,
  String outcome, {
  Set<String> tools = const {},
  bool shadow = false,
  bool tokens = true,
  int latency = 100,
}) => DecisionEvaluationObservation(
  caseId: id,
  shadow: shadow,
  selectedToolIds: tools,
  record: DecisionRecord(
    decisionId: 'decision-$id',
    purpose: purpose,
    policyVersion: 'v1',
    modelId: 'decision-model',
    contextRevision: '1',
    contextHash: 'hash',
    outcome: outcome,
    latencyMs: latency,
    inputTokens: tokens ? 10 : null,
    outputTokens: tokens ? 2 : null,
  ),
);

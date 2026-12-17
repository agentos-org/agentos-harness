import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:test/test.dart';

void main() {
  test('empty and duplicate suites reject before any execution', () async {
    var calls = 0;
    Future<HarnessEvaluationObservation> execute(
      HarnessEvaluationCase _,
    ) async {
      calls++;
      return _observation();
    }

    await expectLater(
      HarnessEvaluationRunner.run(cases: [], execute: execute),
      throwsArgumentError,
    );
    await expectLater(
      HarnessEvaluationRunner.run(
        cases: [
          HarnessEvaluationCase(caseId: 'same'),
          HarnessEvaluationCase(caseId: 'same'),
        ],
        execute: execute,
      ),
      throwsArgumentError,
    );
    expect(calls, 0);
    expect(HarnessEvaluationReport(cases: []).passed, isFalse);
  });

  test(
    'baseline comparison rejects omitted cases and suite identity changes',
    () async {
      Future<HarnessEvaluationReport> run(
        List<String> ids, {
        String suite = 'suite',
      }) => HarnessEvaluationRunner.run(
        suiteId: suite,
        cases: ids.map((id) => HarnessEvaluationCase(caseId: id)),
        execute: (_) async => _observation(),
      );
      final baseline = await run(['a', 'b']);
      final missing = await run(['a']);
      expect(missing.passed, isTrue);
      expect(
        missing.compareAgainst(baseline).regressions,
        contains('candidate omitted cases: b'),
      );
      expect(
        (await run(['a', 'b'], suite: 'other')).compareAgainst(baseline).passed,
        isFalse,
      );
      expect(
        (await run(['a', 'b', 'c'])).compareAgainst(baseline).passed,
        isFalse,
      );
    },
  );

  test('manually assembled duplicate reports cannot pass comparison', () {
    final result = HarnessEvaluationCaseResult(
      caseId: 'same',
      passed: true,
      failures: [],
      observation: _observation(),
    );
    final invalid = HarnessEvaluationReport(cases: [result, result]);
    expect(invalid.passed, isFalse);
    expect(
      invalid.compareAgainst(HarnessEvaluationReport(cases: [result])).passed,
      isFalse,
    );
  });
}

HarnessEvaluationObservation _observation() => HarnessEvaluationObservation(
  result: HarnessResult(
    runId: 'run',
    status: RunStatus.completed,
    output: 'done',
  ),
);

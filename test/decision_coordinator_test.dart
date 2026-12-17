import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:test/test.dart';

void main() {
  const policy = DecisionPolicy(
    version: 'test-v1',
    timeout: Duration(seconds: 1),
  );
  test(
    'records stable context identity, usage and purpose without raw data',
    () async {
      final records = <DecisionRecord>[];
      final coordinator = DecisionCoordinator(onRecord: records.add);
      for (final state in [
        {'secret': 'private', 'a': 1},
        {'a': 1, 'secret': 'private'},
      ]) {
        await DecisionCoordinator.withContext(
          DecisionContext(threadId: 't', runId: 'r', contextRevision: '3'),
          () => coordinator.execute(
            purpose: DecisionPurpose.authorization,
            policy: policy,
            modelId: 'm',
            state: state,
            invoke: (_, __) async => 'allow',
            assess: (value) => DecisionAssessment(value),
            usage: (_) => (inputTokens: 5, outputTokens: 1),
          ),
        );
      }
      expect(records[0].contextHash, records[1].contextHash);
      expect(records[0].inputTokens, 5);
      expect(records[0].contextRevision, '3');
      expect(records[0].toJson().toString(), isNot(contains('private')));
      expect(
        DecisionRecord.fromJson(records[0].toJson()).toJson(),
        records[0].toJson(),
      );
    },
  );

  test('refreshed scopes bind each decision to the latest revision and release listeners', () async {
    var revision = 1;
    var released = 0;
    final records = <DecisionRecord>[];
    await DecisionCoordinator.withContext(
      DecisionContext(
        refresh: () {
          final captured = revision;
          return DecisionContext(
            contextRevision: '$captured',
            isCurrent: () => captured == revision,
            dispose: () => released++,
            onRecord: records.add,
          );
        },
      ),
      () async {
        for (var i = 0; i < 2; i++) {
          await const DecisionCoordinator().execute(
            purpose: DecisionPurpose.steering,
            policy: policy,
            modelId: 'm',
            state: {},
            invoke: (_, __) async => 'queue',
            assess: DecisionAssessment.new,
          );
          revision++;
        }
      },
    );
    expect(records.map((record) => record.contextRevision), ['1', '2']);
    expect(released, 2);
  });

  test(
    'cancellation reaches transport and late answers cannot grant authority',
    () async {
      final cancel = Completer<void>();
      final answer = Completer<String>();
      final dispatched = Completer<void>();
      var transportCancelled = false;
      final records = <DecisionRecord>[];
      final future = DecisionCoordinator.withContext(
        DecisionContext(cancellation: cancel.future),
        () => DecisionCoordinator(onRecord: records.add).execute(
          purpose: DecisionPurpose.authorization,
          policy: policy,
          modelId: 'm',
          state: {},
          invoke: (cancellation, _) {
            cancellation.then((_) => transportCancelled = true);
            dispatched.complete();
            return answer.future;
          },
          assess: DecisionAssessment.new,
        ),
      );
      final assertion = expectLater(
        future,
        throwsA(
          isA<DecisionUnavailable>().having(
            (e) => e.reason,
            'reason',
            'cancelled',
          ),
        ),
      );
      await dispatched.future;
      cancel.complete();
      await assertion;
      answer.complete('allow');
      await Future<void>.delayed(Duration.zero);
      expect(transportCancelled, true);
      expect(records.single.outcome, 'fallback');
      expect(records.single.fallbackReason, 'cancelled');
    },
  );

  test('shared budget stops calls before transport and revision guard rejects stale answers', () async {
    final budget = DecisionBudget(maxCalls: 1);
    final records = <DecisionRecord>[];
    var calls = 0;
    Future<String> execute() =>
        DecisionCoordinator(onRecord: records.add).execute(
          purpose: DecisionPurpose.toolRanking,
          policy: policy,
          modelId: 'm',
          state: {},
          invoke: (_, __) async {
            calls++;
            return 'ranked';
          },
          assess: DecisionAssessment.new,
        );
    await DecisionCoordinator.withContext(
      DecisionContext(budget: budget),
      () async {
        await execute();
        await expectLater(
          execute(),
          throwsA(
            isA<DecisionUnavailable>().having(
              (e) => e.reason,
              'reason',
              'budget_exhausted',
            ),
          ),
        );
      },
    );
    expect(calls, 1);
    var current = true;
    await expectLater(
      DecisionCoordinator.withContext(
        DecisionContext(isCurrent: () => current),
        () => const DecisionCoordinator().execute(
          purpose: DecisionPurpose.steering,
          policy: policy,
          modelId: 'm',
          state: {},
          invoke: (_, __) async {
            current = false;
            return 'steer';
          },
          assess: DecisionAssessment.new,
        ),
      ),
      throwsA(
        isA<DecisionUnavailable>().having(
          (e) => e.reason,
          'reason',
          'stale_context',
        ),
      ),
    );
  });
}

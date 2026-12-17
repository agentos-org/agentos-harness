import 'dart:async';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

/// A process that was killed mid-Run (Windows has no graceful SIGTERM) leaves
/// its Run lease behind. Restoring the Thread must still succeed: the host may
/// not fail to start because of a lease owned by a dead process.
void main() {
  for (final kind in _StoreKind.values) {
    group('restart recovery with a leftover Run lease (${kind.name})', () {
      late ManualHarnessClock clock;
      late _Fixture fixture;

      setUp(() async {
        clock = ManualHarnessClock(DateTime.utc(2026));
        fixture = await _Fixture.create(kind, clock);
        addTearDown(fixture.dispose);
      });

      test(
        'expired lease: restore succeeds, pauses and resumes the run',
        () async {
          await fixture.seedInterruptedRun(
            leaseDuration: const Duration(seconds: 30),
          );
          clock.advance(const Duration(minutes: 1));

          final engine = await fixture.restore();

          final paused = await fixture.pausedEvents();
          expect(paused, hasLength(1));
          expect(paused.single.payload['reason'], 'recovered_after_restart');
          // The automatic resume only works when the recovery released the
          // lease it took over to commit the pause.
          await _expectCompleted(engine);
          await fixture.expectLeaseFree();
        },
      );

      test('live lease: restore succeeds, the run is recovered once the '
          'previous owner expires', () async {
        await fixture.seedInterruptedRun(
          leaseDuration: const Duration(minutes: 5),
        );

        final engine = await fixture.restore();

        // The old owner may still be alive: nothing is written yet and the
        // saved Run is left untouched.
        expect(await fixture.pausedEvents(), isEmpty);
        expect(
          (await fixture.persistence.loadCheckpoint(_threadId))!
              .runs
              .single
              .status,
          RunStatus.running,
        );

        clock.advance(const Duration(minutes: 6));
        await _eventually(
          () async => (await fixture.pausedEvents()).isNotEmpty,
        );

        expect(
          (await fixture.pausedEvents()).single.payload['reason'],
          'recovered_after_restart',
        );
        await _expectCompleted(engine);
        await fixture.expectLeaseFree();
      });

      test('disposing the engine cancels the deferred recovery', () async {
        await fixture.seedInterruptedRun(
          leaseDuration: const Duration(minutes: 5),
        );
        final engine = await fixture.restore();
        await engine.dispose();

        clock.advance(const Duration(minutes: 6));
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(await fixture.pausedEvents(), isEmpty);
      });
    });
  }
}

const _threadId = 'thread-restore';
const _runId = 'run-restore';

enum _StoreKind { inMemory, jsonl }

final class _Fixture {
  final _StoreKind kind;
  final ManualHarnessClock clock;
  final HarnessPersistence persistence;
  final RunLeaseStore leases;
  final Directory? directory;
  final _engines = <InMemoryHarnessEngine>[];

  _Fixture._(
    this.kind,
    this.clock,
    this.persistence,
    this.leases,
    this.directory,
  );

  static Future<_Fixture> create(
    _StoreKind kind,
    ManualHarnessClock clock,
  ) async {
    switch (kind) {
      case _StoreKind.inMemory:
        final store = InMemoryHarnessPersistence(clock: clock);
        return _Fixture._(kind, clock, store, store, null);
      case _StoreKind.jsonl:
        final directory = await Directory.systemTemp.createTemp(
          'harness-restart-lease-',
        );
        final journal = JsonlHarnessPersistence(
          directory.path,
          leaseStore: JsonFileHarnessPersistence(
            '${directory.path}/.control',
            clock: clock,
          ),
        );
        return _Fixture._(kind, clock, journal, journal.leaseStore, directory);
    }
  }

  Future<void> dispose() async {
    for (final engine in _engines) {
      await engine.dispose();
    }
    await directory?.delete(recursive: true);
  }

  /// Writes what a killed process leaves behind: a Run that was still
  /// running, the lease it owned and the journal head.
  Future<void> seedInterruptedRun({required Duration leaseDuration}) async {
    final lease = await leases.acquireRunLease(
      _runId,
      workerId: 'crashed-worker',
      leaseDuration: leaseDuration,
    );
    final config = LLMConfig(model: 'restore-model', maxTokens: 512);
    await persistence.saveCheckpoint(
      HarnessCheckpoint(
        threadId: _threadId,
        defaultConfig: config,
        configVersion: 1,
        sequence: 1,
        turns: [
          HarnessTurnCheckpoint(
            turnId: 'turn-restore',
            threadId: _threadId,
            input: 'resume this',
            status: TurnStatus.running,
            config: config,
            configVersion: 1,
            initialMessages: [
              AgentMessage(role: AgentMessageRole.user, content: 'resume this'),
            ],
          ),
        ],
        runs: [
          HarnessRunCheckpoint(
            runId: _runId,
            turnId: 'turn-restore',
            status: RunStatus.running,
            config: config,
            configVersion: 1,
            runLeaseId: lease!.leaseId,
            messages: [
              AgentMessage(role: AgentMessageRole.user, content: 'resume this'),
            ],
          ),
        ],
      ),
    );
    await persistence.appendEvent(
      HarnessEvent(
        eventId: '$_threadId:event:1',
        threadId: _threadId,
        sequence: 1,
        timestamp: DateTime.utc(2026),
        type: HarnessEventType.runStarted,
        lifecycle: EventLifecycle.started,
      ),
    );
  }

  Future<InMemoryHarnessEngine> restore() async {
    final engine = await InMemoryHarnessEngine.restoreFrom(
      persistence: persistence,
      runLeaseStore: leases,
      clock: clock,
      workerId: 'restarted-worker',
      modelExecutor: _ImmediateModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    _engines.add(engine);
    return engine;
  }

  Future<List<HarnessEvent>> pausedEvents() async =>
      (await persistence.readEvents(_threadId))
          .where((event) => event.type == HarnessEventType.runPaused)
          .toList();

  Future<void> expectLeaseFree() async {
    // A finished Run releases its lease in the background.
    RunLease? probe;
    await _eventually(() async {
      probe = await leases.acquireRunLease(
        _runId,
        workerId: 'probe',
        leaseDuration: const Duration(seconds: 1),
      );
      return probe != null;
    });
    await leases.releaseRunLease(probe!);
  }
}

/// An interrupted Run resumes by itself after the recovery pause.
Future<void> _expectCompleted(InMemoryHarnessEngine engine) async {
  final result = await engine
      .waitForRun(_runId)
      .timeout(const Duration(seconds: 3));
  expect(result.status, RunStatus.completed);
  expect(result.output, 'restored');
}

Future<void> _eventually(Future<bool> Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition was not met in time');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

final class _ImmediateModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(
      role: AgentMessageRole.assistant,
      content: 'restored',
    ),
    finishReason: ModelFinishReason.stop,
  );
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async =>
      ToolReturn(id: functionCall.id, result: const {});

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

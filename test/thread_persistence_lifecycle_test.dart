import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:test/test.dart';

void main() {
  for (final kind in ['memory', 'json', 'jsonl']) {
    test(
      '$kind engine deletion survives restore and preserves other threads',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'harness-delete-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final memory = InMemoryHarnessPersistence();
        HarnessPersistence open() => switch (kind) {
          'memory' => memory,
          'json' => JsonFileHarnessPersistence(directory.path),
          _ => JsonlHarnessPersistence(directory.path),
        };
        final store = open();
        await store.saveCheckpoint(_checkpoint('deleted'));
        await store.saveCheckpoint(_checkpoint('retained'));
        await store.appendEvent(
          HarnessEvent(
            eventId: 'event',
            timestamp: DateTime.utc(2026),
            lifecycle: EventLifecycle.completed,
            threadId: 'deleted',
            sequence: 1,
            type: HarnessEventType.runCompleted,
          ),
        );
        final engine = await _restore(store);
        await engine.deleteThread('deleted');
        await engine.deleteThread('deleted');
        expect(await engine.readThread('deleted'), isNull);
        expect(await store.readEvents('deleted'), isEmpty);
        await engine.dispose();
        final restored = await _restore(open());
        addTearDown(restored.dispose);
        expect(
          (await restored.listThreads()).map((thread) => thread.threadId),
          ['retained'],
        );
      },
    );
  }

  test(
    'failed durable deletion retains the in-memory thread for retry',
    () async {
      final store = _FailingStore();
      await store.saveCheckpoint(_checkpoint('thread'));
      final engine = await _restore(store);
      addTearDown(engine.dispose);
      await expectLater(engine.deleteThread('thread'), throwsStateError);
      expect(await engine.readThread('thread'), isNotNull);
      expect(await store.loadCheckpoint('thread'), isNotNull);
      store.failDeletion = false;
      await engine.deleteThread('thread');
      expect(await engine.readThread('thread'), isNull);
    },
  );

  test(
    'JSONL host cleanup runs before checkpoint removal and can retry',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'harness-delete-hook-',
      );
      addTearDown(() => directory.delete(recursive: true));
      var failCleanup = true;
      var calls = 0;
      final store = JsonlHarnessPersistence(
        directory.path,
        beforeDeleteThread: (threadId, checkpoint) async {
          calls++;
          expect(checkpoint?.threadId, 'thread');
          if (failCleanup) throw StateError('retry cleanup');
        },
      );
      await store.saveCheckpoint(_checkpoint('thread'));
      await expectLater(store.deleteThread('thread'), throwsStateError);
      expect(await store.loadCheckpoint('thread'), isNotNull);
      failCleanup = false;
      await store.deleteThread('thread');
      expect(await store.loadCheckpoint('thread'), isNull);
      expect(calls, 2);
    },
  );
}

HarnessCheckpoint _checkpoint(String id) => HarnessCheckpoint(
  threadId: id,
  defaultConfig: LLMConfig(model: 'test'),
  configVersion: 1,
  sequence: 1,
);

Future<InMemoryHarnessEngine> _restore(HarnessPersistence persistence) {
  final tools = CallbackToolProvider([]);
  return InMemoryHarnessEngine.restoreFrom(
    persistence: persistence,
    modelExecutor: _NoModel(),
    toolCatalog: tools,
    toolRouter: tools,
  );
}

final class _NoModel implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) => throw StateError('Deleting an idle thread must not execute a model');
}

final class _FailingStore
    implements HarnessPersistence, HarnessThreadPersistenceLifecycle {
  final delegate = InMemoryHarnessPersistence();
  var failDeletion = true;
  @override
  Future<void> deleteThread(String threadId) async {
    if (failDeletion) throw StateError('storage unavailable');
    await delegate.deleteThread(threadId);
  }

  @override
  Future<void> saveCheckpoint(HarnessCheckpoint checkpoint) =>
      delegate.saveCheckpoint(checkpoint);
  @override
  Future<HarnessCheckpoint?> loadCheckpoint(String threadId) =>
      delegate.loadCheckpoint(threadId);
  @override
  Future<List<HarnessCheckpoint>> loadCheckpoints() =>
      delegate.loadCheckpoints();
  @override
  Future<void> appendEvent(HarnessEvent event) => delegate.appendEvent(event);
  @override
  Future<List<HarnessEvent>> readEvents(
    String threadId, {
    int afterSequence = 0,
  }) => delegate.readEvents(threadId, afterSequence: afterSequence);
}

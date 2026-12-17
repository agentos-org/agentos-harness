import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:test/test.dart';

import 'fixtures/jsonl_other_writer.dart' show thread, epoch, checkpoint, event;

void main() {
  late Directory directory;
  JsonlHarnessPersistence open({int limit = 128, int writers = 32 << 20}) =>
      JsonlHarnessPersistence(
        directory.path,
        maxCacheBytes: limit,
        maxAppendCacheBytes: writers,
      );
  File journal() => directory.listSync().whereType<File>().singleWhere(
    (file) => file.path.endsWith('.jsonl'),
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('jsonl-append-');
  });
  tearDown(() => directory.delete(recursive: true));

  for (final atomic in [false, true]) {
    test(
      'crossing the cache limit keeps writes incremental, atomic=$atomic',
      () async {
        var store = open(limit: 4096);
        Future<bool> append(int n) => atomic
            ? store.commitEventAndCheckpoint(event(n), checkpoint(n))
            : store.appendEventIfNext(event(n));
        expect(await append(1), isTrue);
        expect(journal().lengthSync(), lessThan(store.maxCacheBytes));
        for (var i = 2; i <= 40; i++) {
          expect(await append(i), isTrue);
        }
        expect(journal().lengthSync(), greaterThan(store.maxCacheBytes));
        expect(store.fullReplayCount, 0);
        store = open(limit: 4096);
        for (var i = 41; i <= 60; i++) {
          expect(await append(i), isTrue);
        }
        expect(await append(59), isFalse);
        if (atomic) {
          expect(
            (await store.loadCheckpoint(thread))!.toJson(),
            checkpoint(60).toJson(),
          );
          final last = jsonDecode(journal().readAsLinesSync().last);
          expect(last['type'], 'commit');
          expect(last['checkpoint']['type'], 'patch');
        }
        expect(store.fullReplayCount, 1);
        final events = await store.readRunEvents(
          thread,
          'run',
          afterSequence: 58,
        );
        expect(events.map((e) => e.sequence), [59, 60]);
        final scans = store.fullReplayCount;
        expect(await append(61), isTrue);
        expect(store.fullReplayCount, scans);
      },
    );
  }

  test(
    'exact ID checks, stale sequences, compaction and reuse survive eviction',
    () async {
      var store = open();
      await store.appendEvent(event(1, id: 'custom'));
      expect(await store.appendEventIfNext(event(2)), isTrue);
      expect(await store.appendEventIfNext(event(2, id: 'fresh')), isFalse);
      expect(
        await store.commitEventAndCheckpoint(
          event(3, id: 'custom'),
          checkpoint(3),
        ),
        isFalse,
      );
      expect(await store.loadCheckpoint(thread), isNull);
      expect(
        await store.appendEventIfNext(event(3, id: '$thread:event:2')),
        isFalse,
      );
      expect(await store.compactEvents(thread, throughSequence: 1), 1);
      // A cold scan sees 'custom' before its compaction. Verify the hint
      // against the journal and accept the reuse.
      store = open();
      expect(await store.appendEventIfNext(event(3, id: 'custom')), isTrue);
      expect(store.fullReplayCount, 2);
      expect(await store.appendEventIfNext(event(4, id: 'custom')), isFalse);
      expect(await store.appendEventIfNext(event(4)), isTrue);
      final window = await store.eventWindow(thread);
      expect(window.earliestSequence, 2);
      expect(window.latestSequence, 4);
      expect((await open().readEvents(thread)).map((e) => e.sequence), [
        2,
        3,
        4,
      ]);
      expect(await store.compactEvents(thread, throughSequence: 9), 3);
      expect(await store.appendEventIfNext(event(9)), isFalse);
      expect(await store.appendEventIfNext(event(10)), isTrue);
    },
  );

  test(
    'a replacement with the same size and mtime invalidates the writer',
    () async {
      final store = open();
      await store.appendEvent(event(1));
      final f = journal();
      await f.setLastModified(epoch);
      await store.loadCheckpoint(thread);
      final before = await f.stat();
      final lines = await f.readAsLines();
      lines[1] = jsonEncode({'type': 'event', 'event': event(8).toJson()});
      final temp = File('${f.path}.replacement');
      await temp.writeAsString('${lines.join('\n')}\n', flush: true);
      await temp.setLastModified(before.modified);
      await temp.rename(f.path);
      expect(await f.length(), before.size);
      expect(await f.lastModified(), before.modified);
      expect(await store.appendEventIfNext(event(2)), isFalse);
      expect(await store.appendEventIfNext(event(9)), isTrue);
    },
  );

  test('another process appends and replaces a warm journal', () async {
    final store = open();
    await store.commitEventAndCheckpoint(event(1), checkpoint(1));
    for (final mode in ['append', 'replace']) {
      final child = await Process.run(Platform.resolvedExecutable, [
        '--packages=.dart_tool/package_config.json',
        'test/fixtures/jsonl_other_writer.dart',
        directory.path,
        mode,
      ]);
      expect(child.exitCode, 0, reason: child.stderr.toString());
      final n = mode == 'append' ? 2 : 8;
      expect(await store.appendEventIfNext(event(n)), isFalse);
      expect((await store.loadCheckpoint(thread))!.sequence, n);
      expect(
        await store.commitEventAndCheckpoint(event(n + 1), checkpoint(n + 1)),
        isTrue,
      );
    }
    expect(store.fullReplayCount, 2);
    expect((await open().readEvents(thread)).map((e) => e.sequence), [8, 9]);
    expect((await open().loadCheckpoint(thread))!.sequence, 9);
  });

  test(
    'truncated UTF-8 and a torn commit never advance the checkpoint',
    () async {
      final store = open();
      await store.commitEventAndCheckpoint(
        event(1, size: 140000),
        checkpoint(1),
      );
      final f = journal();
      final bytes = f.lengthSync();
      await store.commitEventAndCheckpoint(event(2), checkpoint(2));
      final file = f.openSync(mode: FileMode.append);
      file.truncateSync(bytes + 25);
      file.writeFromSync([0xf0, 0x9f]);
      file.closeSync();
      expect((await store.loadCheckpoint(thread))!.sequence, 1);
      expect(
        await store.commitEventAndCheckpoint(event(2), checkpoint(2)),
        isTrue,
      );
      expect(f.readAsLinesSync().map(jsonDecode).toList(), hasLength(3));
      final reader = open();
      expect((await reader.loadCheckpoint(thread))!.sequence, 2);
      expect((await reader.readEvents(thread)).map((e) => e.sequence), [1, 2]);
      await f.writeAsString('{"type":"bad"}\n', mode: FileMode.append);
      await expectLater(
        store.appendEventIfNext(event(3)),
        throwsFormatException,
      );
    },
  );

  test('competing writers serialize, replay stays consistent, deletion resets the ID fence', () async {
    final a = open(), b = open();
    await a.appendEvent(event(1));
    final results = await Future.wait([
      a.appendEventIfNext(event(2)),
      b.appendEventIfNext(event(2)),
      a.readEvents(thread).then((events) {
        expect(events.map((e) => e.sequence), [1, 2]);
        return false;
      }),
    ]);
    expect(results.where((r) => r), hasLength(1));
    await b.deleteThread(thread);
    expect(await a.appendEventIfNext(event(1)), isTrue);
    expect((await b.readEvents(thread)).single.sequence, 1);
  });

  test('two tiers honor LRU eviction and zero disables caching', () async {
    final store = open(limit: 800, writers: 1500 * 1024);
    for (final key in ['a', 'b', 'a', 'b']) {
      await store.appendEvent(event(1, key: key));
    }
    expect(store.fullReplayCount, 0);
    await store.appendEvent(event(1, key: 'c', size: 2000));
    await store.appendEvent(event(2, key: 'c'));
    expect(store.fullReplayCount, 0);
    await store.appendEvent(event(2, key: 'b'));
    expect(store.fullReplayCount, 1);
    final disabled = open(limit: 0);
    for (var i = 3; i <= 6; i++) {
      expect(await disabled.appendEventIfNext(event(i, key: 'c')), isTrue);
    }
    expect(disabled.fullReplayCount, 4);
    for (var i = 1; i <= 3; i++) {
      expect(
        await disabled.commitEventAndCheckpoint(event(i), checkpoint(i)),
        isTrue,
      );
    }
    expect(disabled.fullReplayCount, 6);
    expect((await open().loadCheckpoint(thread))!.sequence, 3);
  });

  test(
    'a warm writer still checks the current lease before each commit',
    () async {
      final clock = ManualHarnessClock(epoch);
      final leases = JsonFileHarnessPersistence(
        '${directory.path}/leases',
        clock: clock,
      );
      final store = JsonlHarnessPersistence(
        directory.path,
        maxCacheBytes: 128,
        leaseStore: leases,
      );
      final lease = (await leases.acquireRunLease(
        'run',
        workerId: 'worker',
        leaseDuration: const Duration(seconds: 10),
      ))!;
      expect(
        await store.commitEventAndCheckpoint(
          event(1),
          checkpoint(1, lease: lease.leaseId),
        ),
        isTrue,
      );
      final bytes = journal().lengthSync();
      expect(
        await store.commitEventAndCheckpoint(
          event(2),
          checkpoint(2, lease: 'wrong'),
        ),
        isFalse,
      );
      clock.advance(const Duration(seconds: 11));
      expect(
        await store.commitEventAndCheckpoint(
          event(2),
          checkpoint(2, lease: lease.leaseId),
        ),
        isFalse,
      );
      expect(journal().lengthSync(), bytes);
      expect((await open().loadCheckpoint(thread))!.sequence, 1);
    },
  );
}

import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:agentos_harness_web_host/sqlite_harness_store.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  test(
    'adds cloud vision preferences without replacing existing runtime settings',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'harness-vision-preferences-',
      );
      addTearDown(() => root.delete(recursive: true));
      final databasePath = path.join(root.path, 'harness.sqlite');
      final previous = sqlite3.open(databasePath);
      previous.execute("""
      CREATE TABLE cloud_user_runtime_preferences (
        actor_id TEXT PRIMARY KEY,
        approval_mode TEXT NOT NULL,
        decision_model_id TEXT NOT NULL,
        tool_selection INTEGER NOT NULL
      );
      INSERT INTO cloud_user_runtime_preferences VALUES ('alice', 'ask', 'decision', 0);
    """);
      previous.close();

      final store = await SqliteHarnessStore.open(databasePath);
      addTearDown(store.close);
      final initial = store.readCloudRuntimePreferences('alice');
      expect(initial.visionMode, 'auto');
      expect(initial.visionModelId, '');
      store.writeCloudRuntimePreferences(
        'alice',
        visionMode: 'model',
        visionModelId: 'reader',
      );
      expect(store.readCloudRuntimePreferences('alice'), (
        approvalMode: 'ask',
        decisionModelId: 'decision',
        systemOneToolSelectionEnabled: false,
        visionMode: 'model',
        visionModelId: 'reader',
      ));
      expect(store.readCloudRuntimePreferences('bob').visionMode, 'auto');
    },
  );

  test(
    'purges only expired resolved receipts for durably finished runs',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'harness-receipt-sweep-',
      );
      addTearDown(() => root.delete(recursive: true));
      final storage = await JsonlHarnessStorage.open(
        path.join(root.path, 'harness.sqlite'),
      );
      addTearDown(storage.close);
      final now = DateTime.utc(2026, 2, 2);
      final before = now.subtract(const Duration(days: 1));
      final old = before.subtract(const Duration(seconds: 1));
      final recent = before.add(const Duration(seconds: 1));
      final config = LLMConfig(model: 'test');
      final runs = [
        (id: 'finished', status: RunStatus.completed, at: old),
        (id: 'failed', status: RunStatus.failed, at: old),
        (id: 'cancelled', status: RunStatus.cancelled, at: old),
        (id: 'paused', status: RunStatus.paused, at: old),
        (id: 'active', status: RunStatus.running, at: old),
        (id: 'recent', status: RunStatus.completed, at: recent),
      ];
      await storage.persistence.saveCheckpoint(
        HarnessCheckpoint(
          threadId: 'chat',
          defaultConfig: config,
          configVersion: 1,
          sequence: 1,
          savedAt: recent,
          runs: [
            for (final run in runs)
              HarnessRunCheckpoint(
                runId: run.id,
                turnId: run.id,
                status: run.status,
                config: config,
                configVersion: 1,
                summary: HarnessRunSummary(
                  runId: run.id,
                  turnId: run.id,
                  status: run.status,
                  createdAt: old,
                  completedAt: run.at,
                ),
              ),
          ],
        ),
      );
      final models = [
        (
          key: 'old-completed',
          run: 'finished',
          status: ModelReceiptStatus.completed,
          at: old,
        ),
        (
          key: 'old-failed',
          run: 'failed',
          status: ModelReceiptStatus.failed,
          at: old,
        ),
        (
          key: 'paused',
          run: 'paused',
          status: ModelReceiptStatus.completed,
          at: old,
        ),
        (
          key: 'active',
          run: 'active',
          status: ModelReceiptStatus.completed,
          at: old,
        ),
        (
          key: 'recent-run',
          run: 'recent',
          status: ModelReceiptStatus.completed,
          at: old,
        ),
        (
          key: 'recent-receipt',
          run: 'finished',
          status: ModelReceiptStatus.completed,
          at: recent,
        ),
        (
          key: 'unknown',
          run: 'finished',
          status: ModelReceiptStatus.unknown,
          at: old,
        ),
        (
          key: 'pending',
          run: 'finished',
          status: ModelReceiptStatus.pending,
          at: old,
        ),
        (
          key: 'retryable',
          run: 'finished',
          status: ModelReceiptStatus.retryable,
          at: old,
        ),
        (
          key: 'missing-run',
          run: 'missing',
          status: ModelReceiptStatus.completed,
          at: old,
        ),
      ];
      for (final receipt in models) {
        await storage.modelCallReceiptStore.saveModelReceipt(
          ModelCallReceipt(
            idempotencyKey: receipt.key,
            requestHash: 'hash',
            model: 'test',
            threadId: 'chat',
            runId: receipt.run,
            status: receipt.status,
            startedAt: old,
            completedAt: receipt.at,
          ),
        );
      }
      final tools = [
        (
          key: 'completed',
          status: ToolReceiptStatus.completed,
          effect: ToolSideEffectStatus.completed,
        ),
        (
          key: 'compensated',
          status: ToolReceiptStatus.compensated,
          effect: ToolSideEffectStatus.compensated,
        ),
        (
          key: 'unconfirmed',
          status: ToolReceiptStatus.failed,
          effect: ToolSideEffectStatus.accepted,
        ),
        (
          key: 'unknown',
          status: ToolReceiptStatus.unknown,
          effect: ToolSideEffectStatus.unknown,
        ),
      ];
      for (final receipt in tools) {
        await storage.toolReceiptStore.saveReceipt(
          ToolCallReceipt(
            idempotencyKey: receipt.key,
            callId: receipt.key,
            toolId: 'tool',
            functionName: 'call',
            threadId: 'chat',
            runId: 'cancelled',
            status: receipt.status,
            sideEffectStatus: receipt.effect,
            startedAt: old,
            completedAt: old,
          ),
        );
      }
      expect(await storage.purgeExpiredRunReceipts(before), 4);
      expect(await storage.purgeExpiredRunReceipts(before), 0);
      expect(
        (await storage.receipts.listModelReceipts()).map(
          (r) => r.idempotencyKey,
        ),
        unorderedEquals(models.skip(2).map((r) => r.key)),
      );
      expect(
        (await storage.receipts.listReceipts()).map((r) => r.idempotencyKey),
        unorderedEquals(['unconfirmed', 'unknown']),
      );
      expect(
        (await storage.persistence.loadCheckpoint('chat'))!.runs,
        hasLength(runs.length),
      );
    },
  );

  test(
    'conversation history persists in JSONL without SQLite chat tables',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'harness-jsonl-storage-',
      );
      addTearDown(() => root.delete(recursive: true));
      final databasePath = path.join(root.path, 'harness.sqlite');
      var storage = await JsonlHarnessStorage.open(databasePath);
      final checkpoint = HarnessCheckpoint(
        threadId: 'chat/thread',
        defaultConfig: LLMConfig(model: 'test'),
        configVersion: 1,
        sequence: 2,
        savedAt: DateTime.utc(2026),
        transcript: [
          AgentMessage(
            role: AgentMessageRole.user,
            content: '文' * 20000,
            contentParts: [
              ImageContentPart(
                source: MediaReference.base64(
                  'aGVsbG8=',
                  mimeType: 'image/png',
                ),
              ),
            ],
          ),
        ],
      );
      final event = HarnessEvent(
        eventId: 'event-1',
        threadId: checkpoint.threadId,
        sequence: 2,
        timestamp: DateTime.utc(2026),
        type: HarnessEventType.agentDone,
        lifecycle: EventLifecycle.completed,
        payload: {'output': 'done'},
      );
      await storage.persistence.saveCheckpoint(checkpoint);
      final sessionName = sha256.convert(utf8.encode(checkpoint.threadId));
      final sessionPath = path.join(
        root.path,
        'sessions',
        '$sessionName.jsonl',
      );
      expect(await File(sessionPath).readAsString(), contains('aGVsbG8='));
      expect(await File('$sessionPath.index').exists(), isTrue);
      expect(await File('$sessionPath.lock').exists(), isTrue);
      await storage.persistence.appendEvent(event);
      await storage.renameThread(checkpoint.threadId, 'JSONL title');
      await storage.toolReceiptStore.saveReceipt(
        ToolCallReceipt(
          idempotencyKey: 'tool-one',
          callId: 'call-one',
          toolId: 'tool',
          functionName: 'read',
          threadId: checkpoint.threadId,
          runId: 'run-one',
          status: ToolReceiptStatus.completed,
          sideEffectStatus: ToolSideEffectStatus.completed,
          startedAt: DateTime.utc(2026),
          result: {'output': 'tool result'},
        ),
      );
      await storage.modelCallReceiptStore.saveModelReceipt(
        ModelCallReceipt(
          idempotencyKey: 'model-one',
          requestHash: 'hash',
          threadId: checkpoint.threadId,
          runId: 'run-one',
          model: 'test',
          status: ModelReceiptStatus.completed,
          startedAt: DateTime.utc(2026),
          response: ModelResponse(
            message: AgentMessage(
              role: AgentMessageRole.assistant,
              content: 'model response',
            ),
          ),
        ),
      );
      await storage.commandQueue.enqueue(
        const StopTurn(
          commandId: 'pending',
          threadId: 'chat/thread',
          targetTurnId: 'turn',
        ),
      );
      storage.close();

      final db = sqlite3.open(databasePath, mode: OpenMode.readOnly);
      final tables = db
          .select("SELECT name FROM sqlite_master WHERE type='table'")
          .map((row) => row['name'])
          .toSet();
      expect(tables, contains('commands'));
      expect(
        tables.intersection({
          'checkpoints',
          'checkpoint_objects',
          'events',
          'event_compaction',
          'thread_metadata',
          'tool_receipts',
          'model_receipts',
        }),
        isEmpty,
      );
      db.close();
      expect(await File('$databasePath.pre-jsonl.backup').exists(), isFalse);

      storage = await JsonlHarnessStorage.open(databasePath);
      expect(
        (await storage.persistence.loadCheckpoint(
          checkpoint.threadId,
        ))!.toJson(),
        checkpoint.toJson(),
      );
      expect(
        (await storage.persistence.readEvents(
          checkpoint.threadId,
        )).single.toJson(),
        event.toJson(),
      );
      expect(
        (await storage.loadThreadTitles())[checkpoint.threadId],
        'JSONL title',
      );
      expect(storage.commandQueue.pending(checkpoint.threadId), hasLength(1));
      expect((await storage.toolReceiptStore.loadReceipt('tool-one'))!.result, {
        'output': 'tool result',
      });
      expect(
        (await storage.modelCallReceiptStore.loadModelReceipt(
          'model-one',
        ))!.response!.message!.content,
        'model response',
      );
      // Kit deletion goes through the persistence port; host operational
      // state must still be removed before the journal disappears.
      await (storage.persistence as HarnessThreadPersistenceLifecycle)
          .deleteThread(checkpoint.threadId);
      await storage.deleteThread(
        checkpoint.threadId,
      ); // App cleanup is idempotent.
      expect(
        await storage.persistence.loadCheckpoint(checkpoint.threadId),
        isNull,
      );
      expect(storage.commandQueue.pending(checkpoint.threadId), isEmpty);
      expect(await storage.toolReceiptStore.loadReceipt('tool-one'), isNull);
      expect(
        await storage.modelCallReceiptStore.loadModelReceipt('model-one'),
        isNull,
      );
      storage.close();
    },
  );
}

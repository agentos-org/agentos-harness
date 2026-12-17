import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:path/path.dart' as path;

import 'harness_storage.dart';
import 'sqlite_harness_store.dart';

/// JSONL owns conversation history and receipts; SQLite holds host control state.
final class JsonlHarnessStorage
    implements
        HarnessStorage,
        HarnessCommandReceiptLookup,
        HarnessThreadMetadataStore,
        HarnessWorkspaceStore,
        HarnessAppWorkspaceStore {
  final SqliteHarnessStore control;
  final JsonlHarnessPersistence journal;
  final JsonlReceiptStore receipts;
  final ProviderSessionStore providerSessions;

  JsonlHarnessStorage._(
    this.control,
    this.journal,
    this.receipts,
    this.providerSessions,
  );

  static Future<JsonlHarnessStorage> open(
    String databasePath, {
    bool includeSecrets = false,
    bool strictDecoding = true,
    HarnessFileStorage fileStorage = const LocalHarnessFileStorage(),
  }) async {
    final control = await SqliteHarnessStore.open(
      databasePath,
      includeSecrets: includeSecrets,
    );
    final receipts = JsonlReceiptStore(
      path.join(path.dirname(databasePath), 'receipts'),
    );
    final journal = JsonlHarnessPersistence(
      path.join(path.dirname(databasePath), 'sessions'),
      includeSecrets: includeSecrets,
      strictDecoding: strictDecoding,
      fileStorage: fileStorage,
      beforeDeleteThread: (threadId, checkpoint) async {
        final runIds = await control.deleteThread(
          threadId,
          additionalRunIds: {
            for (final run in checkpoint?.runs ?? <HarnessRunCheckpoint>[])
              run.runId,
          },
        );
        await receipts.deleteThread(threadId, runIds: runIds);
      },
    );
    final storage = JsonlHarnessStorage._(
      control,
      journal,
      receipts,
      JsonFileProviderSessionStore(
        path.join(path.dirname(databasePath), 'provider-sessions'),
        fileStorage: fileStorage,
      ),
    );
    return storage;
  }

  @override
  HarnessPersistence get persistence => journal;
  @override
  CommandQueue get commandQueue => control;
  @override
  ToolReceiptStore get toolReceiptStore => receipts;
  @override
  ModelCallReceiptStore get modelCallReceiptStore => receipts;
  @override
  RunLeaseStore get runLeaseStore => journal.leaseStore;
  @override
  ContextArtifactStore get contextArtifactStore => control;

  Future<int> purgeExpiredRunReceipts(DateTime before) {
    final expiredRunsByThread = <String, Future<Set<String>>>{};
    return receipts.purgeExpiredRunReceipts(
      before: before,
      isExpiredRun: (threadId, runId) async {
        final expired = await expiredRunsByThread.putIfAbsent(
          threadId,
          () async {
            final checkpoint = await journal.loadCheckpoint(threadId);
            return {
              for (final run
                  in checkpoint?.runs ?? const <HarnessRunCheckpoint>[])
                if (const {
                      RunStatus.completed,
                      RunStatus.failed,
                      RunStatus.cancelled,
                    }.contains(run.status) &&
                    (run.summary?.completedAt?.isBefore(before) ?? false))
                  run.runId,
            };
          },
        );
        return expired.contains(runId);
      },
    );
  }

  @override
  Future<CommandReceipt?> readCommandReceipt(String commandId) =>
      control.readCommandReceipt(commandId);

  @override
  Future<Map<String, String>> loadThreadTitles() => journal.loadTitles();

  @override
  Future<void> renameThread(String threadId, String title) =>
      journal.renameThread(threadId, title);

  @override
  Future<void> deleteThread(String threadId) => journal.deleteThread(threadId);

  @override
  Future<void> migrateAppWorkspaces(Map<String, Set<String>> owners) =>
      control.migrateAppWorkspaces(owners);
  @override
  Future<List<HarnessWorkspace>> listAppWorkspaces(
    String appId, {
    bool includeArchived = false,
  }) => control.listAppWorkspaces(appId, includeArchived: includeArchived);
  @override
  Future<HarnessWorkspace?> readAppWorkspace(
    String appId,
    String workspaceId,
  ) => control.readAppWorkspace(appId, workspaceId);
  @override
  Future<void> saveAppWorkspace(String appId, HarnessWorkspace workspace) =>
      control.saveAppWorkspace(appId, workspace);

  @override
  Future<List<HarnessWorkspace>> listWorkspaces({
    bool includeArchived = false,
  }) => control.listWorkspaces(includeArchived: includeArchived);
  @override
  Future<HarnessWorkspace?> readWorkspace(String workspaceId) =>
      control.readWorkspace(workspaceId);
  @override
  Future<void> saveWorkspace(HarnessWorkspace workspace) =>
      control.saveWorkspace(workspace);
  @override
  void close() => control.close();
}

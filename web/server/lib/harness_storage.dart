import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:path/path.dart' as path;

/// Host-owned collection of durable ports required by the Harness engine.
///
/// The core package only sees these individual contracts. A host can compose
/// SQLite, PostgreSQL, or another SQL adapter behind this bundle without
/// making the Dart SDK depend on a database driver.
abstract interface class HarnessStorage {
  HarnessPersistence get persistence;

  CommandQueue get commandQueue;

  ToolReceiptStore get toolReceiptStore;

  ModelCallReceiptStore get modelCallReceiptStore;

  RunLeaseStore get runLeaseStore;

  ContextArtifactStore get contextArtifactStore;

  void close();
}

/// Durable receipt lookup used to resolve remote CAS reservations after a
/// process crash. Absence means the command outcome remains unknown.
abstract interface class HarnessCommandReceiptLookup {
  Future<CommandReceipt?> readCommandReceipt(String commandId);
}

/// Optional host storage operations for naming and deleting Harness threads.
abstract interface class HarnessThreadMetadataStore {
  Future<Map<String, String>> loadThreadTitles();

  Future<void> renameThread(String threadId, String title);

  Future<void> deleteThread(String threadId);
}

/// Device-local registry for folders a Harness host is allowed to use as
/// workspaces. The browser never persists filesystem paths itself.
abstract interface class HarnessWorkspaceStore {
  Future<List<HarnessWorkspace>> listWorkspaces({bool includeArchived = false});

  Future<HarnessWorkspace?> readWorkspace(String workspaceId);

  Future<void> saveWorkspace(HarnessWorkspace workspace);
}

/// Separate workspace registries for authenticated applications.
abstract interface class HarnessAppWorkspaceStore {
  Future<void> migrateAppWorkspaces(Map<String, Set<String>> owners);
  Future<List<HarnessWorkspace>> listAppWorkspaces(
    String appId, {
    bool includeArchived = false,
  });
  Future<HarnessWorkspace?> readAppWorkspace(String appId, String workspaceId);
  Future<void> saveAppWorkspace(String appId, HarnessWorkspace workspace);
}

/// Configuration shared by the web host's storage adapters.
///
/// `driver` is intentionally a string rather than an enum so an embedding
/// host can register a new SQL backend without changing this package. The
/// standalone demo ships with `jsonl`; custom drivers are registered through
/// [HarnessStorageOpener].
final class HarnessStorageConfig {
  final String driver;
  final String? databasePath;
  final String? databaseUrl;
  final bool includeSecrets;
  final bool strictDecoding;

  const HarnessStorageConfig({
    this.driver = 'jsonl',
    this.databasePath,
    this.databaseUrl,
    this.includeSecrets = false,
    this.strictDecoding = true,
  });

  factory HarnessStorageConfig.fromEnvironment({
    Map<String, String>? environment,
  }) {
    final source = environment ?? Platform.environment;
    final driver = _normalized(
      source['HARNESS_STORAGE_DRIVER'] ??
          source['HARNESS_DB_DRIVER'] ??
          'jsonl',
    );
    final explicitDatabasePath = _optional(source['HARNESS_DB_PATH']);
    final databasePath = driver == 'jsonl'
        ? explicitDatabasePath ??
              _databasePathFromDirectory(source['HARNESS_DATA_DIR']) ??
              _databasePathFromDirectory(source['DATA_DIR'])
        : explicitDatabasePath;
    return HarnessStorageConfig(
      driver: driver,
      databasePath: databasePath,
      databaseUrl: _optional(
        source['HARNESS_DATABASE_URL'] ?? source['HARNESS_DB_URL'],
      ),
      includeSecrets: _readBool(source['HARNESS_DB_INCLUDE_SECRETS']),
      strictDecoding: !_readBool(source['HARNESS_DB_NON_STRICT']),
    );
  }

  String get displayLocation => databaseUrl ?? databasePath ?? 'default';

  @override
  String toString() =>
      'HarnessStorageConfig(driver: $driver, location: $displayLocation)';
}

/// A host-provided opener for a non-default storage backend.
typedef HarnessStorageOpener =
    Future<HarnessStorage> Function(HarnessStorageConfig config);

String _normalized(String value) => value.trim().toLowerCase();

String? _optional(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

bool _readBool(String? value) {
  return switch (value?.trim().toLowerCase()) {
    '1' || 'true' || 'yes' || 'on' => true,
    _ => false,
  };
}

String? _databasePathFromDirectory(String? value) {
  final directory = _optional(value);
  return directory == null ? null : path.join(directory, 'harness.sqlite3');
}

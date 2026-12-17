import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart'
    show HarnessFileStorage, LocalHarnessFileStorage;
import 'package:path/path.dart' as path;

import 'harness_storage.dart';
import 'jsonl_harness_storage.dart';

/// Opens the configured host storage.
///
/// JSONL is the default for the local demo. Other storage drivers stay outside
/// the Harness SDK: an embedding host registers an opener under its driver
/// name, receives the same [HarnessStorageConfig], and returns an adapter that
/// implements the durable Harness ports.
Future<HarnessStorage> openHarnessStorage(
  HarnessStorageConfig config, {
  Map<String, HarnessStorageOpener> openers = const {},
  HarnessFileStorage fileStorage = const LocalHarnessFileStorage(),
}) async {
  final driver = config.driver.trim().toLowerCase();
  if (driver == 'jsonl') {
    return JsonlHarnessStorage.open(
      resolveHarnessSqliteDatabasePath(config),
      includeSecrets: config.includeSecrets,
      strictDecoding: config.strictDecoding,
      fileStorage: fileStorage,
    );
  }
  final opener = openers[driver];
  if (opener != null) return opener(config);
  throw StateError(
    'No Harness storage adapter is registered for driver "$driver". '
    'Register a host-owned opener or set HARNESS_STORAGE_DRIVER=jsonl.',
  );
}

/// Resolves the final SQLite path without appending the local fallback twice.
///
/// [HarnessStorageConfig.fromEnvironment] has already selected an explicit
/// database path or a `data-dir/harness.sqlite3` path. The only remaining
/// fallback is the original local-development location.
String resolveHarnessSqliteDatabasePath(HarnessStorageConfig config) {
  final configuredPath = config.databasePath;
  if (configuredPath == null) {
    return path.join(Directory.current.path, 'data', 'harness.sqlite3');
  }
  return path.normalize(
    path.isAbsolute(configuredPath)
        ? configuredPath
        : path.join(Directory.current.path, configuredPath),
  );
}

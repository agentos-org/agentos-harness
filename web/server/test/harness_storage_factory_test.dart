import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness_web_host/harness_storage.dart';
import 'package:agentos_harness_web_host/harness_storage_factory.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:agentos_harness_web_host/sqlite_harness_store.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  test('SQLite command receipt lookup survives reopen', () async {
    final root = await Directory.systemTemp.createTemp('harness-receipt-test-');
    final databasePath = path.join(root.path, 'harness.sqlite3');
    try {
      final store = await SqliteHarnessStore.open(databasePath);
      final queued = await store.enqueue(
        const StopTurn(
          commandId: 'receipt-one',
          threadId: 'thread-one',
          targetTurnId: 'turn-one',
        ),
      );
      expect(queued.status, CommandStatus.queued);
      expect(
        (await store.readCommandReceipt('receipt-one'))?.toJson(),
        queued.toJson(),
      );
      store.close();

      final reopened = await SqliteHarnessStore.open(databasePath);
      try {
        expect(
          (await reopened.readCommandReceipt('receipt-one'))?.toJson(),
          queued.toJson(),
        );
        expect(await reopened.readCommandReceipt('missing'), isNull);
      } finally {
        reopened.close();
      }
    } finally {
      await root.delete(recursive: true);
    }
  });

  test('HARNESS_DB_PATH wins over data directory settings', () {
    final config = HarnessStorageConfig.fromEnvironment(
      environment: <String, String>{
        'HARNESS_DB_PATH': '/tmp/explicit/harness.sqlite3',
        'HARNESS_DATA_DIR': '/tmp/harness-data',
        'DATA_DIR': '/tmp/data',
      },
    );

    expect(config.databasePath, '/tmp/explicit/harness.sqlite3');
  });

  test('HARNESS_DATA_DIR selects its direct SQLite child path', () {
    final dataDirectory = '/tmp/harness-data';
    final config = HarnessStorageConfig.fromEnvironment(
      environment: <String, String>{'HARNESS_DATA_DIR': dataDirectory},
    );

    expect(config.databasePath, path.join(dataDirectory, 'harness.sqlite3'));
  });

  test('DATA_DIR selects its direct SQLite child path', () {
    final dataDirectory = '/tmp/data';
    final config = HarnessStorageConfig.fromEnvironment(
      environment: <String, String>{'DATA_DIR': dataDirectory},
    );

    expect(config.databasePath, path.join(dataDirectory, 'harness.sqlite3'));
  });

  test('a derived relative path is not appended to the fallback twice', () {
    final config = HarnessStorageConfig.fromEnvironment(
      environment: <String, String>{'DATA_DIR': 'data'},
    );

    expect(config.databasePath, path.join('data', 'harness.sqlite3'));
    expect(
      resolveHarnessSqliteDatabasePath(config),
      path.join(Directory.current.path, 'data', 'harness.sqlite3'),
    );
  });

  test('empty environment preserves the existing fallback marker', () {
    final config = HarnessStorageConfig.fromEnvironment(
      environment: <String, String>{},
    );

    expect(config.databasePath, isNull);
    expect(config.displayLocation, 'default');
  });

  test('non-SQLite drivers keep their existing database path behavior', () {
    final config = HarnessStorageConfig.fromEnvironment(
      environment: <String, String>{
        'HARNESS_STORAGE_DRIVER': 'postgres',
        'HARNESS_DATA_DIR': '/tmp/harness-data',
      },
    );

    expect(config.databasePath, isNull);
  });

  test('opening JSONL creates the complete data parent directory', () async {
    final root = await Directory.systemTemp.createTemp('harness-storage-test-');
    final dataDirectory = path.join(root.path, 'nested', 'data');
    try {
      final config = HarnessStorageConfig.fromEnvironment(
        environment: <String, String>{'HARNESS_DATA_DIR': dataDirectory},
      );
      final storage = await openHarnessStorage(config);
      try {
        final databasePath = path.join(dataDirectory, 'harness.sqlite3');
        expect(await Directory(dataDirectory).exists(), isTrue);
        expect(await File(databasePath).exists(), isTrue);
        expect(
          (storage as JsonlHarnessStorage).control.databasePath,
          databasePath,
        );
      } finally {
        storage.close();
      }
    } finally {
      await root.delete(recursive: true);
    }
  });
}

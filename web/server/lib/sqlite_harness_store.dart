import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';

import 'harness_storage.dart';

/// SQLite-backed control state for command queues and workspaces.
/// Conversation checkpoints, titles and events are stored in JSONL.
final class SqliteHarnessStore
    implements
        HarnessCommandReceiptLookup,
        RunLeaseStore,
        ContextArtifactStore,
        ContextArtifactRetriever,
        RunLeaseVerifier,
        LeasedCommandQueue,
        PendingCommandThreads,
        RetryableCommandQueue,
        DeadLetterCommandQueue,
        DeadLetterReplayQueue,
        BackoffCommandQueue,
        DraftCommandQueue,
        HarnessWorkspaceStore,
        HarnessAppWorkspaceStore {
  final String databasePath;
  final bool includeSecrets;
  final HarnessClock clock;
  final Database _database;
  final math.Random _random = math.Random();
  var _closed = false;
  SqliteHarnessStore._(
    this.databasePath,
    this._database, {
    required this.includeSecrets,
    required this.clock,
  }) {
    _initializeSchema();
  }

  /// Opens the database and creates the demo-owned schema if needed.
  static Future<SqliteHarnessStore> open(
    String databasePath, {
    bool includeSecrets = false,
    HarnessClock clock = const SystemHarnessClock(),
  }) async {
    final directory = Directory(path.dirname(databasePath));
    await directory.create(recursive: true);
    return SqliteHarnessStore._(
      databasePath,
      sqlite3.open(databasePath),
      includeSecrets: includeSecrets,
      clock: clock,
    );
  }

  @override
  Future<ContextArtifact> put(
    String content, {
    String mediaType = 'text/plain',
    Map<String, Object?> metadata = const {},
  }) async => _transaction(() {
    final artifact = ContextArtifact(
      artifactId:
          'context-artifact-${DateTime.now().microsecondsSinceEpoch}-'
          '${_random.nextInt(1 << 32)}',
      mediaType: mediaType,
      content: content,
      metadata: metadata,
    );
    _database.execute(
      '''
      INSERT INTO context_artifacts
        (artifact_id, media_type, content, created_at, metadata_json)
      VALUES (?, ?, ?, ?, ?)
      ''',
      [
        artifact.artifactId,
        artifact.mediaType,
        artifact.content,
        artifact.createdAt.toIso8601String(),
        _encode(artifact.metadata),
      ],
    );
    return artifact;
  });

  @override
  Future<ContextArtifact?> get(String artifactId) async {
    final rows = _database.select(
      'SELECT * FROM context_artifacts WHERE artifact_id = ?',
      [artifactId],
    );
    if (rows.isEmpty) return null;
    return _decodeContextArtifact(rows.first);
  }

  @override
  Future<List<ContextArtifact>> search(String query, {int limit = 8}) async {
    if (limit < 0) throw ArgumentError.value(limit, 'limit');
    final terms = query
        .toLowerCase()
        .split(RegExp(r'[^\p{L}\p{N}_]+', unicode: true))
        .where((term) => term.length >= 3)
        .toSet();
    final ranked =
        _database
            .select('SELECT * FROM context_artifacts')
            .map((row) {
              final artifact = _decodeContextArtifact(row);
              final haystack =
                  '${artifact.content} ${_encode(artifact.metadata)}'
                      .toLowerCase();
              final score = terms.where(haystack.contains).length;
              return (artifact: artifact, score: score);
            })
            .where((entry) => terms.isEmpty || entry.score > 0)
            .toList()
          ..sort((left, right) {
            final score = right.score.compareTo(left.score);
            return score == 0
                ? right.artifact.createdAt.compareTo(left.artifact.createdAt)
                : score;
          });
    return List.unmodifiable(ranked.take(limit).map((entry) => entry.artifact));
  }

  ContextArtifact _decodeContextArtifact(Row row) {
    final metadata = jsonDecode(_string(row['metadata_json'])!);
    return ContextArtifact(
      artifactId: _string(row['artifact_id'])!,
      mediaType: _string(row['media_type'])!,
      content: _string(row['content'])!,
      createdAt: DateTime.tryParse(_string(row['created_at']) ?? ''),
      metadata: metadata is Map ? _objectMap(metadata) : const {},
    );
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _database.close();
  }

  ({
    String language,
    String theme,
    List<String> disabledSkillIds,
    bool automatic,
  })
  readCloudPreferences(String actor) {
    final row = _database.select(
      'SELECT * FROM cloud_user_preferences WHERE actor_id = ?',
      [actor],
    ).firstOrNull;
    return (
      language: row?['language'] as String? ?? 'system',
      theme: row?['theme'] as String? ?? 'system',
      disabledSkillIds: row == null
          ? const []
          : List<String>.from(
              jsonDecode(row['disabled_skill_ids'] as String) as List,
            ),
      automatic: row == null || row['automatic_skills'] == 1,
    );
  }

  void updateCloudPreferences(
    String actor, {
    String? language,
    String? theme,
    List<String>? disabledSkillIds,
    bool? automatic,
  }) {
    _database.execute(
      '''
      INSERT INTO cloud_user_preferences (
        actor_id, language, theme, disabled_skill_ids, automatic_skills
      ) VALUES (?1, coalesce(?2, 'system'), coalesce(?3, 'system'),
                coalesce(?4, '[]'), coalesce(?5, 1))
      ON CONFLICT(actor_id) DO UPDATE SET
        language = coalesce(?2, language),
        theme = coalesce(?3, theme),
        disabled_skill_ids = coalesce(?4, disabled_skill_ids),
        automatic_skills = coalesce(?5, automatic_skills)
      ''',
      [
        actor,
        language,
        theme,
        disabledSkillIds == null ? null : jsonEncode(disabledSkillIds),
        automatic == null ? null : (automatic ? 1 : 0),
      ],
    );
  }

  Set<String> readCloudDisabledToolIds(String actor) {
    final row = _database.select(
      'SELECT disabled_tool_ids FROM cloud_user_tool_preferences WHERE actor_id = ?',
      [actor],
    ).firstOrNull;
    return row == null
        ? const {}
        : Set<String>.from(
            jsonDecode(row['disabled_tool_ids'] as String) as List,
          );
  }

  void writeCloudDisabledToolIds(String actor, Set<String> disabledToolIds) {
    _database.execute(
      'INSERT INTO cloud_user_tool_preferences (actor_id, disabled_tool_ids) '
      'VALUES (?, ?) ON CONFLICT(actor_id) DO UPDATE SET '
      'disabled_tool_ids = excluded.disabled_tool_ids',
      [actor, jsonEncode(disabledToolIds.toList()..sort())],
    );
  }

  ({
    String approvalMode,
    String decisionModelId,
    bool systemOneToolSelectionEnabled,
    String visionMode,
    String visionModelId,
  })
  readCloudRuntimePreferences(String actor) {
    final row = _database.select(
      'SELECT * FROM cloud_user_runtime_preferences WHERE actor_id = ?',
      [actor],
    ).firstOrNull;
    return (
      approvalMode: row?['approval_mode'] as String? ?? 'onRisk',
      decisionModelId: row?['decision_model_id'] as String? ?? '',
      systemOneToolSelectionEnabled: row == null || row['tool_selection'] == 1,
      visionMode: row?['vision_mode'] as String? ?? 'auto',
      visionModelId: row?['vision_model_id'] as String? ?? '',
    );
  }

  void writeCloudRuntimePreferences(
    String actor, {
    String? approvalMode,
    String? decisionModelId,
    bool? systemOneToolSelectionEnabled,
    String? visionMode,
    String? visionModelId,
  }) {
    _database.execute(
      "INSERT INTO cloud_user_runtime_preferences "
      "(actor_id, approval_mode, decision_model_id, tool_selection, vision_mode, vision_model_id) "
      "VALUES (?1, coalesce(?2, 'onRisk'), coalesce(?3, ''), coalesce(?4, 1), "
      "coalesce(?5, 'auto'), coalesce(?6, '')) "
      "ON CONFLICT(actor_id) DO UPDATE SET "
      "approval_mode = coalesce(?2, approval_mode), "
      "decision_model_id = coalesce(?3, decision_model_id), "
      "tool_selection = coalesce(?4, tool_selection), "
      "vision_mode = coalesce(?5, vision_mode), "
      "vision_model_id = coalesce(?6, vision_model_id)",
      [
        actor,
        approvalMode,
        decisionModelId,
        switch (systemOneToolSelectionEnabled) {
          true => 1,
          false => 0,
          null => null,
        },
        visionMode,
        visionModelId,
      ],
    );
  }

  void _initializeSchema() {
    _database.execute('PRAGMA busy_timeout = 5000;');
    _database.execute('PRAGMA foreign_keys = ON;');
    _database.execute('PRAGMA journal_mode = WAL;');
    _database.execute('''
      CREATE TABLE IF NOT EXISTS cloud_user_preferences (
        actor_id TEXT PRIMARY KEY,
        language TEXT NOT NULL,
        theme TEXT NOT NULL,
        disabled_skill_ids TEXT NOT NULL,
        automatic_skills INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS cloud_user_tool_preferences (
        actor_id TEXT PRIMARY KEY,
        disabled_tool_ids TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS cloud_user_runtime_preferences (
        actor_id TEXT PRIMARY KEY,
        approval_mode TEXT NOT NULL,
        decision_model_id TEXT NOT NULL,
        tool_selection INTEGER NOT NULL,
        vision_mode TEXT NOT NULL DEFAULT 'auto',
        vision_model_id TEXT NOT NULL DEFAULT ''
      );
    ''');
    _transaction(() {
      final columns = _database
          .select('PRAGMA table_info(cloud_user_runtime_preferences)')
          .map((column) => column['name'])
          .toSet();
      if (!columns.contains('vision_mode')) {
        _database.execute(
          "ALTER TABLE cloud_user_runtime_preferences "
          "ADD COLUMN vision_mode TEXT NOT NULL DEFAULT 'auto'",
        );
      }
      if (!columns.contains('vision_model_id')) {
        _database.execute(
          "ALTER TABLE cloud_user_runtime_preferences "
          "ADD COLUMN vision_model_id TEXT NOT NULL DEFAULT ''",
        );
      }
    });
    _database.execute('''
      CREATE TABLE IF NOT EXISTS commands (
        command_id TEXT PRIMARY KEY,
        thread_id TEXT NOT NULL,
        command_priority INTEGER NOT NULL,
        dispatch_priority INTEGER NOT NULL,
        created_at TEXT NOT NULL,
        available_at TEXT,
        claimed_worker_id TEXT,
        claimed_lease_id TEXT,
        claimed_expires_at TEXT,
        delivery_attempt INTEGER NOT NULL DEFAULT 0,
        payload_json TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS command_receipts (
        command_id TEXT PRIMARY KEY,
        payload_json TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS dead_letters (
        thread_id TEXT NOT NULL,
        command_id TEXT NOT NULL,
        delivery_attempt INTEGER NOT NULL,
        reason TEXT NOT NULL,
        failed_at TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        PRIMARY KEY (thread_id, command_id)
      );
      CREATE TABLE IF NOT EXISTS run_leases (
        run_id TEXT PRIMARY KEY,
        worker_id TEXT NOT NULL,
        lease_id TEXT NOT NULL,
        expires_at TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS context_artifacts (
        artifact_id TEXT PRIMARY KEY,
        media_type TEXT NOT NULL,
        content TEXT NOT NULL,
        created_at TEXT NOT NULL,
        metadata_json TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS workspaces (
        workspace_id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        root_path TEXT NOT NULL UNIQUE,
        folder_paths_json TEXT NOT NULL DEFAULT '[]',
        revision INTEGER NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        archived_at TEXT
      );
      CREATE TABLE IF NOT EXISTS app_workspaces (
        app_id TEXT NOT NULL,
        workspace_id TEXT NOT NULL,
        name TEXT NOT NULL,
        root_path TEXT NOT NULL,
        folder_paths_json TEXT NOT NULL,
        revision INTEGER NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        archived_at TEXT,
        PRIMARY KEY (app_id, workspace_id),
        UNIQUE (app_id, root_path)
      );
      CREATE TABLE IF NOT EXISTS app_workspace_migrations (
        version INTEGER PRIMARY KEY
      );
      CREATE INDEX IF NOT EXISTS idx_commands_thread_ready
        ON commands (thread_id, dispatch_priority DESC, created_at, command_id);
      CREATE INDEX IF NOT EXISTS idx_commands_available
        ON commands (thread_id, available_at);
      CREATE INDEX IF NOT EXISTS idx_context_artifacts_created
        ON context_artifacts (created_at);
    ''');
    _ensureWorkspaceFoldersColumn();
    _database.execute('PRAGMA optimize;');
  }

  void _ensureWorkspaceFoldersColumn() {
    final columns = _database.select('PRAGMA table_info(workspaces)');
    if (!columns.any((row) => row['name'] == 'folder_paths_json')) {
      _database.execute(
        "ALTER TABLE workspaces ADD COLUMN folder_paths_json TEXT NOT NULL DEFAULT '[]'",
      );
    }
    final legacyRows = _database.select(
      "SELECT workspace_id, root_path FROM workspaces WHERE folder_paths_json = '[]' OR folder_paths_json = ''",
    );
    for (final row in legacyRows) {
      _database.execute(
        'UPDATE workspaces SET folder_paths_json = ? WHERE workspace_id = ?',
        [
          _encode(<String>[_string(row['root_path'])!]),
          _string(row['workspace_id']),
        ],
      );
    }
  }

  void _ensureOpen() {
    if (_closed) throw StateError('SQLite Harness store has been closed');
  }

  T _transaction<T>(T Function() operation, {bool readOnly = false}) {
    _ensureOpen();
    _database.execute(readOnly ? 'BEGIN' : 'BEGIN IMMEDIATE');
    try {
      final result = operation();
      developer.Timeline.timeSync('harness.sqlite.commit', () {
        _database.execute('COMMIT');
      });
      return result;
    } catch (_) {
      try {
        _database.execute('ROLLBACK');
      } catch (_) {
        // Preserve the original database error.
      }
      rethrow;
    }
  }

  DateTime get _now => clock.now.toUtc();

  String _encode(Object? value) => jsonEncode(value);

  Map<String, Object?> _objectMap(Object? value) {
    if (value is Map<String, Object?>) return value;
    if (value is Map) {
      return value.map((key, item) => MapEntry(key.toString(), item));
    }
    return const <String, Object?>{};
  }

  DateTime? _date(Object? value) =>
      value is String ? DateTime.tryParse(value)?.toUtc() : null;

  String? _string(Object? value) => value is String ? value : null;

  int _int(Object? value, [int fallback = 0]) =>
      value is num ? value.toInt() : fallback;

  Future<Set<String>> deleteThread(
    String threadId, {
    Set<String> additionalRunIds = const {},
  }) async {
    return _transaction(() {
      final runIds = <String>{...additionalRunIds};
      final relatedCommands = _database.select(
        '''
        SELECT payload_json FROM commands WHERE thread_id = ?
        UNION ALL
        SELECT payload_json FROM dead_letters WHERE thread_id = ?
        ''',
        [threadId, threadId],
      );
      for (final row in relatedCommands) {
        final payload = _string(row['payload_json']);
        if (payload == null) continue;
        try {
          _collectRunIds(jsonDecode(payload), runIds);
        } on FormatException {
          // An invalid queued command must not prevent deleting the thread.
        }
      }
      final commandIds = <String>{
        for (final row in _database.select(
          'SELECT command_id FROM commands WHERE thread_id = ?',
          [threadId],
        ))
          _string(row['command_id'])!,
        for (final row in _database.select(
          'SELECT command_id FROM dead_letters WHERE thread_id = ?',
          [threadId],
        ))
          _string(row['command_id'])!,
      };
      for (final commandId in commandIds) {
        _database.execute('DELETE FROM command_receipts WHERE command_id = ?', [
          commandId,
        ]);
      }
      for (final runId in runIds) {
        _database.execute('DELETE FROM run_leases WHERE run_id = ?', [runId]);
      }

      _database.execute('DELETE FROM commands WHERE thread_id = ?', [threadId]);
      _database.execute('DELETE FROM dead_letters WHERE thread_id = ?', [
        threadId,
      ]);
      return runIds;
    });
  }

  @override
  Future<void> migrateAppWorkspaces(Map<String, Set<String>> owners) async {
    _transaction(() {
      if (_database
          .select(
            'SELECT version FROM app_workspace_migrations WHERE version = 1',
          )
          .isNotEmpty)
        return;
      for (final entry in owners.entries) {
        for (final appId in entry.value) {
          _database.execute(
            '''
            INSERT OR IGNORE INTO app_workspaces
              (app_id, workspace_id, name, root_path, folder_paths_json, revision, created_at, updated_at, archived_at)
            SELECT ?, workspace_id, name, root_path, folder_paths_json, revision, created_at, updated_at, archived_at
            FROM workspaces WHERE workspace_id = ?
          ''',
            [appId, entry.key],
          );
        }
      }
      _database.execute(
        'INSERT INTO app_workspace_migrations (version) VALUES (1)',
      );
    });
  }

  @override
  Future<List<HarnessWorkspace>> listAppWorkspaces(
    String appId, {
    bool includeArchived = false,
  }) async {
    _ensureOpen();
    final rows = _database.select(
      '''
      SELECT workspace_id, name, root_path, folder_paths_json, revision, created_at, updated_at, archived_at
      FROM app_workspaces WHERE app_id = ? ${includeArchived ? '' : 'AND archived_at IS NULL'}
      ORDER BY name COLLATE NOCASE, workspace_id
    ''',
      [appId],
    );
    return List.unmodifiable(rows.map(_workspaceFromRow));
  }

  @override
  Future<HarnessWorkspace?> readAppWorkspace(
    String appId,
    String workspaceId,
  ) async {
    _ensureOpen();
    final rows = _database.select(
      '''
      SELECT workspace_id, name, root_path, folder_paths_json, revision, created_at, updated_at, archived_at
      FROM app_workspaces WHERE app_id = ? AND workspace_id = ?
    ''',
      [appId, workspaceId],
    );
    return rows.isEmpty ? null : _workspaceFromRow(rows.first);
  }

  @override
  Future<void> saveAppWorkspace(
    String appId,
    HarnessWorkspace workspace,
  ) async {
    _ensureOpen();
    _database.execute(
      '''
      INSERT INTO app_workspaces
        (app_id, workspace_id, name, root_path, folder_paths_json, revision, created_at, updated_at, archived_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(app_id, workspace_id) DO UPDATE SET
        name = excluded.name, root_path = excluded.root_path,
        folder_paths_json = excluded.folder_paths_json, revision = excluded.revision,
        updated_at = excluded.updated_at, archived_at = excluded.archived_at
    ''',
      [
        appId,
        workspace.workspaceId,
        workspace.name,
        workspace.rootPath,
        _encode(workspace.folderPaths),
        workspace.revision,
        workspace.createdAt.toUtc().toIso8601String(),
        workspace.updatedAt.toUtc().toIso8601String(),
        workspace.archivedAt?.toUtc().toIso8601String(),
      ],
    );
  }

  @override
  Future<List<HarnessWorkspace>> listWorkspaces({
    bool includeArchived = false,
  }) async {
    _ensureOpen();
    final rows = _database.select('''
      SELECT workspace_id, name, root_path, folder_paths_json, revision, created_at, updated_at, archived_at
      FROM workspaces
      ${includeArchived ? '' : 'WHERE archived_at IS NULL'}
      ORDER BY name COLLATE NOCASE, workspace_id
      ''');
    return List.unmodifiable(rows.map(_workspaceFromRow));
  }

  @override
  Future<HarnessWorkspace?> readWorkspace(String workspaceId) async {
    _ensureOpen();
    final rows = _database.select(
      '''
      SELECT workspace_id, name, root_path, folder_paths_json, revision, created_at, updated_at, archived_at
      FROM workspaces WHERE workspace_id = ?
      ''',
      [workspaceId],
    );
    return rows.isEmpty ? null : _workspaceFromRow(rows.first);
  }

  @override
  Future<void> saveWorkspace(HarnessWorkspace workspace) async {
    _ensureOpen();
    _database.execute(
      '''
      INSERT INTO workspaces (
        workspace_id, name, root_path, folder_paths_json, revision, created_at, updated_at, archived_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(workspace_id) DO UPDATE SET
        name = excluded.name,
        root_path = excluded.root_path,
        folder_paths_json = excluded.folder_paths_json,
        revision = excluded.revision,
        updated_at = excluded.updated_at,
        archived_at = excluded.archived_at
      ''',
      [
        workspace.workspaceId,
        workspace.name,
        workspace.rootPath,
        _encode(workspace.folderPaths),
        workspace.revision,
        workspace.createdAt.toUtc().toIso8601String(),
        workspace.updatedAt.toUtc().toIso8601String(),
        workspace.archivedAt?.toUtc().toIso8601String(),
      ],
    );
  }

  HarnessWorkspace _workspaceFromRow(Row row) => HarnessWorkspace(
    workspaceId: _string(row['workspace_id'])!,
    name: _string(row['name'])!,
    rootPath: _string(row['root_path'])!,
    folderPaths:
        _decodeStringList(_string(row['folder_paths_json'])) ??
        <String>[_string(row['root_path'])!],
    revision: _int(row['revision'], 1),
    createdAt: _date(row['created_at'])!,
    updatedAt: _date(row['updated_at'])!,
    archivedAt: _date(row['archived_at']),
  );

  List<String>? _decodeStringList(String? encoded) {
    if (encoded == null || encoded.isEmpty) return null;
    try {
      final value = jsonDecode(encoded);
      if (value is! List) return null;
      final paths = value
          .whereType<String>()
          .map((path) => path.trim())
          .where((path) => path.isNotEmpty)
          .toList(growable: false);
      return paths.isEmpty ? null : paths;
    } on FormatException {
      return null;
    }
  }

  void _collectRunIds(Object? value, Set<String> runIds) {
    if (value is Map) {
      for (final entry in value.entries) {
        if (entry.key.toString() == 'runId' && entry.value is String) {
          runIds.add(entry.value as String);
        }
        _collectRunIds(entry.value, runIds);
      }
    } else if (value is List) {
      for (final item in value) {
        _collectRunIds(item, runIds);
      }
    }
  }

  @override
  Future<RunLease?> acquireRunLease(
    String runId, {
    required String workerId,
    required Duration leaseDuration,
  }) async => _transaction(() {
    if (runId.trim().isEmpty || workerId.trim().isEmpty) {
      throw ArgumentError('runId and workerId must not be empty');
    }
    if (leaseDuration <= Duration.zero) {
      throw ArgumentError.value(
        leaseDuration,
        'leaseDuration',
        'must be greater than zero',
      );
    }
    final existing = _readRunLease(runId);
    final now = _now;
    if (existing != null && existing.isExpiredAt(now) == false) return null;
    final lease = RunLease(
      runId: runId,
      workerId: workerId,
      leaseId:
          'lease-${now.microsecondsSinceEpoch}-${_random.nextInt(1 << 32)}',
      expiresAt: now.add(leaseDuration),
    );
    _database.execute(
      '''
      INSERT INTO run_leases (run_id, worker_id, lease_id, expires_at)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(run_id) DO UPDATE SET
        worker_id = excluded.worker_id,
        lease_id = excluded.lease_id,
        expires_at = excluded.expires_at
      ''',
      [
        lease.runId,
        lease.workerId,
        lease.leaseId,
        lease.expiresAt.toIso8601String(),
      ],
    );
    return lease;
  });

  RunLease? _readRunLease(String runId) {
    final rows = _database.select(
      'SELECT worker_id, lease_id, expires_at FROM run_leases WHERE run_id = ?',
      [runId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final expiresAt = _date(row['expires_at']);
    if (expiresAt == null) return null;
    return RunLease(
      runId: runId,
      workerId: _string(row['worker_id']) ?? '',
      leaseId: _string(row['lease_id']) ?? '',
      expiresAt: expiresAt,
    );
  }

  @override
  Future<bool> renewRunLease(
    RunLease lease, {
    required Duration leaseDuration,
  }) async => _transaction(() {
    if (leaseDuration <= Duration.zero) {
      throw ArgumentError.value(
        leaseDuration,
        'leaseDuration',
        'must be greater than zero',
      );
    }
    final current = _readRunLease(lease.runId);
    final now = _now;
    if (current == null ||
        current.workerId != lease.workerId ||
        current.leaseId != lease.leaseId ||
        current.isExpiredAt(now)) {
      return false;
    }
    _database.execute('UPDATE run_leases SET expires_at = ? WHERE run_id = ?', [
      now.add(leaseDuration).toIso8601String(),
      lease.runId,
    ]);
    return true;
  });

  @override
  Future<void> releaseRunLease(RunLease lease) async {
    _transaction(() {
      _database.execute(
        'DELETE FROM run_leases WHERE run_id = ? AND worker_id = ? AND lease_id = ?',
        [lease.runId, lease.workerId, lease.leaseId],
      );
    });
  }

  @override
  Future<bool> isCurrentRunLease(RunLease lease) async {
    _ensureOpen();
    final current = _readRunLease(lease.runId);
    return current != null &&
        current.workerId == lease.workerId &&
        current.leaseId == lease.leaseId &&
        !current.isExpiredAt(_now);
  }

  @override
  Future<CommandReceipt> enqueue(HarnessCommand command) async =>
      _transaction(() => _enqueueUnlocked(command));

  CommandReceipt _enqueueUnlocked(HarnessCommand command) {
    final previous = _readCommandReceipt(command.commandId);
    if (previous != null) {
      return CommandReceipt(
        commandId: command.commandId,
        status: CommandStatus.duplicate,
        threadId: previous.threadId,
        turnId: previous.turnId,
        runId: previous.runId,
      );
    }
    if (command.commandId.trim().isEmpty || command.threadId.trim().isEmpty) {
      final receipt = CommandReceipt(
        commandId: command.commandId,
        status: CommandStatus.rejected,
        threadId: command.threadId,
        reason: 'commandId and threadId are required',
      );
      _saveCommandReceipt(receipt);
      return receipt;
    }
    final receipt = CommandReceipt(
      commandId: command.commandId,
      status: CommandStatus.queued,
      threadId: command.threadId,
      turnId: command is SubmitTurn ? command.turnId : null,
      runId: command is SubmitTurn ? command.runId : null,
    );
    _database.execute(
      '''
      INSERT INTO commands (
        command_id, thread_id, command_priority, dispatch_priority,
        created_at, delivery_attempt, payload_json
      ) VALUES (?, ?, ?, ?, ?, 0, ?)
      ''',
      [
        command.commandId,
        command.threadId,
        command.priority.index,
        command.dispatchPriority,
        _now.toIso8601String(),
        _encode(harnessCommandToJson(command, includeSecrets: includeSecrets)),
      ],
    );
    _saveCommandReceipt(receipt);
    return receipt;
  }

  @override
  HarnessCommand? takeNext(String threadId) => _transaction(() {
    final row = _findReadyCommandRow(threadId);
    if (row == null) return null;
    final command = _decodeCommand(row);
    _database.execute('DELETE FROM commands WHERE command_id = ?', [
      command.commandId,
    ]);
    return command;
  });

  @override
  Set<String> pendingThreadIds() {
    _ensureOpen();
    return _database
        .select('SELECT DISTINCT thread_id FROM commands')
        .map((row) => row['thread_id'] as String)
        .toSet();
  }

  @override
  List<HarnessCommand> pending(String threadId) {
    _ensureOpen();
    final rows = _database.select(
      '''
      SELECT payload_json FROM commands
      WHERE thread_id = ?
      ORDER BY created_at ASC, command_id ASC
      ''',
      [threadId],
    );
    return List.unmodifiable(rows.map(_decodeCommand));
  }

  Row? _findReadyCommandRow(String threadId, {bool controlsOnly = false}) {
    final rows = _database.select(
      '''
      SELECT * FROM commands
      WHERE thread_id = ?
      ORDER BY dispatch_priority DESC, created_at ASC, command_id ASC
      ''',
      [threadId],
    );
    final now = _now;
    for (final row in rows) {
      final command = _decodeCommand(row);
      if (!command.dispatchable ||
          (controlsOnly && command.priority != CommandPriority.control)) {
        continue;
      }
      final availableAt = _date(row['available_at']);
      if (availableAt != null && availableAt.isAfter(now)) continue;
      final claimExpiresAt = _date(row['claimed_expires_at']);
      final claimedLease = _string(row['claimed_lease_id']);
      if (claimedLease != null &&
          claimExpiresAt != null &&
          claimExpiresAt.isAfter(now)) {
        continue;
      }
      if (claimedLease != null) {
        _clearCommandClaim(command.commandId);
      }
      return row;
    }
    return null;
  }

  void _clearCommandClaim(String commandId) {
    _database.execute(
      '''
      UPDATE commands SET
        claimed_worker_id = NULL,
        claimed_lease_id = NULL,
        claimed_expires_at = NULL
      WHERE command_id = ?
      ''',
      [commandId],
    );
  }

  HarnessCommand _decodeCommand(Row row) => harnessCommandFromJson(
    _objectMap(jsonDecode(_string(row['payload_json'])!)),
  );

  @override
  Future<CommandClaim?> claimNext(
    String threadId, {
    required String workerId,
    required Duration leaseDuration,
    bool controlsOnly = false,
  }) async => _transaction(() {
    if (workerId.trim().isEmpty) {
      throw ArgumentError.value(workerId, 'workerId', 'must not be empty');
    }
    if (leaseDuration <= Duration.zero) {
      throw ArgumentError.value(
        leaseDuration,
        'leaseDuration',
        'must be greater than zero',
      );
    }
    final row = _findReadyCommandRow(threadId, controlsOnly: controlsOnly);
    if (row == null) return null;
    final command = _decodeCommand(row);
    final now = _now;
    final deliveryAttempt = _int(row['delivery_attempt']) + 1;
    final leaseId =
        'command-lease-${now.microsecondsSinceEpoch}-${_random.nextInt(1 << 32)}';
    final expiresAt = now.add(leaseDuration);
    _database.execute(
      '''
      UPDATE commands SET
        claimed_worker_id = ?,
        claimed_lease_id = ?,
        claimed_expires_at = ?,
        delivery_attempt = ?
      WHERE command_id = ?
      ''',
      [
        workerId,
        leaseId,
        expiresAt.toIso8601String(),
        deliveryAttempt,
        command.commandId,
      ],
    );
    return CommandClaim(
      command: command,
      threadId: threadId,
      commandId: command.commandId,
      workerId: workerId,
      leaseId: leaseId,
      expiresAt: expiresAt,
      deliveryAttempt: deliveryAttempt,
    );
  });

  Row? _commandRow(String commandId) {
    final rows = _database.select(
      'SELECT * FROM commands WHERE command_id = ?',
      [commandId],
    );
    return rows.isEmpty ? null : rows.first;
  }

  bool _claimMatches(Row row, CommandClaim claim) {
    return _string(row['thread_id']) == claim.threadId &&
        _string(row['claimed_worker_id']) == claim.workerId &&
        _string(row['claimed_lease_id']) == claim.leaseId;
  }

  @override
  Future<bool> renewClaim(
    CommandClaim claim, {
    required Duration leaseDuration,
  }) async => _transaction(() {
    if (leaseDuration <= Duration.zero) return false;
    final row = _commandRow(claim.commandId);
    if (row == null || !_claimMatches(row, claim)) return false;
    final expiresAt = _date(row['claimed_expires_at']);
    if (expiresAt == null || !expiresAt.isAfter(_now)) return false;
    _database.execute(
      'UPDATE commands SET claimed_expires_at = ? WHERE command_id = ?',
      [_now.add(leaseDuration).toIso8601String(), claim.commandId],
    );
    return true;
  });

  @override
  Future<void> ackClaim(CommandClaim claim) async {
    _transaction(() {
      final row = _commandRow(claim.commandId);
      if (row != null && _claimMatches(row, claim)) {
        _database.execute('DELETE FROM commands WHERE command_id = ?', [
          claim.commandId,
        ]);
      }
    });
  }

  @override
  Future<void> releaseClaim(CommandClaim claim, {bool requeue = true}) async {
    _transaction(() {
      final row = _commandRow(claim.commandId);
      if (row == null || !_claimMatches(row, claim)) return;
      if (requeue) {
        _clearCommandClaim(claim.commandId);
      } else {
        _database.execute('DELETE FROM commands WHERE command_id = ?', [
          claim.commandId,
        ]);
      }
    });
  }

  @override
  Future<void> retryClaim(CommandClaim claim, {required Duration delay}) async {
    _transaction(() {
      final row = _commandRow(claim.commandId);
      if (row == null || !_claimMatches(row, claim)) return;
      _database.execute(
        '''
        UPDATE commands SET
          claimed_worker_id = NULL,
          claimed_lease_id = NULL,
          claimed_expires_at = NULL,
          available_at = ?
        WHERE command_id = ?
        ''',
        [_now.add(delay).toIso8601String(), claim.commandId],
      );
    });
  }

  @override
  Future<void> deadLetter(CommandClaim claim, {required String reason}) async {
    _transaction(() {
      final row = _commandRow(claim.commandId);
      if (row == null || !_claimMatches(row, claim)) return;
      _database.execute(
        '''
        INSERT OR REPLACE INTO dead_letters
          (thread_id, command_id, delivery_attempt, reason, failed_at, payload_json)
        VALUES (?, ?, ?, ?, ?, ?)
        ''',
        [
          claim.threadId,
          claim.commandId,
          claim.deliveryAttempt,
          reason,
          _now.toIso8601String(),
          _string(row['payload_json']),
        ],
      );
      _database.execute('DELETE FROM commands WHERE command_id = ?', [
        claim.commandId,
      ]);
    });
  }

  @override
  List<DeadLetterRecord> deadLetters(String threadId) {
    _ensureOpen();
    final rows = _database.select(
      '''
      SELECT command_id, delivery_attempt, reason, failed_at, payload_json
      FROM dead_letters WHERE thread_id = ? ORDER BY failed_at ASC, command_id ASC
      ''',
      [threadId],
    );
    return List.unmodifiable(
      rows.map(
        (row) => DeadLetterRecord(
          command: harnessCommandFromJson(
            _objectMap(jsonDecode(_string(row['payload_json'])!)),
          ),
          threadId: threadId,
          commandId: _string(row['command_id']) ?? '',
          deliveryAttempt: _int(row['delivery_attempt'], 1),
          reason: _string(row['reason']) ?? 'unknown',
          failedAt:
              _date(row['failed_at']) ??
              DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        ),
      ),
    );
  }

  @override
  Future<CommandReceipt> requeueDeadLetter(
    String threadId,
    String commandId, {
    String? newCommandId,
  }) async => _transaction(() {
    final rows = _database.select(
      '''
      SELECT payload_json FROM dead_letters
      WHERE thread_id = ? AND command_id = ?
      ''',
      [threadId, commandId],
    );
    if (rows.isEmpty) {
      throw DeadLetterCommandException(
        'Unknown dead-letter command $commandId for thread $threadId',
      );
    }
    final command = harnessCommandFromJson(
      _objectMap(jsonDecode(_string(rows.first['payload_json'])!)),
    );
    final replayId = replayCommandId(commandId, newCommandId);
    final receipt = _enqueueUnlocked(
      copyHarnessCommandWithId(command, replayId),
    );
    if (receipt.status == CommandStatus.duplicate) {
      throw DeadLetterCommandException(
        'Replay command id already exists: $replayId',
      );
    }
    _database.execute(
      'DELETE FROM dead_letters WHERE thread_id = ? AND command_id = ?',
      [threadId, commandId],
    );
    return receipt;
  });

  @override
  DateTime? nextClaimExpiry(String threadId) {
    _ensureOpen();
    final rows = _database.select(
      '''
      SELECT MIN(claimed_expires_at) AS earliest
      FROM commands
      WHERE thread_id = ? AND claimed_expires_at IS NOT NULL
      ''',
      [threadId],
    );
    return rows.isEmpty ? null : _date(rows.first['earliest']);
  }

  @override
  DateTime? nextAvailableAt(String threadId) {
    _ensureOpen();
    final rows = _database.select(
      '''
      SELECT MIN(available_at) AS earliest
      FROM commands
      WHERE thread_id = ? AND available_at IS NOT NULL
      ''',
      [threadId],
    );
    return rows.isEmpty ? null : _date(rows.first['earliest']);
  }

  @override
  Future<bool> promoteDraft(String threadId, String turnId) async =>
      _transaction(() {
        final rows = _database.select(
          '''
          SELECT * FROM commands
          WHERE thread_id = ? ORDER BY created_at ASC, command_id ASC
          ''',
          [threadId],
        );
        for (final row in rows) {
          final command = _decodeCommand(row);
          if (command is! SubmitTurn ||
              command.turnId != turnId ||
              command.queueMode != TurnQueueMode.draft) {
            continue;
          }
          final promoted = command.copyWithQueueMode(TurnQueueMode.insertNext);
          _updateCommandPayload(promoted);
          return true;
        }
        return false;
      });

  @override
  Future<CommandReceipt?> discardDraft(String threadId, String turnId) async =>
      _transaction(() {
        final rows = _database.select(
          '''
          SELECT * FROM commands
          WHERE thread_id = ? ORDER BY created_at ASC, command_id ASC
          ''',
          [threadId],
        );
        for (final row in rows) {
          final command = _decodeCommand(row);
          if (command is! SubmitTurn ||
              command.turnId != turnId ||
              command.queueMode != TurnQueueMode.draft) {
            continue;
          }
          _database.execute('DELETE FROM commands WHERE command_id = ?', [
            command.commandId,
          ]);
          final receipt = CommandReceipt(
            commandId: command.commandId,
            status: CommandStatus.discarded,
            threadId: threadId,
            turnId: command.turnId,
            runId: command.runId,
            reason: 'draft discarded',
          );
          _saveCommandReceipt(receipt);
          return receipt;
        }
        return null;
      });

  @override
  Future<bool> reorderDraft(
    String threadId,
    String turnId, {
    String? beforeTurnId,
  }) async => _transaction(() {
    final rows = _database.select(
      '''
      SELECT * FROM commands
      WHERE thread_id = ? ORDER BY created_at ASC, command_id ASC
      ''',
      [threadId],
    );
    final drafts = rows
        .map(_decodeCommand)
        .whereType<SubmitTurn>()
        .where((command) => command.queueMode == TurnQueueMode.draft)
        .toList();
    final targetIndex = drafts.indexWhere(
      (command) => command.turnId == turnId,
    );
    if (targetIndex < 0) return false;
    final target = drafts.removeAt(targetIndex);
    if (beforeTurnId == null) {
      drafts.add(target);
    } else {
      final beforeIndex = drafts.indexWhere(
        (command) => command.turnId == beforeTurnId,
      );
      if (beforeIndex < 0) return false;
      drafts.insert(beforeIndex, target);
    }
    final base = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    for (var index = 0; index < drafts.length; index++) {
      final command = drafts[index];
      _database
          .execute('UPDATE commands SET created_at = ? WHERE command_id = ?', [
            base.add(Duration(microseconds: index + 1)).toIso8601String(),
            command.commandId,
          ]);
    }
    return true;
  });

  void _updateCommandPayload(HarnessCommand command) {
    _database.execute(
      '''
      UPDATE commands SET dispatch_priority = ?, payload_json = ?
      WHERE command_id = ?
      ''',
      [
        command.dispatchPriority,
        _encode(harnessCommandToJson(command, includeSecrets: includeSecrets)),
        command.commandId,
      ],
    );
  }

  CommandReceipt? _readCommandReceipt(String commandId) {
    final rows = _database.select(
      'SELECT payload_json FROM command_receipts WHERE command_id = ?',
      [commandId],
    );
    if (rows.isEmpty) return null;
    return CommandReceipt.fromJson(
      _objectMap(jsonDecode(_string(rows.first['payload_json'])!)),
    );
  }

  @override
  Future<CommandReceipt?> readCommandReceipt(String commandId) async =>
      _readCommandReceipt(commandId);

  void _saveCommandReceipt(CommandReceipt receipt) {
    _database.execute(
      '''
      INSERT INTO command_receipts (command_id, payload_json)
      VALUES (?, ?)
      ON CONFLICT(command_id) DO UPDATE SET payload_json = excluded.payload_json
      ''',
      [receipt.commandId, _encode(receipt.toJson())],
    );
  }
}

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

import 'harness_storage.dart';
import 'harness_app_scope.dart';

/// Owns path validation and instruction resolution for device-local workspaces.
/// The HTTP client only supplies workspace IDs after registration.
final class HarnessWorkspaceService {
  static const maxInstructionBytes = 64 * 1024;

  final HarnessWorkspaceStore store;
  final path.Context _paths = path.Context(
    style: Platform.isWindows ? path.Style.windows : path.Style.posix,
  );
  final Random _random = Random.secure();

  HarnessWorkspaceService(this.store);

  Future<List<HarnessWorkspace>> list({
    bool includeArchived = false,
    String? appId,
  }) => appId == null
      ? store.listWorkspaces(includeArchived: includeArchived)
      : _scopedStore.listAppWorkspaces(appId, includeArchived: includeArchived);

  HarnessAppWorkspaceStore get _scopedStore {
    final value = store;
    if (value is! HarnessAppWorkspaceStore) {
      throw StateError('Application-scoped workspaces are unavailable');
    }
    return value as HarnessAppWorkspaceStore;
  }

  Future<HarnessWorkspace?> read(String id, {String? appId}) => appId == null
      ? store.readWorkspace(id)
      : _scopedStore.readAppWorkspace(appId, id);

  Future<void> _save(HarnessWorkspace workspace, String? appId) => appId == null
      ? store.saveWorkspace(workspace)
      : _scopedStore.saveAppWorkspace(appId, workspace);

  Future<HarnessWorkspace> register(String requestedRoot, {String? name}) =>
      registerFolders(<String>[requestedRoot], name: name);

  Future<HarnessWorkspace> registerFolders(
    List<String> requestedFolders, {
    String? name,
    String? appId,
  }) async {
    final canonicalFolders = await _canonicalDirectories(requestedFolders);
    final canonicalRoot = canonicalFolders.first;
    final existing = await list(includeArchived: true, appId: appId);
    for (final workspace in existing) {
      if (_samePathList(workspace.folderPaths, canonicalFolders)) {
        if (workspace.isArchived) {
          final restored = workspace.copyWith(
            rootPath: canonicalRoot,
            folderPaths: canonicalFolders,
            revision: workspace.revision + 1,
            updatedAt: DateTime.now().toUtc(),
            clearArchivedAt: true,
          );
          await _save(restored, appId);
          return restored;
        }
        return workspace;
      }
      if (workspace.folderPaths.any(
        (folder) =>
            canonicalFolders.any((candidate) => _samePath(folder, candidate)),
      )) {
        throw ArgumentError('A selected folder is already registered');
      }
    }

    final now = DateTime.now().toUtc();
    final workspace = HarnessWorkspace(
      workspaceId: _newWorkspaceId(),
      name: _cleanName(name) ?? _paths.basename(canonicalRoot),
      rootPath: canonicalRoot,
      folderPaths: canonicalFolders,
      revision: 1,
      createdAt: now,
      updatedAt: now,
    );
    await _save(workspace, appId);
    return workspace;
  }

  Future<HarnessWorkspace> update(
    String workspaceId, {
    String? name,
    String? rootPath,
    List<String>? folderPaths,
    bool? archived,
    String? appId,
  }) async {
    final current = await _read(workspaceId, appId);
    final requestedFolders =
        folderPaths ??
        (rootPath == null ? current.folderPaths : <String>[rootPath]);
    final nextFolders = folderPaths == null && rootPath == null
        ? current.folderPaths
        : await _canonicalDirectories(requestedFolders);
    final nextRoot = nextFolders.first;
    if (folderPaths != null || rootPath != null) {
      for (final other in await list(includeArchived: true, appId: appId)) {
        if (other.workspaceId != workspaceId &&
            other.folderPaths.any(
              (folder) =>
                  nextFolders.any((candidate) => _samePath(folder, candidate)),
            )) {
          throw ArgumentError(
            'A selected folder is already registered in another workspace',
          );
        }
      }
    }
    final nextName =
        _cleanName(name) ??
        (folderPaths == null && rootPath == null
            ? current.name
            : _paths.basename(nextRoot));
    final archivedAt = archived == null
        ? current.archivedAt
        : archived
        ? (current.archivedAt ?? DateTime.now().toUtc())
        : null;
    final updated = current.copyWith(
      name: nextName,
      rootPath: nextRoot,
      folderPaths: nextFolders,
      revision: current.revision + 1,
      updatedAt: DateTime.now().toUtc(),
      archivedAt: archivedAt,
      clearArchivedAt: archived == false,
    );
    await _save(updated, appId);
    return updated;
  }

  Future<WorkspaceExecutionContext> resolve(
    String workspaceId, {
    String? appId,
  }) async {
    final workspace = await _read(workspaceId, appId);
    if (workspace.isArchived) {
      throw ArgumentError('Workspace is archived');
    }
    final roots = await _canonicalDirectories(workspace.folderPaths);
    final sources = <WorkspaceInstructionSource>[];
    for (final root in roots) {
      final instructionFile = File(_paths.join(root, 'AGENTS.md'));
      if (!await instructionFile.exists()) continue;
      final resolvedInstructionPath = _paths.normalize(
        await instructionFile.resolveSymbolicLinks(),
      );
      if (!_contains(root, resolvedInstructionPath)) {
        throw ArgumentError('Workspace AGENTS.md resolves outside its root');
      }
      final length = await instructionFile.length();
      if (length > maxInstructionBytes) {
        throw ArgumentError(
          'Workspace AGENTS.md exceeds the ${maxInstructionBytes ~/ 1024} KiB limit',
        );
      }
      final bytes = await instructionFile.readAsBytes();
      final content = utf8.decode(bytes, allowMalformed: false);
      sources.add(
        WorkspaceInstructionSource(
          path: _paths.join(root, 'AGENTS.md'),
          sha256: sha256.convert(bytes).toString(),
          content: content,
        ),
      );
    }
    return WorkspaceExecutionContext(
      workspaceId: workspace.workspaceId,
      workspaceRevision: workspace.revision,
      canonicalRoot: roots.first,
      canonicalRoots: roots,
      workingDirectory: roots.first,
      accessPolicy: appId == null || appId == HarnessAppScope.hostAppId
          ? const WorkspaceAccessPolicy(
              requireApprovalForSideEffects: false,
              allowExternalFileAccess: true,
            )
          : const WorkspaceAccessPolicy(),
      instructions: ResolvedInstructionManifest(sources: sources),
    );
  }

  Future<HarnessWorkspace> _read(String id, String? appId) async {
    final normalized = id.trim();
    if (normalized.isEmpty) throw ArgumentError('workspaceId is required');
    final workspace = await read(normalized, appId: appId);
    if (workspace == null) throw ArgumentError('Unknown workspace');
    return workspace;
  }

  Future<String> _canonicalDirectory(String requested) async {
    final value = requested.trim();
    if (value.isEmpty) throw ArgumentError('A workspace folder is required');
    final absolute = _paths.normalize(
      _paths.isAbsolute(value)
          ? value
          : _paths.join(Directory.current.path, value),
    );
    try {
      final directory = Directory(absolute);
      if (!await directory.exists()) {
        throw ArgumentError('Workspace folder does not exist');
      }
      return _paths.normalize(await directory.resolveSymbolicLinks());
    } on FileSystemException catch (error) {
      throw ArgumentError('Workspace folder is unavailable: ${error.message}');
    }
  }

  Future<List<String>> _canonicalDirectories(List<String> requested) async {
    if (requested.isEmpty)
      throw ArgumentError('At least one folder is required');
    final canonical = <String>[];
    for (final value in requested) {
      final root = await _canonicalDirectory(value);
      if (!canonical.any((existing) => _samePath(existing, root))) {
        canonical.add(root);
      }
    }
    if (canonical.isEmpty)
      throw ArgumentError('At least one folder is required');
    return List.unmodifiable(canonical);
  }

  bool _contains(String root, String candidate) {
    final relative = _paths.relative(candidate, from: root);
    return relative.isEmpty ||
        (!_paths.isAbsolute(relative) &&
            relative != '..' &&
            !relative.startsWith('..${_paths.separator}'));
  }

  bool _samePath(String left, String right) {
    final normalizedLeft = _paths.normalize(left);
    final normalizedRight = _paths.normalize(right);
    return Platform.isWindows
        ? normalizedLeft.toLowerCase() == normalizedRight.toLowerCase()
        : normalizedLeft == normalizedRight;
  }

  bool _samePathList(List<String> left, List<String> right) =>
      left.length == right.length &&
      List.generate(
        left.length,
        (index) => _samePath(left[index], right[index]),
      ).every((same) => same);

  String? _cleanName(String? value) {
    final clean = value?.trim();
    if (clean == null || clean.isEmpty) return null;
    if (clean.length > 120) {
      throw ArgumentError('Workspace name must contain 1 to 120 characters');
    }
    return clean;
  }

  String _newWorkspaceId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }
}

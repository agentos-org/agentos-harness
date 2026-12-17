/// A directory registered with this Harness host.
///
/// Workspace metadata is device-local. The canonical path is returned by the
/// local API only; remote clients should receive the id and display name.
final class HarnessWorkspace {
  final String workspaceId;
  final String name;

  /// First folder kept as the compatibility default working directory.
  final String rootPath;
  final List<String> folderPaths;
  final int revision;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? archivedAt;

  HarnessWorkspace({
    required this.workspaceId,
    required this.name,
    required this.rootPath,
    List<String>? folderPaths,
    required this.revision,
    required this.createdAt,
    required this.updatedAt,
    this.archivedAt,
  }) : folderPaths = List.unmodifiable(
         folderPaths == null || folderPaths.isEmpty
             ? <String>[rootPath]
             : folderPaths,
       );

  bool get isArchived => archivedAt != null;

  HarnessWorkspace copyWith({
    String? name,
    String? rootPath,
    List<String>? folderPaths,
    int? revision,
    DateTime? updatedAt,
    DateTime? archivedAt,
    bool clearArchivedAt = false,
  }) => HarnessWorkspace(
    workspaceId: workspaceId,
    name: name ?? this.name,
    rootPath:
        rootPath ??
        (folderPaths == null || folderPaths.isEmpty
            ? this.rootPath
            : folderPaths.first),
    folderPaths:
        folderPaths ??
        (rootPath == null ? this.folderPaths : <String>[rootPath]),
    revision: revision ?? this.revision,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    archivedAt: clearArchivedAt ? null : archivedAt ?? this.archivedAt,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'workspaceId': workspaceId,
    'name': name,
    'rootPath': rootPath,
    'folderPaths': folderPaths,
    'revision': revision,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'archivedAt': archivedAt?.toUtc().toIso8601String(),
  };

  factory HarnessWorkspace.fromJson(Map<String, Object?> json) {
    final workspaceId = json['workspaceId'];
    final name = json['name'];
    final rootPath = json['rootPath'];
    final rawFolderPaths = json['folderPaths'];
    final folderPaths = rawFolderPaths is List
        ? rawFolderPaths
              .whereType<String>()
              .map((value) => value.trim())
              .where((value) => value.isNotEmpty)
              .toList(growable: false)
        : const <String>[];
    if (workspaceId is! String ||
        workspaceId.trim().isEmpty ||
        name is! String ||
        name.trim().isEmpty ||
        (rootPath is! String || rootPath.trim().isEmpty) &&
            folderPaths.isEmpty) {
      throw const FormatException('Invalid Harness workspace metadata');
    }
    final createdAt = DateTime.tryParse(json['createdAt'] as String? ?? '');
    final updatedAt = DateTime.tryParse(json['updatedAt'] as String? ?? '');
    if (createdAt == null || updatedAt == null) {
      throw const FormatException('Workspace timestamps are invalid');
    }
    return HarnessWorkspace(
      workspaceId: workspaceId,
      name: name,
      rootPath: folderPaths.isNotEmpty ? folderPaths.first : rootPath as String,
      folderPaths: folderPaths,
      revision: (json['revision'] as num?)?.toInt() ?? 1,
      createdAt: createdAt.toUtc(),
      updatedAt: updatedAt.toUtc(),
      archivedAt: DateTime.tryParse(json['archivedAt'] as String? ?? '')
          ?.toUtc(),
    );
  }
}

/// Workspace-scoped filesystem and approval constraints carried to a Run.
///
/// This describes policy; enforcement still belongs to the provider or tool
/// host that performs the actual filesystem/process operation.
final class WorkspaceAccessPolicy {
  final bool restrictFilesystemToWorkspace;
  final bool requireApprovalForSideEffects;
  final bool allowExternalFileAccess;

  const WorkspaceAccessPolicy({
    this.restrictFilesystemToWorkspace = true,
    this.requireApprovalForSideEffects = true,
    this.allowExternalFileAccess = false,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'restrictFilesystemToWorkspace': restrictFilesystemToWorkspace,
    'requireApprovalForSideEffects': requireApprovalForSideEffects,
    if (allowExternalFileAccess) 'allowExternalFileAccess': true,
  };

  factory WorkspaceAccessPolicy.fromJson(Map<String, Object?> json) =>
      WorkspaceAccessPolicy(
        allowExternalFileAccess: json['allowExternalFileAccess'] == true,
        restrictFilesystemToWorkspace:
            json['restrictFilesystemToWorkspace'] as bool? ?? true,
        requireApprovalForSideEffects:
            json['requireApprovalForSideEffects'] as bool? ?? true,
      );
}

/// One project instruction file captured for a particular Run.
final class WorkspaceInstructionSource {
  final String path;
  final String sha256;
  final String content;

  const WorkspaceInstructionSource({
    required this.path,
    required this.sha256,
    required this.content,
  });

  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'sha256': sha256,
    'content': content,
  };

  factory WorkspaceInstructionSource.fromJson(Map<String, Object?> json) =>
      WorkspaceInstructionSource(
        path: json['path'] as String? ?? '',
        sha256: json['sha256'] as String? ?? '',
        content: json['content'] as String? ?? '',
      );
}

/// Frozen instruction sources used to build a Run's initial model context.
final class ResolvedInstructionManifest {
  final List<WorkspaceInstructionSource> sources;

  ResolvedInstructionManifest({
    List<WorkspaceInstructionSource> sources = const [],
  }) : sources = List.unmodifiable(sources);

  bool get isEmpty => sources.isEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
    'sources': sources.map((source) => source.toJson()).toList(),
  };

  factory ResolvedInstructionManifest.fromJson(Map<String, Object?> json) {
    final sources = json['sources'];
    return ResolvedInstructionManifest(
      sources: sources is List
          ? sources
                .whereType<Map>()
                .map(
                  (source) => WorkspaceInstructionSource.fromJson(
                    _workspaceObjectMap(source),
                  ),
                )
                .toList(growable: false)
          : const [],
    );
  }
}

/// Immutable workspace snapshot attached to a Run or its Thread binding.
final class WorkspaceExecutionContext {
  final String workspaceId;
  final int workspaceRevision;
  final String canonicalRoot;
  final List<String> canonicalRoots;
  final String workingDirectory;
  final WorkspaceAccessPolicy accessPolicy;
  final ResolvedInstructionManifest instructions;

  WorkspaceExecutionContext({
    required this.workspaceId,
    required this.workspaceRevision,
    required this.canonicalRoot,
    List<String>? canonicalRoots,
    required this.workingDirectory,
    this.accessPolicy = const WorkspaceAccessPolicy(),
    ResolvedInstructionManifest? instructions,
  }) : canonicalRoots = List.unmodifiable(
         canonicalRoots == null || canonicalRoots.isEmpty
             ? <String>[canonicalRoot]
             : canonicalRoots,
       ),
       instructions = instructions ?? ResolvedInstructionManifest() {
    if (workspaceId.trim().isEmpty ||
        workspaceRevision <= 0 ||
        canonicalRoot.trim().isEmpty ||
        workingDirectory.trim().isEmpty) {
      throw ArgumentError('Workspace execution context is incomplete');
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'workspaceId': workspaceId,
    'workspaceRevision': workspaceRevision,
    'canonicalRoot': canonicalRoot,
    'canonicalRoots': canonicalRoots,
    'workingDirectory': workingDirectory,
    'accessPolicy': accessPolicy.toJson(),
    'instructions': instructions.toJson(),
  };

  factory WorkspaceExecutionContext.fromJson(Map<String, Object?> json) {
    final accessPolicy = json['accessPolicy'];
    final instructions = json['instructions'];
    return WorkspaceExecutionContext(
      workspaceId: json['workspaceId'] as String? ?? '',
      workspaceRevision: (json['workspaceRevision'] as num?)?.toInt() ?? 0,
      canonicalRoot: json['canonicalRoot'] as String? ?? '',
      canonicalRoots: json['canonicalRoots'] is List
          ? (json['canonicalRoots'] as List).whereType<String>().toList()
          : null,
      workingDirectory: json['workingDirectory'] as String? ?? '',
      accessPolicy: accessPolicy is Map
          ? WorkspaceAccessPolicy.fromJson(_workspaceObjectMap(accessPolicy))
          : const WorkspaceAccessPolicy(),
      instructions: instructions is Map
          ? ResolvedInstructionManifest.fromJson(
              _workspaceObjectMap(instructions),
            )
          : ResolvedInstructionManifest(),
    );
  }
}

/// Resolves the latest host-owned execution context for a registered folder.
/// The engine calls this when a queued command is about to become a Run so
/// changes made while it waited are applied to that Run.
typedef WorkspaceExecutionContextResolver =
    Future<WorkspaceExecutionContext> Function(String workspaceId);

typedef AppWorkspaceExecutionContextResolver =
    Future<WorkspaceExecutionContext> Function(
      String workspaceId,
      String threadId,
    );
typedef AppDefaultWorkspaceContextResolver =
    Future<WorkspaceExecutionContext?> Function(String threadId);

Map<String, Object?> _workspaceObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  return const <String, Object?>{};
}

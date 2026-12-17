import 'dart:convert';
import 'dart:io';

import 'artifact_store.dart';
import '../persistence/json_file_lock.dart';

/// Simple filesystem implementation for local recovery and development.
/// Each artifact is written as one JSON document under [directoryPath].
///
/// This adapter belongs to the native entrypoint because it uses `dart:io`.
final class JsonFileContextArtifactStore
    implements ContextArtifactStore, ContextArtifactMaintenance {
  final String directoryPath;
  var _counter = 0;

  JsonFileContextArtifactStore(this.directoryPath);

  @override
  Future<ContextArtifact> put(
    String content, {
    String mediaType = 'text/plain',
    Map<String, Object?> metadata = const {},
  }) async {
    return _withStoreLock(() async {
      _counter++;
      final artifact = ContextArtifact(
        artifactId:
            'context-artifact-${DateTime.now().microsecondsSinceEpoch}-$_counter',
        mediaType: mediaType,
        content: content,
        metadata: metadata,
      );
      final file = File(
        '$_pathPrefix/${_safeSegment(artifact.artifactId)}.json',
      );
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(jsonEncode(artifact.toJson()), flush: true);
      await temporary.rename(file.path);
      return artifact;
    });
  }

  @override
  Future<ContextArtifact?> get(String artifactId) async {
    final file = File('$_pathPrefix/${_safeSegment(artifactId)}.json');
    if (!await file.exists()) return null;
    final value = jsonDecode(await file.readAsString());
    if (value is! Map) return null;
    return ContextArtifact.fromJson(
      value.map((key, value) => MapEntry(key.toString(), value)),
    );
  }

  @override
  Future<List<ContextArtifact>> listArtifacts({
    DateTime? createdBefore,
    int? limit,
  }) async {
    if (limit != null && limit < 0) {
      throw ArgumentError.value(limit, 'limit', 'must not be negative');
    }
    return _withStoreLock(() async {
      final directory = Directory(directoryPath);
      if (!await directory.exists()) return const [];
      final files = await directory
          .list()
          .where((entity) => entity is File && entity.path.endsWith('.json'))
          .cast<File>()
          .toList();
      final artifacts = <ContextArtifact>[];
      for (final file in files) {
        try {
          final value = jsonDecode(await file.readAsString());
          if (value is! Map) continue;
          final artifact = ContextArtifact.fromJson(
            value.map((key, value) => MapEntry(key.toString(), value)),
          );
          if (createdBefore == null ||
              artifact.createdAt.isBefore(createdBefore)) {
            artifacts.add(artifact);
          }
        } on FormatException {
          // Ignore malformed historical artifacts during maintenance scans.
        }
      }
      artifacts.sort(
        (left, right) => left.createdAt.compareTo(right.createdAt),
      );
      final bounded = limit == null || limit >= artifacts.length
          ? artifacts
          : artifacts.sublist(0, limit);
      return List.unmodifiable(bounded);
    });
  }

  @override
  Future<bool> delete(String artifactId) async {
    return _withStoreLock(() async {
      final file = File('$_pathPrefix/${_safeSegment(artifactId)}.json');
      if (!await file.exists()) return false;
      await file.delete();
      return true;
    });
  }

  String get _pathPrefix => directoryPath;

  File get _lockFile => File('$_pathPrefix/artifacts.lock');

  Future<T> _withStoreLock<T>(Future<T> Function() action) async {
    await Directory(directoryPath).create(recursive: true);
    return withJsonFileLock(_lockFile, action);
  }

  String _safeSegment(String value) {
    final segment = value.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_.-]+'), '_');
    return segment.isEmpty ? 'artifact' : segment;
  }
}

import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:path/path.dart' as path;

/// Local unbound chats can inspect the host filesystem. Shared hosts retain
/// their isolated fallback directory; registered workspaces resolve separately.
Future<WorkspaceExecutionContext> resolveDefaultExecutionContext({
  required Map<String, String> environment,
  required String storageDirectory,
  bool sharedHost = false,
}) async {
  if (sharedHost) {
    final directory = Directory(
      path.join(storageDirectory, 'default-workspace'),
    );
    await directory.create(recursive: true);
    final root = await directory.resolveSymbolicLinks();
    return WorkspaceExecutionContext(
      workspaceId: 'harness-default',
      workspaceRevision: 1,
      canonicalRoot: root,
      workingDirectory: root,
    );
  }

  final home =
      (Platform.isWindows ? environment['USERPROFILE'] : environment['HOME'])
          ?.trim();
  if (home == null || home.isEmpty || !path.isAbsolute(home)) {
    throw StateError('Local Harness requires an absolute user home directory');
  }
  final workingDirectory = await Directory(home).resolveSymbolicLinks();
  return WorkspaceExecutionContext(
    workspaceId: 'harness-local-filesystem',
    workspaceRevision: 1,
    canonicalRoot: path.rootPrefix(workingDirectory),
    workingDirectory: workingDirectory,
    accessPolicy: const WorkspaceAccessPolicy(
      restrictFilesystemToWorkspace: false,
    ),
  );
}

import 'dart:io';

import 'package:agentos_harness_web_host/default_execution_context.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  test(
    'local chat has global scope and starts at home without creating a workspace',
    () async {
      final home = await Directory.systemTemp.createTemp('harness-home-');
      addTearDown(() => home.delete(recursive: true));
      final storage = path.join(home.path, 'storage');
      final context = await resolveDefaultExecutionContext(
        environment: {'HOME': home.path, 'USERPROFILE': home.path},
        storageDirectory: storage,
      );
      expect(context.workingDirectory, await home.resolveSymbolicLinks());
      expect(context.canonicalRoot, path.rootPrefix(context.workingDirectory));
      expect(context.accessPolicy.restrictFilesystemToWorkspace, isFalse);
      expect(context.accessPolicy.requireApprovalForSideEffects, isTrue);
      expect(await Directory(storage).exists(), isFalse);
    },
  );

  test('shared host retains isolated default scope', () async {
    final storage = await Directory.systemTemp.createTemp('harness-shared-');
    addTearDown(() => storage.delete(recursive: true));
    final context = await resolveDefaultExecutionContext(
      environment: {},
      storageDirectory: storage.path,
      sharedHost: true,
    );
    expect(
      context.canonicalRoot,
      await Directory(
        path.join(storage.path, 'default-workspace'),
      ).resolveSymbolicLinks(),
    );
    expect(context.accessPolicy.restrictFilesystemToWorkspace, isTrue);
    expect(context.accessPolicy.requireApprovalForSideEffects, isTrue);
  });
}

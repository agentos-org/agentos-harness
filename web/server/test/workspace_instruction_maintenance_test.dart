import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness_web_host/harness_workspace_service.dart';
import 'package:agentos_harness_web_host/sqlite_harness_store.dart';
import 'package:agentos_harness_web_host/workspace_instruction_maintenance.dart';
import 'package:test/test.dart';

void main() {
  test(
    'maintains verified root paths while preserving manual instructions',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'harness-workspace-facts-',
      );
      addTearDown(() => temp.delete(recursive: true));
      final root = await Directory('${temp.path}/project').create();
      final store = await SqliteHarnessStore.open('${temp.path}/store.sqlite');
      addTearDown(store.close);
      final service = HarnessWorkspaceService(store);
      final workspace = await service.register(root.path);
      final context = await service.resolve(workspace.workspaceId);
      final state = Directory('${temp.path}/state');
      final maintenance = WorkspaceInstructionMaintenance(service, state);
      final instructions = File('${root.path}/AGENTS.md');

      await maintenance.maintain(context);
      expect(await instructions.exists(), isFalse);

      const manual = '# Team rules\n\nKeep this text.\n';
      await instructions.writeAsString(manual);
      await File('${root.path}/README.md').writeAsString('# Project');
      await maintenance.maintain(context);
      final initial = await instructions.readAsString();
      expect(initial, startsWith(manual));
      expect(initial, contains('- `README.md`'));
      expect(
        (await service.resolve(
          workspace.workspaceId,
        )).instructions.sources.single.content,
        initial,
      );

      final modifiedAt = await instructions.lastModified();
      await maintenance.maintain(context);
      expect(await instructions.lastModified(), modifiedAt);
      await Directory('${root.path}/docs').create();
      await maintenance.maintain(context);
      expect(await instructions.readAsString(), contains('- `docs/`'));

      final edited = (await instructions.readAsString()).replaceFirst(
        '- `README.md`',
        '- Read the team README first.',
      );
      await instructions.writeAsString(edited);
      HarnessEvent evidence(
        int sequence,
        String id,
        HarnessEventType type,
        Map<String, Object?> data,
      ) => HarnessEvent(
        eventId: 'event-$sequence',
        threadId: 'thread',
        sequence: sequence,
        timestamp: DateTime.utc(2026),
        type: type,
        lifecycle: type == HarnessEventType.toolStarted
            ? EventLifecycle.started
            : EventLifecycle.completed,
        callId: id,
        payload: {
          'functionName': 'PTYServer_spawnAndAttach',
          'toolId': 'pty',
          'idempotencyKey': id,
          ...data,
        },
      );
      List<HarnessEvent> command(
        int sequence,
        String id,
        String file,
        List<String> args,
        int exitCode,
      ) => [
        evidence(sequence, id, HarnessEventType.toolStarted, {
          'arguments': {
            'cwd': context.canonicalRoot,
            'file': file,
            'args': args,
          },
        }),
        evidence(sequence + 1, id, HarnessEventType.toolCompleted, {
          'result': {
            'streamEvents': [
              {
                'event': 'data',
                'result': {'type': 'exit', 'exitCode': exitCode},
              },
            ],
          },
        }),
      ];
      await maintenance.maintain(
        context,
        events: [
          ...command(1, 'verified', 'dart', ['test'], 0),
          ...command(3, 'failed', 'cargo', ['test'], 1),
          ...command(5, 'unsafe', 'sh', ['-c', 'dart test'], 0),
        ],
      );
      final withCommands = await instructions.readAsString();
      expect(withCommands, contains('- Read the team README first.'));
      expect(withCommands, isNot(contains('- `README.md`')));
      expect(withCommands, contains('- Verified command: `dart test`'));
      expect(withCommands, isNot(contains('cargo test')));
      expect(withCommands, isNot(contains('sh -c')));
      await WorkspaceInstructionMaintenance(service, state).maintain(context);
      expect(await instructions.readAsString(), withCommands);

      await instructions.writeAsString(manual);
      await WorkspaceInstructionMaintenance(service, state).maintain(context);
      expect(await instructions.readAsString(), manual);
    },
  );
}

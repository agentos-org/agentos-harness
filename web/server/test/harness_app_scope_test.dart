import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness_web_host/harness_app_scope.dart';
import 'package:agentos_harness_web_host/harness_workspace_service.dart';
import 'package:agentos_harness_web_host/sqlite_harness_store.dart';
import 'package:test/test.dart';

void main() {
  const host = HarnessAppScope.hostAppId;
  const app = 'com.test.other';
  final prefix =
      '__agentos_bundle_${base64Url.encode(utf8.encode(app)).replaceAll('=', '')}_';
  final appThread =
      '$prefix${base64Url.encode(utf8.encode('same-id')).replaceAll('=', '')}';
  final config = LLMConfig(model: 'test');

  HarnessCheckpoint checkpoint(String id, String? actor, String workspaceId) =>
      HarnessCheckpoint(
        threadId: id,
        defaultConfig: config,
        configVersion: 1,
        sequence: 0,
        workspaceContext: WorkspaceExecutionContext(
          workspaceId: workspaceId,
          workspaceRevision: 1,
          canonicalRoot: '/tmp',
          workingDirectory: '/tmp',
        ),
        turns: [
          HarnessTurnCheckpoint(
            turnId: 'turn',
            threadId: id,
            input: 'x',
            status: TurnStatus.completed,
            config: config,
            configVersion: 1,
            actorId: actor,
          ),
        ],
      );

  test('checks both existing and new threads against the requesting app', () {
    final scope = HarnessAppScope([
      checkpoint('host-thread', host, 'shared'),
      checkpoint(appThread, app, 'shared'),
      checkpoint('ambiguous', 'com.test.other', 'foreign'),
    ]);
    expect(scope.allows(host, 'host-thread'), isTrue);
    expect(scope.allows(host, appThread), isFalse);
    expect(scope.allows(app, appThread), isTrue);
    expect(scope.allows(app, 'host-thread'), isFalse);
    expect(scope.allows(host, 'ambiguous'), isFalse);
    expect(scope.workspaceOwners['shared'], {host, app});
    expect(scope.allowsCommand(host, '${prefix}foreign'), isFalse);
    expect(scope.allowsCommand(app, '${prefix}own'), isTrue);
  });

  test('migrates shared workspaces into independent app records', () async {
    final root = await Directory.systemTemp.createTemp('harness-app-scope-');
    addTearDown(() => root.delete(recursive: true));
    final project = await Directory('${root.path}/project').create();
    final orphan = await Directory('${root.path}/orphan').create();
    final db = '${root.path}/state.sqlite';
    var store = await SqliteHarnessStore.open(db);
    final legacy = HarnessWorkspaceService(store);
    final shared = await legacy.register(project.path, name: 'shared');
    final unassigned = await legacy.register(orphan.path, name: 'unassigned');
    await store.migrateAppWorkspaces({
      shared.workspaceId: {host, app},
    });
    final scoped = HarnessWorkspaceService(store);
    expect(
      (await scoped.list(appId: host)).single.workspaceId,
      shared.workspaceId,
    );
    expect(
      (await scoped.list(appId: app)).single.workspaceId,
      shared.workspaceId,
    );
    expect(await scoped.read(unassigned.workspaceId, appId: host), isNull);
    await scoped.update(
      shared.workspaceId,
      name: 'host-only name',
      appId: host,
    );
    expect((await scoped.read(shared.workspaceId, appId: app))!.name, 'shared');
    expect(
      (await scoped.resolve(
        shared.workspaceId,
        appId: app,
      )).accessPolicy.restrictFilesystemToWorkspace,
      isTrue,
    );
    store.close();
    store = await SqliteHarnessStore.open(db);
    expect(
      (await store.readAppWorkspace(host, shared.workspaceId))!.name,
      'host-only name',
    );
    expect(
      (await store.readAppWorkspace(app, shared.workspaceId))!.name,
      'shared',
    );
    store.close();
  });
}

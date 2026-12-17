import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:agentos_harness_web_host/harness_app_scope.dart';
import 'package:agentos_harness_web_host/harness_workspace_service.dart';
import 'package:agentos_harness_web_host/sqlite_harness_store.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'each app can only list and access its own threads, runs and workspaces',
    () async {
      const host = HarnessAppScope.hostAppId;
      const app = 'com.test.other';
      const otherApp = 'com.test.anrelated';
      final appPrefix =
          '__agentos_bundle_${base64Url.encode(utf8.encode(app)).replaceAll('=', '')}_';
      final foreignThread =
          '$appPrefix${base64Url.encode(utf8.encode('chat')).replaceAll('=', '')}';
      final persistence = InMemoryHarnessPersistence();
      final engine = InMemoryHarnessEngine(
        persistence: persistence,
        modelExecutor: _Model(),
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: RuntimeToolRouter(_NoTools()),
      );
      Future<String> start(String threadId, String actor) async {
        final handle = await engine.start(
          HarnessRequest(
            requestId: 'request-$actor',
            threadId: threadId,
            actorId: actor,
            goal: 'hello',
            llmConfig: LLMConfig(model: 'test'),
          ),
        );
        await handle.result;
        return handle.runId;
      }

      final hostRun = await start('host-thread', host);
      final foreignRun = await start(foreignThread, app);
      final scope = HarnessAppScope(await persistence.loadCheckpoints());
      final root = await Directory.systemTemp.createTemp('harness-app-http-');
      final hostFolder = await Directory('${root.path}/host').create();
      final appFolder = await Directory('${root.path}/other').create();
      final storage = await SqliteHarnessStore.open(
        '${root.path}/state.sqlite',
      );
      final workspace = HarnessWorkspaceService(storage);
      final hostWorkspace = await workspace.registerFolders([
        hostFolder.path,
      ], appId: host);
      final server = HarnessHttpServer(
        engine: engine,
        port: 0,
        bearerToken: 'test-token',
        actorIdResolver: (request) =>
            request.headers.value('x-agentos-app-bundle-id'),
        threadAccessChecker: scope.allows,
        commandAccessChecker: scope.allowsCommand,
        appWorkspaceListProvider: (actor, {required includeArchived}) =>
            workspace.list(
              appId: scope.appId(actor),
              includeArchived: includeArchived,
            ),
        appWorkspaceCreateHandler: (actor, folders, name) => workspace
            .registerFolders(folders, name: name, appId: scope.appId(actor)),
        appWorkspaceUpdateHandler:
            (actor, id, {name, rootPath, folderPaths, archived}) =>
                workspace.update(
                  id,
                  name: name,
                  rootPath: rootPath,
                  folderPaths: folderPaths,
                  archived: archived,
                  appId: scope.appId(actor),
                ),
        appWorkspaceContextResolver: (actor, id) =>
            workspace.resolve(id, appId: scope.appId(actor)),
      );
      await server.start();
      final client = HttpClient();
      Future<(int, Map<String, dynamic>)> request(
        String actor,
        String method,
        String url, [
        Map<String, Object?>? body,
      ]) async {
        final req = await client.openUrl(
          method,
          Uri.parse('http://127.0.0.1:${server.boundPort}$url'),
        );
        req.headers.set('authorization', 'Bearer test-token');
        req.headers.set('x-agentos-app-bundle-id', actor);
        if (body != null) {
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode(body));
        }
        final response = await req.close();
        return (
          response.statusCode,
          jsonDecode(await utf8.decoder.bind(response).join())
              as Map<String, dynamic>,
        );
      }

      try {
        final (_, hostList) = await request(host, 'GET', '/v1/threads');
        final (_, appList) = await request(app, 'GET', '/v1/threads');
        expect((hostList['threads'] as List).map((item) => item['threadId']), [
          'host-thread',
        ]);
        expect((appList['threads'] as List).map((item) => item['threadId']), [
          foreignThread,
        ]);
        final escapedForeign = Uri.encodeComponent(foreignThread);
        for (final url in [
          '/v1/threads/$escapedForeign',
          '/v1/threads/$escapedForeign/events',
          '/v1/runs/${Uri.encodeComponent(foreignRun)}/result',
        ]) {
          expect((await request(host, 'GET', url)).$1, 404, reason: url);
        }
        expect((await request(app, 'GET', '/v1/threads/host-thread')).$1, 404);
        expect(
          (await request(
            app,
            'GET',
            '/v1/runs/${Uri.encodeComponent(hostRun)}/result',
          )).$1,
          404,
        );
        expect(
          (await request(host, 'POST', '/v1/threads', {
            'sourceThreadId': foreignThread,
            'threadId': 'copy',
            'throughTurnId': 'turn',
            'title': 'copy',
          })).$1,
          404,
        );
        expect(
          (await request(host, 'POST', '/v1/threads/host-thread/commands', {
            'type': 'resume_run',
            'commandId': 'owned',
            'targetRunId': foreignRun,
          })).$1,
          404,
        );
        final (_, operations) = await request(host, 'GET', '/v1/ops/snapshot');
        expect(operations['threadCount'], 1);
        final (createdStatus, createdBody) = await request(
          app,
          'POST',
          '/v1/workspaces',
          {
            'folderPaths': [hostFolder.path],
            'name': 'app workspace',
          },
        );
        expect(createdStatus, 201);
        final appWorkspaceId =
            (createdBody['workspace'] as Map)['workspaceId'] as String;
        expect(appWorkspaceId, isNot(hostWorkspace.workspaceId));
        final (_, hostWorkspaces) = await request(
          host,
          'GET',
          '/v1/workspaces',
        );
        final (_, appWorkspaces) = await request(app, 'GET', '/v1/workspaces');
        expect(
          (hostWorkspaces['workspaces'] as List).single['workspaceId'],
          hostWorkspace.workspaceId,
        );
        expect(
          (appWorkspaces['workspaces'] as List).single['workspaceId'],
          appWorkspaceId,
        );
        final (updatedStatus, updatedBody) = await request(
          app,
          'PATCH',
          '/v1/workspaces/$appWorkspaceId',
          {'name': 'changed'},
        );
        expect(updatedStatus, 200);
        expect((updatedBody['workspace'] as Map)['name'], 'changed');
        final (relinkedStatus, relinkedBody) = await request(
          app,
          'POST',
          '/v1/workspaces/$appWorkspaceId/relink',
          {'rootPath': appFolder.path},
        );
        expect(relinkedStatus, 200);
        expect(
          (relinkedBody['workspace'] as Map)['rootPath'],
          await appFolder.resolveSymbolicLinks(),
        );
        expect(
          (await request(
            app,
            'POST',
            '/v1/workspaces/$appWorkspaceId/validate',
            {},
          )).$1,
          200,
        );
        for (final (actor, method, url, body) in [
          (host, 'PATCH', '/v1/workspaces/$appWorkspaceId', {'name': 'wrong'}),
          (
            otherApp,
            'PATCH',
            '/v1/workspaces/$appWorkspaceId',
            {'name': 'wrong'},
          ),
          (
            otherApp,
            'POST',
            '/v1/workspaces/$appWorkspaceId/relink',
            {'rootPath': hostFolder.path},
          ),
          (
            app,
            'PATCH',
            '/v1/workspaces/${hostWorkspace.workspaceId}',
            {'name': 'wrong'},
          ),
          (
            app,
            'POST',
            '/v1/workspaces/${hostWorkspace.workspaceId}/relink',
            {'rootPath': appFolder.path},
          ),
        ]) {
          expect(
            (await request(actor, method, url, body)).$1,
            400,
            reason: url,
          );
        }
        expect(
          (await workspace.read(hostWorkspace.workspaceId, appId: host))!.name,
          hostWorkspace.name,
        );
        expect((await workspace.list(appId: otherApp)), isEmpty);
        expect(
          (await request(
            host,
            'POST',
            '/v1/workspaces/$appWorkspaceId/validate',
            {},
          )).$1,
          400,
        );
        final (
          bound,
          _,
        ) = await request(app, 'POST', '/v1/threads/$escapedForeign/commands', {
          'type': 'set_thread_workspace',
          'commandId': '${appPrefix}b3du',
          'workspaceId': appWorkspaceId,
          'expectedBindingVersion': 0,
        });
        expect(bound, 202);
        final (_, ownThread) = await request(
          app,
          'GET',
          '/v1/threads/$escapedForeign',
        );
        expect(
          (ownThread['workspaceContext'] as Map)['workspaceId'],
          appWorkspaceId,
        );
        expect(
          (ownThread['workspaceContext'] as Map)['canonicalRoot'],
          await appFolder.resolveSymbolicLinks(),
        );
        final (
          crossWorkspace,
          _,
        ) = await request(app, 'POST', '/v1/threads/$escapedForeign/commands', {
          'type': 'set_thread_workspace',
          'commandId': '${appPrefix}b3RoZXI',
          'workspaceId': hostWorkspace.workspaceId,
          'expectedBindingVersion': 1,
        });
        expect(crossWorkspace, 400);
      } finally {
        client.close(force: true);
        await server.close(force: true);
        await engine.dispose();
        storage.close();
        await root.delete(recursive: true);
      }
    },
  );
}

final class _Model implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
    finishReason: ModelFinishReason.stop,
  );
}

final class _NoTools implements ToolRuntime {
  @override
  Future<ToolReturn> call(String id, FunctionCall call) =>
      throw UnimplementedError();
  @override
  Future<void> streamCall(
    String id,
    FunctionCall call,
    ToolStreamEventHandler handler,
  ) => throw UnimplementedError();
}

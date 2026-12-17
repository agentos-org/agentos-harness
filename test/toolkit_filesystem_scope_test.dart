import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  test(
    'host previews cover only known file operations and exact supplied paths',
    () async {
      final client = AgentOSToolkitClient(
        bearerToken: 'test',
        httpClient: MockClient((request) async {
          final isList = request.url.path.endsWith('/list');
          final textEditor = request.url.pathSegments.any(
            (part) => part == 'editor' || part == 'app:editor',
          );
          return http.Response(
            jsonEncode(
              isList
                  ? {
                      'tools': [
                        {'id': 'files'},
                        {'id': 'editor'},
                        {'id': 'app:editor'},
                        {'id': 'unrelated'},
                      ],
                    }
                  : {
                      'info': {
                        'title': textEditor
                            ? 'Text File Edit'
                            : request.url.path.contains('/files/')
                            ? 'Files'
                            : 'Other',
                        'version': '1',
                      },
                      'functions': [
                        for (final name
                            in textEditor
                                ? ['read', 'write', 'edit']
                                : request.url.path.contains('/files/')
                                ? [
                                    'pwd',
                                    'ls',
                                    'search_scope',
                                    'tree',
                                    'file_stat',
                                    'send_file',
                                  ]
                                : ['write', 'send_file'])
                          {
                            'name': name,
                            'description': name,
                            'parameters': [
                              if (textEditor)
                                for (final key in [
                                  'path',
                                  if (name == 'edit') ...['oldText', 'newText'],
                                ])
                                  {
                                    'name': key,
                                    'schema': {'type': 'string'},
                                  },
                            ],
                          },
                      ],
                    },
            ),
            200,
          );
        }),
      );
      addTearDown(client.close);
      await client.initialize();
      final definitions = (await client.snapshot()).tools;
      ToolDefinition find(String id, String name) => definitions.singleWhere(
        (tool) => tool.toolId == id && tool.targetFunctionName == name,
      );
      expect(find('editor', 'write').sideEffect, isTrue);
      expect(find('editor', 'edit').sideEffect, isTrue);
      expect(find('editor', 'read').sideEffect, isFalse);
      expect(find('app:editor', 'write').sideEffect, isFalse);
      expect(find('unrelated', 'write').sideEffect, isFalse);
      final workspace = WorkspaceExecutionContext(
        workspaceId: 'project',
        workspaceRevision: 1,
        canonicalRoot: '/project',
        workingDirectory: '/project',
      );
      final write = await find('editor', 'write').operationPreview!({
        'path': 'src/a.dart',
        'patch': '-old\n+new',
      }, workspace);
      expect(write!.affectedResources, ['/project/src/a.dart']);
      expect(write.diff, '-old\n+new');
      expect(write.reversible, isNull);
      final read = await find('files', 'ls').operationPreview!({
        'path': '/project/src',
      }, workspace);
      expect(read!.affectedResources, ['/project/src']);
      expect(
        await find('files', 'ls').operationPreview!({'path': '.'}, workspace),
        isNull,
      );
      expect(
        await find('files', 'send_file').operationPreview!({
          'path': '/project/a',
        }, workspace),
        isNull,
      );
      expect(find('unrelated', 'write').operationPreview, isNull);
    },
  );

  test('global chat can read outside cwd; selected workspace rejects escape and symlinks', () async {
    final root = await Directory.systemTemp.createTemp('harness-scope-');
    addTearDown(() => root.delete(recursive: true));
    final project = await Directory(path.join(root.path, 'project')).create();
    final outside = await File(path.join(root.path, 'outside.txt'))
        .writeAsString('fixture');
    final canonicalProject = await project.resolveSymbolicLinks();
    final canonicalOutside = await outside.resolveSymbolicLinks();
    final calls = <Map<String, dynamic>>[];
    final client = AgentOSToolkitClient(
      bearerToken: 'test',
      httpClient: MockClient((request) async {
        Object response;
        if (request.url.path.endsWith('/list')) {
          response = {
            'tools': [
              {'id': 'files'},
            ],
          };
        } else if (request.url.path.endsWith('/load')) {
          response = {
            'info': {'title': 'Files', 'version': '1'},
            'functions': [
              for (final name in ['pwd', 'ls', 'search_scope', 'cd'])
                {'name': name, 'description': name, 'parameters': []},
            ],
          };
        } else {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          calls.add(body);
          response = {
            'id': body['id'],
            'result': {'ok': true},
          };
        }
        return http.Response(jsonEncode(response), 200);
      }),
    );
    addTearDown(client.close);
    await client.initialize();
    expect(client.lastError, isNull);
    final definitions = (await client.snapshot()).tools;
    expect(definitions.map((tool) => tool.functionName), [
      'Files_pwd',
      'Files_ls',
      'Files_search_scope',
      'Files_cd',
    ]);
    expect(definitions.map((tool) => tool.targetFunctionName), [
      'pwd',
      'ls',
      'search_scope',
      'cd',
    ]);

    ToolExecutionContext context(bool restricted, {int bindingVersion = 0}) =>
        ToolExecutionContext(
          idempotencyKey: 'test',
          callId: 'test',
          threadId: 'moving-thread',
          workspaceBindingVersion: bindingVersion,
          workspaceContext: WorkspaceExecutionContext(
            workspaceId: 'scope',
            workspaceRevision: 1,
            canonicalRoot: canonicalProject,
            workingDirectory: canonicalProject,
            accessPolicy: WorkspaceAccessPolicy(
              restrictFilesystemToWorkspace: restricted,
            ),
          ),
        );
    Future<ToolReturn> list(String target, bool restricted) =>
        client.callWithExecutionContext(
          'files',
          FunctionCall(id: 'test', name: 'ls', arguments: {'path': target}),
          context: context(restricted),
        );

    await list(canonicalOutside, false);
    expect(calls.last['arguments']['path'], canonicalOutside);
    await expectLater(list(canonicalOutside, true), throwsArgumentError);
    await list('.', true);
    expect(calls.last['arguments']['path'], canonicalProject);
    final home =
        Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME']!;
    await list('~', false);
    expect(
      calls.last['arguments']['path'],
      await Directory(home).resolveSymbolicLinks(),
    );
    await expectLater(list('~', true), throwsArgumentError);
    // Moving away and back without a file call in between must not revive
    // the old directory cached for the same workspace id and revision.
    await client.callWithExecutionContext(
      'files',
      FunctionCall(id: 'cd', name: 'cd', arguments: {'path': root.path}),
      context: context(false),
    );
    final beforeMove = await client.callWithExecutionContext(
      'files',
      FunctionCall(id: 'pwd', name: 'pwd', arguments: {}),
      context: context(false),
    );
    expect(beforeMove.result['cwd'], await root.resolveSymbolicLinks());
    final afterMove = await client.callWithExecutionContext(
      'files',
      FunctionCall(id: 'pwd', name: 'pwd', arguments: {}),
      context: context(false, bindingVersion: 2),
    );
    expect(afterMove.result['cwd'], canonicalProject);
    if (!Platform.isWindows) {
      final link = await Link(path.join(canonicalProject, 'escape'))
          .create(canonicalOutside);
      await list(link.path, false);
      expect(calls.last['arguments']['path'], canonicalOutside);
      await expectLater(list(link.path, true), throwsArgumentError);
    }
  });
}

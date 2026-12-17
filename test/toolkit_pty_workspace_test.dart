import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late Directory scratch;
  late String project;
  late AgentOSToolkitClient client;
  late List<Map<String, dynamic>> calls;
  final ignored = Object();

  WorkspaceExecutionContext workspace(
    String directory, {
    String id = 'project',
  }) => WorkspaceExecutionContext(
    workspaceId: id,
    workspaceRevision: 1,
    canonicalRoot: directory,
    workingDirectory: directory,
  );

  ToolExecutionContext context(
    WorkspaceExecutionContext? workspace, {
    FunctionCall? prepared,
    int binding = 1,
    ToolCancellationToken? cancellation,
    void Function()? authorize,
  }) => ToolExecutionContext(
    callId: 'tool',
    idempotencyKey: 'tool',
    threadId: 'thread',
    workspaceContext: workspace,
    workspaceBindingVersion: binding,
    preparedWorkspaceCall: prepared,
    cancellation: cancellation,
    validateAuthorization: authorize,
  );

  FunctionCall call(String method, Object? cwd) => FunctionCall(
    id: 'tool',
    name: method,
    arguments: {
      'file': 'pwd',
      'args': <String>[],
      if (!identical(cwd, ignored)) 'cwd': cwd,
    },
  );

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('harness-workspace-pty-');
    addTearDown(() => scratch.delete(recursive: true));
    final root = await scratch.resolveSymbolicLinks();
    project = path.join(root, 'project');
    await Directory(path.join(project, 'assets')).create(recursive: true);
    calls = [];
    client = AgentOSToolkitClient(
      bearerToken: 'test',
      httpClient: MockClient((request) async {
        final segments = request.url.pathSegments;
        final operation = segments.last;
        if (operation == 'list') {
          return http.Response(
            jsonEncode({
              'tools': [
                {'id': 'pty'},
                {'id': 'other'},
              ],
            }),
            200,
          );
        }
        if (operation == 'load') {
          return http.Response(
            jsonEncode({
              'info': {
                'title': segments[1] == 'pty' ? 'PTY Server' : 'Other',
                'version': '0.2.1',
              },
              'functions': [
                for (final name in ['spawn', 'spawnAndAttach', 'read', 'write'])
                  {
                    'name': name,
                    'description': name,
                    'parameters': [
                      if (name == 'spawn' || name == 'spawnAndAttach')
                        for (final key in ['file', 'cwd'])
                          {
                            'name': key,
                            'schema': {'type': 'string'},
                            'description': key,
                            'required': key == 'file',
                          },
                    ],
                    if (name == 'spawnAndAttach')
                      'stream': {
                        'data': {
                          'name': 'event',
                          'description': 'PTY data',
                          'schema': {'type': 'object'},
                        },
                      },
                  },
              ],
            }),
            200,
          );
        }
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        calls.add(body);
        final data = jsonEncode({
          'id': body['id'],
          'result': {'ok': true},
        });
        return operation == 'streamCall'
            ? http.Response(
                'event: data\ndata: $data\n\nevent: done\ndata: $data\n\n',
                200,
              )
            : http.Response(data, 200);
      }),
    );
    addTearDown(client.close);
    await client.initialize();
    expect(client.lastError, isNull);
  });

  for (final method in ['spawn', 'spawnAndAttach']) {
    test('$method forwards the same absolute cwd shown for approval', () async {
      final w = workspace(project);
      final assets = path.join(project, 'assets');
      final router = RuntimeToolRouter(client);
      final route = ToolRoute(
        toolId: 'pty',
        functionName: 'PTYServer_$method',
        remoteFunctionName: method,
      );
      for (final (cwd, expected) in [
        (ignored, project),
        ('.', project),
        ('assets', assets),
        (project, project),
        ('   ', project),
      ]) {
        final original = call('PTYServer_$method', cwd);
        final preview = (await router.workspaceApproval(
          route,
          original,
          context(w),
        ))!;
        expect(preview.requiresApproval, isNull);
        expect(preview.call.arguments['cwd'], expected);
        await router.executeWithContext(
          route,
          original,
          context: context(w, prepared: preview.call),
        );
        expect(calls.last['arguments'], preview.call.arguments);
        expect(calls.last['name'], method);
        expect(original.arguments['cwd'], identical(cwd, ignored) ? null : cwd);
      }
    });

    test(
      '$method rejects invalid cwd before sending a Toolkit request',
      () async {
        final w = workspace(project);
        final outside = await Directory(path.join(scratch.path, 'outside'))
            .create();
        final filename = path.join(project, 'fixture.txt');
        await File(filename).writeAsString('fixture');
        final definition = (await client.snapshot()).tools.singleWhere(
          (tool) => tool.toolId == 'pty' && tool.targetFunctionName == method,
        );
        final invalid = <Object?>[
          null,
          123,
          'assets\u0000',
          '../outside',
          outside.path,
          filename,
          'missing',
        ];
        if (!Platform.isWindows) {
          await Link(path.join(project, 'escape')).create(outside.path);
          invalid.add('escape');
        }
        for (final cwd in invalid) {
          final request = call(method, cwd);
          expect(
            await const ToolArgumentValidator().validateForExecution(
              definition,
              request.arguments,
              workspace: w,
            ),
            isNotNull,
            reason: 'cwd=$cwd',
          );
          await expectLater(
            client.callWithExecutionContext(
              'pty',
              request,
              context: context(w),
            ),
            throwsExceptionOrArgumentError,
          );
        }
        expect(calls, isEmpty);
      },
    );
  }

  test('unbound chat, another spawn tool and existing PTY sessions keep their arguments', () async {
    final w = workspace(project);
    for (final workspace in [
      null,
      for (final id in [
        'harness-local-filesystem',
        'harness-default',
        'harness-app-default',
      ])
        WorkspaceExecutionContext(
          workspaceId: id,
          workspaceRevision: 1,
          canonicalRoot: project,
          workingDirectory: project,
        ),
    ]) {
      for (final cwd in [ignored, 'assets']) {
        final original = call('spawn', cwd);
        final ctx = context(workspace);
        expect(await client.workspaceApprovalFor('pty', original, ctx), isNull);
        await client.callWithExecutionContext('pty', original, context: ctx);
        expect(calls.last['arguments'], original.arguments);
      }
    }
    for (final (tool, method, args) in <(String, String, Map<String, dynamic>)>[
      ('other', 'spawn', {'file': 'pwd', 'cwd': '.'}),
      ('pty', 'read', {'sessionId': 'test-session'}),
      ('pty', 'write', {'sessionId': 'test-session', 'data': 'pwd\n'}),
    ]) {
      final original = FunctionCall(id: 'tool', name: method, arguments: args);
      final ctx = context(w);
      expect(await client.workspaceApprovalFor(tool, original, ctx), isNull);
      await client.callWithExecutionContext(tool, original, context: ctx);
      expect(calls.last['arguments'], args);
    }
  });

  test('retargeted symlink, rebound context, cancellation and revocation block dispatch', () async {
    final w = workspace(project);
    final second = await Directory(path.join(project, 'second')).create();
    final request = call('spawn', ignored);
    final fixed = (await client.workspaceApprovalFor(
      'pty',
      request,
      context(w),
    ))!.call;
    final canonicalSecond = await second.resolveSymbolicLinks();
    final rebound = context(
      workspace(canonicalSecond),
      prepared: fixed,
      binding: 2,
    );
    await expectLater(
      client.callWithExecutionContext('pty', request, context: rebound),
      throwsArgumentError,
    );
    await expectLater(
      client.callWithExecutionContext(
        'pty',
        request,
        context: context(null, prepared: fixed),
      ),
      throwsArgumentError,
    );
    if (!Platform.isWindows) {
      final link = await Link(path.join(project, 'alias')).create('assets');
      final linked = call('spawn', 'alias');
      final before = (await client.workspaceApprovalFor(
        'pty',
        linked,
        context(w),
      ))!.call;
      expect(before.arguments['cwd'], path.join(project, 'assets'));
      await link.delete();
      await link.create('second');
      await expectLater(
        client.callWithExecutionContext(
          'pty',
          linked,
          context: context(w, prepared: before),
        ),
        throwsArgumentError,
      );
    }
    final cancellation = ToolCancellationToken()..cancel();
    await expectLater(
      client.callWithExecutionContext(
        'pty',
        request,
        context: context(w, prepared: fixed, cancellation: cancellation),
      ),
      throwsA(isA<ExecutionCancelled>()),
    );
    await expectLater(
      client.callWithExecutionContext(
        'pty',
        request,
        context: context(
          w,
          prepared: fixed,
          authorize: () => throw StateError('revoked'),
        ),
      ),
      throwsStateError,
    );
    expect(calls, isEmpty);
    await client.callWithExecutionContext(
      'pty',
      request,
      context: context(workspace(canonicalSecond), binding: 2),
    );
    expect(calls.single['arguments']['cwd'], canonicalSecond);
  });

  for (final rebind in [false, true]) {
    test('engine requests approval for the effective cwd, rebind=$rebind', () async {
      final engine = InMemoryHarnessEngine(
        modelExecutor: _PtyModel(),
        toolCatalog: client,
        toolRouter: RuntimeToolRouter(client),
        requireApprovalBinding: true,
      );
      addTearDown(engine.dispose);
      final approval = engine
          .subscribe('thread')
          .firstWhere(
            (event) => event.type == HarnessEventType.approvalRequired,
          )
          .timeout(const Duration(seconds: 5));
      final run = await engine.start(
        HarnessRequest(
          requestId: 'test',
          threadId: 'thread',
          goal: 'Use PTYServer_spawn to print the current directory with pwd',
          llmConfig: LLMConfig(model: 'mock'),
          workspaceContext: workspace(project),
          toolPolicy: ToolPolicy(
            approvalMode: ToolApprovalMode.ask,
            allowedToolIds: {'pty'},
          ),
        ),
      );
      final event = await Future.any([
        approval,
        run.result.then<HarnessEvent>(
          (result) => throw StateError(
            'Run ended before approval: ${result.status}, ${result.error?.toJson()}, '
            '${result.toolCalls.map((tool) => tool.error?.toJson()).toList()}',
          ),
        ),
      ]);
      final approvedArgs =
          (event.payload['functionCall'] as Map)['arguments'] as Map;
      expect(approvedArgs['cwd'], project);
      expect(calls, isEmpty);
      if (rebind) {
        final next = path.join(project, 'assets');
        final receipt = await engine.submit(
          SetThreadWorkspace(
            commandId: 'rebind',
            threadId: 'thread',
            workspaceContext: workspace(next, id: 'new-project'),
          ),
        );
        expect(receipt.status, CommandStatus.accepted);
      }
      await engine.submit(
        ResolveApproval(
          commandId: 'approve',
          threadId: 'thread',
          targetRunId: run.runId,
          callId: event.callId!,
          approved: true,
          bindingHash: event.payload['bindingHash'] as String,
        ),
      );
      final result = await run.result.timeout(const Duration(seconds: 5));
      if (rebind) {
        expect(calls, isEmpty);
        final failed = result.toolCalls.single;
        expect(failed.error?.code, 'tool_workspace_changed');
      } else {
        expect(calls.single['arguments'], approvedArgs);
        expect(result.status, RunStatus.completed);
      }
    });
  }
}

final throwsExceptionOrArgumentError = throwsA(
  anyOf(isA<Exception>(), isA<ArgumentError>()),
);

final class _PtyModel implements ModelExecutor {
  var calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (calls++ == 0) {
      final available = request.tools.map((tool) => tool.functionName).toList();
      if (!available.contains('PTYServer_spawn')) {
        throw StateError('PTY tool unavailable: $available');
      }
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'pty-call',
            name: 'PTYServer_spawn',
            arguments: {'file': 'pwd'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

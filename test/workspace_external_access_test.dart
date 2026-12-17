import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('workspace permits explicit external reads and requires approval for writes in Trust', () async {
    final root = await Directory.systemTemp.createTemp('harness-external-');
    addTearDown(() => root.delete(recursive: true));
    final project = await Directory('${root.path}/project').create();
    final outside = await File('${root.path}/data.csv')
        .writeAsString('fixture');
    final canonicalRoot = await project.resolveSymbolicLinks();
    final externalPath = await outside.resolveSymbolicLinks();
    final dispatches = <String>[];
    final client = AgentOSToolkitClient(
      bearerToken: 'test',
      httpClient: MockClient((request) async {
        Object payload;
        if (request.url.path.endsWith('/list')) {
          payload = {
            'tools': [
              {'id': 'editor'},
            ],
          };
        } else if (request.url.path.endsWith('/load')) {
          payload = {
            'info': {'title': 'Text File Edit', 'version': '1'},
            'functions': [
              for (final name in ['read', 'write'])
                {
                  'name': name,
                  'description': name,
                  'parameters': [
                    {
                      'name': 'path',
                      'required': true,
                      'schema': {'type': 'string'},
                    },
                  ],
                },
            ],
          };
        } else {
          final body = jsonDecode(request.body) as Map;
          dispatches.add(body['name'] as String);
          expect(body['arguments']['path'], externalPath);
          payload = {
            'id': body['id'],
            'result': {'ok': true},
          };
        }
        return http.Response(jsonEncode(payload), 200);
      }),
    );
    addTearDown(client.close);
    await client.initialize();
    expect(client.lastError, isNull);
    final workspace = WorkspaceExecutionContext(
      workspaceId: 'project',
      workspaceRevision: 1,
      canonicalRoot: canonicalRoot,
      workingDirectory: canonicalRoot,
      accessPolicy: const WorkspaceAccessPolicy(allowExternalFileAccess: true),
    );

    for (final (operation, mode, expectedApproval) in [
      ('read', ToolApprovalMode.systemOne, false),
      ('write', ToolApprovalMode.fullAccess, true),
    ]) {
      final definition = (await client.snapshot()).tools.firstWhere(
        (tool) => tool.targetFunctionName == operation,
      );
      final call = FunctionCall(
        id: 'call-$operation',
        name: definition.functionName,
        arguments: {'path': externalPath},
      );
      final approved = <FunctionCall>[];
      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          threadId: 'thread',
          turnId: 'turn',
          runId: 'run-$operation',
          goal: '$operation `$externalPath`',
          llmConfig: LLMConfig(model: 'test'),
          workspaceContext: workspace,
          toolPolicy: ToolPolicy(approvalMode: mode),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: _OneCallModel(call),
        toolCatalog: client,
        toolSelector: const BudgetedToolSelector(),
        toolRouter: ToolExecutionCoordinator(RuntimeToolRouter(client)),
        events: (_) async {},
        approveToolCall: (_, candidate) async {
          expect(dispatches.contains(operation), isFalse);
          approved.add(candidate);
          return true;
        },
      );
      expect(
        result.toolCalls.single.status,
        'completed',
        reason: result.toolCalls.single.error?.message,
      );
      expect(approved, hasLength(expectedApproval ? 1 : 0));
      if (expectedApproval)
        expect(approved.single.arguments['path'], externalPath);
    }
    expect(dispatches, ['read', 'write']);

    final write = FunctionCall(
      id: 'direct',
      name: 'write',
      arguments: {'path': externalPath},
    );
    await expectLater(
      client.callWithExecutionContext(
        'editor',
        write,
        context: ToolExecutionContext(
          idempotencyKey: 'direct',
          callId: 'direct',
          workspaceContext: workspace,
        ),
      ),
      throwsArgumentError,
    );
    expect(dispatches, ['read', 'write']);

    final alias = await Link('${project.path}/alias.csv').create(externalPath);
    final aliasedWrite = FunctionCall(
      id: 'alias',
      name: 'write',
      arguments: {'path': alias.path},
    );
    final context = ToolExecutionContext(
      idempotencyKey: 'alias',
      callId: 'alias',
      workspaceContext: workspace,
    );
    final access = (await client.workspaceApprovalFor(
      'editor',
      aliasedWrite,
      context,
    ))!;
    expect(access.requiresApproval, isTrue);
    expect(access.call.arguments['path'], externalPath);
    final other = await File('${root.path}/other.csv').writeAsString('other');
    await alias.update(await other.resolveSymbolicLinks());
    await expectLater(
      client.callWithExecutionContext(
        'editor',
        aliasedWrite,
        context: ToolExecutionContext(
          idempotencyKey: 'alias',
          callId: 'alias',
          workspaceContext: workspace,
          approvedWorkspaceCall: access.call,
        ),
      ),
      throwsArgumentError,
    );
    expect(dispatches, ['read', 'write']);
  });
}

final class _OneCallModel implements ModelExecutor {
  final FunctionCall call;
  bool _sent = false;
  _OneCallModel(this.call);

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (!_sent) {
      _sent = true;
      return ModelResponse(
        functionCalls: [call],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

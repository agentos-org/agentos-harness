import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'resolves identical workspace IDs separately for each app thread',
    () async {
      WorkspaceExecutionContext context(String directory) =>
          WorkspaceExecutionContext(
            workspaceId: 'same-id',
            workspaceRevision: 1,
            canonicalRoot: '/projects/$directory',
            workingDirectory: '/projects/$directory',
          );
      final model = _CaptureModel();
      final defaultLookups = <String>[];
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        appWorkspaceContextResolver: (workspaceId, threadId) async =>
            context(threadId),
        appDefaultWorkspaceContextResolver: (threadId) async {
          defaultLookups.add(threadId);
          return context('default-$threadId');
        },
      );
      addTearDown(engine.dispose);
      for (final threadId in ['app-a', 'app-b']) {
        final handle = await engine.start(
          HarnessRequest(
            requestId: 'req-$threadId',
            threadId: threadId,
            goal: 'inspect',
            llmConfig: LLMConfig(model: 'test'),
            workspaceContext: context('original'),
          ),
        );
        expect((await handle.result).status, RunStatus.completed);
        expect(
          model.requests.last.workspaceContext!.workingDirectory,
          '/projects/$threadId',
        );
      }
      expect(defaultLookups, isEmpty);
      final unbound = await engine.start(
        HarnessRequest(
          requestId: 'unbound',
          threadId: 'app-c',
          goal: 'inspect',
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      expect((await unbound.result).status, RunStatus.completed);
      expect(
        model.requests.last.workspaceContext!.workingDirectory,
        '/projects/default-app-c',
      );
      expect(defaultLookups, ['app-c']);
    },
  );

  test('moving a chat global -> A -> B -> global refreshes execution scope and instructions', () async {
    final global = WorkspaceExecutionContext(
      workspaceId: 'global',
      workspaceRevision: 1,
      canonicalRoot: '/',
      workingDirectory: '/home/user',
      accessPolicy: const WorkspaceAccessPolicy(
        restrictFilesystemToWorkspace: false,
      ),
    );
    WorkspaceExecutionContext project(String name) => WorkspaceExecutionContext(
      workspaceId: name,
      workspaceRevision: 1,
      canonicalRoot: '/projects/$name',
      workingDirectory: '/projects/$name',
    );
    final projects = {'A': project('A'), 'B': project('B')};
    final model = _CaptureModel();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      defaultWorkspaceContext: global,
      workspaceContextResolver: (id) async => projects[id]!,
    );
    addTearDown(engine.dispose);
    var turn = 0;
    Future<void> run(WorkspaceExecutionContext expected, int version) async {
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'turn-${turn++}',
          threadId: 'moving-chat',
          goal: 'Inspect files',
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      expect((await handle.result).status, RunStatus.completed);
      final request = model.requests.last;
      expect(request.workspaceContext!.toJson(), expected.toJson());
      expect(request.workspaceBindingVersion, version);
      final instructions = request.messages
          .where((m) => m.metadata['harnessWorkspaceInstructions'] == true)
          .toList();
      expect(instructions, hasLength(1));
      expect(
        instructions.single.content,
        contains('Default working directory: ${expected.workingDirectory}'),
      );
      expect(
        instructions.single.content,
        contains(
          'restrictFilesystemToWorkspace=${expected.accessPolicy.restrictFilesystemToWorkspace}',
        ),
      );
      expect(
        instructions.single.content,
        expected == global
            ? contains('This chat has no selected project')
            : contains('active project'),
      );
    }

    Future<void> move(WorkspaceExecutionContext? workspace, int version) async {
      final receipt = await engine.submit(
        SetThreadWorkspace(
          commandId: 'move-$version',
          threadId: 'moving-chat',
          workspaceContext: workspace,
          expectedBindingVersion: version,
        ),
      );
      expect(receipt.status, CommandStatus.accepted);
      final snapshot = await engine.readThread('moving-chat');
      expect(snapshot!.workspaceContext?.workspaceId, workspace?.workspaceId);
      expect(snapshot.workspaceBindingVersion, version + 1);
    }

    await run(global, 0);
    await move(projects['A'], 0);
    await run(projects['A']!, 1);
    await move(projects['B'], 1);
    await run(projects['B']!, 2);
    await move(null, 2);
    await run(global, 3);
  });
}

final class _CaptureModel implements ModelExecutor {
  final requests = <ModelRequest>[];
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall call) async =>
      ToolReturn(id: call.id, result: {});
  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall call,
    ToolStreamEventHandler onEvent,
  ) async {}
}

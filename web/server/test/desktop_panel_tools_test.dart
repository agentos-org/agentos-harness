import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness_web_host/desktop_panel_tools.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('desktop actions are advertised only for opted-in runs', () async {
    final tools = DesktopPanelTools();
    expect((await tools.snapshot()).tools, isEmpty);
    final catalog = await DecisionCoordinator.withContext(
      const DecisionContext(threadId: 'desktop', desktopPanels: true),
      tools.snapshot,
    );
    expect(catalog.tools.map((tool) => tool.functionName), [
      'harness_show_file',
      'harness_draft_terminal_command',
    ]);
    expect(catalog.tools.every((tool) => !tool.sideEffect), isTrue);
    expect((await tools.snapshot()).tools, isEmpty);
  });

  test('terminal and file callbacks return presentation data only', () async {
    final tools = DesktopPanelTools();
    const command = 'printf "%s\\n" hello';
    const terminal = 'harness_draft_terminal_command';
    final draft = await tools.provider.execute(
      const ToolRoute(toolId: DesktopPanelTools.toolId, functionName: terminal),
      FunctionCall(
        id: 'draft',
        name: terminal,
        arguments: {'command': command},
      ),
    );
    expect(draft.result, {
      'desktopPanel': 'terminal',
      'command': command,
      'status': 'requested',
    });

    const file = 'harness_show_file';
    final location = await tools.provider.execute(
      const ToolRoute(toolId: DesktopPanelTools.toolId, functionName: file),
      FunctionCall(id: 'file', name: file, arguments: {'path': 'README.md'}),
    );
    expect(location.result, {
      'desktopPanel': 'file',
      'path': 'README.md',
      'status': 'requested',
    });
    await expectLater(
      tools.provider.execute(
        const ToolRoute(toolId: DesktopPanelTools.toolId, functionName: file),
        FunctionCall(id: 'invalid', name: file, arguments: {'path': ''}),
      ),
      throwsFormatException,
    );
  });

  test(
    'an opted-in Harness run emits a terminal draft and archives its action',
    () async {
      final tools = DesktopPanelTools();
      final engine = InMemoryHarnessEngine(
        modelExecutor: _DraftModel(),
        toolCatalog: tools,
        toolRouter: tools.provider,
      );
      addTearDown(engine.dispose);
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'desktop-action-request',
          goal: 'Put pwd in my desktop terminal for me to run',
          llmConfig: LLMConfig(model: 'desktop-test-model'),
          context: const {'desktopPanels': true},
          plan: HarnessPlan(
            planId: 'desktop-action-plan',
            version: 1,
            steps: [
              PlanStepSpec(
                stepId: 'show',
                title: 'Show the command draft',
                kind: PlanStepKind.agent,
              ),
            ],
          ),
        ),
      );
      final event = handle.events.firstWhere(
        (event) => event.type == HarnessEventType.toolCompleted,
      );
      final result = await handle.result.timeout(const Duration(seconds: 3));
      expect(result.status, RunStatus.completed);
      expect(result.summary?.hasDesktopPanelActions, isTrue);
      expect(
        (await event.timeout(
          const Duration(seconds: 3),
        )).payload['result'].toString(),
        contains('"desktopPanel":"terminal"'),
      );
    },
  );
}

final class _DraftModel implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (request.messages.any(
      (message) => message.role == AgentMessageRole.tool,
    )) {
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'Command draft prepared.',
        ),
        finishReason: ModelFinishReason.stop,
      );
    }
    const name = 'harness_draft_terminal_command';
    expect(request.tools.any((tool) => tool.functionName == name), isTrue);
    return ModelResponse(
      functionCalls: [
        FunctionCall(
          id: 'draft-pwd',
          name: name,
          arguments: {'command': 'pwd'},
        ),
      ],
      finishReason: ModelFinishReason.toolCall,
    );
  }
}

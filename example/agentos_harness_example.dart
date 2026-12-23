import 'package:agentos_harness/agentos_harness_core.dart';

Future<void> main() async {
  final tools = CallbackToolProvider(const []);
  final engine = InMemoryHarnessEngine(
    modelExecutor: GreetingModel(),
    toolCatalog: tools,
    toolRouter: tools,
  );

  try {
    final run = await engine.start(
      HarnessRequest(
        requestId: 'hello-1',
        goal: 'Greet the reader.',
        llmConfig: LLMConfig(model: 'offline'),
      ),
    );
    final result = await run.result;
    print(result.output); // Hello from AgentOS Harness!
  } finally {
    await engine.dispose();
  }
}

/// Supplies a fixed response so this example works without a model server.
final class GreetingModel implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'Hello from AgentOS Harness!',
      ),
    );
  }
}

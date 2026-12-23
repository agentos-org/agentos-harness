# agentos_harness

Run an AI agent inside a Dart application or connect to one over HTTP. The
runtime manages model calls, tools, approvals and conversation history. Your
application chooses the model and which tools the agent may use.

[中文说明](https://github.com/agentos-org/agentos-harness/blob/main/README-zh_CN.md) · [Runtime and deployment guide](https://github.com/agentos-org/agentos-harness/blob/main/docs/guide.md) · [HTTP API](https://github.com/agentos-org/agentos-harness/blob/main/API.md)

## Features

- **Run and control tasks.** Set time, model turn and tool call limits. Follow
  events, pause a run for input, resume it or cancel it.
- **Choose models and tools.** Supply a `ModelExecutor`, route requests across
  model profiles, register Dart callbacks or connect to an OpenTool daemon.
- **Manage permissions.** Select skills and ask for approval before a tool
  performs a sensitive operation.
- **Recover and debug.** Save checkpoints to resume work after a restart.
  Replay recorded model and tool calls in tests.
- **Connect remotely.** Host a Harness as an HTTP service and stream run
  events to clients using server-sent events (SSE).

## Installation

Use Dart 3.13 or later in the Dart 3 series. From your application directory, run

```sh
dart pub add agentos_harness
```

## Run an agent offline

Save the following as `bin/hello.dart` and run `dart run bin/hello.dart`.
The model returns a fixed greeting, so you can try the real run lifecycle
without a network connection, API key or daemon.

```dart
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
```

`engine.start` returns a handle. Listen to `run.events` for progress or
await `run.result` for the final status, output and any error. To use a live
model, replace `GreetingModel` with your own executor or the native
`DartOpenAIModelExecutor`. Resolve credentials in the host application.

## Choose an import

| Task | Library | Main types |
| --- | --- | --- |
| Embed the runtime with your own adapters | `agentos_harness_core.dart` | `InMemoryHarnessEngine`, `ModelExecutor`, `CallbackToolProvider` |
| Use native model, file and OpenTool adapters | `agentos_harness_native.dart` or `agentos_harness.dart` | `DartOpenAIModelExecutor`, `OpenToolDaemonCatalog` |
| Serve runs over HTTP and SSE | `agentos_harness_server.dart` | `HarnessHttpServer` |
| Start and observe remote runs | `agentos_harness_client.dart` | `HarnessClient` |

## Examples and deployment

Run the [examples](https://github.com/agentos-org/agentos-harness/tree/main/example)
from a repository checkout after `dart pub get`.

| Command | Requirements |
| --- | --- |
| `dart run example/agentos_harness_example.dart` | Runs offline. |
| `dart run example/model_executor_smoke.dart` | An OpenAI-compatible model server. |
| `dart run example/client_server.dart` | A model server. The example starts its own local Harness HTTP server. |
| `dart run example/openai_opentool.dart` | A model endpoint and an OpenTool daemon. |

The two local server examples default to `http://127.0.0.1:1234`. Set
`OPENAI_BASE_URL` and `OPENAI_MODEL` to select a different endpoint and model.
Set `OPENAI_API_KEY` only for a trusted endpoint that requires it. The OpenTool
example defaults to the OpenAI API and a daemon at `127.0.0.1:19627`.

The standalone service, web console and optional vendor builds are available
in the [GitHub repository](https://github.com/agentos-org/agentos-harness).
They are excluded from the pub package.

## License

[MIT](https://github.com/agentos-org/agentos-harness/blob/main/LICENSE) © 2026 Litevar

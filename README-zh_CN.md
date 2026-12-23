# agentos_harness

在 Dart 应用里运行 AI Agent，或通过 HTTP 连接远程 Agent。应用负责选择模型、
提供工具并设置权限，运行时负责调用模型和工具、处理审批并维护对话历史。

[English](https://github.com/agentos-org/agentos-harness/blob/main/README.md) · [运行与部署指南](https://github.com/agentos-org/agentos-harness/blob/main/docs/guide-zh_CN.md) · [HTTP API 中文版](https://github.com/agentos-org/agentos-harness/blob/main/API-zh_CN.md)

## 主要功能

- **任务控制**。限制执行时间、模型轮次和工具调用次数。通过事件流跟踪进度，按需暂停、恢复或取消任务。
- **模型与工具接入**。实现 `ModelExecutor`，按任务选择模型，注册 Dart 回调函数或连接 OpenTool 守护进程。
- **权限与审批**。为任务选择技能，并要求 Agent 在执行敏感操作前取得用户批准。
- **恢复与调试**。保存检查点，在重启后恢复任务。测试时可回放已经记录的模型和工具调用。
- **远程运行**。通过 HTTP 提供服务，客户端通过服务器发送事件（SSE）接收实时进度。

## 安装

需要 Dart 3.13 或更高的 Dart 3.x 版本。在应用目录中执行以下命令。

```sh
dart pub add agentos_harness
```

## 离线运行第一个任务

把下面的代码保存为 `bin/hello.dart`，然后执行 `dart run bin/hello.dart`。
示例用固定回复模拟模型，完整运行一次任务，无需联网、API Key 或后台服务。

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

/// 用固定回复演示任务执行流程，无需连接模型服务。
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

`engine.start` 会返回任务句柄。监听 `run.events` 可以跟踪进度，等待 `run.result`
可以读取最终状态、输出和错误。接入真实模型时，将 `GreetingModel` 替换为自己的
执行器或原生适配器 `DartOpenAIModelExecutor`，由宿主应用提供凭据。

## 按功能选择导入入口

| 用途 | 入口文件 | 主要类型 |
| --- | --- | --- |
| 在应用内运行 Agent，自行提供适配器 | `agentos_harness_core.dart` | `InMemoryHarnessEngine`、`ModelExecutor`、`CallbackToolProvider` |
| 使用原生模型、文件和 OpenTool 适配器 | `agentos_harness_native.dart` 或 `agentos_harness.dart` | `DartOpenAIModelExecutor`、`OpenToolDaemonCatalog` |
| 提供 HTTP 和 SSE 服务 | `agentos_harness_server.dart` | `HarnessHttpServer` |
| 发起并跟踪远程任务 | `agentos_harness_client.dart` | `HarnessClient` |

## 示例与部署

从 GitHub 克隆仓库后，在根目录运行 `dart pub get`，再按需要运行[示例](https://github.com/agentos-org/agentos-harness/tree/main/example)。

| 命令 | 运行条件 |
| --- | --- |
| `dart run example/agentos_harness_example.dart` | 可离线运行。 |
| `dart run example/model_executor_smoke.dart` | 需要兼容 OpenAI 的模型服务。 |
| `dart run example/client_server.dart` | 需要模型服务，示例会自行启动本机 Harness HTTP 服务。 |
| `dart run example/openai_opentool.dart` | 需要模型服务和 OpenTool 守护进程。 |

两个本机服务示例默认连接 `http://127.0.0.1:1234`，可用 `OPENAI_BASE_URL` 和
`OPENAI_MODEL` 指定服务地址和模型。仅在可信服务要求认证时设置 `OPENAI_API_KEY`。
OpenTool 示例默认连接 OpenAI API 和 `127.0.0.1:19627` 上的守护进程。

独立服务、Web 控制台和可选的第三方构建脚本保留在 [GitHub 仓库](https://github.com/agentos-org/agentos-harness)中，pub 包不包含这些文件。

## 许可证

[MIT](https://github.com/agentos-org/agentos-harness/blob/main/LICENSE) © 2026 Litevar

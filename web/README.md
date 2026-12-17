# AgentOS Harness Web Console

这是一个使用 Vite、React、TypeScript、Tailwind CSS、`lucide-react` 和
`agentos-sdk-ts` 实现的本地测试页。它对接当前 Harness 的 HTTP/SSE API，
并通过 AgentOS SDK 发现 ModelKit 模型和 ToolKit 工具；浏览器不直接保存模型 API Key。
页面以事件流驱动的 Run Timeline 为主视图，最终回答与执行细节分层显示。

## 启动

在本目录执行 `pnpm dev` 会同时启动 Dart Harness 服务和 Vite 前端；按一次
`Ctrl+C` 会一起停止两个进程：

```bash
pnpm install
pnpm dev
```

如果只需要启动前端，可以执行 `pnpm dev:web`。

如果 Dart 不在当前 shell 的 `PATH` 中，可以显式指定 Dart 可执行文件：

```bash
DART_BIN=/path/to/dart pnpm dev
```

服务端默认使用 AgentOS Harness。可以在启动前选择 `agentos`、`codex` 或
`deepseek`：

```bash
HARNESS_BACKEND=deepseek pnpm dev
```

DeepSeek 引擎在 WebUI 提供 endpoint/key 时会延迟到第一个 Run 才建立 ACP；本地
loopback OpenAI-compatible endpoint 可以不填云端 key，远程 endpoint 仍需要
`DEEPSEEK_API_KEY`。Node 22.19+ 或 24+ 会被自动查找，也可以设置 `NODE_BIN`。

首次使用或依赖发生变化时，在 `web/server` 安装 Dart Host 依赖：

```bash
cd server
dart pub get
cd ..
```

Web demo 的 Dart Host 位于 `server/`。会话检查点和事件以 JSONL 保存在数据库同级的
`sessions` 目录；Codex 和 DeepSeek 也保留各自原生会话日志。模型和工具的防重复执行
回执以追加式 JSONL 保存在 `receipts/model` 和 `receipts/tool`。SQLite 仍保存工作区、
命令队列和上下文工件；排队命令可能包含用户输入。默认数据库文件为
`server/data/harness.sqlite3`。可用 `HARNESS_DB_PATH` 指定数据库位置，
用 `HARNESS_DB_INCLUDE_SECRETS=true` 明确允许持久化配置中的密钥（默认不写入）。
SQLite 路径优先级为 `HARNESS_DB_PATH`、`HARNESS_DATA_DIR/harness.sqlite3`、
`DATA_DIR/harness.sqlite3`，最后回退到当前工作目录下的 `data/harness.sqlite3`；
数据库父目录会自动递归创建，且不会重复拼接 `data/harness.sqlite3`。

AgentOS 桌面网关按 AppKit bundle ID 隔离会话、运行结果、事件和工作区登记；旧工作区
根据已有会话归属迁移，无法确定归属的记录保留但不展示。不同 App 使用同一个文件夹时，
各有独立的工作区记录。第三方 App 可以通过 HarnessKit 登记和更改属于自己的本机工作区；
未绑定工作区的第三方会话使用各 App 独立的默认目录。签名远程监听器仍不接受工作区修改。

隔离依赖网关提供可信的 App 身份：当前 AppKit 注册仍允许调用方自行声明 bundle ID，
因此这只能防止正常应用之间的数据混用，不能防止恶意应用冒充其他应用。部署方需要通过
可信的应用注册和身份验证机制补足这一边界。网关与运行时必须同时支持 App 隔离；
新网关连接旧运行时时会拒绝相关请求。

Harness Runtime 的组装也由 Host 负责：Host 注入 `HarnessStorage`、`ToolCatalog`、
`ToolRouter` 和 `HarnessBackendFactory`。Web demo 在 `bin/server.dart` 选择 JSONL 存储、
AgentOS ToolKit 和内置模型后端；嵌入 Harness 的应用可以注入自己的数据库适配器、工具目录、
工具路由和 `ModelExecutor`，Harness Runtime 不读取进程环境，也不创建具体模型提供方。

App 自有工具可以通过 `CallbackToolProvider` 直接在宿主进程中实现，并按需与 ToolKit
目录/路由组合。下面的 `toolKitAdapter` 由宿主自己决定是否创建；不使用 ToolKit 时省略它，
只注入 App 自己的目录和路由即可：

```dart
final appTools = CallbackToolProvider([
  CallbackTool(
    definition: ToolDefinition(
      toolId: 'crm',
      functionName: 'crm.lookupCustomer',
      description: 'Look up a customer owned by this app.',
      inputSchema: {
        'type': 'object',
        'properties': {'customerId': {'type': 'string'}},
        'required': ['customerId'],
      },
    ),
    handler: (call) async => {
      'customerId': call.functionCall.arguments['customerId'],
      'name': await appCustomerService.lookupName(
        call.functionCall.arguments['customerId'] as String,
      ),
    },
  ),
]);

final catalogs = <ToolCatalog>[appTools];
if (useToolKit) catalogs.add(toolKitAdapter.catalog);

final toolCatalog = CompositeToolCatalog(catalogs);
final toolRouter = CompositeToolRouter(
  routersByToolId: {'crm': appTools},
  fallback: useToolKit ? toolKitAdapter.router : null,
);

final backendFactory = (String id) async => HarnessBackend(
  id: id,
  modelExecutor: appOwnedModelExecutor,
);
final runtime = HarnessRuntimeManager(
  storage: appOwnedStorage,
  toolCatalog: toolCatalog,
  toolRouter: toolRouter,
  backendFactory: backendFactory,
  workerId: 'my-app-worker',
);
```

`CallbackToolProvider` 收到 Harness 传入的 `ToolExecutionContext`，其中包含稳定的调用幂等键；
只有回调实际用该键保护副作用时，才应将
`supportsProviderIdempotency: true`。各目录对模型暴露的 `functionName` 必须唯一。模型、工具
和存储由宿主组装，因此 Harness App 可以继续在自己的组装代码中选择 ModelKit、ToolKit 与
数据库，其他 App 则可以完全使用自己的实现。

打开 <http://127.0.0.1:5173>。

## 独立生产服务

在生产环境可以只启动 Dart HTTP/SSE API，也可以让同一个 `HttpServer` 同时托管
Vite 构建后的 WebUI；不会启动 Vite、Node 或第二个 HTTP 端口。

```bash
# 构建根路径或子路径版本
VITE_BASE_PATH=/ pnpm build
VITE_BASE_PATH=/apps/harness/ pnpm build

# 从 web/server 目录启动同一个 API + WebUI 进程
cd server
HARNESS_STATIC_ROOT=../dist \
HARNESS_STATIC_PREFIX=/ \
HARNESS_PORT=8080 \
dart run bin/server.dart
```

相对 `HARNESS_STATIC_ROOT` 相对于服务进程当前工作目录解析；未设置时保持 API-only。
设置 `HARNESS_STATIC_PREFIX=/apps/harness/` 时，构建也要使用
`VITE_BASE_PATH=/apps/harness/`。`HARNESS_PORT=0` 会使用动态端口，启动日志会打印
实际端口；`HARNESS_HOST`/`HARNESS_PORT` 分别优先于 `HOST`/`PORT`。也可以用
`--host`、`--port`、`--static-root` 和 `--static-prefix` CLI 参数。

如果 Harness 不在默认地址，可以创建 `.env.local`：

```dotenv
VITE_HARNESS_API_URL=http://127.0.0.1:8080
VITE_AGENTOS_API_URL=http://127.0.0.1:8888
```

`GET /v1/threads` 和 `GET /v1/threads/{threadId}` 返回服务端持久化的会话 transcript；
浏览器只保留临时 UI 状态。Web Host 默认将 JSONL 保存在 `server/data/sessions`，
可通过 `HARNESS_DB_PATH` 改变数据目录，通过 `HARNESS_DB_INCLUDE_SECRETS` 调整密钥持久化。
每轮的轻量统计随 Thread snapshot 返回；reasoning 和工具事件保存在会话 JSONL 中，
并在展开该轮时读取。

## 当前已接通的能力

- `submit_turn` 命令和多轮本地会话
- `GET /v1/threads/{threadId}/events` 的 SSE 流式事件
- 模型输出增量、计划、工具调用、上下文和 Skill 事件轨迹
- 结构化 Run Timeline：reasoning 流式追加、工具调用状态/耗时/参数/结果、最终回答分层
- `approval.required` 的允许/拒绝操作
- Run 的暂停、恢复和停止
- 运行结果、Token 统计和本地会话历史
- Model endpoint、模型、预算、streaming、reasoning 和工具审批策略设置
- 外观设置：跟随系统 / English / 中文，以及跟随系统 / 浅色 / 深色主题
- 多个 LLM 配置：可新增、切换、编辑 endpoint、模型和推理参数
- AgentOS 连接：使用 `com.litevar.agentosHarness` 注册后订阅，断开时自动退避重连，也支持指示灯菜单手工重连
- AgentOS ModelKit：发现 chat 模型并加入 LLM 配置；仍保留手工模型配置
- AgentOS ToolKit：发现工具、加入或移除工具，并将已选工具写入 Harness 的工具策略
- 设置弹窗采用左侧模块导航、右侧详情的两栏布局

页面仅借用 Codex desktop 的中性灰阶色板、布局比例、字号层级、间距、边框和输入区质感；
页面结构、导航和功能入口仍保持 AgentOS Harness 自己的会话、运行轨迹、审批和能力设置。

## 执行 Timeline

用户提交指令后，页面立即创建一个 Run，并把每条 SSE 事件归约到独立的
`Run -> RunItem[]` 节点。节点不会被拼成 Markdown 文本：

```text
Run
├─ Reasoning（streaming）
├─ Read package.json · 0.3s
├─ Search “OpenToolClient” · 0.8s
├─ Reasoning（streaming）
├─ Edit client.dart · 1.2s
└─ Final answer
```

- Run timer 在提交时启动，运行中每秒更新；每个 tool call 根据自己的
  `startedAt`/`finishedAt` 单独计时。
- reasoning 首个事件到达就显示正文，delta 原位追加；工具调用按发生顺序单独显示。
  Run 完成后自动折叠整段历史，重新展开仍可查看完整推理和工具调用。
- tool call 默认折叠，显示工具名、动作摘要、running/success/error/cancelled 状态和耗时；
  展开后可在结构化 viewer 中查看 arguments、过程输出和 tool result。
- Final Answer 位于 timeline 后方并保持主要视觉层级。Run 完成后，历史可折叠为
  `已执行 32 秒 · 7 次工具调用`，再次点击恢复完整顺序。
- 活动节点保持最高权重，已完成节点降低 opacity。用户手动展开的节点或整段 timeline 会
  保持展开，不会被后续 streaming 自动关闭。
- 消息区域接近底部时自动跟随新事件；向上滚动后停止强制滚动，回到底部再恢复跟随。

## 引擎切换和 DeepSeek 调试

左下角“设置”旁的 Harness 引擎菜单调用 `POST /v1/runtime/harness-engine`。服务端会先
创建候选引擎，切换失败时保留当前引擎；DeepSeek 使用请求级配置时，候选创建成功后在
首次 Run 建立 ACP。若出现 `stdout closed unexpectedly`，检查错误中的 stderr、vendor
build、`NODE_BIN` 和 `DEEPSEEK_HARNESS_BIN`。若出现 route 不匹配，原生请求应使用 DSH
广告的 `provider/model`；AgentOS ModelKit 配置通过 `deepseekSkipModelSelection` 使用
DSH 默认 route。

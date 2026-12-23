# AgentOS Harness 运行与部署指南

[包使用说明](../README-zh_CN.md) · [English guide](guide.md) · [HTTP API 中文版](../API-zh_CN.md) · [云端打包与部署](../README-cloud.md)

请先从 GitHub 克隆仓库，在仓库根目录执行 `dart pub get`，再运行下文的命令。
服务端应用、Web 控制台和可选的第三方构建脚本均在仓库中提供。

## 项目定位

Harness 自己拥有 Agent Loop、Planning、上下文管理、工具选择、Skill 编排、命令控制、
持久化和事件生命周期；公开契约和事件模型也由 Harness 自己定义。

每轮模型请求都带有临时的当前时间和剩余预算上下文；工具循环为最终回答预留模型轮次和
时间，在收尾阶段关闭工具暴露，让模型基于已有证据作答。该上下文不会写入会话历史。
运行进入终态后，迟到的模型或工具取消结果不会覆盖原始错误。

- `opentool_dart`：工具协议和函数调用边界。
- `opentool_daemon`：工具发现、启动/停止、加载和调用运行时。
- `dart_openai_sdk`：当前提供的 OpenAI-compatible ModelExecutor 实现。
- `LLMConfig`：Provider 绑定以及凭据/调用配置入口。可选的
  `ModelProfile` / `ModelSelector` 提供宿主定义的模型画像身份，不改变
  Provider 适配边界。
- 价格和计费：核心不计算真实货币价格；Selector 可以使用宿主提供的输入/输出
  相对倍数、token 长度分段和时间窗口做路由，实际 usage、延迟、成功率和吞吐仍通过
  `HarnessUsageHook` / `ModelRateController` 交给宿主统计或治理。缓存命中价格元数据可以
  保留用于目录兼容，但不会参与计算，因为模型边界不能可靠地告诉 Harness 本次请求是否命中
  Provider 缓存；采集到的性能样本也可以在达到阈值后反馈给后续模型选择。

## 快速开始

这是一个单 package、多 library entrypoint 的 Dart 项目。根据依赖边界选择入口：

```dart
import 'package:agentos_harness/agentos_harness.dart';
import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:agentos_harness/agentos_harness_client.dart';
```

| 入口 | 用途 |
| --- | --- |
| `agentos_harness_core.dart` | 平台无关的 AgentLoop、Planning、Context、Queue、事件、持久化端口、模型/工具接口和内存实现；不导出 `dart:io`、HTTP、daemon 或文件适配器。 |
| `agentos_harness_native.dart` | 重新导出 Core，并增加 `dart_openai_sdk`、`opentool_daemon`、文件持久化、文件 Skill Catalog 和 Native 日志 sink。 |
| `agentos_harness_server.dart` | HTTP/SSE Server 边界；应用需要另外组合 Core 或 Native 来创建 Engine、ModelExecutor 和 ToolRuntime。 |
| `agentos_harness_client.dart` | 远程 HTTP/SSE Client、请求/结果类型和 Harness 事件 DTO；不依赖 Server 实现。 |
| `agentos_harness.dart` | Native 聚合入口，导出 Core 以及 Native 模型、工具、文件和日志适配器。 |

最小原生组合如下。真实模型和工具的具体实现由应用传入：

```dart
final engine = InMemoryHarnessEngine(
  modelExecutor: modelExecutor,
  toolCatalog: toolCatalog,
  toolRouter: toolRouter,
  planner: LLMPlanner(modelExecutor: modelExecutor),
);

final handle = await engine.start(
  HarnessRequest(
    requestId: 'request-1',
    goal: '完成一项工作',
    llmConfig: LLMConfig(
      provider: 'openai-compatible',
      baseUrl: 'http://127.0.0.1:1234',
      model: 'qwen3.5-4b',
      contextWindowSize: 4096,
    ),
  ),
);

final result = await handle.result;
print(result.output);
```

### 由 App 提供工具、模型和存储

App 可以用 `CallbackToolProvider` 注册进程内自有工具，再通过
`CompositeToolCatalog` / `CompositeToolRouter` 选择性加入 ToolKit。模型执行器和持久化端口也
由 App 直接注入；下面的 `appDatabase` 实现 Harness 持久化接口，具体数据库由 App 决定：

```dart
final appTools = CallbackToolProvider([
  CallbackTool(
    definition: ToolDefinition(
      toolId: 'crm',
      functionName: 'crm.lookupCustomer',
      description: '查询 App 自有客户记录',
      inputSchema: {
        'type': 'object',
        'properties': {'customerId': {'type': 'string'}},
        'required': ['customerId'],
      },
    ),
    handler: (call) async => {
      'customerId': call.functionCall.arguments['customerId'],
      'name': await customerService.lookupName(
        call.functionCall.arguments['customerId'] as String,
      ),
    },
  ),
]);

final catalog = CompositeToolCatalog([
  appTools,
  if (useToolKit) toolKitCatalog,
]);
final router = CompositeToolRouter(
  routersByToolId: {'crm': appTools},
  fallback: useToolKit ? RuntimeToolRouter(toolKitRuntime) : null,
);

final engine = InMemoryHarnessEngine(
  modelExecutor: appOwnedModelExecutor,
  toolCatalog: catalog,
  toolRouter: router,
  persistence: appDatabase,
);
```

若 App 不使用 ToolKit，移除对应目录和 `fallback` 即可。各目录对模型暴露的
`functionName` 必须唯一。回调会收到 `ToolExecutionContext`；只有 App 的回调确实使用其中的
幂等键保护副作用时，才设置 `supportsProviderIdempotency: true`。

省略 `planner` 时使用确定性的离线 `RuleBasedPlanner`；需要在
`AgentLoop` 之前先发起一次结构化规划请求时，注入 `LLMPlanner`。若要启用
受控的自适应循环，设置 `adaptivePlanningEnabled: true`；Engine 会在失败/跳过步骤
后执行 `plan → critic → execute → observe → re-plan`，也可以通过
`replanAfterSuccessfulStep: true` 在成功步骤后检查。`maxPlanRevisions` 限制单个
Run 的计划替换次数。

自动模型路由是可选能力。宿主提供包含能力、可用性、质量、延迟、可靠性、安全事实、
输入/输出相对成本倍数（也可以配置输入/输出 token 长度分段和 Provider 的计费时间窗口）
和可选限流信息的模型画像，再把 Selector 注入 Engine。
只有一个画像时也完全兼容单模型模式：

```dart
final modelSelector = WeightedModelSelector(
  registry: InMemoryModelRegistry([
    ModelProfile(
      id: 'fast-worker',
      config: LLMConfig(model: 'fast-worker'),
      capabilities: ModelCapabilities(
        supportsReasoning: false,
        supportsToolCall: true,
        supportsStreaming: true,
        contextWindowSize: 32768,
      ),
      qualityScore: 0.8,
      expectedLatency: const Duration(milliseconds: 400),
      equivalentCost: 1,
    ),
  ]),
);

final engine = InMemoryHarnessEngine(
  modelExecutor: modelExecutor,
  toolCatalog: toolCatalog,
  toolRouter: toolRouter,
  modelSelector: modelSelector,
);
```

Engine 会按需为 `entry`、`planner`、`worker`、`verifier` 选择并持久化绑定。
选择前先执行硬约束过滤，再按质量/延迟/相对成本/可靠性评分；`model.selected`
事件和 `HarnessResult.modelSelections` 会暴露模型、分数和选择理由。
`HarnessRequest.routingPolicy`（`SubmitTurn` 也支持）可以限制相对成本/延迟、
Provider、数据处理方式，并控制未知信息或降级切换是否必须暂停请示。Provider 返回可安全
分类的临时故障时，Engine 会隔离失败画像，并在策略边界内自动切换；额度、欠费、认证和
不确定的传输故障则暂停等待恢复，不会盲目重放。启用 Selector 时默认使用
`AdaptiveModelRateController` 做进程内并发/速率/性能统计；宿主也可以注入自己的
`ModelRateController` 接入共享配额治理。将
`ModelRoutingPolicy.adaptToObservedPerformance` 设为 `true` 后，已有模型绑定在成功率
或 p95 延迟超过阈值时可以被重新评估；选择结果和 `model.selected` 事件会携带本次使用的
性能快照，便于审计模型为何发生切换。

可运行的示例：

```bash
dart run example/model_executor_smoke.dart
OPENAI_BASE_URL='http://127.0.0.1:1234' \
OPENAI_MODEL='qwen3.5-4b' \
dart run example/client_server.dart
```

`example/client_server.dart` 会启动临时 HTTP Server，并走完整的 Client → HTTP/SSE →
Harness Engine → OpenAI-compatible ModelExecutor 链路。`example/openai_opentool.dart`
还会连接外部 `opentool_daemon`。

### ModelKit 决策模型

Harness 不再随包携带或启动 SystemOne 服务和模型运行时。宿主从 ModelKit 读取
`task=decision` 的模型，并在「决策模型」下拉框中展示；每个 Turn 将选中的模型 ID
传给 Harness。Provider 凭据和端点仍由 ModelKit 与宿主管理。

可以在 `HarnessRequest` 上设置 `DecisionModelConfig`，也可以通过 `SubmitTurn` 的
`decisionModelConfigOverride` 传入。App 使用所选模型做工具排序、授权分类、Skill 路由、
自动 Steer 建议及达到重复结果阈值后的进展检查；工具排序有独立开关。
`SystemOneComplexityPolicy` 是可单独使用的 Native 适配器，当前 App 的 Engine 未注入它，
选择决策模型不代表每个任务都会调用模型做复杂度分类。

工具排序先通过索引检索至多 24 个候选，再用决策模型排序；默认整个排序过程最多 3 次请求、
32 KiB 总输入及 5 秒。Required/pinned 工具独立进入最终预算装配，仍受权限、schema 和数量上限约束。
未加载的候选通过动态工具发现继续获取，不因 topK 截断而关闭发现。模型只评估能力描述，不生成
参数或执行工具。未选择模型、关闭排序、超时或结果无效时沿用常规索引式选择。

`DecisionCoordinator` 为 App 和 Kit 共用的决策生命周期，按 `DecisionPurpose` 区分策略，
记录模型/可选模型版本、策略版本、上下文 revision/hash、结果、fallback、延迟和已知 token 用量。
Engine 通过 `decision.recorded` 事件持久化这些记录，并保存累计决策预算；恢复 Run 不重置预算。
宿主的 `DecisionContext` 绑定取消信号和版本检查，迟到答案不能应用到已经改变的指令或权限。
原始模型建议不会覆盖 Engine 的授权及执行约束；记录也不会复制整段敏感输入。

自动 Steer 的上下文打包、模型调用及阈值判断在服务器完成，浏览器只提交目标 Run 和新指令。
`HarnessClient.decideSteering` / `SteeringDecisionProvider` 返回建议，不自动提交命令。
提交 `automaticSteering: true` 时必须附上返回记录的 `contextRevision`，Engine 再次校验目标和权限。
手动 Steer 不依赖该决策。`SystemOneNoProgressPolicy` 仅在确定性检测器发现相同参数与结果重复时调用，
默认 600 ms 超时、低置信回退到规则；达到硬性干预上限后暂停请示，模型不能以 continue 无限续跑。

Web 控制台和原生 Harness app 都从 ModelKit 加载下拉选项。「推理模型」仍是负责主对话的模型，
与决策模型分开配置。

### Kit 生命周期与决策回归

`HarnessThreadPersistenceLifecycle` 是可选的持久删除端口。Engine 会先排除活动 Run 和排队命令，再删除持久状态，最后移除内存 Thread；存储不支持此端口时明确拒绝删除。内存、JSON、JSONL 内置存储均实现该端口，JSONL Host 通过 `beforeDeleteThread` 在删除检查点前清理单独组合的队列和回执。外部 Provider Session 仍由宿主清理。

`HarnessEvaluationRunner.run(suiteId: ..., cases: ..., execute: ...)` 在执行前拒绝空集和重复 caseId；候选与基线比较同时校验 suiteId 与 case 集合，不能靠漏跑用例通过。`DecisionEvaluationRunner.evaluate` 直接读取 `DecisionEvaluationFixture` 和保存的 `DecisionRecord`，不执行模型、工具或 steer。它按 `DecisionPurpose` 分别计算准确率、错误放行/错误 steer、工具召回与精度、fallback、p95 延迟和已知 token 用量；可通过 `byPurpose` 配置阈值。shadow 记录使用同一套指标，候选/基线比较绑定 fixture 指纹，修改标签或输入会被报告。

### 验收、审批和长工具执行

Kit 可通过 `InMemoryHarnessEngine(completionVerificationEnabled: true)` 开启工具任务的完成验收，
或注入 `HarnessCompletionValidator` 检查宿主掌握的真实后置条件。Kit 默认关闭模型验收以保持兼容；
Web 的 AgentOS 后端默认开启，纯聊天不会增加验收调用。显式 `PlanStepKind.verification` 同样使用
结构化结果：`pass`、`fail`、`unknown`，每条通过项必须附证据。默认 verifier 只读取任务与工具结果，
不重复执行动作；宿主应为文件存在、远程提交等领域条件实现真实检查。模型给出的通过不是独立的外部状态证明。
格式错误、虚构证据引用或证据不足不会标记完成，自动完成门禁会暂停并保留答案和检查结果，等待纠正或恢复。
`HarnessResult.verification` 和 `run.verification` 事件支持展示、重连及恢复。

审批可由 `ToolDefinition.operationPreview` 提供可信预览，展示目标资源、变化、可逆性及已知 diff；
缺少预览时界面明确显示未知。用户可主动勾选记住批准，并随 `ResolveApproval` 提交当前 `bindingHash`
和 `rememberForThread: true`。授权只复用到同一会话、actor、工具、参数和执行范围，1 小时过期；
指令、权限或 workspace 改变会失效，`RevokeAuthorizationGrants` 可主动撤销。授权随 checkpoint 保存，
不扩张成目录或域名通配权限，也不绕过 `ask` 策略及最终执行校验。

长工具通过 `ToolExecutionContext` 接收 `deadline`、协作取消 token 和 `reportProgress`，
进度以 `tool.data` 事件即时到达界面。只有提供者明确报告计数才显示数值，不把 heartbeat 当作百分比。
不支持取消的远程工具仍可能继续运行，取消后的副作用状态保留为 unknown，不自动重放。
默认无进展检测在相同参数、相同结果重复 3 次时要求换策略，再次达到阈值则暂停；分页、结果变化和
明确仍在运行的轮询不会误计。状态保存在工具消息中，恢复不会重新获得无限重试机会。

### 截图与辅助视觉模型

「视觉模型」设置支持自动选择、指定模型和关闭辅助视觉。自动模式按模型目录顺序，
选择推理模型池中已启用、接受图片输入且能输出文本的第一个模型。当前辅助调用用于
AgentOS Harness 引擎和 AgentOS 模型；手动端点及其他引擎不启用辅助视觉。

工具返回的 CUA/MCP 图片保存为当前 Run 检查点中的图片资源，文字结果仅携带 `imageId`，
不再截断 base64。视觉主模型直接收到图片；文本主模型可调用
`harness_inspect_image(imageId, question)` 获取辅助模型的观察结果。辅助模型没有操作工具，
沿用当前会话的模型端点、账号、超时、取消和累计 token 预算。工具事件记录实际模型与识别结果。
没有可用模型时返回明确错误，不将其解释成系统截图权限问题。图片引用可随 Run 恢复；
它不是跨会话的文件访问接口。用户上传附件仍遵循主模型原有的图片输入检查。

本地路径与图片资源超过 8 MiB 时，静态 PNG/JPEG 会在隔离任务中生成不超过 1600 像素长边、
4 MiB 的 PNG 副本，为 Base64 编码和 JSON 请求预留空间；上游服务仍可能有更小的限制。
原图不改写，也不创建临时图片文件。源文件上限为 128 MiB、
4000 万像素；PNG 解压量、处理时间和并发数另有限制，无法安全处理的图片返回明确错误。
GIF/WebP 和动画 PNG 当前不支持缩放，20 MiB 以内仍直接发送，可能超出上游限制；超过
20 MiB 会返回错误。路径仍按 workspace 策略检查。
工具结果的 `image` 包含模型实际看到的 `width`、`height` 和 `coordinateSpace`；缩放时还包含
`originalWidth`、`originalHeight` 和 `orientationApplied`。坐标属于副本像素空间，不能直接当作
原图或屏幕坐标。图片处理支持取消；未报告的模型 token 用量保留为未知而不是零。

## Codex app-server 后端

AgentOS 和 DeepSeek 引擎可以选择 `modelEndpoints` 包含 Chat Completions 的模型。模型同时声明两个接口时，Codex 优先选择 `/v1/responses`，通过 HTTP 直接请求 ModelKit 的 `/modelkit/chat/v1/responses` 并接收 SSE。Codex 使用 Chat Completions 时会按需启动或复用 `codex-relay`。省略协议元数据的旧目录记录默认按 Chat Completions 处理。

```bash
cargo build --manifest-path vendor/codex/codex-rs/Cargo.toml -p codex-app-server
cargo build --manifest-path vendor/codex-relay/Cargo.toml -p codex-relay
HARNESS_BACKEND=codex \
CODEX_APP_SERVER_BIN="$PWD/vendor/codex/codex-rs/target/debug/codex-app-server" \
CODEX_RELAY_BIN="$PWD/vendor/codex-relay/target/debug/codex-relay" \
OPENAI_BASE_URL='https://api.openai.com/v1' \
OPENAI_API_KEY='...' \
dart run apps/harness_server/bin/server.dart
```

`CodexModelExecutor` 按 ModelKit 地址和凭据隔离直连进程，为每个
Harness Thread 启动一个 Codex Thread，并把当前 Harness
选择出的 `ToolDefinition` 作为 Codex 实验性 `dynamicTools` 注册。Codex 通过
`item/tool/call` 回调工具；适配器会先校验参数，再通过 Engine 的
`ToolExecutionCoordinator` 执行，因此仍然带有 receipt 和 lease 上下文。
Codex 内置的 shell/file approval 请求在专用 approval bridge 完成前会默认拒绝。
独立使用适配器时默认采用临时 Thread；Web Host 会持久化并恢复 Codex 原生会话。

Codex 使用 Chat Completions 时，`OPENAI_BASE_URL` 表示上游 Chat Completions 地址，不会直接
作为 Codex 的地址。适配器会在运行时把 relay 的本地 Responses 地址注入
`thread/start`。`CODEX_RELAY_UPSTREAM` 和 `CODEX_RELAY_API_KEY` 可以覆盖进程级的
上游默认值；请求级 `LLMConfig.baseUrl` 和 `LLMConfig.apiKey` 仍然优先。若已有独立
运行的 relay，可设置 `CODEX_RELAY_BASE_URL` 复用它，此时不会在本地启动 relay；设置
`CODEX_RELAY_AUTO_START=false` 可以强制要求外部 relay。

Harness 按需启动原版 Chat relay。上游地址和 API key 相同的请求复用一个进程，同时使用不同凭据的请求各用一个进程。每轮调用持有 relay 直到结束。轮次之间刷新 token 或重新启动 relay 时，Harness 用会话历史建立新的 Codex 原生会话。

专用 Responses 子进程和本地 relay 共用空闲配额。`HARNESS_CODEX_MAX_IDLE_PROCESSES` 默认 4，`HARNESS_CODEX_PROCESS_IDLE_MS` 默认 600000。超过配额先回收最久未用的进程，超时也会自动回收。将空闲进程配额设为 0，可在最后一个活动请求结束后立即回收。共享的默认 app-server 随引擎启停。

Web Host 的 ModelKit 会话默认共用 Codex app-server、Chat relay 或 DeepSeek ACP 进程。模型请求按当前会话和本轮凭据转发。DeepSeek 在 ACP 进程内从正常请求动态登记模型定义，新模型可与正在使用的模型并发执行。

适配器在每个 `turn/start` 都传入当前模型，因此切换模型不需要修改 `.codex`
配置。Base URL、dynamic tool schema 以及其他 Thread 级运行时绑定（provider、cwd、
sandbox、approval、config）会在 Codex Thread 启动时固定；如果这些绑定变化，应创建
新的 Harness Thread。relay 默认只在进程内保留短期 continuation 状态。

Harness 首次启动 Codex 时会创建 `~/.agentos-harness-codex`，并为自己的 Codex 进程设置
`CODEX_HOME`。引擎配置放在该目录的 `config.toml`，也可以通过 Harness 服务的
`HARNESS_CODEX_HOME` 指定其他目录。`~/.codex` 中已有的 Codex 会话和文件式登录凭据
保留在原目录。受信任工作区的项目级 `.codex/config.toml` 仍可覆盖目录中的默认配置。

### Vendor 构建缓存

`tool/build_agentos_bundle.sh` 会优先读取 `artifacts/<platform>/` 下已经固化的
vendor 产物。`platform` 可以是 `linux-arm64`、`linux-x64`、`darwin-arm64` 或
`darwin-x64`。每个平台目录包含两个 Rust 可执行文件、一个 DeepSeek Harness
runtime 压缩包和 `manifest.env`。manifest 记录每个 vendor 最近一次被修改的
commit、精确的 Git tree hash 以及产物 SHA-256；因此只要 vendor 没有变化，后续
build 不会重复编译这些包。

DeepSeek runtime 含有平台相关的 Node 依赖，首次生成某个平台的缓存应在该平台上
执行；脚本不会把 macOS 的 Node runtime 当作 Linux 产物复用。

当设置 `HARNESS_BUILD_ENGINE_ARTIFACTS=1` 时，只有缓存缺失或 manifest 不匹配的
vendor 才会重新构建，构建成功后会更新对应的平台缓存。普通 build 即使不设置该变量
也会使用匹配的缓存；没有缓存时则继续尝试使用本机 `vendor/**/target` 或已有的
DeepSeek build 产物。可用 `HARNESS_VENDOR_ARTIFACTS_UPDATE=0` 禁止 build 自动写入
缓存，用 `HARNESS_VENDOR_ARTIFACTS_DIR` 指定其它缓存根目录。

从 GitHub 检出后，可以用固定版本的 Codex、codex-relay 和 DeepSeek Harness
子模块构建本地缓存。

```bash
git submodule update --init --recursive
HARNESS_BUILD_ENGINE_ARTIFACTS=1 ./tool/build_agentos_bundle.sh host
```

要更新到 `.gitmodules` 中记录的分支最新提交，运行
`git submodule update --remote vendor/codex vendor/codex-relay vendor/deepseek-harness`，然后检查并提交对应的 gitlink 变更。
平台 manifest 会记录各 submodule commit 和构建产物的 SHA-256；只有这些固定提交仍匹配且 Harness 工作区干净时才复用缓存。

## DeepSeek Harness ACP 后端

切换到 vendor 中的 DeepSeek Harness Node runtime 时，HTTP/SSE 契约同样保持不变。
适配器通过 stdio 运行 ACP profile，并把当前 Harness 选中的 AgentOS 工具挂载到
按请求创建的 loopback Streamable HTTP MCP Server：

`Harness HTTP/SSE → DeepSeekModelExecutor → dsh --profile acp（ACP/stdio）→ AgentOS MCP bridge`

```bash
HARNESS_BACKEND=deepseek \
DEEPSEEK_BASE_URL='https://api.deepseek.com/v1' \
DEEPSEEK_API_KEY='...' \
dart run apps/harness_server/bin/server.dart
```

`DeepSeekAcpOptions` 会优先使用已经构建的
`vendor/deepseek-harness/apps/cli/lib/bin.js`；否则回退到
`pnpm --dir vendor/deepseek-harness dsh --profile acp`。vendor 项目要求使用其
`package.json` 声明的 Node 版本（当前为 Node 22.19+ 或 24+），并按该项目说明准备
依赖和 build 产物。使用已构建 bundle 时，适配器会在 `PATH` 和常见安装目录中自动查找
兼容的 Node；可以用 `NODE_BIN` 显式指定。Node 版本不兼容时会返回可操作的启动错误。
命令、profile、超时和状态处理可以通过 `DEEPSEEK_HARNESS_BIN`、
`DEEPSEEK_HARNESS_COMMAND`、`DEEPSEEK_HARNESS_ARGS`、`PNPM_BIN`、
`DEEPSEEK_HARNESS_PROFILE`、`DEEPSEEK_HARNESS_TIMEOUT_MS`、
`DEEPSEEK_HARNESS_HOME`、`DSH_HOME` 和 `DEEPSEEK_HARNESS_EPHEMERAL` 覆盖。
`DEEPSEEK_MODEL` 仅是独立 demo 启动日志中的标签；Run 实际使用的模型由请求中的
`LLMConfig.model` 和 DSH 广告的 route 决定。

Harness 默认将 DeepSeek 子进程的 `DSH_HOME` 设为 `~/.agentos-harness-dsh`。引擎配置
放在该目录的 `cordis.patch.yml`，也可以通过 Harness 服务的 `DSH_HOME` 指定其他目录。
如需使用临时状态，可以在未设置目录时设置 `DEEPSEEK_HARNESS_EPHEMERAL=true`。
已有的 DeepSeek 原生会话保留在原目录，AgentOS 继续保存聊天记录和 durable Run 状态。
请求中的 `LLMConfig.provider`/`model` 会通过 ACP config
option 选择，所以只要 DSH 已广告该 route，切换模型不需要修改 settings 文件。Web Host
只有在进程级同时提供 `DEEPSEEK_API_KEY` 和 `DEEPSEEK_BASE_URL` 时才会预热 DeepSeek；
如果凭据来自 WebUI 当前的 `LLMConfig`，ACP 会延迟到第一次模型请求时启动，避免丢失请求级
endpoint/key。ACP 初始化后进程级绑定不会改变，切换它们需要新建适配器进程。本机 loopback
OpenAI-compatible endpoint 可以不填 API key；适配器只为满足 DSH 的 credential check
注入内部本地占位凭据，远程或官方 DeepSeek endpoint 仍必须提供真实
`DEEPSEEK_API_KEY`。

MCP bridge 只暴露当前 Harness `ToolPolicy` 允许的工具。工具调用仍然经过 Engine
的 `ToolExecutionCoordinator`，包含参数校验、审批、receipt、幂等键、取消和副作用
状态；ACP update 也会折叠回现有 Harness 事件流，HTTP/SSE 层无需增加 provider 专属
契约。

当 WebUI 选择 AgentOS ModelKit 模型并使用 DeepSeek 引擎时，页面会设置
`deepseekSkipModelSelection`，避免把 AgentOS model id 当成 DSH route。ACP 会继续使用
DSH 广告的默认 route，而请求 endpoint、凭据、streaming 和 reasoning 设置仍来自当前
AgentOS LLM 配置。原生 HTTP 请求则应直接使用 DSH 广告的 `provider/model`，或显式设置
同名 Provider option。

如果 ACP 报告 `stdout closed unexpectedly`，先查看错误中附带的 stderr，确认 vendor build
和 Node 版本，并在桌面进程 PATH 不正确时设置 `NODE_BIN` 或
`DEEPSEEK_HARNESS_BIN`。如果报告缺少 API key，远程 endpoint 需要配置
`DEEPSEEK_API_KEY`；本地网关则在 WebUI 的 LLM 配置中填写 loopback
`DEEPSEEK_BASE_URL`。

## 独立单进程服务

Harness HTTP 边界是一个独立运行的 `dart:io` 单进程服务，继续提供现有的
`/healthz`、`/v1/*` API 和 SSE 接口。`apps/harness_server` 默认是 API-only：

```bash
OPENAI_BASE_URL='http://127.0.0.1:1234' \
OPENAI_MODEL='qwen3.5-4b' \
HARNESS_HOST='127.0.0.1' \
HARNESS_PORT=8080 \
dart run apps/harness_server/bin/server.dart
```

`HARNESS_HOST` 优先于 `HOST`，`HARNESS_PORT` 优先于 `PORT`。也可以使用
`--host`、`--port`/`-p`、`--static-root` 和 `--static-prefix` CLI 参数。
设置 `HARNESS_PORT=0`（或 `--port 0`）会让操作系统分配空闲端口；启动日志和
`HarnessHttpServer.boundPort` 可以获取实际绑定端口。

可选 WebUI 由同一个 Dart 进程、同一个 `HttpServer` 和同一个端口直接托管：

```bash
cd web
VITE_BASE_PATH=/ pnpm build
cd server
HARNESS_STATIC_ROOT=../dist \
HARNESS_STATIC_PREFIX=/ \
HARNESS_PORT=8080 \
dart run bin/server.dart
```

部署到子路径时，Vite 和服务端使用对应配置，例如
`VITE_BASE_PATH=/apps/harness/`、`HARNESS_STATIC_PREFIX=/apps/harness/`。
`HARNESS_STATIC_ROOT` 未设置时保持 API-only；设置后无扩展名的前端路由会 fallback
到 `index.html`，API 路由仍优先，静态请求沿用现有 Harness 认证策略。
相对 `HARNESS_STATIC_ROOT` 相对于服务进程当前工作目录解析。

`VITE_HARNESS_API_URL` 仍可用于单独部署的 API；为空或未设置时，生产 WebUI
使用同源的 `/healthz` 和 `/v1`。`VITE_BASE_PATH` 默认是 `/`，也可以在 `web`
目录验证根路径和子路径构建：

```bash
VITE_BASE_PATH=/ pnpm build
VITE_BASE_PATH=/apps/harness/ pnpm build
```

`web/server` 的 SQLite 路径优先级为：`HARNESS_DB_PATH`、
`HARNESS_DATA_DIR/harness.sqlite3`、`DATA_DIR/harness.sqlite3`，最后是已有的本地
fallback `<当前工作目录>/data/harness.sqlite3`。显式路径和数据库父目录会按需递归创建；
PostgreSQL 或其他宿主注册的 storage driver 行为不变。

Web Host 在数据库同级的 `sessions` 目录中为每个会话保存 JSONL 检查点和事件，
并保存 Codex、DeepSeek 原生会话的关联，以便切换引擎后仍能恢复统一会话列表。
模型和工具的防重复执行回执也以追加式 JSONL 保存在 `receipts/model` 和 `receipts/tool`。
SQLite 仍用于工作区、命令队列和上下文工件；排队命令可能包含用户输入。

JSONL 适配器默认按文件大小缓存 64 MiB 的历史，另为最近写入的会话共享 32 MiB 估算预算
（`maxAppendCacheBytes`）。每个写入条目保留检查点状态和 1 MiB 事件 ID 过滤器，
疑似重复时在文件锁内查原日志确认。冷启动、外部修改、缓存淘汰、检查点自身超出预算或显式读取历史时
可能重新扫描，可用 `fullReplayCount` 查看累计次数。`maxCacheBytes` 设为零会关闭两级缓存。
缓存预算不等于进程内存峰值。

## Web 测试控制台

`web/` 提供一个独立的 Vite + React + TypeScript + Tailwind CSS 测试页。页面仅借用
Codex desktop 的中性灰阶色板、布局比例、字号层级、间距、边框和输入区质感；导航和功能仍保持
AgentOS Harness 自己的结构。它连接当前 Harness 的 HTTP/SSE API，支持流式回答、工具/计划
事件、审批、暂停/恢复/停止和本地会话历史。

```bash
cd web
pnpm install
pnpm dev
```

`pnpm dev` 会同时启动 Dart Harness 服务（默认 `8080`）和 Vite 前端；按一次
`Ctrl+C` 就会一起停止两个进程。打开 <http://127.0.0.1:5173>。开发服务器默认把 `/healthz` 和 `/v1` 代理到
`http://127.0.0.1:8080`；如果 Harness 在其他地址，可以在 `web/.env.local` 设置：

```dotenv
VITE_HARNESS_API_URL=http://127.0.0.1:8080
```

如果 AgentOS ModelKit/ToolKit 服务不在默认的 `http://127.0.0.1:8888`，可以设置
`VITE_AGENTOS_API_URL`。`HARNESS_BACKEND=agentos`、`codex` 或 `deepseek` 可以在
`pnpm dev` 前指定初始服务端引擎。

原生服务端分别控制 ToolKit 注册/目录请求超时
（`AGENTOS_TOOLKIT_TIMEOUT_MS`，默认 5000 ms）和工具执行超时
（`AGENTOS_TOOLKIT_CALL_TIMEOUT_MS`，默认 300000 ms）。每次运行的工具预算仍然生效，
搜索等较慢的操作不会被目录请求的短超时截断。

如果 Dart 不在当前 shell 的 `PATH` 中，可以用 `DART_BIN=/path/to/dart pnpm dev`
显式指定 Dart 可执行文件。

页面不会保存模型 API Key；模型凭据仍由 Dart 服务端的环境变量或 secret resolver 提供。
WebUI 左下角“设置”右侧的“Harness 引擎”菜单可以在 AgentOS Harness（默认）、Codex
和 DeepSeek Harness 之间切换。确认后服务端会启动候选引擎，并在可用时完成握手，再切换
现有 HTTP/SSE 服务背后的引擎。带请求级凭据的 DeepSeek 候选会延迟到第一个 Run 才完成
ACP 握手。候选在切换阶段启动失败时会 toast 提示，原引擎继续运行；延迟启动的 DeepSeek
在首次 Run 握手失败时会将该 Run 标记为失败，并在执行历史中保留错误。

### 执行 Timeline

控制台把执行过程渲染为结构化 Run timeline，不把 reasoning、工具调用和结果拼成一段
Markdown 消息。每个流式事件都会增量归约到 `Run -> RunItem[]` 状态模型；每个 item 都
保留自己的类型、状态、时间戳、折叠状态、内容、参数和结果值。

```text
Run
├─ Reasoning（流式）
├─ 读取 package.json · 0.3s
├─ 搜索 “OpenToolClient” · 0.8s
├─ Reasoning（流式）
├─ 编辑 client.dart · 1.2s
└─ 最终回答
```

- 用户提交指令时立即开始 Run 计时，事件到达期间实时更新；每个工具调用单独维护
  running / success / error / cancelled 状态和耗时。
- 第一个 reasoning 事件到达就显示推理正文，后续 delta 原位追加；工具调用按发生顺序
  单独显示。Run 完成后自动折叠整段历史，重新展开可查看完整 reasoning 和调用过程。
- 工具调用默认折叠，摘要包含工具名称、动作描述、状态和耗时；展开后在受限的结构化
  viewer 中查看完整 arguments、过程输出和最终 tool result。
- Final Answer 位于执行历史之后，并使用更高的视觉层级。Run 完成后，执行历史可折叠为
  `已执行 32 秒 · 7 次工具调用`，再次点击可恢复完整事件顺序。
- 当前活动 item 具有最高视觉权重，已完成项目自动降低权重。用户手动展开的工具详情或
  timeline 会被标记为手动控制，后续 streaming 不会自动把它关闭。
- 消息区域只有在用户接近底部时才跟随新事件；主动向上滚动会停止强制跟随，回到底部后
  自动恢复。稳定的 item key 和高度过渡动画让增量更新保持布局稳定。

## 运行模型

```text
Thread
  → Turn
  → Run
  → Step
  → AgentLoop
  → ModelExecutor
  → ToolSelector
  → ToolRouter
  → ToolRuntime
  → ToolReturn
```

- Thread 是可持续的对话/业务状态。
- Turn 是一条用户指令。
- Run 是 Turn 的一次执行实例。
- Step 是 Run 内的业务步骤，可以是 Agent、Tool、审批、验证或人工输入步骤。
- AgentLoop 负责模型响应、FunctionCall、ToolReturn 和最终回答闭环。
- Engine 负责命令队列、Run 状态、计划执行、事件、恢复和控制边界。

组件边界和恢复模型见 [`docs/architecture.md`](architecture.md)。

## 当前能力

- `HarnessAgentLoop`：模型响应、FunctionCall、工具结果和最终回答循环。
- `BudgetedToolSelector`：相关性、Allow/Deny 策略、schema token 预算和工具数量上限。
- `ToolApprovalMode` / `ToolRiskLevel`：类似 Codex 的 `ask`、`onRisk`、`fullAccess` 三档授权模式，以及由适配器提供的工具风险分类。
- `ToolSearchIndex` / `IndexedToolSelector`：工具很多时先检索候选，再执行策略和注册预算。
- `ToolDiscoveryPolicy` / `ToolDiscovery`：默认向开放工具目录暴露两个很小的 Harness 元工具
  `harness_search_tools` 和 `harness_describe_tool`。模型可以先按能力检索或查看 schema；Harness
  会在下一轮把命中的真实工具动态加入上下文，并继续执行全局 ToolPolicy、Skill scope、schema
  budget、`maxExposedTools` 和审批边界。带显式 allow-list 的 Skill 保持封闭范围，不自动向模型
  暴露目录发现能力。
- `BudgetedContextManager`：上下文窗口/预算计算、历史压缩和 artifact 外置。
- `ArtifactBackedContextManager`：把超出窗口的消息存入外部 artifact，只按 ID 显式取回；`ContextArtifactMaintenance` 提供有界列举和显式删除，供宿主清理任务使用。
- `SemanticContextManager` / `ContextSummarizer`：带确定性抽取式兜底的语义压缩、摘要
  artifact 持久化，以及可注入的 `ContextArtifactRetriever` 检索。检索必须显式通过
  `contextQuery` 或 `retrieveArtifactIds` 请求，避免把无关历史静默注入 Run。
- `HarnessPlanner` / `LLMPlanner` / `AdaptiveHarnessPlanner` /
  `DependencyPlanExecutor`：可选的结构化 JSON LLM Planner；Harness 会校验工具目录、全局策略、Skill scope 和 DAG，再执行依赖 DAG、步骤重试、并发上限与断点恢复。启用自适应模式后增加受控 critic、动态 re-plan 和替换上限；只有定义未变化的已完成步骤会跨计划复用，并发出 `plan.critique_started`、`plan.critiqued`、`plan.replanning`、`plan.revised` 事件。`RuleBasedPlanner` 仍是离线默认实现。
- `StepAttempt` / `RetryPolicy` / `PlanDataBindingResolver`：为每个计划步骤持久化 attempt 生命周期，暂停/恢复复用未完成 attempt，失败重试采用有界指数退避和 jitter；可用 `$steps.<stepId>.data...`、`output`、`status`、`error` 将上游结构化结果绑定到下游参数或输入。
- `PlanStepOutputContract`：可选、可序列化的 JSON schema 子集，用于校验 Step 完成后的结构化 data 或文本 output；不满足时返回结构化的 `plan_step_output_invalid` 失败。
- `HumanInputCoordinator` / `ResolveHumanInput`：人工输入是可持久化、可过期、可绑定校验的 Harness step；暂停时会取消 waiter 但保留 pending request，恢复后可继续等待，过期会产生明确的失败结果。具体 UI、审批人身份和业务表单仍由宿主提供。
- `ComplexityPolicy` / `HeuristicComplexityPolicy`：确定性的任务复杂度分类；结果会持久化，并在不超过调用方上限的前提下收紧或放宽执行预算。复杂任务配置 `LLMPlanner` 时会自动进入有上限的 critic/re-plan，简单和标准任务保持一次规划；自定义 policy 仍可保持严格的一次请求契约。
- `RunLimits.maxTotalInputTokens` / `maxTotalOutputTokens` /
  `maxTotalTokens`：单个 Run 的累计模型 token 上限。Engine 聚合 Provider usage，
  将计数写入 checkpoint，调用前会按剩余额度收紧输出上限；如提供
  `ModelInputTokenEstimator`，输入额度也会在发出 Provider 请求前 fail-closed，
  超过上限时返回 `run_token_budget_exceeded`。启用严格可靠性 profile 后，凡使用硬输入/总量
  上限的 Run 都必须提供 estimator，否则会在 Provider 调用前以
  `reliability_configuration_invalid` 拒绝。兼容 profile 仍允许响应后校验。Provider usage
  会先做非负和加总一致性校验；严格成本模式下，如果 Provider 缺少硬预算所需字段，
  会以 `model_usage_incomplete` fail-closed，而不是把未知值当成 0。
- `ToolExecutionCoordinator` / `ToolReceiptStore`：稳定幂等键、pending/completed/unknown/retryable 回执、完成结果 replay，以及对不确定副作用的 fail-closed 核对边界和显式对账 API。只有明确标记为 retryable 且确认没有启动副作用时，才允许安全重试；`HarnessReceiptReader` / `HarnessReceiptMaintenance` 提供结构化查询和显式 purge。可选强制 Provider 幂等和 lease fencing，避免旧 Run owner 继续调用 Provider；业务补偿必须由具体 adapter 显式提供。新 receipt 还记录规范化 arguments hash，`ReplayToolRouter` 会拒绝参数不一致的回放。
- `ModelExecutionCoordinator` / `ModelCallReceiptStore`：模型调用 receipt、完成响应 replay，以及模型调用超时/恢复后的 fail-closed 去重；明确核对完成后才允许 replay，不会自动向 Provider 发第二次请求。`ModelRetryPolicy` 只重试 adapter 明确证明 Provider 没有接受的失败；超时和取消仍保持 unknown。模型 receipt 同样支持显式 retryable 恢复。`ReplayModelExecutor` / `ReplayToolRouter` 可基于已完成 receipt 做不接触实时 Provider 的确定性回放，缺失或不匹配时 fail-closed。
- `HarnessReplayBundle`：按版本捕获、导出和导入一个 Run 的已完成 model/tool receipt 以及可选事件片段，并直接生成确定性 replay adapter；只保存 request/argument hash，不额外复制原始请求。
- `HarnessEvaluationRunner` / `HarnessEvaluationRegression`：基于 Replay 的用例断言和
  baseline/candidate 回归检查，覆盖正确性、事件契约、模型/工具调用次数、token 总量和
  时延；执行器由宿主提供，因此同一套用例可以跑内存 Engine、恢复后的 checkpoint 或
  Replay bundle。
- `LeasedCommandQueue` / `RunLeaseStore`：命令 claim/续租/确认/释放和 Run owner 语义，支持投递次数、指数退避、死信保留、租约过期恢复、owner 丢失事件，以及带新 command ID 的 `DeadLetterReplayQueue` 重放。
- `RunAdmissionController` / `AdmissionWaitPolicy`：可选的全局/actor 并发上限，以及模型/工具调用前的保守 token/tool-call 预留，避免超额任务进入执行。显式开启等待后，`WaitableRunAdmissionController` 按 FIFO 释放容量，Run 进入 `waitingForAdmission`，支持暂停、协作式取消和最大等待超时，并发出 `run.admission_waiting` / `run.admission_acquired`；默认仍是兼容模式的 fail-fast。重启恢复会保守地要求显式 Resume。
- `HarnessMetricsSink` / `InMemoryHarnessMetrics`：运行、失败和终态的低基数生命周期指标，并覆盖 admission 等待/拒绝与时长、预算拒绝、re-plan/revision、恢复暂停和契约漂移，可桥接到宿主遥测系统。
- `RunContractDriftPolicy` / `RunContractFingerprint`：可选的 Resume 时契约漂移检测，覆盖绑定的模型配置、effective limits、工具目录/策略、Skill activation、planner identity 和 Harness reliability policy。`report` 会记录并接受新契约，`fail` 会在外部调用前停止；显式 `RebindPausedRun` 会建立新契约。
- `InMemoryHarnessEngine`：命令队列、事件回放、停止、暂停/恢复、按最新指令原子编辑后重发、草稿队列控制、模型配置切换，以及 pending Turn 的默认工具策略切换。
- `HarnessPersistence` / `PersistentEventBus`：可插拔 checkpoint、事件日志和重连回放，并提供 schema version、恢复不变量校验和可选 checkpoint migration hook。`EventCompactionStore` 通过显式 sequence cutoff 压缩事件，旧 cursor 会收到 `EventReplayGap`；`HarnessAdapterConformance` 提供 persistence、queue、tool receipt、model receipt 的可复用契约检查。
- `HarnessEngineLifecycle` / `HarnessDrainResult`：优雅 Drain 边界，停止接收新工作、保留队列中的持久化命令，等待活动 Run 到达终态或安全暂停点，并在超时后返回明确结果；已有的 `dispose()` 仍保留为立即关闭边界。
- `HarnessOperationalReader` / `HarnessOperationalSnapshot`：不包含 prompt、凭据或工具参数的运维快照，提供生命周期、活动/暂停/等待中的 Run、队列和未核对 receipt 计数；Engine 实现该接口时，HTTP 侧提供 `GET /v1/ops/snapshot`。
- `HarnessCheckpointMigrationChain`：连续、fail-closed 的 checkpoint 版本迁移链，严格校验版本跳转和恢复不变量；可配置在 persistence adapter 上，也可以传给 `restoreFrom`。
- `HarnessClock` / `ManualHarnessClock`：把重试、队列租约、admission、审批/人工输入、模型/工具/Planner 执行以及 Run deadline 的时间判断注入为可测试边界，生产默认仍使用系统时钟。
- `HarnessReliabilityProfile.strictCost` / `.strict`：可选的 fail-closed 模式；前者对硬累计 token 预算要求 `ModelInputTokenEstimator` 和完整 Provider usage，后者还要求原子 event/checkpoint、Run lease 校验、模型/工具 fencing、side-effect receipt 和严格恢复解码。不满足能力时拒绝运行，不把兼容模式伪装成 exactly-once。
- `EventReplayGap` / `EventStreamOverflow`：有界事件历史和订阅缓冲在 cursor 过旧或消费者跟不上时显式报错，避免静默丢事件；`HarnessResultReader` 支持恢复后按 `runId` 查询结果/快照；`HarnessRunSummaryReader` / `HarnessRunSummary` 提供持久化的低成本 Run 摘要，包括 Step/tool/model 计数、token、时间、admission 等待、契约 fingerprint 和终态错误码。
- `JsonFileHarnessPersistence` / `JsonFileCommandQueue`：本地原子 checkpoint、JSONL 事件日志、tool/model 幂等回执、持久化队列、严格事件去重、DLQ replay，以及默认脱敏。
- `JsonFileApprovalCoordinator`：持久化 approval request/decision，可由独立本地进程处理，并支持过期和可选的 request/decision binding 校验。
- `FileSystemSkillCatalog` / `FileSystemSkillLoader`：发现和加载本地 `SKILL.md`，资源按需加载。
- `OpenToolDaemonCatalog` / `OpenToolDaemonRuntime`：直接通过 `opentool_daemon` 发现、加载、调用和消费 SSE。
- `OpenToolControlPlane`：外部传入 OpenTool list/inspect/start/stop 能力，Skill 依赖可在激活时检查和启动。
- `ModelCapabilities` / `ModelCapabilityResolver`：外部提供上下文窗口、图像、Reasoning、Tool Call 和流式能力快照。
- `ModelProfile` / `ModelRegistry` / `ModelSelector` /
  `WeightedModelSelector`：可选的确定性模型路由，使用宿主提供的能力、角色范围、可用性/负载、质量、可靠性、预期延迟、相对成本、安全事实和限流信息。选择结果以及失败模型隔离按 Run 和 Agent step 持久化，恢复时不会悄悄为既有调用换模型。
- `ModelRoutingPolicy` / `ModelRateController` /
  `AdaptiveModelRateController`：可选的成本/延迟/安全/故障切换策略，以及进程内并发、速率和性能反馈；达到显式样本阈值后，性能反馈可以参与模型选择；共享配额应由宿主替换 Controller 管理。
- `ModelProviderFailure`：统一的临时、限流、额度、欠费、认证、上下文和模型可用性结果。只有适配器确认安全的故障才能自动切换；不确定的模型调用仍然进入 receipt 核对边界。
- `AgentMessage.contentParts`：文本与图片内容；URL、base64 和应用资产 ID 均可作为媒体引用。
- `HarnessEventProjector`：把内部事件投影成公开的 `{type, data}` SSE 事件结构。
- `HarnessHttpServer`：HTTP start/command/result 接口和 Harness SSE。
- `HarnessProcessLogFormatter` / `HarnessTraceTextFormatter`：分别提供过程日志和报文级收发日志。
- `HarnessTraceFileSink`：把报文 trace 以标准单行 `.log` 格式追加到文件。
- `DartOpenAIModelExecutor`：基于 `dart_openai_sdk`，支持 OpenAI-compatible base URL、流式文本、Reasoning、FunctionCall 聚合、usage，以及对自有 HTTP 请求的尽力中止。
- `HarnessUsageHook`：输出模型 usage、工具时长和状态样本，核心不绑定价格规则。
- `HarnessUsageAccumulator`：按 Run 聚合 token、模型/工具调用次数、状态和耗时摘要，不计算价格；`HarnessTraceRedactor`：在内置凭据脱敏后提供宿主级二次脱敏钩子。

取消语义仍然是诚实的协作式取消：`CancellableModelExecutor` 和
`CancellableToolRouter` 在适配器支持时会中止本地/Provider 请求，但无法撤销已经被远端接受的副作用。此类工具调用会记录为 `cancelled`，并带有 `sideEffectStatus: unknown`；需要业务回滚时，应由具体 Runtime 提供幂等、领域相关的补偿动作。

## Skill

Skill 是 Harness 的一等能力模块，不是 Tool 的别名。请求通过 `SkillSelectionSpec` 表达意图，
Engine 在 Turn 开始时解析并生成版本化的 `SkillActivation`：

```dart
final engine = InMemoryHarnessEngine(
  modelExecutor: modelExecutor,
  toolCatalog: toolCatalog,
  toolRouter: toolRouter,
  skillCoordinator: DefaultSkillCoordinator(
    catalog: FileSystemSkillCatalog(['/opt/my-harness/skills']),
    loader: FileSystemSkillLoader(['/opt/my-harness/skills']),
  ),
);

final handle = await engine.start(
  HarnessRequest(
    requestId: 'request-1',
    goal: '研究并总结这个主题',
    llmConfig: config,
    skillSelection: const SkillSelectionSpec(
      required: [SkillReference(skillId: 'research.web')],
    ),
  ),
);
```

本地 `SKILL.md` 使用 Agent Skills 的 `name`、`description`、`metadata`、`allowed-tools`
等 front matter。Harness 的 OpenTool 依赖放在标准 `metadata` map 的 namespaced key 中，
值是 JSON 字符串：

```yaml
metadata:
  com.opentool-hub.dependencies: '[{"provider":"opentool","toolId":"vision-tool","functions":["describe"],"required":true,"autoStart":true}]'
```

Skill 的工具范围会与全局 `ToolPolicy`、工具选择和 schema 预算求交集；全局策略始终优先。
Skill 版本、hash、资源和工具依赖会进入事件、结果和 checkpoint。恢复 Run 时使用保存的
Skill revision，不会静默切换到 Catalog 的最新版本。

## 工具数量和上下文窗口

工具选择发生在模型请求建立之前：

```text
完整 ToolCatalog
  → ToolSearchIndex / IndexedToolSelector
  → ToolPolicy 和 Skill tool scope
  → 相关性排序
  → schema token budget
  → maxExposedTools
  → ModelExecutor
```

当工具目录很大时，模型上下文中不会放入全部工具，也不需要猜测未暴露的函数名：开放目录会额外
看到 `harness_search_tools` / `harness_describe_tool`。发现结果只包含当前允许且可用的工具，
命中的工具会在下一次模型请求中获得完整 schema；发现工具本身不经过远端 ToolRouter，也不会
绕过审批或 allow/deny。发现调用和动态激活会进入普通 tool lifecycle 事件与 `ToolCallRecord`。

```text
少量元工具
  → 模型搜索/描述能力
  → Harness 过滤并激活命中工具
  → 下一轮只暴露激活工具的完整 schema
  → 普通 FunctionCall / ToolRouter / 审批流程
```

上下文窗口由 `ContextManager` 处理。窗口不足时先压缩历史；配置
`ArtifactBackedContextManager` 后，被移出的内容会进入 `ContextArtifactStore`，之后通过
`retrieveArtifactIds` 显式取回。`SemanticContextManager` 还提供有界摘要和可选的词法/向量/
远程检索适配器，默认摘要不产生额外模型调用。上下文预算、artifact 引用、摘要/检索元数据
和压缩事件会保留在 Run 状态中。

## 模型能力和图文输入

Harness 不直接依赖 `agentos_dart.modelkit`，应用可以把 modelkit 或自己的模型注册表映射到
`ModelCapabilities`：

```dart
final engine = InMemoryHarnessEngine(
  modelExecutor: modelExecutor,
  toolCatalog: toolCatalog,
  toolRouter: toolRouter,
  modelCapabilityResolver: CallbackModelCapabilityResolver((config) async {
    return ModelCapabilities(
      inputModalities: {
        AgentInputModality.text,
        AgentInputModality.image,
      },
      supportsReasoning: true,
      supportsToolCall: true,
      supportsStreaming: true,
      contextWindowSize: 131072,
    );
  }),
);
```

`ModelCapabilities.contextWindowSize` 是必填字段。只有能力快照明确包含
`AgentInputModality.image` 时，图片输入才会放行；`DartOpenAISdkTransport` 会把 URL/base64
映射为 OpenAI-compatible `image_url`。应用资产 ID 必须由应用自己的 provider adapter 解析。
Reasoning 的公共名称是 `supportsReasoning`；Harness 不使用 `supportsThinking` 作为核心字段。

## 停止、暂停、恢复、重发和模型切换

控制命令具有高于工作命令的优先级：

- `StopTurn`：在协作式安全点停止当前 Turn。
- `PauseRun` / `ResumeRun`：保存当前模型/工具状态，暂停后显式恢复。
- `EditAndResend`：使原 Turn superseded，并排队一个带新输入的替代 Turn。
- `EditLatestAndResend`：由 Harness 原子解析最新的 pending、active、paused 或已终态指令后编辑重发，不要求 UI 先自行读取并竞争 `turnId`。可传 `expectedTurnId` 做乐观并发保护，避免用户编辑期间方向已被更新时误改新指令。暂停中的 Run 会安全 supersede；已终态 Run 会保留原结果并创建新的 child Turn，因为已经发生的外部副作用不能回滚。
- `SubmitTurn.queueMode` 支持 `append`（普通 FIFO）、`insertNext`（在普通追加工作前执行）和 `draft`（持久化但绝不自动执行）。`PromoteDraft`、`ReorderDraft`、`DiscardDraft` 管理草稿生命周期。内置内存队列和 JSON 队列都支持持久化；宿主自定义队列实现 `DraftCommandQueue` 后即可提供相同控制。
- `UpdateDefaultLLMConfig`：更新 future turns、pending turns 或指定 pending Turn 的配置。
- `RebindPausedRun`：在恢复前给暂停 Run 绑定新的 `LLMConfig`，包括新的模型、上下文窗口和输出预算。

未配置 `ModelSelector` 时，每个 Run 在开始时绑定自己的 `LLMConfig`。配置 Selector 后，
该配置作为初始 entry 绑定，Engine 可以为同一个 Run 持久化独立的 Planner、Worker 和
Verifier 绑定。已经运行的 Run 不会被默认配置更新悄悄改变，队列中的 Turn 可以在真正执行前
解析最新配置；显式 `RebindPausedRun` 会清除已有角色选择，并在恢复时重新进入选择边界。

## 授权模式和用户审计

工具授权由 Harness 自己执行，不依赖模型实现：

| 模式 | 行为 |
| --- | --- |
| `ToolApprovalMode.ask` | 模型或 plan 发起的每次工具调用都要求审批。 |
| `ToolApprovalMode.onRisk` | `safe` 调用自动放行；`potentiallyUnsafe` 和 `dangerous` 调用要求审批。这是默认模式。 |
| `ToolApprovalMode.fullAccess` | 跳过交互式审批；但 allow/deny 列表仍然生效。 |

每个 `ToolDefinition` 都可以由 Catalog adapter 标记 `ToolRiskLevel`。OpenTool daemon
适配器保留旧的 `isSideEffect` 回调，同时支持更细的 `riskLevel` 回调。文件写入、网络请求
或其他对外可见操作，至少应标记为 `potentiallyUnsafe`。

```dart
final handle = await engine.start(
  HarnessRequest(
    requestId: 'request-1',
    actorId: 'alice',
    goal: '更新报告',
    llmConfig: config,
    toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.onRisk),
  ),
);

// UI 通过正常事件/SSE 流收到 approval.required。
await engine.submit(
  ResolveApproval(
    commandId: 'approval-1',
    threadId: 'thread-1',
    actorId: 'reviewer-1',
    targetRunId: handle.runId,
    callId: 'call-1',
    approved: true,
    reason: '用户已批准',
  ),
);
```

使用 `UpdateDefaultToolPolicy` 可以修改会话默认策略，作用范围可以是 future Turns、已经
排队的 Turns 或某个指定的 queued Turn。运行中的 Turn 保留开始时的策略快照。
`HarnessAuditSink` 会接收命令提交、授权请求和决策、工具执行生命周期记录。HTTP Server
可以配置 `HarnessHttpServer.actorIdResolver`，把已认证 token 映射为稳定的用户身份；配置该
resolver 后，body 中的 `actorId` 会被它覆盖。

## 对外事件和 HTTP API

Harness 事件包含 planning、context、approval、config 和 Skill 生命周期。对外 SSE 事件结构为：

```json
{
  "eventId": "thread-1:event:12",
  "threadId": "thread-1",
  "turnId": "turn-1",
  "runId": "run-1",
  "stepId": null,
  "callId": null,
  "sequence": 12,
  "timestamp": "2026-09-03T03:00:29.007743Z",
  "type": "run.completed",
  "lifecycle": "completed",
  "data": {"output": "完成"}
}
```

Server 的 SSE endpoint 使用同一事件 DTO；Client 可按 `afterSequence` 重连，并按 `runId`
过滤同一 Thread 中的其他 Run。完整的 HTTP 路由、请求字段、Command、SSE 和错误结构见：

- [API.md](../API.md)
- [API-zh_CN.md](../API-zh_CN.md)

## 日志和可观测性

过程日志是结构化事件的可读投影；报文 trace 用来观察“发出了什么、收到了什么”。两者现在
都输出常规 `.log` 风格：

```text
2026-09-03T03:00:15.126Z DEBUG [client-wire] OUT http.request scope=run-2 payload={...}
2026-09-03T03:00:15.153Z DEBUG [server-http] IN http.request scope=thread-1 payload={...}
2026-09-03T03:00:15.176Z DEBUG [server-engine] OUT model.request scope=run-2/turn-1 payload={...}
2026-09-03T03:00:29.007Z INFO [harness-process] seq=12 scope=run-2/turn-1 type=run.completed Run completed: 完成
```

```dart
final traceFile = HarnessTraceFileSink(
  File('build/harness.log'),
  formatter: const HarnessTraceTextFormatter(loggerName: 'harness'),
);

final engine = InMemoryHarnessEngine(
  modelExecutor: modelExecutor,
  toolCatalog: toolCatalog,
  toolRouter: toolRouter,
  traceSink: traceFile.call,
);

await traceFile.close();
```

Audit 是独立的结构化审计 sink，用于记录授权和责任归属，不替代可重连的事件流。适用时，
审计记录包含 `actorId`、`decision`、`approvalMode` 和 `riskLevel`。Core 不负责持久化或查询
审计数据库，保留周期、脱敏规则和访问控制由宿主应用决定。

Trace 默认保留 payload，但会递归截断长文本并脱敏 API key、authorization、token、password
等字段。模型 token delta 默认关闭；开发调试时可以设置
`HarnessTraceOptions(includeModelDeltas: true)`。

## 持久化和恢复

```dart
final persistence = JsonFileHarnessPersistence('/var/lib/my-harness/state');
final artifacts = JsonFileContextArtifactStore('/var/lib/my-harness/artifacts');
final queue = await JsonFileCommandQueue.open(
  '/var/lib/my-harness/state/commands.json',
);

final engine = await InMemoryHarnessEngine.restoreFrom(
  persistence: persistence,
  commandQueue: queue,
  modelExecutor: modelExecutor,
  toolCatalog: toolCatalog,
  toolRouter: toolRouter,
  contextManager: ArtifactBackedContextManager(store: artifacts),
);
```

恢复时，正在调用模型或工具的未完成 Run，以及曾在 admission 等待中的 Run，会被保守地置为
`paused`，不会自动重做可能产生副作用的调用；应用需要显式发送 `ResumeRun`。当配置的 persistence 同时实现
`ToolReceiptStore`、`ModelCallReceiptStore` 和 `RunLeaseStore` 时，Engine 会 replay 已完成的
tool/model 幂等调用、阻止 pending/unknown 调用直到核对，并续租 Run owner。JSON adapter 使用原子文件和宿主机内锁，
默认不落 credentials，并保存命令重试/DLQ 状态。approval 需要跨 worker 存活时，使用
`JsonFileApprovalCoordinator`。多宿主部署仍应提供事务存储、分布式 lease，以及经过认证的
actor/approval 边界。

## OpenAI-compatible + OpenTool 示例

```bash
OPENAI_API_KEY='...' \
OPENAI_BASE_URL='https://api.openai.com/v1' \
OPENAI_MODEL='gpt-4o-mini' \
dart run example/openai_opentool.dart '使用天气 OpenTool 查询上海天气'
```

本地 LM Studio 之类的服务可以不提供 API Key：

```bash
OPENAI_BASE_URL='http://127.0.0.1:1234' \
OPENAI_MODEL='qwen3.5-4b' \
dart run example/openai_opentool.dart '使用工具完成一次测试并总结结果'
```

示例默认连接 `127.0.0.1:19627` 的 `opentool_daemon`，可通过
`OPENTOOL_DAEMON_HOST` 和 `OPENTOOL_DAEMON_PORT` 覆盖。建议通过应用侧的 key resolver
或 secret manager 提供密钥，不把凭据写入 checkpoint 或日志。

## 当前非目标

- Core 不绑定具体模型厂商、数据库、计费系统或 OpenTool 进程管理器。
- HTTP Server 当前是轻量 `dart:io` 边界；TLS、反向代理、CORS、限流和生产鉴权由部署层负责。
- 默认 `InMemoryHarnessEngine`、事件总线和 Server result registry 都是进程内；需要显式组合 JSON 或宿主提供的 persistence adapter。恢复后的 Engine 如果实现 `HarnessResultReader`，重新挂载后仍可查询结果/快照。JSON 文件锁不提供跨宿主协调。

## 开发验证

```bash
dart analyze .
dart test
(cd web && pnpm build)
```

发布前应通过 Dart 静态分析、Dart 测试套件和 WebUI 生产构建。当前已验证真实的
Client → HTTP Server → 本地 OpenAI-compatible 模型链路；WebUI 的 DeepSeek 路径也已分别
验证流式本地最终回答，以及会产生工具事件的流式 Run。

### Web / Desktop 技能库

Web host 为 AgentOS、Codex 和 DeepSeek 三种后端接入同一个本地技能库。
在「设置 → 技能」选择或填写服务器本机目录后导入，可启停技能及切换自动匹配。
配置保存在 Harness settings 文件旁的 `.skills.json`，重启和切换后端后继续生效。
导入失败不会覆盖已保存的配置；已导入目录暂时不可用时，界面显示缺失目录，host 仍可启动。

输入 `$` 可以搜索、选择技能，方向键选择，Enter / Tab 确认，Escape 关闭建议。
已知的 `$skillId` 会作为本次任务的必选技能；普通的 shell 变量不会被作为未知技能提交。
自动匹配由共享 Skill Router 结合当前请求、近期对话和任务摘要做语义选择；
路由不可用时回退到有上下文的名称、描述和标签匹配。模型也始终可以通过
`harness_skills_list`、`harness_skills_load` 在任务中发现、激活更多技能。
`harness_skills_read_resource` 按需读取已激活技能的声明资源。
`references/`、`scripts/`、`assets/` 下的文件会自动登记为资源，脚本执行仍需走现有工具及权限。

任务过程展示已激活技能，激活版本与内容哈希随 checkpoint 保存。
中途加载保留已有技能，并继续检查技能依赖、排除项、数量、指令预算和工具权限；
已激活指令在磁盘上发生变化时，要求启动新任务，避免在同一任务中悄悄替换。
技能管理工具只管理宿主已导入的技能，不能导入路径或扩大 ToolPolicy。
Codex 在会话复用时继续携带当前 system 上下文，工具集合改变时用完整上下文建立新的 provider 会话。

接口：`GET /v1/skills` 返回不含本机路径的可用技能目录；
`GET /PUT /admin/api/harness/skills` 使用与 Harness 工具设置相同的应用授权，
读取或保存 `{roots, disabledSkillIds, automatic}`。目录管理只能通过受授权的应用进行。

默认随 host 编译预置 5 个通用技能：`harness.research`（研究总结）、
`harness.writing`（文档写作）、`harness.code-review`（代码审查）、
`harness.debugging`（问题排查）、`harness.data-analysis`（数据分析）。
首次启动无需导入目录或下载，设置中标记为“内置”，可单独禁用。
禁用记录和自动匹配偏好会保留，升级不会重新启用被关闭的技能。
内置技能提供工作方法，不自带外部工具或账号，也不扩大现有权限。


### 根据对话选择 Skill

Web host 的三个后端共用 `ContextualSkillRouter`。路由只读取最多 24 个候选技能的
ID、名称、描述和标签，以及受限的近期对话、任务摘要；不会把所有正文发送给路由模型。
默认最多自动选择 3 个技能，也允许选择零个。只有最终激活的正文进入主任务上下文。
路由使用当前选定模型的 HTTP 配置发起独立请求，不调用 Codex/DeepSeek 的任务会话。
原生引擎只有进程配置、没有显式 HTTP endpoint 时，使用上下文匹配回退。

任务开始和宿主控制的模型调用边界会重新检查，输入未变化时复用持久化的路由指纹。
用户 `$` 指定以及模型显式加载的技能保持绑定；自动选择的技能可以随步骤退出。
Skill 已加载版本、固定绑定、路由来源和简短原因随 checkpoint 保存，界面悬停技能标签可查看原因。
路由请求无工具权限，使用独立的模型回执，并计入同一 Run 的 token 预算；
支持暂停和取消。决策模型阶段最多等待 1.5 秒，主模型阶段最多等待 5 秒；
无效选择或可用性故障会回退，预算和控制信号会继续向上传递。
Codex 的技能上下文变化会新建 provider 会话，DeepSeek 原本就为每次宿主调用建立新 ACP session；
两个引擎内部自行进行的推理步骤继续通过技能发现/加载工具补充能力。


AgentOS Harness 开启决策模型后，Skill Router 优先使用该模型的 System One 接口，
一次批量评分候选技能并选择最多 3 个。未开启时沿用主模型；决策模型不可用或输出无效时，
依次回退到主模型和上下文规则匹配。决策模型用量及无效但已完成的响应也计入模型回执与任务预算。
“用决策模型筛选工具”开关只控制工具筛选，不影响已开启决策模型的技能选择。
此优先路径只在 AgentOS Harness 注入；Codex、DeepSeek 不传递或使用决策模型配置，保持原有 Skill 路径。

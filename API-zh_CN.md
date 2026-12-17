# Harness HTTP API

版本：`v1` · 传输：HTTP JSON 和 SSE

[English API](API.md) · [中文 README](README-zh_CN.md) · [English README](README.md)

本文档描述仓库中 `HarnessHttpServer` 当前实际实现的 HTTP 边界。Server 是一个轻量的
`dart:io` 边界，Harness Engine 仍然是命令、状态、事件和结果的唯一事实来源。

## Base URL 和鉴权

示例 Server 默认监听 `http://127.0.0.1:8080`。应用在构造
`HarnessHttpServer` 时可以选择其他 host 和 port。

`GET /healthz` 始终不需要鉴权。如果 Server 构造时传入了非空 `bearerToken`，其他接口
可以使用下面任一种请求头：

```http
Authorization: Bearer <token>
```

或：

```http
X-API-Key: <token>
```

当前边界不实现 TLS、CORS、限流或 token 刷新。生产环境应放在反向代理或 API Gateway 后面。

## 通用约定

- 除非另有说明，请求和响应 body 都是 UTF-8 JSON object。
- POST 请求使用 `Content-Type: application/json`。
- URL path segment 中的 ID 必须 URI encode；Dart Client 会自动处理。
- `timestamp` 使用 UTC ISO-8601 字符串。
- `sequence` 在一个 Thread 内单调递增。客户端重连时把最后收到的 sequence 作为
  `afterSequence`；`sequence <= afterSequence` 的事件不会再次发送。
- `commandId` 是命令的幂等键。重复提交同一个命令可能得到 `duplicate` receipt。
- `actorId` 是可选的应用身份元数据。Server 部署时建议配置
  `HarnessHttpServer.actorIdResolver`，从鉴权上下文得到身份，而不是信任 body 中的字段。
- URL 中的 `threadId` 是权威值。对于 start 请求，Server 会用 path 中的值添加/替换 body
  中的 `threadId`。
- HTTP API 不直接暴露任意工具执行接口。工具必须由 Server 侧通过 `ToolCatalog` 和
  `ToolRuntime` 配置。

## 接口概览

| 方法 | 路径 | 鉴权 | 用途 |
| --- | --- | --- | --- |
| `GET` | `/healthz` | 否 | 存活检查。 |
| `GET` | `/admin/api/harness/settings` | 配置后需要 | 读取由 Harness App 管理的全局 Harness 设置。 |
| `PUT` | `/admin/api/harness/settings` | 配置后需要 | 为所有 Harness 客户端更新全局 Harness 设置。 |
| `GET` | `/v1/runtime/harness-engine` | 配置后需要 | 查询 Web Host 当前引擎和可用引擎 ID。 |
| `POST` | `/v1/runtime/harness-engine` | 配置后需要 | 对 Web Host 执行蓝绿引擎切换。 |
| `GET` | `/v1/threads` | 配置后需要 | 列出供重连 UI 使用的持久化 Thread snapshot。 |
| `GET` | `/v1/workspaces` | 配置后需要 | 列出已注册工作区；远程客户端只收到 ID 和名称，不会收到路径。 |
| `POST` | `/v1/workspaces` | 配置后需要 | 将本机目录注册为工作区。 |
| `PATCH` | `/v1/workspaces/{workspaceId}` | 配置后需要 | 重命名或归档/恢复工作区。 |
| `POST` | `/v1/workspaces/{workspaceId}/relink` | 配置后需要 | 更新工作区对应的本机目录。 |
| `POST` | `/v1/workspaces/{workspaceId}/validate` | 配置后需要 | 检查已注册目录及项目指令文件。 |
| `GET` | `/v1/threads/{threadId}` | 配置后需要 | 查询一个 Thread 的权威 transcript 和 Run 元数据。 |
| `PATCH` | `/v1/threads/{threadId}` | 配置后需要 | 在 Host 提供 thread metadata storage 时修改会话名称。 |
| `DELETE` | `/v1/threads/{threadId}` | 配置后需要 | 在 Host 提供 thread 管理和 metadata storage 时删除会话及其运行数据。 |
| `POST` | `/v1/threads/{threadId}/runs` | 配置后需要 | 接受一个新的 Run。 |
| `POST` | `/v1/threads/{threadId}/commands` | 配置后需要 | 提交工作命令或控制命令。 |
| `POST` | `/v1/threads/{threadId}/decisions/steering` | 配置后需要 | 根据服务器当前 Run 查询 Steer/排队建议。 |
| `GET` | `/v1/threads/{threadId}/events` | 配置后需要 | 订阅或重连 SSE 事件。 |
| `GET` | `/v1/runs/{runId}/result` | 配置后需要 | 查询 Run 当前或终态结果。 |
| `GET` | `/v1/ops/snapshot` | 配置后需要 | 查询不包含敏感内容的 Engine 运维快照。 |

## Harness App 设置

官方 Harness Server 可以注入 `HarnessToolSettingsStore`，并通过 `adminApiAuthorizer` 绑定
可信的 Harness App 身份。管理接口持久化共享运行时中被禁用的 ToolKit ID：

```http
GET /admin/api/harness/settings
```

```json
{"disabledToolIds":["opentool-server-pty"]}
```

使用相同 JSON 格式调用 `PUT /admin/api/harness/settings` 替换禁用列表。两个操作都需要通过
Server 常规鉴权和配置的 Harness App 身份授权，因此其他 HarnessKit 客户端可以使用共享运行时，
但没有设置权限。列表中没有的工具默认启用，新发现的工具也默认启用。Server 会把全局禁用列表
合并到每条新指令的策略中，因此同一运行时上的其他 HarnessKit 客户端会自动遵循共享策略。

## `GET /healthz`

返回简单的存活响应：

```http
GET /healthz HTTP/1.1
Host: 127.0.0.1:8080
```

```http
HTTP/1.1 200 OK
Content-Type: application/json
```

```json
{"status":"ok"}
```

当前该接口不检查模型或 OpenTool daemon 的连通性。

## Runtime 引擎控制

Web Host 提供可选的蓝绿引擎切换边界。HTTP listener 保持绑定，服务端在后台创建
AgentOS、Codex 或 DeepSeek 候选引擎；候选在可用的启动握手阶段失败时会被丢弃，当前引擎
继续服务。如果 DeepSeek 的 endpoint 或 key 来自请求，候选会延迟启动，ACP 握手在第一次
模型请求时完成，而不是在切换请求中预热。

### `GET /v1/runtime/harness-engine`

返回不包含凭据或子进程参数的运行时元数据：

```json
{
  "status": "ready",
  "engine": "agentos",
  "activeEngine": "agentos",
  "availableEngines": ["agentos", "codex", "deepseek"],
  "switching": false
}
```

`status` 可以是 `starting`、`ready` 或 `switching`。

### `POST /v1/runtime/harness-engine`

请求切换到 `availableEngines` 中的一个引擎：

```http
POST /v1/runtime/harness-engine HTTP/1.1
Content-Type: application/json

{"engine":"deepseek"}
```

响应的 `status` 可以是 `switched`、`unchanged` 或 `failed`，并包含
`activeEngine`；失败时还会返回 `message`。切换失败时，原引擎继续提供 HTTP/SSE 服务。
该接口不会返回凭据或进程参数。

## 持久化 Thread 查询

可选的 `HarnessThreadReader` 为 WebUI 的服务端会话列表提供数据。
`GET /v1/threads` 按最近更新时间倒序返回 snapshot；未知 Thread 的
`GET /v1/threads/{threadId}` 返回 `404`。
Host 提供 `HarnessThreadMetadataStore` 后，snapshot 会带上用户自定义的会话名称。
`PATCH /v1/threads/{threadId}` 接收非空 `title`，长度最多 120 个字符。
`DELETE /v1/threads/{threadId}` 会删除内存中的会话，以及持久化的对话、命令、
运行租约和工具/模型回执；Run 仍在运行或命令仍在排队时返回 `409`。

```json
{
  "schemaVersion": 1,
  "threadId": "research-thread",
  "updatedAt": "2026-09-03T03:00:29.007743Z",
  "activeRunId": "run-1",
  "queuedCommandCount": 0,
  "runCount": 3,
  "hasPausedRun": false,
  "messages": [
    {"role":"user","content":"Find and summarize the answer","metadata":{}},
    {"role":"assistant","content":"Done","metadata":{}}
  ]
}
```

该 transcript 是服务端权威状态。浏览器可以保留临时视图状态，但刷新或进程重启后应从
这些 snapshot 重新构建会话消息。
snapshot 同时包含每轮的轻量 `runSummaries`（状态、耗时、工具/模型调用数和 Token 数）；
reasoning、工具参数与结果等详细事件保存在独立的事件日志中。WebUI 只在展开某轮时，
通过 `/events?runId=...` 按 Run 读取这些详情。

## 工作区

持久化 Web Host 可以在本机工作区存储中登记目录。工作区包含稳定的 `workspaceId`、显示
名称和带版本号的根目录。只有本机客户端可以登记、重命名、归档、恢复或重新关联目录；
签名远程监听器只返回已有工作区的 ID 和名称，不返回设备路径，也不接受注册表修改。

`POST /v1/workspaces` 接收 `{ "rootPath": "/absolute/folder", "name": "optional" }`。
Host 会规范化目录，并在创建每个 Run 的上下文时读取根目录下的 `AGENTS.md`。指令内容和
SHA-256 摘要会随 Run checkpoint 保存，因此活动 Run 不会因文件后来被编辑而改变指令。

`PATCH /v1/workspaces/{workspaceId}` 接收 `name`、`archived: true` 或 `archived: false`。
`POST /v1/workspaces/{workspaceId}/relink` 接收新的本机 `rootPath`；
`POST /v1/workspaces/{workspaceId}/validate` 检查登记目录和指令文件。SQLite Web Host
将这些记录保存在现有 Harness 数据库中。

新 Thread 的 `submit_turn` 可以包含 `workspaceId`；Host 会解析该 ID，并忽略客户端传入的
`workspaceContext`。Thread 绑定工作区后，每个新 Run 都会从 Host 重新解析工作区和最新的
项目指令；已运行的 Run 保持其冻结快照。已有 Thread 只能通过带版本的
`set_thread_workspace` 命令更改绑定；传入 `workspaceId`（或 `null` 表示取消绑定）及当前的
`expectedBindingVersion`。Engine 会在 Run 活动、暂停或仍有命令排队时拒绝移动。成功移动会
增加绑定版本；Codex 会为新的工作区绑定创建 provider Thread。

本机 Thread snapshot 包含完整执行上下文。远程 snapshot 只包含 `workspaceId` 和
`workspaceRevision`，不会返回项目指令或绝对路径。

## `POST /v1/threads/{threadId}/runs`

为指定 Thread 接受一个新的 Run。接口在 Engine 接受请求后立即返回；通过返回的 SSE 路径
跟踪生命周期事件，并通过 result 接口查询最终结构化结果。

### 请求

```http
POST /v1/threads/research-thread/runs HTTP/1.1
Content-Type: application/json
Authorization: Bearer <token>
```

请求 body 示例：

```json
{
  "requestId": "request-1",
  "actorId": "alice",
  "goal": "Find and summarize the answer",
  "llmConfig": {
    "provider": "openai-compatible",
    "baseUrl": "http://127.0.0.1:1234",
    "model": "qwen3.5-4b",
    "adapter": null,
    "headers": null,
    "providerOptions": {"stream": true},
    "temperature": 0.7,
    "maxTokens": 4096,
    "contextWindowSize": 4096,
    "topP": 1.0,
    "supportsToolCall": true,
    "supportsReasoning": false
  },
  "messages": [
    {
      "role": "system",
      "content": "Be concise and cite the important result.",
      "toolCallId": null,
      "metadata": {}
    }
  ],
  "context": {},
  "plan": null,
  "toolPolicy": {
    "allowedToolIds": null,
    "deniedToolIds": [],
    "approvalMode": "onRisk",
    "requireApprovalForSideEffects": true
  },
  "skillSelection": {
    "required": [],
    "preferred": [],
    "excludedSkillIds": [],
    "autoSelect": false,
    "maxActiveSkills": null,
    "maxInstructionTokens": null
  },
  "skillPolicy": {
    "allowedTrustLevels": ["trusted", "verified"],
    "allowedSkillIds": null,
    "deniedSkillIds": [],
    "allowAutomaticSelection": false,
    "defaultMaxActiveSkills": 8,
    "defaultMaxInstructionTokens": 0
  },
  "limits": {
    "maxDurationMs": 1800000,
    "maxTotalDurationMs": 7200000,
    "continuous": false,
    "modelStreamMaxDurationMs": 900000,
    "toolTimeoutMs": 300000,
    "maxAgentTurns": 50,
    "maxToolCalls": 100,
    "maxContextTokens": 0,
    "maxOutputTokens": 4096,
    "maxToolSchemaTokens": 8192,
    "maxToolResultTokens": 16384,
    "maxExposedTools": 64,
    "maxParallelism": 1,
    "maxPlanRevisions": 3,
    "maxTotalInputTokens": 0,
    "maxTotalOutputTokens": 0,
    "maxTotalTokens": 0
  }
}
```

body 可以省略 `threadId`。如果 body 中提供了它，Server 仍然以 URL path 中的值为准。
最小有意义字段是 `requestId`、`goal` 和 `llmConfig.model`。

### 接受响应

状态码：`202 Accepted`

```json
{
  "status": "accepted",
  "threadId": "research-thread",
  "runId": "run-1",
  "events": "/v1/threads/research-thread/events?runId=run-1"
}
```

`events` 是同一 Server 的相对路径。它只是便捷字段；客户端也可以自己构造 URL，并加上
`afterSequence`。

## 请求对象字段

`HarnessRequest` 和 `submit_turn` 命令使用相同的核心字段。

### `LLMConfig`

| 字段 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `provider` | `string \| null` | `null` | Provider 或 adapter 家族名称。 |
| `baseUrl` | `string` | `""` | OpenAI-compatible endpoint 根地址；为空时由 Native adapter 使用自身默认值。 |
| `apiKey` | `string \| null` | `null` | 可选凭据。建议由应用侧 resolver 提供，并从 HTTP/checkpoint 中省略。 |
| `model` | `string` | 必填 | 初始 `LLMConfig` 绑定使用的 Provider 模型名称。Native 进程内宿主还可以通过 `ModelSelector` 配置 `ModelProfile.id`；该注册表不通过 HTTP 请求传入。 |
| `adapter` | `string \| null` | `null` | 应用或 Provider adapter 选择器。 |
| `headers` | object \| null | `null` | 额外 Provider 请求头，按可能包含密钥处理。 |
| `providerOptions` | object \| null | `null` | Provider 扩展选项，例如 `stream`、`reasoningEffort`、`enableReasoning` 或 `deepseekSkipModelSelection`。 |
| `temperature` | number | `0.7` | 不能为负数。 |
| `maxTokens` | integer | `4096` | 正的输出 token 预算。 |
| `contextWindowSize` | integer \| null | `null` | 可选配置提示；解析后的 `ModelCapabilities` 必须提供正的上下文窗口。 |
| `topP` | number | `1.0` | 范围为 `(0, 1]`。 |
| `supportsToolCall` | boolean | `true` | 配置层面的 Tool Call 能力提示。 |
| `supportsReasoning` | boolean | `false` | 配置层面的 Reasoning 能力提示。 |

`providerOptions` 有意保持开放。Harness 负责校验公共能力要求，具体 Provider adapter
决定支持哪些扩展选项。

对于 DeepSeek ACP adapter，`deepseekSkipModelSelection: true` 会保留 DSH 广告的默认
route，不尝试选择 `[provider, LLMConfig.model]`。当 WebUI 把 AgentOS ModelKit model ID
交给 DeepSeek 引擎时会自动设置该选项；原生客户端只有在确实要使用 endpoint 默认 DSH
route 时才应设置它。

### `routingPolicy`（可选）

Native 宿主可以把请求与进程内的 `ModelSelector` 组合使用；模型注册表和 Provider
凭据不通过这个 HTTP 字段传入。配置 Selector 时，`routingPolicy` 支持以下可选字段：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `minQualityScore` | number | `[0, 1]` 的最低质量分。 |
| `maxRelativeCost` | number | 宿主定义的相对成本上限，不是真实货币价格。 |
| `maxExpectedLatencyMs` / `deadlineMs` | integer | 可选模型的有效延迟上限。 |
| `weights` | object | 非负的 `quality`、`latency`、`cost`、`reliability` 权重。 |
| `dataSensitivity` | string | `public`、`internal`、`confidential` 或 `restricted`。 |
| `allowExternalProcessing` | boolean | 是否允许使用标记为外部处理的画像。 |
| `requireNoTraining` / `requireTrustedProvider` | boolean | 要求宿主提供对应安全事实。 |
| `allowedProviders` / `allowedRegions` | string[] | 可选的 Provider/区域白名单。 |
| `onUncertainty` | string | 无法安全判断时使用 `allow`、`ask` 或 `deny`。 |
| `allowAutomaticFailover` | boolean | 是否启用安全的 Provider 故障切换。 |
| `askBeforeDegrading` | boolean | 切换到更弱 trade-off 前是否先暂停请示。 |
| `maxFailoverAttempts` | integer | 每个绑定允许的自动切换次数。 |

该字段可省略；省略时保持现有单模型兼容行为。Provider 额度/欠费/认证故障和不确定的
模型传输故障会暂停等待恢复；只有适配器确认安全的故障才允许自动切换画像。

Native `ModelProfile.relativeCost` 可以使用平坦的输入/输出倍率，也可以增加 `tiers` 和
`timeWindows`。选择时，先取第一个匹配 token 长度的分段，再用第一个匹配的时间窗口处理峰谷
时段倍率。这些都是宿主定义的相对单位，不是货币价格。缓存命中倍率元数据仅为兼容目录格式而
保留，不会参与估算，因为模型边界不能可靠地提供缓存命中 token 数量。

### `AgentMessage`

```json
{
  "role": "user",
  "content": "Describe this image",
  "contentParts": [
    {
      "type": "image",
      "source": {
        "kind": "url",
        "value": "https://example.test/image.png",
        "mimeType": "image/png"
      },
      "detail": "auto",
      "estimatedImageTokens": 256,
      "metadata": {}
    }
  ],
  "toolCallId": null,
  "metadata": {}
}
```

支持的 role 是 `system`、`user`、`assistant` 和 `tool`。Tool 消息必须包含对应的
`toolCallId`。Content part 支持 `text` 和 `image`；图片 source kind 支持 `url`、
`base64` 和 `asset`。

只有解析出的 `ModelCapabilities` 包含 `image` 输入模态时，Engine 才接受图片输入。内置
OpenAI-compatible adapter 会把 URL/base64 图片映射为 `image_url`；`asset` 引用必须由
宿主应用在调用 adapter 前解析。

Thread 的生命周期可能比接收图片的模型更长。当绑定模型不支持图片时，较早消息中的图片
在模型请求里会被替换为文本 `[Image omitted: the bound model does not accept image input]`，
因此切换到纯文本模型后对话仍可继续；已存储的 transcript 保留原图，供之后支持视觉的模型使用。
最新一条用户消息中的图片仍会以 `model_capability_violation` 被拒绝。

### `ToolPolicy`

```json
{
  "allowedToolIds": ["weather"],
  "deniedToolIds": [],
  "approvalMode": "onRisk",
  "requireApprovalForSideEffects": true
}
```

`allowedToolIds: null` 表示没有 allow-list 限制；空数组表示不允许任何工具。Deny 始终
优先。`approvalMode` 可以是：

| 模式 | 行为 |
| --- | --- |
| `ask` | 模型或 plan 发起的每次工具调用都要求审批。 |
| `onRisk` | `safe` 调用自动放行；`potentiallyUnsafe` 和 `dangerous` 调用要求审批。这是默认模式。 |
| `fullAccess` | 跳过交互式审批；allow/deny 列表仍然生效。 |

`requireApprovalForSideEffects` 是兼容旧版本的字段。如果没有 `approvalMode`，`true` 映射为
`onRisk`，`false` 映射为 `fullAccess`；两者同时存在时以 `approvalMode` 为准。

每个 Catalog 的 `ToolDefinition` 都带有 `riskLevel`：`safe`、`potentiallyUnsafe` 或
`dangerous`。OpenTool daemon 适配器可以使用旧的 `isSideEffect` 回调，也可以使用更精细的
`riskLevel` 回调；Server 不会猜测远程工具是否会改文件或访问网络。

### `SkillSelectionSpec` 和 `SkillPolicy`

Selection 表达 Turn 想要什么，Policy 表达当前部署允许什么。Skill 引用格式为：

```json
{"skillId":"research.web","version":null}
```

```json
{
  "required": [{"skillId":"research.web","version":null}],
  "preferred": [],
  "excludedSkillIds": [],
  "autoSelect": false,
  "maxActiveSkills": null,
  "maxInstructionTokens": null
}
```

```json
{
  "allowedTrustLevels": ["trusted", "verified"],
  "allowedSkillIds": null,
  "deniedSkillIds": [],
  "allowAutomaticSelection": false,
  "defaultMaxActiveSkills": 8,
  "defaultMaxInstructionTokens": 0
}
```

Skill 工具范围会与全局 ToolPolicy 和工具预算求交集。HTTP API 不提供单独读取 Skill 文件
内容的接口。

开放工具目录默认向模型提供两个 Harness 内置发现工具：
`harness_search_tools` 和 `harness_describe_tool`。模型可以先按能力搜索或查看允许工具的
schema；匹配工具会在下一轮请求中动态加入完整定义。发现结果仍受 ToolPolicy、Skill scope、
工具可用性、`maxExposedTools` 和 schema budget 约束，发现调用不会绕过审批或直接暴露 HTTP
工具执行接口。带显式 allow-list 的 Skill 保持封闭工具范围，不自动启用目录发现。

### `RunLimits`

所有 duration 都是毫秒整数。`maxContextTokens` 或 `maxToolSchemaTokens` 等 token 预算
字段为 `0` 时，表示该字段不额外施加预算；正数会由 Engine/Loop 执行。
`maxTotalInputTokens`、`maxTotalOutputTokens` 和 `maxTotalTokens` 是单个 Run
跨所有模型调用累计计算的上限。

`continuous` 默认为 `false`。启用后，`maxDurationMs`、`maxAgentTurns` 和
`maxToolCalls` 限制单个执行段；到达安全边界后，Harness 会持久化同一个 Run 并自动续跑。
整个 Run 仍受 `maxTotalDurationMs` 限制，默认 `7200000`（2 小时），计算段间等待时间；超时会返回
`run_total_timeout`。累计 token 上限会跨执行段继续累计。

Engine 在每次 Provider 调用前都会把 request 的输出上限收紧到剩余额度。
`maxTotalInputTokens` 只有在进程内组合时提供 `ModelInputTokenEstimator` 才能做请求前输入准入；否则
输入 usage 会在响应后校验。`HarnessReliabilityProfile.strictCost` 或 `.strict` 在配置硬输入/总量上限时要求 estimator，缺失会在
Provider 调用前返回 `reliability_configuration_invalid`；兼容 profile 仍允许响应后校验。Provider
返回的已知 usage 必须非负，且同时提供三项时必须满足 `totalTokens = inputTokens + outputTokens`。严格成本模式下，
如果缺少硬预算所需字段，会返回 `model_usage_incomplete`，不会把未知值当成 0。额度拒绝和
usage 异常会以结构化 Run error 返回。

在命令的 `limits` 中按需配置以下正整数毫秒字段。省略 `modelTimeoutMs` 时，流式请求采用流式策略，
非流式请求默认 5 分钟。显式传入的值和旧检查点中保存的值仍是单次硬期限。例如
`{"limits":{"modelTimeoutMs":480000}}` 将单次调用限制在 8 分钟内。
流式上限、显式期限和剩余运行预算以最早到期者为准。仅非空白的推理、正文或工具参数增量刷新空闲计时。
`model_timeout` 的 `details.timeoutReason` 区分 `first_progress`、`stream_idle` 和 `model_deadline`。
运行预算用尽标记为 `run_budget`。

开启推理的流式请求默认等待首个有效增量 300 秒，其他流式请求默认等待 120 秒。
按实际请求的 `enableThinking` 或 `enableReasoning` 判断，显式 `reasoningEffort` 优先
（`none`、`off`、`disabled` 表示关闭），也支持下划线写法。仅声明模型支持推理不会延长等待时间。
显式配置（包括 120000）优先于上述默认值，写入检查点后仍会保留。在新建 `submit_turn` 时可设置
`{"limits":{"modelFirstProgressTimeoutMs":180000}}`。等待时间包含本地排队和发出请求的时间。
心跳、响应头和空增量不会延长期限。收到首个有效增量后启用空闲超时。
流式上限、单次硬期限和剩余运行预算继续生效。恢复和追加指令沿用当前运行的限制。

追加指令后 `requestIndex` 可能相同，按 `model.request_timing` 的 `attemptId` 区分调用。
`providerAttempts` 按顺序列出各次提供方尝试。除排队耗时 `queueMs` 外，时间均为从本次调用开始计算的毫秒数。
`sendMs` 表示交给 HTTP 客户端，`responseHeadersMs` 表示收到响应头，
`firstByteMs` 表示 SSE 解析前收到首批非空响应体字节。
`firstProgressMs` 和原有的 `timeToFirstChunkMs` 只统计有效内容。
`cancelRequestedMs`、`timeoutMs` 和 `clientClosedMs` 记录本地取消请求、超时和自有客户端关闭时间。
客户端关闭不能证明上游已停止执行。缺失的阶段表示没有观测到。

`deltaForwardCount` 统计转发的 agent.chunk 增量（含空增量），`streamChunkCount` 只统计有效进度。
持久化记录数需单独统计。`deltaForwardMs` 是等待本地处理增量的累计时间，包括跟踪、持久化和发布。
超时时尚在等待的部分也会计入，重叠的等待只计一次。它占 `durationMs` 的比例高时，应排查本地积压。
其余时间还需结合提供方各阶段耗时判断。

| 字段 | 默认值 |
| --- | ---: |
| `maxDurationMs` | `1800000` |
| `maxTotalDurationMs` | `7200000` |
| `continuous` | `false` |
| `modelTimeoutMs` | — |
| `modelFirstProgressTimeoutMs` | `120000` / `300000` (开启推理时) |
| `modelIdleTimeoutMs` | `90000` |
| `modelStreamMaxDurationMs` | `900000` |
| `toolTimeoutMs` | `300000` |
| `maxAgentTurns` | `50` |
| `maxToolCalls` | `100` |
| `maxContextTokens` | `0` |
| `maxOutputTokens` | `4096` |
| `maxToolSchemaTokens` | `8192` |
| `maxToolResultTokens` | `16384` |
| `maxExposedTools` | `64` |
| `maxParallelism` | `1` |
| `maxPlanRevisions` | `3` |
| `maxTotalInputTokens` | `0` |
| `maxTotalOutputTokens` | `0` |
| `maxTotalTokens` | `0` |

### `HarnessPlan`

可选 plan 是一个依赖 DAG：

```json
{
  "planId": "plan-1",
  "version": 1,
  "steps": [
    {
      "stepId": "lookup",
      "title": "Look up the value",
      "kind": "tool",
      "dependsOn": [],
      "input": null,
      "toolId": "weather",
      "functionName": "get_weather",
      "arguments": {"city":"Shanghai"},
      "argumentBindings": {},
      "inputBinding": null,
      "maxAttempts": 2,
      "continueOnFailure": false,
      "metadata": {},
      "outputContract": {
        "source": "data",
        "schema": {
          "type": "object",
          "required": ["id"],
          "properties": {"id": {"type": "string"}}
        }
      }
    }
  ]
}
```

`kind` 可以是 `agent`、`tool`、`approval`、`verification`、`parallel`、`retry` 或
`humanInput`。

`argumentBindings` 和 `inputBinding` 用于引用已完成依赖步骤的结构化结果，例如
`$steps.lookup.data.city`、`$steps.lookup.output` 或 `$steps.lookup.status`。引用必须指向
显式列出的 `dependsOn` 步骤；缺失或 null 的值会 fail-closed。
`outputContract` 可选，`source` 可以是 `data` 或 `output`；schema 支持常用的 JSON 类型、必填属性、属性/数组项、enum、长度和数值边界校验。已完成 Step 不满足契约时会返回 `plan_step_output_invalid`。

## `POST /v1/threads/{threadId}/commands`

提交工作命令或控制命令。控制命令的调度优先级高于工作命令。

### 通用命令字段

每个命令都包含：

```json
{
  "type": "<command type>",
  "commandId": "command-1",
  "threadId": "research-thread",
  "actorId": "alice"
}
```

Server 会使用 path 中的 `threadId`。`commandId` 在客户端重试时应保持稳定。

### `submit_turn`

排队一个新的用户 Turn。省略可覆盖字段时，通常会继承适用的 Thread 配置或策略。
`decisionModelConfigOverride` 是 Turn 级配置；为 null 或省略时不选择决策模型。

```json
{
  "type": "submit_turn",
  "commandId": "command-1",
  "threadId": "research-thread",
  "input": "Continue with the next source",
  "llmConfigOverride": null,
  "decisionModelConfigOverride": null,
  "messages": [],
  "state": {},
  "toolPolicy": null,
  "skillSelection": null,
  "skillPolicy": null,
  "limits": null,
  "plan": null,
  "turnId": null,
  "runId": null,
  "parentTurnId": null
}
```

`llmConfigOverride` 可以在 Turn 开始前替换推理模型配置。`decisionModelConfigOverride` 用于
选择可选的 ModelKit 决策模型，供复杂度判断以及按需的候选工具排序使用；对象格式为
`{"modelId":"...","toolSelectionEnabled":true}`；省略 `toolSelectionEnabled` 时默认为 true。
工具较少或普通检索已能覆盖候选时会跳过排序；
模型未选择、不可用、超时或返回无效结果时回退到启发式判断和索引式工具检索。System One
只选择工具，不构造参数或执行调用；完整工具 schema 和参数生成仍由推理模型负责。历史配置中的
`directCallConfidence` 会被忽略。`turnId` 和 `runId` 通常由 Engine 分配；除非正在协调恢复的命令，
否则应保持为 null。

### `stop_turn`

```json
{
  "type": "stop_turn",
  "commandId": "command-stop-1",
  "threadId": "research-thread",
  "targetTurnId": "turn-1"
}
```

取消是协作式的。Provider 或 ToolRuntime 可能提供更强的底层取消能力，但 HTTP 边界无法
撤销已经完成的副作用。

### `pause_run` 和 `resume_run`

```json
{
  "type": "pause_run",
  "commandId": "command-pause-1",
  "threadId": "research-thread",
  "targetRunId": "run-1"
}
```

```json
{
  "type": "resume_run",
  "commandId": "command-resume-1",
  "threadId": "research-thread",
  "targetRunId": "run-1"
}
```

### `edit_and_resend`

使目标 Turn 变为 superseded，并排队替代输入：

```json
{
  "type": "edit_and_resend",
  "commandId": "command-edit-1",
  "threadId": "research-thread",
  "targetTurnId": "turn-1",
  "newInput": "Use only the first-party source and try again",
  "llmConfigOverride": null,
  "decisionModelConfigOverride": null,
  "toolPolicy": null,
  "skillSelection": null,
  "skillPolicy": null
}
```

`decisionModelConfigOverride` 的格式与 `submit_turn` 相同。为 null 时，替代 Turn 不选择决策模型。

### `update_default_llm_config`

更新 future 或尚未启动 Turn 使用的配置：

```json
{
  "type": "update_default_llm_config",
  "commandId": "command-config-1",
  "threadId": "research-thread",
  "llmConfig": {
    "provider": "openai-compatible",
    "baseUrl": "http://127.0.0.1:1234",
    "model": "qwen3.5-4b",
    "maxTokens": 4096,
    "contextWindowSize": 4096,
    "supportsToolCall": true,
    "supportsReasoning": false
  },
  "scope": "pendingTurns",
  "targetTurnId": null
}
```

`scope` 可以是 `futureTurns`、`pendingTurns` 或 `specificTurn`。最后一种需要提供
`targetTurnId`。已经运行的 Run 保持其启动时绑定的配置。

### `update_default_tool_policy`

修改 future 或已排队 Turn 的默认授权模式：

```json
{
  "type": "update_default_tool_policy",
  "commandId": "command-policy-1",
  "threadId": "research-thread",
  "actorId": "reviewer-1",
  "toolPolicy": {
    "allowedToolIds": null,
    "deniedToolIds": [],
    "approvalMode": "fullAccess",
    "requireApprovalForSideEffects": false
  },
  "scope": "pendingTurns",
  "targetTurnId": null
}
```

`scope` 可以是 `futureTurns`、`pendingTurns` 或 `specificTurn`。运行中的 Turn 保留开始时
绑定的策略快照。`submit_turn.toolPolicy` 显式提供的策略优先于默认策略。

### `rebind_paused_run`

在暂停 Run 恢复前替换其模型配置：

```json
{
  "type": "rebind_paused_run",
  "commandId": "command-rebind-1",
  "threadId": "research-thread",
  "targetRunId": "run-1",
  "llmConfig": {
    "provider": "openai-compatible",
    "baseUrl": "http://127.0.0.1:1234",
    "model": "qwen3.5-4b",
    "maxTokens": 2048,
    "contextWindowSize": 4096,
    "supportsToolCall": true,
    "supportsReasoning": false
  }
}
```

新配置可以改变模型、endpoint、上下文窗口、输出预算和 Provider 选项。Run 仍需要显式
发送 `resume_run`。

### `resolve_approval`

处理等待中的工具审批：

```json
{
  "type": "resolve_approval",
  "commandId": "command-approval-1",
  "threadId": "research-thread",
  "targetRunId": "run-1",
  "callId": "call-1",
  "actorId": "reviewer-1",
  "approved": true,
  "reason": "Approved by the requesting user"
}
```

### `resolve_human_input`

处理等待中的人工输入 step。`bindingHash` 应复制 `human_input.required` 事件中的值；如果
Engine 开启了严格绑定校验，缺失或不匹配会被拒绝。

```json
{
  "type": "resolve_human_input",
  "commandId": "command-human-input-1",
  "threadId": "research-thread",
  "targetRunId": "run-1",
  "stepId": "ask-name",
  "actorId": "alice",
  "value": "Ada",
  "bindingHash": "<hash>"
}
```

人工输入请求会带 expiry；Run 可以先 `pause_run`，再提交答案，最后 `resume_run`。

### 命令响应

非 rejected receipt 返回状态码 `202 Accepted`：

```json
{
  "commandId": "command-1",
  "status": "queued",
  "threadId": "research-thread",
  "turnId": "turn-1",
  "runId": "run-1",
  "reason": null
}
```

`status` 可以是 `accepted`、`queued`、`rejected` 或 `duplicate`。被拒绝的命令返回 HTTP
`400`，body 仍是同样的 receipt 结构并且 `status: "rejected"`，不是普通 HTTP error object。

## `GET /v1/threads/{threadId}/events`

订阅 Thread 的 Harness 事件流。

### Query 参数

| 名称 | 必填 | 说明 |
| --- | --- | --- |
| `afterSequence` | 否 | 非负整数，默认 `0`；只发送 sequence 大于该值的事件。 |
| `runId` | 否 | 只发送一个 Run 的事件；当初始排队事件的 `data.runId` 匹配时也会保留它。 |

示例：

```bash
curl -N \
  -H 'Accept: text/event-stream' \
  -H 'Authorization: Bearer <token>' \
  'http://127.0.0.1:8080/v1/threads/research-thread/events?afterSequence=0&runId=run-1'
```

### 响应和帧格式

响应头为：

```http
HTTP/1.1 200 OK
Content-Type: text/event-stream; charset=utf-8
Cache-Control: no-cache
Connection: keep-alive
```

流以注释开头，之后是标准 SSE record：

```text
: harness-events

id: 12
event: run.completed
data: {"eventId":"research-thread:event:12","threadId":"research-thread","turnId":"turn-1","runId":"run-1","stepId":null,"callId":null,"sequence":12,"timestamp":"2026-09-03T03:00:29.007743Z","type":"run.completed","lifecycle":"completed","data":{"output":"done","toolCallCount":0}}

```

`id` 等于 Thread 内的 `sequence`，`event` 等于事件的 `type`。`data:` 后面的 JSON 是
`HarnessEventDto`：

```json
{
  "eventId": "research-thread:event:12",
  "threadId": "research-thread",
  "turnId": "turn-1",
  "runId": "run-1",
  "stepId": null,
  "callId": null,
  "sequence": 12,
  "timestamp": "2026-09-03T03:00:29.007743Z",
  "type": "run.completed",
  "lifecycle": "completed",
  "data": {"output": "done", "toolCallCount": 0}
}
```

`data` 是事件专属内容，外层 envelope 稳定，客户端应使用它做关联和重连。Harness 内部
事件使用 `payload`；对外投影有意改名为 `data`。

## 用户授权和审计

SSE 流是面向用户的审批通知通道。`approval.required` 事件包含 `toolId`、`functionName`、
`functionCall`、`riskLevel` 和 `approvalMode`。用户或授权 reviewer 发送
`resolve_approval` 后，工具才会被调用；可以用 `approved: false` 拒绝。

审计是 Server 侧独立的 hook，不是公共读取接口。给 Engine（需要时也给 HTTP Server）配置
`HarnessAuditSink`，即可接收结构化记录。常见 `action` 包括：

| Action | 含义 |
| --- | --- |
| `command.submitted` | Harness 收到一个命令。 |
| `tool.authorization.requested` | 工具调用正在等待审批。 |
| `approval.decision.submitted` | 某个 actor 提交了同意/拒绝。 |
| `tool.authorization.resolved` | 授权 gate 得到放行/拒绝结果。 |
| `tool.execution.started` / `completed` / `failed` | 工具执行生命周期。 |

记录适用时包含 `actorId`、`decision`、`approvalMode` 和 `riskLevel`。多用户 HTTP Server 应配置
`actorIdResolver`，从已认证请求解析 `actorId`；它会覆盖 body 中的身份字段。审计保留、脱敏和
访问控制由应用负责。

### 事件类型

当前 projector 保留以下事件类型：

| 命名空间 | 类型 |
| --- | --- |
| `command.*` | `command.queued`、`command.accepted`、`command.rejected`、`command.dead_lettered`、`command.replayed` |
| `run.*` | `run.started`、`run.admission_waiting`、`run.admission_acquired`、`run.contract_drift_detected`、`run.complexity_classified`、`run.ownership_acquired`、`run.ownership_lost`、`run.paused`、`run.resumed`、`run.cancelled`、`run.completed`、`run.failed`、`run.model_rebound` |
| `plan.*` | `plan.started`、`plan.updated`、`plan.completed`、`plan.revised`、`plan.critique_started`、`plan.critiqued`、`plan.replanning` |
| `turn.*` | `turn.started`、`turn.paused`、`turn.resumed`、`turn.cancelled`、`turn.superseded`、`turn.forked`、`turn.drafted`、`turn.promoted`、`turn.discarded`、`turn.reordered` |
| `step.*` | `step.started`、`step.attempt`、`step.completed`、`step.failed` |
| `agent.*` | `agent.message`、`agent.chunk`、`agent.function_call`、`agent.done`、`agent.error` |
| `tool.*` | `tool.started`、`tool.data`、`tool.completed`、`tool.failed`、`tool.cancelled`、`tool.receipt_reconciliation_required`、`tool.receipt_reconciled` |
| `model.*` | `model.retry`、`model.failure`、`model.failover`、`model.action_required`、`model.selected`、`model.receipt_reconciliation_required`、`model.receipt_reconciled` |
| `context.*` | `context.selected`、`context.compacted`、`context.externalized`、`context.retrieved`、`context.budget_exceeded` |
| `skill.*` | `skill.resolution_started`、`skill.selected`、`skill.loaded`、`skill.activated`、`skill.resolution_failed` |
| `approval.*` | `approval.required`、`approval.resolved` |
| `human_input.*` | `human_input.required`、`human_input.resolved` |
| `config.*` | `config.updated`、`config.resolved`、`config.bound` |
| `tool_policy.*` | `tool_policy.updated` |

`lifecycle` 可以是 `started`、`delta`、`completed`、`failed` 或 `info`。模型 token 增量
使用 `agent.chunk` 且 `lifecycle: "delta"`；它仍然存在于 SSE 协议中，但 Client 的过程
日志投影默认抑制它。

### SSE 事件到 Run Timeline 的投影

WebUI 会增量消费同一套 envelope，并投影为结构化的 `Run -> RunItem[]` 状态模型，不把
reasoning、工具调用和结果拼成 Markdown。每个 `RunItem` 都有自己的 `type`、`status`、
`startedAt`、`finishedAt`、`collapsed`、`manuallyControlled` 和内容字段；工具 item 还会
保留 `callId`、函数名、arguments 和 result 值。

| SSE 事件 | Timeline 投影 |
| --- | --- |
| `agent.chunk` 的 reasoning/thought 增量 | 追加到当前 reasoning item 并按顺序显示正文；Run 完成后折叠整段历史，重新展开仍保留完整推理内容。 |
| `agent.function_call` 或 `tool.started` | 插入或更新 running 的 `toolCall` item，记录 call ID、函数名和 arguments。 |
| `tool.data` | 为过程输出追加 running 的 `toolResult` 子 item。 |
| `tool.completed` | 将工具调用和结果标记为成功，记录 `finishedAt`，并附加最终结果。 |
| `tool.failed` / `tool.cancelled` | 将调用和结果标记为 error/cancelled，并保留诊断文本。 |
| `agent.message` / `agent.done` | 更新最终 assistant answer；新的工具调用开始时，之前的流式 assistant 片段会保留为独立 item。 |
| `run.completed` / `run.failed` / `run.cancelled` | 停止 Run 计时，结算未完成 item，并允许整个历史折叠成耗时/工具数摘要。 |

UI 在提交时启动 Run 计时，根据各自时间戳计算工具耗时；用户接近底部时跟随 SSE，向上
滚动会停止强制跟随，回到底部后恢复。手动展开的 item 或 timeline 会在后续 delta 到达时
保持展开。

### 重连算法

客户端保存已经成功处理的最大 `sequence`。连接断开后，使用该值重新请求：

```text
lastSequence = 0
直到收到终态 Run 事件：
  连接 /events?afterSequence=lastSequence&runId=run-1
  对每条 event：
    处理 event
    lastSequence = max(lastSequence, event.sequence)
```

当前 EventBus 会先挂接 live subscription，再读取历史，因此回放和实时事件的边界不会丢失。
如果启用了有界历史且 `afterSequence` 早于保留窗口，流会以 `EventReplayGap` 报错；如果
订阅者的有界实时缓冲耗尽，会以 `EventStreamOverflow` 报错。客户端应从可靠 cursor 重新
连接或明确提示 gap，不应静默推进 cursor。

## `GET /v1/runs/{runId}/result`

返回 HTTP Server 当前知道的 Run 结果：

```http
GET /v1/runs/run-1/result HTTP/1.1
Authorization: Bearer <token>
```

```json
{
  "runId": "run-1",
  "status": "completed",
  "output": "done",
  "steps": [
    {
      "stepId": "lookup",
      "status": "completed",
      "output": "42",
      "error": null
    }
  ],
  "toolCalls": [
    {
      "callId": "call-1",
      "toolId": "calculator",
      "functionName": "add",
      "status": "completed",
      "startedAt": "2026-09-03T03:00:20.000Z",
      "completedAt": "2026-09-03T03:00:20.100Z",
      "error": null
    }
  ],
  "artifacts": [],
  "skillActivation": null,
  "modelCapabilities": null,
  "modelSelections": {},
  "summary": {
    "status": "completed",
    "modelCalls": 1,
    "toolCalls": 0,
    "completedStepCount": 0,
    "admissionWaitDurationMs": 0
  },
  "error": null
}
```

### Result status

`created`、`preparing`、`waitingForAdmission`、`running`、`waitingForTool`、`waitingForApproval`、`pausing`、
`paused`、`cancelling`、`completed`、`failed` 和 `cancelled`。

如果有 `error`，结构如下：

```json
{
  "code": "context_budget_exceeded",
  "message": "The model context budget was exceeded",
  "source": "context",
  "retryable": false,
  "details": {}
}
```

当 HTTP Server 和其 Engine 都不知道该 Run 时，result 接口返回 `404`。Server 会优先等待
本次进程接受的 Run；如果 result registry 中没有该 Run，但 Engine 实现了
`HarnessResultReader`（例如恢复后的 `InMemoryHarnessEngine`），则会读取 Engine 当前的
结果/快照。因此恢复后的 Run 不要求依赖原始进程内 handle。实现
`HarnessRunSummaryReader` 的 Engine 可以在不加载完整结果或事件历史的情况下返回同一份紧凑摘要；
实现 `HarnessReplayBundleReader` 的 Engine 可以导出已完成 receipt 和 Run 事件片段，供确定性回放。

## `GET /v1/ops/snapshot`

当配置的 Engine 实现 `HarnessOperationalReader` 时，返回不包含 prompt、凭据或工具参数的运维快照，
包括生命周期状态、Run/队列计数、等待中的审批/admission/人工输入，以及未核对 receipt 计数。

```http
GET /v1/ops/snapshot HTTP/1.1
Authorization: Bearer <token>
```

```json
{
  "schemaVersion": 1,
  "capturedAt": "2026-09-07T00:00:00.000Z",
  "lifecycle": "running",
  "threadCount": 1,
  "activeRunCount": 0,
  "pausedRunCount": 0,
  "waitingForAdmissionCount": 0,
  "waitingForApprovalCount": 0,
  "waitingForHumanInputCount": 0,
  "pendingCommandCount": 0,
  "unresolvedToolReceiptCount": 0,
  "unresolvedModelReceiptCount": 0,
  "threads": []
}
```

如果 Engine 没有实现该 reader，接口返回 `501` 和
`operational_snapshot_unavailable`。

## 错误和状态码

请求无法接受时，错误响应使用以下 envelope：

```json
{
  "error": {
    "code": "invalid_request",
    "message": "Request body is too large"
  }
}
```

| 状态码 | 含义 |
| ---: | --- |
| `200` | health、result 或成功的 JSON 响应。 |
| `202` | Run 已接受，或命令已 accepted/queued/duplicate。 |
| `400` | JSON 格式错误、参数错误、未知命令类型或 rejected command receipt。 |
| `401` | Bearer/API key 鉴权不匹配。 |
| `404` | 未知路由或未知 Run。 |
| `500` | 未处理的 Server/Engine 错误。 |
| `501` | 配置的 Engine 没有实现请求的可选 reader。 |

Client 会把非成功 error envelope 转换成 `HarnessClientException`，其中包含 `statusCode`、
`code`、`message` 和 `details`。Rejected command 是特殊情况：HTTP 状态为 `400`，但因为
body 同时包含 `commandId` 和 `status`，会被解析为 `CommandReceipt`。

## Dart Client 对应关系

`agentos_harness_client.dart` 与 HTTP API 的对应关系如下：

| Dart 方法 | HTTP 操作 |
| --- | --- |
| `HarnessClient.health()` | `GET /healthz` |
| `HarnessClient.startRun(...)` | `POST /v1/threads/{threadId}/runs` |
| `HarnessClient.submitCommand(...)` | `POST /v1/threads/{threadId}/commands` |
| `HarnessClient.events(...)` | `GET /v1/threads/{threadId}/events` |
| `HarnessClient.processLogs(...)` | `events(...)` 上的客户端投影，不是新接口。 |
| `HarnessClient.getResult(...)` | `GET /v1/runs/{runId}/result` |
| `HarnessClient.getOperationalSnapshot()` | `GET /v1/ops/snapshot` |
| `HarnessClient.listThreads()` | `GET /v1/threads` |
| `HarnessClient.readThread(...)` | `GET /v1/threads/{threadId}` |
| `HarnessClient.forkThread(...)` | `POST /v1/threads` |
| `HarnessClient.renameThread(...)` | `PATCH /v1/threads/{threadId}` |
| `HarnessClient.deleteThread(...)` | `DELETE /v1/threads/{threadId}` |
| `HarnessClient.decideSteering(...)` | `POST /v1/threads/{threadId}/decisions/steering` |

`watchRun` 将当前 result 快照与 SSE 活动事件合并，断线后携带最后 sequence 有界重连，并重新读取权威 result；暂停或终态后结束。它不根据事件推断丢失的历史。`maxReconnects`、`reconnectDelay`、`idleTimeout` 控制观察连接，`requestTimeout` 限制普通 HTTP 请求。`HarnessRemoteThread` 保留 title/revision 和远端脱敏的 workspace 引用；只有完整路径存在时才提供 `workspaceContext`。`decideSteering` 仅查询建议，不提交 steer 命令。

示例：

```dart
final client = HarnessClient(
  baseUrl: Uri.parse('http://127.0.0.1:8080'),
  bearerToken: 'server-token',
);

final accepted = await client.startRun(
  threadId: 'research-thread',
  request: HarnessRequest(
    requestId: 'request-1',
    goal: 'Complete the task',
    llmConfig: LLMConfig(
      baseUrl: 'http://127.0.0.1:1234',
      model: 'qwen3.5-4b',
    ),
  ),
);

await for (final event in client.events(
  'research-thread',
  runId: accepted.runId,
)) {
  print('${event.sequence}: ${event.type}');
  if (event.type == 'run.completed' ||
      event.type == 'run.failed' ||
      event.type == 'run.cancelled') {
    break;
  }
}

final result = await client.getResult(accepted.runId);
await client.close();
```

## 限制和部署说明

- 默认请求 body 限制为 4 MiB（`HarnessHttpServer.maxBodyBytes`）。超大或格式错误的 body
  返回 HTTP `400`。
- Server 不直接暴露模型 endpoint 或 OpenTool daemon，只执行宿主应用组合进 Engine 的 adapter。
- Run 在模型执行完成前就会被接受，因此不能把 `202` 当成最终结果。
- 默认 `InMemoryHarnessEngine`、事件总线和 HTTP result map 都是进程内的。重启和多进程运行
  需要组合 `HarnessPersistence`/`PersistentEventBus` 以及合适的部署策略。
- Core 不计算价格。租户记账、配额或 Provider 成本计算应在 Server 侧使用 `HarnessUsageHook`。
- 如果 `LLMConfig` 包含 API key 或敏感 headers，可信 checkpoint 可能序列化它们。建议使用
  Server 侧 secret resolver、HTTPS、Gateway 鉴权和脱敏日志。


## `POST /v1/threads/{threadId}/decisions/steering`

需要常规鉴权和当前应用对 Thread 的访问权。Engine 实现 `SteeringDecisionProvider` 时可用；
未实现时返回 `501`。请求只接受目标和新指令，不使用客户端声明的模型、权限或对话历史：

```json
{"runId":"run-1","newMessage":"只检查，不修改文件"}
```

可附 `contextRevision` 要求匹配已有建议的上下文。服务器从活动 Run 解析所选决策模型、
当前指令和有界观察；只有可自动 Steer 的运行状态才咨询模型。响应示例：

```json
{"decision":"steer","reason":"explicit_current_task_change","durationMs":120,"modelId":"decision-model","confidence":0.95,"record":{"decisionId":"decision-1","purpose":"steering","policyVersion":"steering-v2","modelId":"decision-model","threadId":"thread-1","runId":"run-1","contextRevision":"revision-hash","contextHash":"input-hash","outcome":"steer","inputTokens":200,"outputTokens":10,"latencyMs":120,"createdAt":"2026-11-13T00:00:00.000Z","details":{}}}
```

无模型、超时、预算不足、结果无效或目标已经改变时返回 `decision: queue` 及具体 reason。
此接口不执行 Steer。客户端决定采用建议后，使用现有 `submit_turn` 命令、`queueMode: steer`、
`runId`，并传 `state: {automaticSteering: true, dispatchDecision: {decisionId, contextRevision}}`。
缺失或过时的 revision 会拒绝自动提交；手动 Steer 不需要该标记。
远程命令只保留这两个建议关联字段，客户端不能借此改变权限、模型或执行范围。

`decision.recorded` 事件包含 `DecisionRecord` 的字段，适用于 steering、authorization、
toolRanking、skillRouting、progress 和宿主使用的 complexity 适配器。
`outcome` 是对应 purpose 的模型/策略结论；执行是否获准仍由 Engine 的最终授权规则决定。
预算拒绝和取消等 fallback 保留原因；未知 token 用量为 null，不伪装成零成本。

## 验收、审批复用与工具进度

`HarnessResult` 增加可选 `verification`，`run.verification` 事件先以 `started` 和
`{phase: "checking"}` 表示检查中，再返回下列结果。验收通过后仍以 `run.completed` 作为最终完成信号；
`agent.done` 的 `verificationPending: true` 表示还有验收，不能据此关闭 Run。

```json
{"status":"pass","summary":"产物已确认","checks":[{"id":"saved","description":"产物已写入","status":"pass","evidenceRefs":["tool:call-1"],"detail":"工具报告成功保存"}]}
```

每个 check 的状态为 `pass|fail|unknown`；通过必须有证据引用，整体状态由全部检查推导。
模型验收引用必须来自本 Run 的 `tool:<callId>`、`artifact:<id>` 或 `step:<stepId>`；
可信宿主 validator 可提供自己的检查引用。自动完成验收无法通过时 Run 暂停，错误码为
`verification_fail` 或 `verification_unknown`，可通过正常恢复/steer 继续处理。
独立 Web AgentOS 默认关闭自动验收。Desktop 拉起的 AgentOS 后端在未设置环境变量时，
根据用户目标中的中英文操作与交付要求选择验收，即使模型没有调用工具，也可触发一次只读模型检查。
验收基于本次运行的记录。新交付需要成功的操作回执，已有成果需要能证实当前状态的观察。
仅需答复或已明确报告阻碍时，`run.verification` 可返回 `phase=not_applicable`，不记录验收通过。
设置 `HARNESS_COMPLETION_VERIFICATION_ENABLED=true` 可切换到每次工具运行后验收，
设置为 `false` 可关闭自动检查。显式验收步骤和可信宿主 validator 不受影响。
没有验收结果的 completed 仅表示执行结束，不表示回答中的事实已通过独立验证。
模型验收默认请求 JSON 对象输出；若所选模型配置声明不支持结构化输出，则仅使用文本指令。
发生 steer 后，以最新指令作为验收目标，同时保留原始请求和最近的修正作为上下文。
模型验收最多等待 60 秒；如果配置的模型超时时间更短，则使用该时间。超时后结果为 unknown，
Run 暂停并等待明确操作。

`approval.required` 可包含 `operationPreview`（`summary`、`affectedResources`、可选
`change`、`reversible`、`diff`）以及 `authorizationScopeHash`。
`resolve_approval` 可附 `rememberForThread: true`，必须同时提供匹配当前请求的 `bindingHash`，
且只对批准有效。已记住的批准限同一 actor 和精确操作，1 小时失效。
`revoke_authorization_grants` 接受通常的 `commandId`、`threadId`、`actorId` 和 `expectedRevision`，
可附 `grantId` 撤销指定批准，省略时撤销该会话全部记住的批准；后续工具派发重新核对授权版本。

`tool.data` 可带 `progress: {message, completed, total, event, data}`，所有字段可选，
计数来自工具提供者。Kit 的 `ToolExecutionContext.reportProgress` 将进度送入同一事件流；
协作取消和 deadline 通过 context 交给 provider。终止后的迟到进度被忽略。

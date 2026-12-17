# Harness HTTP API

Version: `v1` · Transport: JSON over HTTP and SSE

[中文 API 文档](API-zh_CN.md) · [README](README.md)

This document describes the HTTP surface implemented by
`HarnessHttpServer` in this repository. The server is a thin `dart:io` edge;
the Harness Engine remains the source of truth for commands, state, events,
and results.

## Base URL and authentication

The example server listens on `http://127.0.0.1:8080` by default. The
application can choose another host and port when constructing
`HarnessHttpServer`.

`GET /healthz` is always unauthenticated. If the server was constructed with a
non-empty `bearerToken`, every other endpoint accepts either of these headers:

```http
Authorization: Bearer <token>
```

or

```http
X-API-Key: <token>
```

The current edge does not implement TLS termination, CORS, rate limiting, or
token refresh. Put it behind the deployment's reverse proxy or gateway for
production exposure.

## Conventions

- All request and response bodies are UTF-8 JSON objects unless stated
  otherwise.
- Use `Content-Type: application/json` for POST requests.
- IDs in URL path segments must be URI encoded. The Client library does this
  automatically.
- `timestamp` values are UTC ISO-8601 strings.
- `sequence` is monotonically increasing within a Thread. A client resumes an
  event stream by passing the last received sequence as `afterSequence`; events
  with `sequence <= afterSequence` are not replayed.
- `commandId` is the idempotency key for a command. Re-submitting the same
  command can return a `duplicate` receipt.
- `actorId` is optional application identity metadata. For a hosted server,
  prefer configuring `HarnessHttpServer.actorIdResolver` so the identity is
  derived from authentication rather than trusted from the request body.
- A `threadId` in the URL is authoritative. For a start request, the server
  adds/replaces the body `threadId` with the path value.
- The HTTP API exposes tools indirectly through the Engine. There is no public
  HTTP endpoint for arbitrary tool execution; tools are configured server-side
  through `ToolCatalog` and `ToolRuntime`.

## Endpoint summary

| Method | Path | Auth | Purpose |
| --- | --- | --- | --- |
| `GET` | `/healthz` | No | Liveness check. |
| `GET` | `/admin/api/harness/settings` | Yes when configured | Read the machine-wide Harness settings managed by the Harness app. |
| `PUT` | `/admin/api/harness/settings` | Yes when configured | Update machine-wide Harness settings for all clients. |
| `GET` | `/v1/runtime/harness-engine` | Yes when configured | Read the active Web Host engine and available engine IDs. |
| `POST` | `/v1/runtime/harness-engine` | Yes when configured | Blue/green switch the Web Host engine. |
| `GET` | `/v1/threads` | Yes when configured | List durable Thread snapshots for a reconnecting UI. |
| `GET` | `/v1/workspaces` | Yes when configured | List registered workspaces; remote clients receive IDs and names without paths. |
| `POST` | `/v1/workspaces` | Yes when configured | Register a local directory as a workspace. |
| `PATCH` | `/v1/workspaces/{workspaceId}` | Yes when configured | Rename or archive/restore a workspace. |
| `POST` | `/v1/workspaces/{workspaceId}/relink` | Yes when configured | Update the local directory for a workspace. |
| `POST` | `/v1/workspaces/{workspaceId}/validate` | Yes when configured | Check the registered directory and its instructions. |
| `GET` | `/v1/threads/{threadId}` | Yes when configured | Read one canonical Thread transcript and run metadata. |
| `PATCH` | `/v1/threads/{threadId}` | Yes when configured | Set a user-facing thread title when the host provides thread metadata storage. |
| `DELETE` | `/v1/threads/{threadId}` | Yes when configured | Delete a thread and its stored run data when the host provides thread management and metadata storage. |
| `POST` | `/v1/threads/{threadId}/runs` | Yes when configured | Accept a new Run. |
| `POST` | `/v1/threads/{threadId}/commands` | Yes when configured | Submit work or control command. |
| `GET` | `/v1/threads/{threadId}/events` | Yes when configured | Subscribe/reconnect to SSE events. |
| `GET` | `/v1/runs/{runId}/result` | Yes when configured | Read the current or terminal Run result. |
| `GET` | `/v1/ops/snapshot` | Yes when configured | Read a non-secret Engine operational snapshot. |

## Harness app settings

The official Harness server can be constructed with a `HarnessToolSettingsStore`
and an `adminApiAuthorizer` bound to the trusted Harness app identity. The admin
endpoint persists the disabled ToolKit IDs used by the shared runtime:

```http
GET /admin/api/harness/settings
```

```json
{"disabledToolIds":["opentool-server-pty"]}
```

Replace the list with `PUT /admin/api/harness/settings` using the same JSON shape.
Both operations require the server's normal authentication and the configured
Harness app authorization, so other HarnessKit clients can use the shared
runtime without being granted settings access.
Tools absent from the list are enabled by default, including newly discovered
tools. The server unions this deny list into every submitted turn so other
HarnessKit clients on the same runtime follow the shared policy automatically.

## `GET /healthz`

Returns a small liveness response:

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

The server currently does not use this endpoint to check model or OpenTool
daemon connectivity.

## Runtime engine control

The Web Host exposes an optional blue/green engine boundary. The HTTP listener
stays bound while a candidate AgentOS, Codex, or DeepSeek engine is built. A
candidate that fails its available startup handshake is discarded and the
current engine remains active. A DeepSeek candidate whose endpoint or key is
provided by the request is lazy-started; its ACP handshake happens on the
first model request instead of during the switch.

### `GET /v1/runtime/harness-engine`

Returns runtime metadata without credentials or child-process arguments:

```json
{
  "status": "ready",
  "engine": "agentos",
  "activeEngine": "agentos",
  "availableEngines": ["agentos", "codex", "deepseek"],
  "switching": false
}
```

`status` is `starting`, `ready`, or `switching`.

### `POST /v1/runtime/harness-engine`

Requests a cutover to one of the advertised engine IDs:

```http
POST /v1/runtime/harness-engine HTTP/1.1
Content-Type: application/json

{"engine":"deepseek"}
```

The response has `status: "switched"`, `"unchanged"`, or `"failed"`, and
includes `activeEngine` plus an error `message` when applicable. On a failed
switch, the previous engine is still serving HTTP/SSE traffic. Credentials and
process options are intentionally never returned by this endpoint.

## Durable Thread reads

The optional `HarnessThreadReader` boundary backs the WebUI's server-owned
session list. `GET /v1/threads` returns snapshots ordered by most recently
updated; `GET /v1/threads/{threadId}` returns `404` for an unknown Thread.
When the host provides a `HarnessThreadMetadataStore`, snapshots also include
the user's title. `PATCH /v1/threads/{threadId}` accepts a non-empty `title` of
up to 120 characters. `DELETE /v1/threads/{threadId}` removes the in-memory
thread and its persisted conversation, command, run lease, and tool/model
receipt data. It returns `409` while a run or queued command is active.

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

The transcript is canonical server state. A browser may keep transient view
state, but it should rebuild conversation messages from these snapshots after
reload or process restart.
Snapshots also include lightweight `runSummaries` (status, timestamps, tool and
model call counts, and token counts). Detailed reasoning and tool events remain
in the separate event journal and are fetched by `runId` only when a Run is
expanded.

## Workspaces

The durable Web Host can register folders in its local workspace store. A
workspace has a stable `workspaceId`, a display name, and a revisioned root
path. Local clients may register, rename, archive, restore, or relink folders;
the signed remote listener only lists existing IDs and names. It never returns
device paths and rejects registry changes.

`POST /v1/workspaces` accepts `{ "rootPath": "/absolute/folder", "name": "optional" }`.
The host canonicalizes the directory and resolves its root `AGENTS.md` when
building a Run context. The context stores the instruction content and SHA-256
digest with the Run checkpoint, so a later edit does not change an active
Run's instructions. A missing or archived workspace cannot be bound.

`PATCH /v1/workspaces/{workspaceId}` accepts `name`, `archived: true`, or
`archived: false`. `POST /relink` accepts a new local `rootPath`; `POST
/validate` checks the registered folder and instruction file. The SQLite Web
Host stores these records in its existing Harness database.

For a new Thread, `submit_turn` may include a `workspaceId`; the host resolves
it and ignores any client-supplied `workspaceContext`. Existing Threads keep
their frozen binding. To move an idle Thread, send the versioned
`set_thread_workspace` command with `workspaceId` (or `null` to unassign) and
the current `expectedBindingVersion`. The Engine rejects the move while a Run
is active, paused, or queued. A successful move increments the binding version;
Codex starts a provider Thread for the new workspace binding.

Local Thread snapshots include the full execution context. Remote snapshots
include only the `workspaceId` and `workspaceRevision`; injected project
instructions and absolute paths are omitted.

## `POST /v1/threads/{threadId}/runs`

Accepts a new Run for a Thread. The endpoint returns as soon as the Engine has
accepted the request; follow the returned SSE path for lifecycle events and
use the result endpoint for the final structured result.

### Request

```http
POST /v1/threads/research-thread/runs HTTP/1.1
Content-Type: application/json
Authorization: Bearer <token>
```

Example body:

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

`threadId` may be omitted from the body. If present, the path value still wins.
The minimum useful fields are `requestId`, `goal`, and `llmConfig.model`.

### Accepted response

Status: `202 Accepted`

```json
{
  "status": "accepted",
  "threadId": "research-thread",
  "runId": "run-1",
  "events": "/v1/threads/research-thread/events?runId=run-1"
}
```

The `events` value is a path relative to the same server. It is a convenience
value; clients may construct the URL themselves and add `afterSequence`.

## Request object fields

The same fields are used by `HarnessRequest` and the `submit_turn` command.

### `LLMConfig`

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `provider` | `string \| null` | `null` | Provider or adapter family name. |
| `baseUrl` | `string` | `""` | OpenAI-compatible endpoint base URL. The native adapter uses its default when empty. |
| `apiKey` | `string \| null` | `null` | Optional credential. Prefer an application-side resolver and omit it from HTTP/checkpoints. |
| `model` | `string` | required | Provider model name used by the initial `LLMConfig` binding. In-process hosts may additionally configure `ModelProfile.id` through `ModelSelector`; that registry is not supplied in the HTTP request. |
| `adapter` | `string \| null` | `null` | Application/provider adapter selector. |
| `headers` | object \| null | `null` | Additional provider headers. Treat as secret-bearing. |
| `providerOptions` | object \| null | `null` | Provider-specific options such as `stream`, `reasoningEffort`, `enableReasoning`, or `deepseekSkipModelSelection`. |
| `temperature` | number | `0.7` | Must not be negative. |
| `maxTokens` | integer | `4096` | Positive output token budget. |
| `contextWindowSize` | integer \| null | `null` | Optional config hint. A resolved `ModelCapabilities` snapshot must provide a positive context window. |
| `topP` | number | `1.0` | `(0, 1]`. |
| `supportsToolCall` | boolean | `true` | Config-level Tool Call capability hint. |
| `supportsReasoning` | boolean | `false` | Config-level Reasoning capability hint. |

`providerOptions` is intentionally open-ended. The Harness validates public
capability requirements; the provider adapter decides which provider options
it understands.

For the DeepSeek ACP adapter, `deepseekSkipModelSelection: true` keeps the
route advertised by DSH instead of trying to select
`[provider, LLMConfig.model]`. The WebUI sets this automatically when an
AgentOS ModelKit model ID is sent through the DeepSeek engine; native clients
should use it only when the endpoint's default DSH route is the intended model.

### `routingPolicy` (optional)

Native hosts may combine the request with an in-process `ModelSelector`; the
registry and provider credentials are not supplied by this HTTP field. When a
selector is configured, `routingPolicy` supports the following optional fields:

| Field | Type | Description |
| --- | --- | --- |
| `minQualityScore` | number | Minimum quality score in `[0, 1]`. |
| `maxRelativeCost` | number | Maximum host-defined relative cost; this is not a currency price. |
| `maxExpectedLatencyMs` / `deadlineMs` | integer | Upper bound for an eligible model's effective latency. |
| `weights` | object | Non-negative `quality`, `latency`, `cost`, and `reliability` weights. |
| `dataSensitivity` | string | `public`, `internal`, `confidential`, or `restricted`. |
| `allowExternalProcessing` | boolean | Whether profiles marked as externally processed may be used. |
| `requireNoTraining` / `requireTrustedProvider` | boolean | Require the corresponding host-supplied security fact. |
| `allowedProviders` / `allowedRegions` | string[] | Optional allow-lists. |
| `onUncertainty` | string | `allow`, `ask`, or `deny` when a safe routing decision cannot be made. |
| `allowAutomaticFailover` | boolean | Enables safe provider failover. |
| `askBeforeDegrading` | boolean | Pauses before switching to a lower-quality tradeoff. |
| `maxFailoverAttempts` | integer | Per-binding automatic failover bound. |

The field is optional. Omitting it preserves the existing single-model
behavior. Provider quota/billing/authentication failures and ambiguous model
transport failures pause for recovery; only adapter-confirmed safe failures
may automatically switch to another profile.

Native `ModelProfile.relativeCost` accepts a flat input/output multiplier or
optional `tiers` and `timeWindows`. The first matching tier supplies the
regular input/output multipliers for the requested token lengths; the first
matching time window scales those multipliers for provider peak/off-peak
schedules. These are host-defined relative units, not currency prices. Any
cache-hit multiplier metadata is retained for compatibility but is not applied,
because the model boundary does not reliably report cache-hit tokens.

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

Supported roles are `system`, `user`, `assistant`, and `tool`. A tool message
must include the corresponding `toolCallId`. Content parts support `text` and
`image`; image source kinds are `url`, `base64`, and `asset`.

The Engine accepts image input only when a resolved `ModelCapabilities` value
contains the `image` input modality. The built-in OpenAI-compatible adapter
maps URL and base64 images to `image_url`; an `asset` reference must be
resolved by the hosting application before that adapter is called.

A Thread may outlive the model that received an image. When the bound model
does not accept images, images in earlier messages are replaced by the text
`[Image omitted: the bound model does not accept image input]` in the model
request, so the conversation can continue after switching to a text-only model.
The stored transcript keeps the original images for later vision-capable
models. An image in the latest user message is still rejected with
`model_capability_violation`.

### `ToolPolicy`

```json
{
  "allowedToolIds": ["weather"],
  "deniedToolIds": [],
  "approvalMode": "onRisk",
  "requireApprovalForSideEffects": true
}
```

`allowedToolIds: null` means there is no allow-list restriction. An empty list
means no tools are allowed. Deny always wins. `approvalMode` is one of:

| Mode | Behavior |
| --- | --- |
| `ask` | Require approval for every model or plan tool call. |
| `onRisk` | Allow `safe` calls automatically; require approval for `potentiallyUnsafe` and `dangerous` calls. This is the default. |
| `fullAccess` | Skip the interactive approval gate; allow/deny lists still apply. |

`requireApprovalForSideEffects` is a legacy compatibility field. When
`approvalMode` is absent, `true` maps to `onRisk` and `false` maps to
`fullAccess`. If both are present, `approvalMode` wins.

Each catalog `ToolDefinition` carries a `riskLevel`: `safe`,
`potentiallyUnsafe`, or `dangerous`. The OpenTool daemon adapter can receive a
legacy `isSideEffect` callback or a more precise `riskLevel` callback. The
server does not guess whether a remote tool edits files or accesses the
network.

### `SkillSelectionSpec` and `SkillPolicy`

Selection expresses what a Turn wants; policy expresses what the deployment
allows. A Skill reference is:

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

Skill tool scopes are intersected with global ToolPolicy and tool budgets. The
public HTTP API does not expose Skill file contents as a separate endpoint.

Open tool catalogs expose two small Harness-owned discovery tools by default:
`harness_search_tools` and `harness_describe_tool`. The model can search by
capability or inspect an allowed tool's schema; matched tools are added with
their full definitions in the next request. Discovery remains subject to
ToolPolicy, Skill scope, availability, `maxExposedTools`, and schema budgets;
it cannot bypass approval or turn the HTTP API into an arbitrary tool-execution
endpoint. A Skill with an explicit allow-list remains closed and does not
enable catalog discovery automatically.

### `RunLimits`

All durations are integer milliseconds. `0` for token budgets such as
`maxContextTokens` or `maxToolSchemaTokens` means the corresponding budget is
not imposed by that field; positive limits are enforced by the Engine/Loop.
`maxTotalInputTokens`, `maxTotalOutputTokens`, and `maxTotalTokens` are
cumulative ceilings across all model calls in one Run.

`continuous` defaults to `false`. When enabled, `maxDurationMs`,
`maxAgentTurns`, and `maxToolCalls` bound one execution segment; at a safe
boundary the same Run is checkpointed and resumed automatically. The complete
Run remains bounded by `maxTotalDurationMs` (default `7200000`, two hours),
including time spent between segments. Exceeding that ceiling returns
`run_total_timeout`. Cumulative token ceilings continue across segments.

Before each provider call, the Engine clamps the request output allowance to
the remaining cumulative budget. Pre-call input admission for
`maxTotalInputTokens` is available to in-process compositions that provide a
`ModelInputTokenEstimator`; otherwise input usage is checked after the
response. `HarnessReliabilityProfile.strictCost` and `.strict` require the
estimator whenever a hard
input or total-token ceiling is configured and returns
`reliability_configuration_invalid` before the provider call if it is missing;
the compatible profile may validate input usage after the response. Strict
cost mode also returns `model_usage_incomplete` when the provider omits a
field needed by a configured hard ceiling. Known provider usage must be
non-negative, and when all three values are present `totalTokens` must equal
`inputTokens + outputTokens`. Admission and usage failures are returned as
structured Run errors.

Set these optional positive millisecond fields in the command's `limits`.
Omit `modelTimeoutMs` to use the stream policy. An explicit value, including
one in an older checkpoint, caps the whole call even during progress. For
example, `{"limits":{"modelTimeoutMs":480000}}` caps a call at eight minutes.
The earliest of the stream cap, explicit deadline and remaining run budget wins.
Non-streaming requests retain the five-minute default. Only nonblank reasoning,
text or tool argument deltas reset the idle timer. `model_timeout` includes
`details.timeoutReason` (`first_progress`, `stream_idle` or `model_deadline`).
Run budget expiration is identified by `run_budget`.

Streaming requests with reasoning enabled wait up to 300 seconds for first
progress. Other streams wait 120 seconds. Harness checks the selected request's
`enableThinking` or `enableReasoning` flag. An explicit `reasoningEffort` takes
precedence (`none`, `off` and `disabled` turn it off). Snake case is also supported.
Capability metadata alone does not enable reasoning. An explicit timeout,
including 120000, overrides either default and survives checkpointing.
To override the default, set `limits.modelFirstProgressTimeoutMs` on a
new `submit_turn`, for example `{"limits":{"modelFirstProgressTimeoutMs":180000}}`.
This includes local admission and dispatch time. Heartbeats, HTTP headers and
empty deltas never extend it. The idle timeout starts at the first useful
delta. The stream cap, explicit model timeout and run budget still apply.
Resume and steering retain the current run's limits.

Use `attemptId` on `model.request_timing` to distinguish calls that share
a `requestIndex` after steering. `providerAttempts` lists provider attempts
in order. Times are milliseconds from call start except `queueMs`, the time
spent waiting for admission. `sendMs` marks HTTP client dispatch,
`responseHeadersMs` receipt of response headers and `firstByteMs` the first
nonempty body bytes before SSE parsing. `firstProgressMs` and the existing
`timeToFirstChunkMs` count useful content only. `cancelRequestedMs`,
`timeoutMs` and `clientClosedMs` identify local actions. Closing an owned
client does not confirm upstream cancellation. Missing phases are unobserved.

`deltaForwardCount` counts forwarded agent chunk deltas, including empty
ones. `streamChunkCount` counts useful progress. Neither measures durable
journal records. `deltaForwardMs` is cumulative wall time awaiting local
delta handling, including tracing, persistence and publication. It includes
pending work at timeout and counts overlapping waits once. A high ratio to
`durationMs` indicates local backpressure. Compare provider timings before
attributing the remaining time to a slow upstream.

| Field | Default |
| --- | ---: |
| `maxDurationMs` | `1800000` |
| `maxTotalDurationMs` | `7200000` |
| `continuous` | `false` |
| `modelTimeoutMs` | — |
| `modelFirstProgressTimeoutMs` | `120000` / `300000` (with reasoning) |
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

The optional plan is a dependency DAG:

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

`kind` may be `agent`, `tool`, `approval`, `verification`, `parallel`,
`retry`, or `humanInput`.

`argumentBindings` and `inputBinding` can reference structured results from
completed dependency steps, such as `$steps.lookup.data.city`,
`$steps.lookup.output`, or `$steps.lookup.status`. A reference must point to
an explicit `dependsOn` step; missing or null values fail closed.
`outputContract` is optional. Its `source` can be `data` or `output`, and its
serializable schema supports the common JSON type, required-property,
property, array-item, enum, length, and numeric-bound checks. A completed step
that violates it becomes `plan_step_output_invalid`.

## `POST /v1/threads/{threadId}/commands`

Submits a work or control command. Control commands have higher scheduling
priority than work commands.

### Common command fields

Every command contains:

```json
{
  "type": "<command type>",
  "commandId": "command-1",
  "threadId": "research-thread",
  "actorId": "alice"
}
```

The path `threadId` is applied by the server. `commandId` should be stable
across client retries.

### `submit_turn`

Queues a new user Turn. Nullable override fields normally inherit the
applicable Thread configuration/policy when omitted. The optional
`decisionModelConfigOverride` is per-Turn; null or omission leaves no decision
model selected.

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

`llmConfigOverride` can replace the model configuration for this Turn before
it starts. `decisionModelConfigOverride` selects an optional ModelKit decision
model for complexity classification and, when needed, ranking tool candidates.
Its shape is `{"modelId":"...","toolSelectionEnabled":true}`. Ranking is
enabled by default and skipped for small catalogs or when ordinary retrieval
fits the tool budget;
missing, unavailable, timed-out, or invalid decision results fall back to the
heuristic classifier and indexed tool retrieval. System One selects tools but
does not construct arguments or execute calls. The inference model receives
full schemas and generates arguments. Historical `directCallConfidence` values
are ignored. `turnId` and `runId` are normally assigned by the Engine; callers
should leave them null unless coordinating a restored command.

### `stop_turn`

```json
{
  "type": "stop_turn",
  "commandId": "command-stop-1",
  "threadId": "research-thread",
  "targetTurnId": "turn-1"
}
```

Cancellation is cooperative. A provider or tool runtime may support a
stronger native cancellation path, but the HTTP edge cannot undo a side effect
that already completed.

### `pause_run` and `resume_run`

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

Supersedes a target Turn and queues replacement input:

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

`decisionModelConfigOverride` follows the same shape as `submit_turn`. A null
value clears the decision model for the replacement Turn.

### `update_default_llm_config`

Updates the configuration used by future or not-yet-started Turns:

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

`scope` is `futureTurns`, `pendingTurns`, or `specificTurn`. The last value
requires `targetTurnId`. A running Run keeps the configuration already bound
to it.

### `update_default_tool_policy`

Changes the default authorization mode for future or queued Turns:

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

`scope` is `futureTurns`, `pendingTurns`, or `specificTurn`. A running Turn
keeps the policy snapshot bound at its start. An explicitly supplied
`submit_turn.toolPolicy` always wins over the default.

### `rebind_paused_run`

Replaces the model configuration of a paused Run before it resumes:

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

The new configuration may change model, endpoint, context window, output
budget, and provider options. The Run must still be explicitly resumed.

### `resolve_approval`

Resolves a pending tool approval:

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

Resolves a pending human-input step. Copy `bindingHash` from the
`human_input.required` event; strict Engine composition rejects a missing or
mismatched hash.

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

Human-input requests carry an expiry. A Run may be paused, resolved while
paused, and then explicitly resumed.

### Command response

Status is `202 Accepted` for a non-rejected receipt:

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

`status` can be `accepted`, `queued`, `rejected`, or `duplicate`. A rejected
command is returned as HTTP `400` with the same receipt shape and
`status: "rejected"`; it is not represented as an HTTP error object.

## `GET /v1/threads/{threadId}/events`

Subscribes to the Thread's Harness event stream.

### Query parameters

| Name | Required | Description |
| --- | --- | --- |
| `afterSequence` | No | Non-negative integer; defaults to `0`. Only events after this sequence are sent. |
| `runId` | No | Emits events for one Run. The initial queued command is retained when its `data.runId` matches. |

Example:

```bash
curl -N \
  -H 'Accept: text/event-stream' \
  -H 'Authorization: Bearer <token>' \
  'http://127.0.0.1:8080/v1/threads/research-thread/events?afterSequence=0&runId=run-1'
```

### Response and framing

The response is:

```http
HTTP/1.1 200 OK
Content-Type: text/event-stream; charset=utf-8
Cache-Control: no-cache
Connection: keep-alive
```

The stream begins with a comment and then sends standard SSE records:

```text
: harness-events

id: 12
event: run.completed
data: {"eventId":"research-thread:event:12","threadId":"research-thread","turnId":"turn-1","runId":"run-1","stepId":null,"callId":null,"sequence":12,"timestamp":"2026-09-03T03:00:29.007743Z","type":"run.completed","lifecycle":"completed","data":{"output":"done","toolCallCount":0}}

```

`id` equals the per-Thread `sequence`. `event` equals the event `type`. The
The JSON after `data:` is a `HarnessEventDto`:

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

The `data` object is event-specific. The outer envelope is stable and should
be used for correlation and reconnect. Internal Harness events use `payload`;
the public projection deliberately calls it `data`.

### Event types

The current projector keeps the following event types:

| Namespace | Types |
| --- | --- |
| `command.*` | `command.queued`, `command.accepted`, `command.rejected`, `command.dead_lettered`, `command.replayed` |
| `run.*` | `run.started`, `run.admission_waiting`, `run.admission_acquired`, `run.contract_drift_detected`, `run.complexity_classified`, `run.ownership_acquired`, `run.ownership_lost`, `run.paused`, `run.resumed`, `run.cancelled`, `run.completed`, `run.failed`, `run.model_rebound` |
| `plan.*` | `plan.started`, `plan.updated`, `plan.completed`, `plan.revised`, `plan.critique_started`, `plan.critiqued`, `plan.replanning` |
| `turn.*` | `turn.started`, `turn.paused`, `turn.resumed`, `turn.cancelled`, `turn.superseded`, `turn.forked`, `turn.drafted`, `turn.promoted`, `turn.discarded`, `turn.reordered` |
| `step.*` | `step.started`, `step.attempt`, `step.completed`, `step.failed` |
| `agent.*` | `agent.message`, `agent.chunk`, `agent.function_call`, `agent.done`, `agent.error` |
| `tool.*` | `tool.started`, `tool.data`, `tool.completed`, `tool.failed`, `tool.cancelled`, `tool.receipt_reconciliation_required`, `tool.receipt_reconciled` |
| `model.*` | `model.retry`, `model.failure`, `model.failover`, `model.action_required`, `model.selected`, `model.receipt_reconciliation_required`, `model.receipt_reconciled` |
| `context.*` | `context.selected`, `context.compacted`, `context.externalized`, `context.retrieved`, `context.budget_exceeded` |
| `skill.*` | `skill.resolution_started`, `skill.selected`, `skill.loaded`, `skill.activated`, `skill.resolution_failed` |
| `approval.*` | `approval.required`, `approval.resolved` |
| `human_input.*` | `human_input.required`, `human_input.resolved` |
| `config.*` | `config.updated`, `config.resolved`, `config.bound` |
| `tool_policy.*` | `tool_policy.updated` |

`lifecycle` is one of `started`, `delta`, `completed`, `failed`, or `info`.
Model token deltas are represented by `agent.chunk` with `lifecycle: "delta"`.
They remain in the SSE protocol; the Client's process-log projection suppresses
them by default.

### Mapping SSE events to a Run Timeline

The WebUI consumes the same envelope incrementally and projects it into a
structured `Run -> RunItem[]` state model. It does not concatenate reasoning,
tool calls, and results into Markdown. A `RunItem` has its own `type`,
`status`, `startedAt`, `finishedAt`, `collapsed`, `manuallyControlled`, and
content fields; tool items also retain `callId`, function name, arguments, and
result values.

| SSE event | Timeline projection |
| --- | --- |
| `agent.chunk` with reasoning/thought deltas | Append to the active reasoning item and render the text in sequence; the whole Run history auto-collapses on completion and retains the full reasoning when reopened. |
| `agent.function_call` or `tool.started` | Insert or update a running `toolCall` item with its call ID, function name, and arguments. |
| `tool.data` | Append a running child `toolResult` item for process output. |
| `tool.completed` | Mark the tool call and result successful, record `finishedAt`, and attach the final result. |
| `tool.failed` / `tool.cancelled` | Mark the call and result as error/cancelled and preserve the diagnostic text. |
| `agent.message` / `agent.done` | Update the final assistant answer; a preceding streamed assistant fragment is retained as its own item when a new tool call begins. |
| `run.completed` / `run.failed` / `run.cancelled` | Stop the Run timer, settle unfinished items, and allow the whole history to collapse to a duration/tool-count summary. |

The UI starts its Run timer at submission, computes each tool duration from its
own timestamps, and follows the SSE stream while the reader is near the bottom.
Scrolling upward disables forced auto-follow until the reader returns to the
bottom. Manual item or timeline expansion is preserved across later deltas.

### Reconnection algorithm

Keep the largest successfully processed `sequence`. If the connection closes,
open a new request with that number:

```text
lastSequence = 0
repeat until a terminal run event is observed:
  connect /events?afterSequence=lastSequence&runId=run-1
  for each event:
    process event
    lastSequence = max(lastSequence, event.sequence)
```

The event bus attaches the live subscription before replaying history, so the
replay/live boundary is safe for reconnects in the current Engine adapters.
If the configured history is bounded and `afterSequence` is older than the
retained window, the stream fails with `EventReplayGap`; if a subscriber's
bounded live buffer is exhausted, it fails with `EventStreamOverflow`. The
client should restart from a known durable cursor or surface the gap instead
of silently advancing.

## User authorization and audit

The SSE stream is the user-facing approval notification channel. A
`approval.required` event contains the `toolId`, `functionName`,
`functionCall`, `riskLevel`, and `approvalMode`. The user or an authorized
reviewer submits `resolve_approval`; the tool is not invoked until the
decision is resolved. The request can be rejected with `approved: false`.

Audit is a separate server-side hook, not a public read endpoint. Attach a
`HarnessAuditSink` to the Engine (and, when desired, the HTTP server) to
receive structured records. Relevant `action` values include:

| Action | Meaning |
| --- | --- |
| `command.submitted` | A Harness command entered the Engine. |
| `tool.authorization.requested` | A tool call is waiting for approval. |
| `approval.decision.submitted` | An actor submitted approve/deny. |
| `tool.authorization.resolved` | The gate produced an allow/deny result. |
| `tool.execution.started` / `completed` / `failed` | Tool execution lifecycle. |

Records may include `actorId`, `decision`, `approvalMode`, and `riskLevel`.
When the HTTP server is shared by multiple users, configure its
`actorIdResolver` to derive `actorId` from the authenticated request; this
overrides a body-supplied identity. Audit retention, redaction, and access
control remain application responsibilities.

## `GET /v1/runs/{runId}/result`

Returns the current or terminal result known by the HTTP server:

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

### Result status values

`created`, `preparing`, `waitingForAdmission`, `running`, `waitingForTool`,
`waitingForApproval`, `pausing`, `paused`, `cancelling`, `completed`,
`failed`, and `cancelled`.

`error`, when present, has this shape:

```json
{
  "code": "context_budget_exceeded",
  "message": "The model context budget was exceeded",
  "source": "context",
  "retryable": false,
  "details": {}
}
```

The result endpoint returns `404` only when neither the HTTP server nor its
Engine knows the Run. The server first waits for Runs accepted in the current
process; when its registry has no entry but the Engine implements
`HarnessResultReader` (for example, a restored `InMemoryHarnessEngine`), it
reads the Engine's current result/snapshot, so recovery does not require the
original in-process handle.
An Engine implementing `HarnessRunSummaryReader` can return the same compact
summary without loading the full result/event history. A
`HarnessReplayBundleReader` can export completed receipts and the Run event
slice for deterministic replay.

## `GET /v1/ops/snapshot`

Returns a non-secret operational snapshot when the configured Engine implements
`HarnessOperationalReader`. It includes lifecycle state, Run and queue counts,
waiting approvals/admission/human-input counts, and unresolved receipt counts;
it does not include prompts, credentials, or tool arguments.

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

If the Engine does not implement the reader, the endpoint returns `501` with
`operational_snapshot_unavailable`.

## Errors and status codes

Error responses use an object envelope when the request cannot be accepted:

```json
{
  "error": {
    "code": "invalid_request",
    "message": "Request body is too large"
  }
}
```

| Status | Meaning |
| ---: | --- |
| `200` | Health, result, or successful JSON response. |
| `202` | Run accepted or command accepted/queued/duplicate. |
| `400` | Malformed JSON, invalid arguments, unknown command type, or rejected command receipt. |
| `401` | Required Bearer/API-key authentication did not match. |
| `404` | Unknown route or unknown Run result. |
| `500` | Unhandled server/Engine failure. |
| `501` | The configured Engine does not expose the requested optional reader. |

The Client maps non-success error envelopes to `HarnessClientException`, which
contains `statusCode`, `code`, `message`, and `details`. A rejected command is
special: it has HTTP `400`, but its body is parsed as `CommandReceipt` because
it contains `commandId` and `status`.

## Dart Client mapping

`agentos_harness_client.dart` maps directly to this API:

| Dart method | HTTP operation |
| --- | --- |
| `HarnessClient.health()` | `GET /healthz` |
| `HarnessClient.startRun(...)` | `POST /v1/threads/{threadId}/runs` |
| `HarnessClient.submitCommand(...)` | `POST /v1/threads/{threadId}/commands` |
| `HarnessClient.events(...)` | `GET /v1/threads/{threadId}/events` |
| `HarnessClient.processLogs(...)` | Client-side projection over `events(...)`; no new endpoint. |
| `HarnessClient.getResult(...)` | `GET /v1/runs/{runId}/result` |
| `HarnessClient.getOperationalSnapshot()` | `GET /v1/ops/snapshot` |
| `HarnessClient.listThreads()` | `GET /v1/threads` |
| `HarnessClient.readThread(...)` | `GET /v1/threads/{threadId}` |
| `HarnessClient.forkThread(...)` | `POST /v1/threads` |
| `HarnessClient.renameThread(...)` | `PATCH /v1/threads/{threadId}` |
| `HarnessClient.deleteThread(...)` | `DELETE /v1/threads/{threadId}` |
| `HarnessClient.decideSteering(...)` | `POST /v1/threads/{threadId}/decisions/steering` |

`watchRun` combines current result snapshots with SSE activity. It reconnects with the last sequence under bounded retry/idle policies, refreshes the authoritative result after disconnects, and ends on pause or terminal status. It does not reconstruct missing history from events. `requestTimeout` bounds HTTP requests. `HarnessRemoteThread` preserves host title/revision and redacted workspace references; `workspaceContext` is only available when full paths are present. `decideSteering` returns a recommendation without submitting a steering command.

Example:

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

## Limits and deployment notes

- The default request body limit is 4 MiB (`maxBodyBytes` on
  `HarnessHttpServer`). Oversized or malformed bodies return HTTP `400`.
- The server does not expose the model endpoint or OpenTool daemon directly.
  It only runs the adapters composed into its Engine.
- A `Run` is accepted before model execution completes. Do not treat `202` as
  the final result.
- The default `InMemoryHarnessEngine`, event bus, and HTTP result map are
  process-local. Use `HarnessPersistence`/`PersistentEventBus` and a deployment
  strategy appropriate for restart and multi-process operation.
- The core does not calculate price. Use `HarnessUsageHook` on the server side
  for tenant accounting, quotas, or provider-specific cost calculation.
- API keys and arbitrary provider headers may be serialized by a trusted
  checkpoint if included in `LLMConfig`. Prefer server-side secret resolution,
  HTTPS, gateway authentication, and redacted diagnostics.


## Steering advice and decision records

`POST /v1/threads/{threadId}/decisions/steering` accepts `{runId, newMessage, contextRevision?}`
under normal authentication and thread access checks. It requires an engine implementing
`SteeringDecisionProvider` (`501` otherwise). Model, permission, task history and bounded process
observations are resolved by the server; client-supplied context or model fields are not used.
The response is `{decision: "steer" | "queue", reason, durationMs, modelId?, confidence?, record?}`.
This endpoint returns advice and does not submit a command.

To apply automatic advice, send the existing `submit_turn` command with `queueMode: "steer"`,
the same `runId`, and `state: {automaticSteering: true, dispatchDecision: {decisionId, contextRevision}}`.
The revision comes from the returned record. Missing or stale revisions reject automatic steering;
manual steering retains its existing semantics. Remote command normalization preserves only these
two correlation fields, which confer no permission or model override.

The shared `DecisionCoordinator` emits `decision.recorded` events through the engine. Records
identify purpose, model/model version, policy version, context revision/hash, outcome/fallback,
latency and known token usage. They do not copy raw inputs. Native tool ranking first retrieves
at most 24 candidates and defaults to at most 3 calls, 32 KiB total input and 5 seconds per pass;
required/pinned functions remain in final budget assembly and dynamic discovery stays available.
`SystemOneNoProgressPolicy` consults the model only for deterministic repeated-outcome incidents,
falls back to bounded rules, and enforces its intervention ceiling before making another call.

## Completion verification, remembered approvals and progress

`HarnessResult.verification` and `run.verification` carry a structured result:

```json
{"status":"pass","summary":"Output confirmed","checks":[{"id":"saved","description":"Output saved","status":"pass","evidenceRefs":["tool:call-1"],"detail":"The tool reported a successful save"}]}
```

Checks use `pass|fail|unknown`; passing requires evidence and the overall status is derived from
all checks. The model may reference only this run's `tool:<callId>`, `artifact:<id>` or `step:<stepId>`.
A trusted `HarnessCompletionValidator` may return host-specific evidence. The default verifier
reviews recorded observations without tools; it does not independently inspect external state.
Kit opts in with `completionVerificationEnabled: true`, `verifyDeliverables: true` or a host validator.
Standalone Web AgentOS leaves automatic checks off by default. With the switch unset, the
Desktop-managed AgentOS backend uses English and Chinese action and delivery cues in the
user goal to select a read-only model review, even if the worker used no tools. New work
requires a successful action receipt. Existing results require evidence of their state.
For a complete informational response or a reported blocker, `run.verification` may emit
`phase=not_applicable` without a passing verdict.
Set `HARNESS_COMPLETION_VERIFICATION_ENABLED=true` for verification after every tool run
or `false` to disable automatic verification.
Explicit verification steps and trusted host validators retain their own checks. A completed
run without a verification result means execution ended, not that its claims were verified.
The model verifier requests JSON object output unless its selected profile declares
structured output unsupported. After steering, it evaluates the latest instruction
as the goal and retains the original request and recent corrections as context.
The model verifier has a 60-second maximum wait, or the configured model timeout if
shorter. A timeout records an unknown verdict and pauses the run for explicit action.

`run.verification` first emits lifecycle `started` with `{phase: "checking"}`. Only `run.completed`
commits completion; `agent.done` with `verificationPending: true` is provisional. An automatic
completion gate returning fail/unknown pauses the run with `verification_fail`/`verification_unknown`,
retains the proposed answer and checks, and supports normal explicit resume/steer.

`approval.required` may include host-provided `operationPreview` (`summary`, `affectedResources`,
optional `change`, `reversible`, `diff`) and `authorizationScopeHash`. A matching `bindingHash`
plus `rememberForThread: true` on an approved `resolve_approval` remembers only that exact operation
for the same actor and execution scope for one hour. It never overrides `ask` policy. Grants persist
in checkpoints and invalidate on steering, permission or workspace changes.
`revoke_authorization_grants` uses the normal command envelope, optionally with `grantId` to revoke
one grant. Omit it to revoke all remembered grants in the thread; dispatch checks the latest revision.

`ToolExecutionContext` exposes a deadline, cooperative cancellation and `reportProgress`.
`tool.data` may carry `progress: {message, completed, total, event, data}` with optional fields.
The UI displays only provider-reported counts and ignores late progress after termination.
Providers without cancellation support may continue remotely; their interrupted side effects
remain unknown and are not automatically replayed.

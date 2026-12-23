# AgentOS Harness runtime and deployment guide

[Package overview](../README.md) · [中文指南](guide-zh_CN.md) · [HTTP API](../API.md)

Run repository commands from the root of a GitHub checkout after `dart pub get`.
The server application, web console and optional vendor builds live in the repository.

## Scope

The Harness owns the Agent Loop, planning, context management, tool selection,
Skill orchestration, command control, persistence, and lifecycle events. Its
public contracts and event model are owned by the Harness.

Each model request receives ephemeral runtime time and remaining-budget
instructions. The tool loop reserves the last model turn and part of its time
budget for a final answer from collected evidence; that phase exposes no tools.
This context is not stored in the conversation transcript. Terminal Run errors
remain authoritative when cancelled model/tool work returns later.

- `opentool_dart` defines the tool and function-call boundary.
- `opentool_daemon` provides tool discovery, lifecycle, loading, invocation,
  and SSE consumption.
- `dart_openai_sdk` provides the current OpenAI-compatible ModelExecutor.
- `LLMConfig` remains the provider binding and credential/configuration entry
  point. Optional `ModelProfile` / `ModelSelector` routing adds a stable
  host-defined model-profile identity without changing the provider boundary.
- The core does not calculate monetary prices. A selector may use host-supplied
  relative input/output cost multipliers, token-length tiers, and time-window
  scales for routing, while
  `HarnessUsageHook` and the built-in `ModelRateController` expose usage,
  latency, success-rate, and throughput observations to the application-owned
  accounting/operations system. The built-in adaptive route can feed those
  observations back into later selections after a configurable sample
  threshold. Cache-hit pricing metadata is preserved for catalog compatibility
  but is never applied because the model boundary does not reliably expose
  whether a request hit a provider cache.

## Package entrypoints

This repository is one Dart package with public library entrypoints. Choose
the entrypoint that matches the dependency boundary:

```dart
import 'package:agentos_harness/agentos_harness.dart';
import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:agentos_harness/agentos_harness_client.dart';
```

| Entry point | Responsibility |
| --- | --- |
| `agentos_harness_core.dart` | Platform-neutral AgentLoop, planning, context, queue, events, persistence ports, model/tool interfaces, and in-memory runtime. It does not export `dart:io`, HTTP, daemon, or file adapters. |
| `agentos_harness_native.dart` | Re-exports Core and adds `dart_openai_sdk`, `opentool_daemon`, file persistence, filesystem Skill catalogs, and native log sinks. |
| `agentos_harness_server.dart` | HTTP/SSE server edge. A host application composes it with Core or Native to construct the Engine, ModelExecutor, and ToolRuntime. |
| `agentos_harness_client.dart` | Remote HTTP/SSE client, request/result types, and Harness event DTOs. It does not depend on the Server implementation. |
| `agentos_harness.dart` | Native aggregate entrypoint; exports Core and the native model, tool, filesystem, and logging adapters. |

The deployable server composition lives in `apps/harness_server`. Deployment
configuration, authentication, persistence paths, model credentials, and
OpenTool daemon settings belong there rather than in the Core runtime.

## Standalone service deployment

The Harness HTTP edge is a single-process `dart:io` service. It serves the
existing `/healthz` and `/v1/*` API routes plus the existing SSE endpoints. The
`apps/harness_server` composition is API-only by default:

```bash
OPENAI_BASE_URL='http://127.0.0.1:1234' \
OPENAI_MODEL='qwen3.5-4b' \
HARNESS_HOST='127.0.0.1' \
HARNESS_PORT=8080 \
dart run apps/harness_server/bin/server.dart
```

`HARNESS_HOST` takes precedence over `HOST`, and `HARNESS_PORT` takes
precedence over `PORT`. The same values can be supplied as
`--host`, `--port`/`-p`, `--static-root`, and `--static-prefix` CLI options.
Set `HARNESS_PORT=0` (or pass `--port 0`) to let the operating system select an
available port; startup logs include the actual bound port via
`HarnessHttpServer.boundPort`.

The optional WebUI is served by the same Dart process, HTTP server, and port.
Build the frontend and point the web Host at its output directory:

```bash
cd web
VITE_BASE_PATH=/ pnpm build
cd server
HARNESS_STATIC_ROOT=../dist \
HARNESS_STATIC_PREFIX=/ \
HARNESS_PORT=8080 \
dart run bin/server.dart
```

For a subpath deployment, use matching values such as
`VITE_BASE_PATH=/apps/harness/` and
`HARNESS_STATIC_PREFIX=/apps/harness/`. `HARNESS_STATIC_ROOT` is optional and
is resolved relative to the server process's current working directory. When
it is unset, the server remains API-only. When it is set, API routes still win
over static routes and the WebUI's no-extension routes fall back to
`index.html`. Static requests use the existing Harness authentication behavior.

`VITE_HARNESS_API_URL` remains available for a separately hosted API. If it is
empty or unset, the production WebUI uses same-origin `/healthz` and `/v1`
requests. `VITE_BASE_PATH` defaults to `/`; build either root or subpath
artifacts from `web`:

```bash
VITE_BASE_PATH=/ pnpm build
VITE_BASE_PATH=/apps/harness/ pnpm build
```

The SQLite path selection used by `web/server` is:
`HARNESS_DB_PATH`, then `HARNESS_DATA_DIR/harness.sqlite3`, then
`DATA_DIR/harness.sqlite3`, then the existing local fallback
`<current-working-directory>/data/harness.sqlite3`. Explicit database paths
and all derived parent directories are created as needed. PostgreSQL and other
host-registered storage drivers keep their existing opener behavior.

### App-owned tools, models, and storage

An App can register in-process tools with `CallbackToolProvider` and optionally
combine them with ToolKit through `CompositeToolCatalog` and
`CompositeToolRouter`. The App also injects its own model executor and
persistence adapter:

```dart
final appTools = CallbackToolProvider([
  CallbackTool(
    definition: ToolDefinition(
      toolId: 'crm',
      functionName: 'crm.lookupCustomer',
      description: 'Look up an App-owned customer record.',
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

When the App does not use ToolKit, omit its catalog and the router fallback.
Model-visible `functionName` values must be unique across catalogs. A callback
receives `ToolExecutionContext`; set `supportsProviderIdempotency: true` only
when the callback actually uses its idempotency key to protect side effects.

Omit `planner` to keep the deterministic offline `RuleBasedPlanner`; inject
`LLMPlanner` when the application wants one structured planning request before
AgentLoop execution. To enable the bounded adaptive loop, set
`adaptivePlanningEnabled: true`; the Engine then runs
`plan → critic → execute → observe → re-plan` after failed/skipped steps (and
optionally after successful steps with `replanAfterSuccessfulStep: true`).
`maxPlanRevisions` caps replacements per Run.

Automatic model routing is opt-in. Hosts provide model profiles with
capabilities, availability, quality, latency, reliability, security facts,
relative input/output cost multipliers (optionally split into input/output
token-length tiers and provider billing time windows), and optional rate
limits, then inject a selector. A one-profile registry is valid and behaves as
single-model routing:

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

The Engine selects and persists separate `entry`, `planner`, `worker`, and
`verifier` bindings when those roles are used. Hard constraints are filtered
before weighted scoring; `model.selected` events and `HarnessResult.modelSelections`
expose the decision and rationale. `HarnessRequest.routingPolicy` (also
available on `SubmitTurn`) can cap relative cost/latency, restrict provider or
data handling, and control whether unknown/degraded failover requires a pause.
When a provider reports a safely classifiable transient failure, the Engine
quarantines the failed profile and can fail over within the configured bound.
Quota, billing, authentication, and ambiguous transport failures pause for
recovery instead of being blindly replayed. `AdaptiveModelRateController` is
enabled by default when a selector is configured; hosts can inject their own
shared-quota implementation through `ModelRateController`. Set
`ModelRoutingPolicy.adaptToObservedPerformance` to let an established
selection be reconsidered when its observed success rate or p95 latency crosses
the configured threshold. The selection result and `model.selected` event carry
the performance snapshot used for that decision, so a host can audit why a
model changed.

Runnable examples:

```bash
dart run example/model_executor_smoke.dart
OPENAI_BASE_URL='http://127.0.0.1:1234' \
OPENAI_MODEL='qwen3.5-4b' \
dart run example/client_server.dart
```

`example/client_server.dart` starts an ephemeral HTTP server and exercises the
full Client → HTTP/SSE → Harness Engine → OpenAI-compatible ModelExecutor
path. `example/openai_opentool.dart` additionally connects to an external
`opentool_daemon`.

### ModelKit decision models

Harness does not ship or start a System One service or model runtime. The host
loads models whose ModelKit task is `decision`, presents them in its Decision
Model selector, and sends the selected model ID with each Turn. Provider
credentials and endpoint configuration remain with ModelKit and the host.

Pass `DecisionModelConfig` on a `HarnessRequest` or as
`decisionModelConfigOverride` on a `SubmitTurn`. The selected model can classify
task complexity and, behind an independent setting, rank a bounded set of tool
candidates when the catalog is large and ordinary retrieval is limited by the
schema or tool-count budget. System One ranks capabilities only; it does not
read or generate call arguments and does not execute tools. The inference model
receives the full schemas and generates arguments. With no selected model, a
disabled ranking option, or an unavailable, timed-out, or invalid decision
result, Harness uses its heuristic complexity policy and ordinary indexed tool
selection.

The Web Console and native Harness app populate this selector from ModelKit.
The inference model remains the main chat model and is configured separately.

## Codex app-server backend

The AgentOS and DeepSeek model pickers accept models whose `modelEndpoints` includes Chat Completions. Codex prefers `/v1/responses` when a model declares it, including models that declare both endpoints. It sends those requests directly to ModelKit at `/modelkit/chat/v1/responses` over HTTP with SSE. For Chat Completions it starts or reuses `codex-relay` when the first turn needs it. Older catalog entries that omit protocol metadata default to Chat Completions.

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

`CodexModelExecutor` isolates native Responses processes by ModelKit URL and credential, starts a
Codex thread for each Harness thread, and sends the selected
`ToolDefinition`s as Codex experimental `dynamicTools`. Codex calls them back
with `item/tool/call`; the adapter validates the arguments and routes the call
through the Engine's `ToolExecutionCoordinator`, including its receipt and
lease context. Codex built-in shell/file approval requests fail closed until a
dedicated approval bridge is configured.
Standalone executors use ephemeral threads by default; the web host persists
and resumes Codex's native threads.

For the Chat Completions route, `OPENAI_BASE_URL` is the upstream Chat Completions base
URL, not the URL passed directly to Codex. The relay's local Responses URL is
injected into `thread/start` at runtime. `CODEX_RELAY_UPSTREAM` and
`CODEX_RELAY_API_KEY` override the process-level upstream defaults; request-level
`LLMConfig.baseUrl` and `LLMConfig.apiKey` still take precedence. Set
`CODEX_RELAY_BASE_URL` when an independently managed relay should be reused;
that disables local relay spawning. Set `CODEX_RELAY_AUTO_START=false` to
require an external relay explicitly.

Harness starts the stock Chat relay on demand and reuses it for the same upstream URL and API key. Concurrent calls with different credentials use separate relay processes. Each turn holds its relay until completion. After a token rotation or relay restart, Harness starts a fresh native thread from the conversation history.

Dedicated Responses processes and local relays share an idle budget. `HARNESS_CODEX_MAX_IDLE_PROCESSES` defaults to 4 and `HARNESS_CODEX_PROCESS_IDLE_MS` defaults to 600000. Harness evicts the least recently used idle process over budget and automatically reclaims expired idle processes. Set the idle process limit to 0 for immediate reclamation after the last active turn. Active invocations retain their process. The default shared app-server lives for the lifetime of the engine.

Web Host ModelKit sessions share a Codex app-server, Chat relay, or DeepSeek ACP process by default. Model calls use the current turn’s session credentials. DeepSeek registers model definitions within the running ACP process so existing turns can continue while a new model is added.

The adapter passes the requested model on every `turn/start`, so changing the
model does not require editing `.codex` configuration. The selected base URL,
dynamic-tool schema, and other thread-scoped runtime bindings (provider, cwd,
sandbox, approval, and config) are fixed when a Codex thread starts; create a
new Harness thread when one of those bindings changes. The relay keeps only its
short-lived continuation state in process memory by default.

Harness creates `~/.agentos-harness-codex` on first use and sets `CODEX_HOME`
for its Codex processes. Put Harness-specific settings in that directory's
`config.toml`, or set `HARNESS_CODEX_HOME` on the Harness host to choose a
different directory. Existing Codex sessions and file-based credentials in
`~/.codex` stay there. Trusted workspaces can still supply project-level
`.codex/config.toml` overrides.

### Vendored engine artifact cache

`tool/build_agentos_bundle.sh` first looks for fixed vendor outputs under
`artifacts/<platform>/`, where `<platform>` is one of `linux-arm64`, `linux-x64`,
`darwin-arm64`, or `darwin-x64`. Each platform directory contains the two Rust
executables, a packaged DeepSeek Harness runtime, and a readable `manifest.env`.
The manifest records the last repository commit touching each vendor, its exact
Git tree hash, and the artifact SHA-256. A matching cache therefore avoids
rebuilding unchanged vendor packages.

The DeepSeek runtime contains platform-specific Node dependencies, so each
platform cache should be seeded on that platform; the script does not reuse a
macOS Node runtime as a Linux artifact.

A formal bundle build starts from a clean Git tree and emits separate
`source-revision`, `contract-version`, and `SHA256SUMS` files alongside
`server/` and `ui/`. These match the Embedded release verifier's input
format. The build may update the vendored binary cache; changes to other
source or build inputs during the build abort the release.

With `HARNESS_BUILD_ENGINE_ARTIFACTS=1`, only missing or stale vendor components
are rebuilt, and a successful build refreshes the platform cache. A normal build
also consumes a matching cache without setting that variable; when no cache is
available it retains the existing fallback to local `vendor/**/target` and
DeepSeek build outputs. Set `HARNESS_VENDOR_ARTIFACTS_UPDATE=0` to prevent a build
from writing the cache, or `HARNESS_VENDOR_ARTIFACTS_DIR` to use another cache
root.

Build the local cache from the pinned Codex, codex-relay, and DeepSeek Harness
submodules after cloning from GitHub.

```bash
git submodule update --init --recursive
HARNESS_BUILD_ENGINE_ARTIFACTS=1 ./tool/build_agentos_bundle.sh host
```

To advance all three pins to the branches recorded in `.gitmodules`, run
`git submodule update --remote vendor/codex vendor/codex-relay vendor/deepseek-harness`
and review the resulting gitlink changes. The platform manifest records each
submodule commit and the built artifact's SHA-256; cached artifacts are reused
only while those pins still match and the Harness checkout is clean.

## DeepSeek Harness ACP backend

The HTTP/SSE contract is also unchanged when the server uses the vendored
DeepSeek Harness Node runtime. The adapter runs its ACP profile over stdio and
bridges the selected AgentOS tools through a request-scoped loopback Streamable
HTTP MCP server:

`Harness HTTP/SSE → DeepSeekModelExecutor → dsh --profile acp (ACP/stdio) → AgentOS MCP bridge`

```bash
HARNESS_BACKEND=deepseek \
DEEPSEEK_BASE_URL='https://api.deepseek.com/v1' \
DEEPSEEK_API_KEY='...' \
dart run apps/harness_server/bin/server.dart
```

`DeepSeekAcpOptions` first uses a built `vendor/deepseek-harness/apps/cli/lib/bin.js`
when present, otherwise it falls back to `pnpm --dir vendor/deepseek-harness dsh
--profile acp`. The vendored runtime requires the Node version declared in its
`package.json` (currently Node 22.19+ or 24+), and its dependencies/build
artifacts must be prepared according to the vendored project's instructions.
The adapter searches `PATH` and common installation locations for a compatible
Node executable when the built bundle is used. Set `NODE_BIN` to select one
explicitly; an incompatible Node version produces an actionable startup error.
`DEEPSEEK_HARNESS_BIN`, `DEEPSEEK_HARNESS_COMMAND`,
`DEEPSEEK_HARNESS_ARGS`, `PNPM_BIN`, `DEEPSEEK_HARNESS_PROFILE`,
`DEEPSEEK_HARNESS_TIMEOUT_MS`, `DEEPSEEK_HARNESS_HOME`, `DSH_HOME`, and
`DEEPSEEK_HARNESS_EPHEMERAL` can override command, profile, timeout, and state
handling. `DEEPSEEK_MODEL` is only a label printed by the standalone demo;
the request `LLMConfig.model` and the routes advertised by DSH determine the
model used for a Run.

Harness sets `DSH_HOME` for its DeepSeek processes to
`~/.agentos-harness-dsh` by default. Put engine preferences in that directory's
`cordis.patch.yml`, or set `DSH_HOME` on the Harness host to use a different
directory. Set `DEEPSEEK_HARNESS_EPHEMERAL=true` without a configured home to
use temporary state. Existing DeepSeek sessions stay in their original
directories. AgentOS retains its conversation history and durable Run state.
The requested `LLMConfig.provider`/`model` is selected
through ACP config options, so switching between routes advertised by DSH does
not require editing a settings file. A Web Host only prewarms DeepSeek when
both process-level `DEEPSEEK_API_KEY` and `DEEPSEEK_BASE_URL` are present; when
the WebUI supplies endpoint/credentials in the current `LLMConfig`, ACP starts
on the first model request so those bindings are not lost. Process-level
bindings remain fixed after ACP initialization, so changing them requires a
new adapter process. A loopback OpenAI-compatible endpoint may omit an API key;
the adapter supplies an internal local credential reference only to satisfy
DSH's credential check. Remote or official DeepSeek endpoints still require a
real `DEEPSEEK_API_KEY`.

Only tools selected by the Harness `ToolPolicy` are mounted in the MCP bridge.
Calls still pass through the Engine's `ToolExecutionCoordinator`, including
argument validation, approval, receipts, idempotency, cancellation, and
side-effect status. ACP updates are folded back into the existing Harness event
stream; the HTTP/SSE layer does not need a provider-specific contract.

When a WebUI AgentOS ModelKit model is used with the DeepSeek engine, the UI
marks `deepseekSkipModelSelection` so an AgentOS model id is not mistaken for a
DSH route. ACP keeps its advertised default route while the request endpoint,
credentials, streaming, and reasoning settings still come from the selected
AgentOS LLM configuration. For a native request, either use a
`provider/model` pair advertised by DSH or set the same provider option
explicitly.

If ACP reports `stdout closed unexpectedly`, inspect the stderr detail included
in the error, verify the vendored build and Node version, and set `NODE_BIN` or
`DEEPSEEK_HARNESS_BIN` when desktop PATH discovery selects the wrong runtime.
If it reports a missing key, configure `DEEPSEEK_API_KEY` for a remote endpoint;
for a local gateway, set its loopback `DEEPSEEK_BASE_URL` in the WebUI LLM
configuration.

## Web test console

`web/` contains an independent Vite + React + TypeScript + Tailwind CSS console.
Its visual language references Codex desktop's neutral palette, layout proportions,
type scale, spacing, borders, and composer surface; its navigation and functionality remain
AgentOS Harness-specific. It connects to the current HTTP/SSE API and supports
streaming output, tool/plan events, approvals, pause/resume/stop controls, and
server-backed session history.

```bash
cd web
pnpm install
pnpm dev
```

This starts both the Dart Harness server (port `8080`) and the Vite frontend;
press `Ctrl+C` once to stop both. Open <http://127.0.0.1:5173>. The Vite dev
server proxies `/healthz` and `/v1` to `http://127.0.0.1:8080` by default. Set `VITE_HARNESS_API_URL` in
`web/.env.local` when the Harness server runs elsewhere. Model API keys stay on
the Dart server and are not stored by the browser UI. Set `VITE_AGENTOS_API_URL`
when the AgentOS ModelKit/ToolKit service runs somewhere other than its default
`http://127.0.0.1:8888`.
The native server separates ToolKit discovery/registration requests
(`AGENTOS_TOOLKIT_TIMEOUT_MS`, default 5000 ms) from tool execution
(`AGENTOS_TOOLKIT_CALL_TIMEOUT_MS`, default 300000 ms). Per-run tool deadlines
still apply, so a slow search is not cut off by the short catalog timeout.
Set `HARNESS_BACKEND=agentos`, `codex`, or `deepseek` before `pnpm dev` to
choose the initial server engine.
The WebUI's `Harness Engine` menu beside `Settings` in the lower-left corner
can switch between AgentOS Harness (the default), Codex, and DeepSeek Harness.
After confirmation, the server starts the candidate engine and performs any
available handshake before cutting over the engine behind the existing
HTTP/SSE service. A DeepSeek candidate with request-level credentials is
intentionally lazy-started and completes its ACP handshake on the first Run.
If the candidate fails during the switch, the UI shows a toast and keeps the
previous engine running. If a lazy DeepSeek handshake fails on the first Run,
that Run is marked failed and the error remains visible in its execution
history.

The web host stores each conversation's checkpoints and events in JSONL files
under the `sessions` directory next to its database. Codex and DeepSeek also
keep their native session logs, and the host retains the bindings needed to
resume them. The unified thread list is restored on startup, independently of
the selected engine. Model and tool idempotency receipts also use append-only
JSONL under `receipts/model` and `receipts/tool`. SQLite remains in use for
workspace settings, command queues and context artifacts; queued commands can
include user inputs. The browser keeps only transient UI state.

The JSONL adapter budgets 64 MiB of journal bytes for replay and a separate
32 MiB estimate for recently used writers (`maxAppendCacheBytes`). Each writer
keeps checkpoint state and a 1 MiB ID filter. Possible duplicates are checked
against the journal under lock. Cold opens, file changes, eviction, oversized
checkpoints or explicit history reads can require a fresh scan. The adapter's
`fullReplayCount` counts scans. Setting `maxCacheBytes` to zero disables both
tiers. These limits apply to cached state, not peak process memory.

Storage configuration is host-owned:

```bash
HARNESS_STORAGE_DRIVER=jsonl
HARNESS_DB_PATH=data/harness.sqlite3
HARNESS_DATABASE_URL=              # passed to a custom adapter when needed
HARNESS_DB_INCLUDE_SECRETS=false
```

The shipped demo uses the JSONL adapter. An embedding HTTP Host can
register a PostgreSQL or other SQL opener with `openHarnessStorage` using the
same `HarnessStorageConfig`; the Core/Dart SDK receives only its persistence,
queue, receipt, and lease contracts and does not depend on a database driver.

### Run Timeline

The console renders execution as a structured Run timeline rather than joining
reasoning, tool calls, and results into a Markdown message. Each streamed event
is reduced into a `Run -> RunItem[]` state model; items retain their own type,
status, timestamps, collapse state, content, arguments, and result value.

```text
Run
├─ Reasoning (streaming)
├─ Read package.json · 0.3s
├─ Search "OpenToolClient" · 0.8s
├─ Reasoning (streaming)
├─ Edit client.dart · 1.2s
└─ Final answer
```

- The Run timer starts when the user submits a prompt and updates while events
  arrive. Each tool call has an independent running/success/error/cancelled
  state and duration.
- Reasoning appears as soon as the first reasoning event arrives and appends
  deltas in place. Completed reasoning automatically becomes a compact summary;
  clicking it reveals the full text with a smooth collapse animation.
- Tool calls are collapsed by default and show the tool name, a short action
  description, status, and duration. Expanding one reveals structured
  arguments, process output, and the final tool result in contained viewers.
- The final answer is rendered after the execution history with stronger visual
  hierarchy. Once a Run completes, its history can collapse to a summary such
  as `Worked for 32s · 7 tool calls`; expanding the summary restores the full
  event order.
- The active item has the highest visual weight while completed items fade back.
  A manual item or timeline expansion is marked as user-controlled and remains
  open while later stream events arrive.
- The message viewport follows new events only while the reader is near the
  bottom. Scrolling upward opts out of forced following; returning to the
  bottom opts back in. Stable item keys and animated height transitions keep
  incremental updates from jumping the page.

## Runtime model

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

- A Thread is durable conversation and business state.
- A Turn is one user instruction.
- A Run is one execution instance of a Turn.
- A Step is a business unit inside a Run. It can be an Agent, Tool, approval,
  verification, parallel, retry, or human-input step.
- `AgentLoop` closes the model/function-call/tool-result/final-answer loop.
- The Engine owns command scheduling, Run state, planning, events, recovery,
  and control boundaries.

The component boundaries and recovery model are described in
[`docs/architecture.md`](architecture.md).

## Implemented capabilities

- `HarnessAgentLoop`: model responses, FunctionCalls, tool results, and final
  answers.
- `BudgetedToolSelector`: relevance scoring, allow/deny policy, schema-token
  budget, and exposed-tool count limit.
- `ToolApprovalMode` / `ToolRiskLevel`: Codex-like `ask`, `onRisk`, and
  `fullAccess` authorization modes with adapter-supplied risk classification.
- `ToolSearchIndex` / `IndexedToolSelector`: candidate retrieval before final
  policy and model registration budgeting for very large tool catalogs.
- `ToolDiscoveryPolicy` / `ToolDiscovery`: open catalogs expose two small,
  Harness-owned meta-tools, `harness_search_tools` and
  `harness_describe_tool`. The model can search by capability or inspect a
  schema; the Harness activates matches in the next turn while preserving
  ToolPolicy, Skill scope, schema budgets, `maxExposedTools`, and approval
  boundaries. A Skill with an explicit allow-list remains a closed scope and
  does not expose catalog discovery automatically.
- `BudgetedContextManager`: context-window and token-budget calculation,
  history compaction, and optional artifact externalization.
- `ArtifactBackedContextManager`: stores omitted messages in a
  `ContextArtifactStore` and retrieves them only by explicit artifact IDs;
  `ContextArtifactMaintenance` provides bounded listing and explicit deletion
  for host cleanup jobs.
- `SemanticContextManager` / `ContextSummarizer`: bounded semantic compaction
  with a deterministic extractive fallback, persisted summary artifacts, and
  optional host-provided artifact search through `ContextArtifactRetriever`.
  Semantic retrieval is explicit (`contextQuery` or `retrieveArtifactIds`) so
  a host does not silently inject unrelated history into a Run.
- `HarnessPlanner` / `LLMPlanner` / `AdaptiveHarnessPlanner` /
  `DependencyPlanExecutor`: an opt-in structured-JSON LLM planner with
  catalog/policy/Skill/DAG validation, plus an optional bounded critic and
  dynamic re-plan loop. The Engine caps plan replacements, preserves only
  completed steps whose definitions are unchanged, and emits
  `plan.critique_started`, `plan.critiqued`, `plan.replanning`, and
  `plan.revised` lifecycle events. `RuleBasedPlanner` remains the offline
  default.
- `StepAttempt` / `RetryPolicy` / `PlanDataBindingResolver`: durable attempt
  lifecycle for every plan step, resume-safe reuse of an unfinished attempt,
  bounded exponential backoff with jitter, and explicit `$steps.<stepId>`
  bindings for structured upstream data, output, status, or error fields.
- `PlanStepOutputContract`: an optional serializable JSON-schema subset for
  accepting or rejecting a completed Step's structured data or text output;
  violations become a structured `plan_step_output_invalid` failure.
- `HumanInputCoordinator` / `ResolveHumanInput`: durable, expiring, optionally
  binding-checked human-input steps that can be paused, resumed, or resolved
  before a resumed Run. Pausing cancels the waiter but retains the pending
  request; expiry produces an explicit failed result. UI, approver identity,
  and business forms remain host concerns.
- `ComplexityPolicy` / `HeuristicComplexityPolicy`: deterministic task
  complexity classification that persists the decision and applies stricter
  or broader execution caps without exceeding the caller's limits. Complex
  work is marked eligible for adaptive planning; an `LLMPlanner` automatically
  uses the bounded critic/re-plan loop for that tier, while simple and standard
  work stays one-shot. A custom policy can keep a strict one-request contract.
- `RunLimits.maxTotalInputTokens` / `maxTotalOutputTokens` /
  `maxTotalTokens`: cumulative per-Run model usage ceilings. The Engine
  aggregates provider usage, persists the counters in the checkpoint, clamps
  the remaining output budget before each provider call, and fails closed with
  `run_token_budget_exceeded` when a ceiling is crossed. Supplying a
  `ModelInputTokenEstimator` also enables pre-call input admission; provider
  usage is validated for non-negative and internally consistent counts. A
  strict reliability profile requires that estimator whenever a hard input or
  total-token ceiling is configured, rejecting the Run with
  `reliability_configuration_invalid` before the provider call. It also fails
  closed with `model_usage_incomplete` when the provider omits a usage field
  needed by a configured hard ceiling; the compatible profile may validate
  input usage after the response.
- `ToolExecutionCoordinator` / `ToolReceiptStore`: stable idempotency keys,
  durable pending/completed/unknown/retryable receipts, completed-result
  replay, and a fail-closed reconciliation boundary for uncertain side
  effects, including an explicit host reconciliation API. Only an explicitly
  retryable receipt proven to have no started side effect may be executed
  again. `HarnessReceiptReader` / `HarnessReceiptMaintenance` expose
  structured read/list/purge operations. Provider idempotency can be required
  for strict exactly-once claims; lease fencing can also be required so
  providers reject calls from stale Run owners; domain compensation is
  explicit and adapter-owned. New receipts include a canonical arguments hash
  so `ReplayToolRouter` can reject a result recorded for different input.
- `LeasedCommandQueue` / `RunLeaseStore`: claim/renew/ack/release semantics
  for commands and Run ownership, with expiry recovery and ownership-loss
  events, delivery attempts, exponential backoff, dead-letter retention, and
  operator-safe `DeadLetterReplayQueue` requeue with a new command ID.
- `ModelExecutionCoordinator` / `ModelCallReceiptStore`: stable model-call
  receipt identity, completed-response replay, fail-closed recovery after an
  unknown/timeout call, and explicit reconciliation without sending a second
  provider request. Model receipts also support the explicit retryable recovery
  path. `ModelRetryPolicy` only retries adapter-marked failures that prove the
  provider did not accept the request; ambiguous timeouts and cancellations
  remain unknown. `ReplayModelExecutor` and `ReplayToolRouter` provide
  deterministic, fail-closed playback from completed receipts without
  contacting live providers.
- `HarnessReplayBundle`: versioned capture/export/import of a Run's completed
  model/tool receipts and optional event slice, with factories for deterministic
  replay adapters. Bundles keep request/argument hashes rather than a second
  raw request copy.
- `HarnessEvaluationRunner` / `HarnessEvaluationRegression`: Replay-driven
  case assertions and baseline-vs-candidate checks for correctness, event
  contracts, model/tool-call counts, token totals, and elapsed time. The
  executor remains host-supplied so the same cases can run against an in-memory
  engine, a restored checkpoint, or a captured Replay bundle.
- `RunAdmissionController` / `AdmissionWaitPolicy`: optional hard global/actor
  concurrency and conservative token/tool-call reservations before model or
  tool execution. With waiting explicitly enabled, a
  `WaitableRunAdmissionController` provides FIFO capacity waiting, the Run
  enters `waitingForAdmission`, observes pause/cancel, and times out through a
  retryable boundary while emitting `run.admission_waiting` and
  `run.admission_acquired`; the compatible default remains fail-fast. Restored
  admission waiters are conservatively paused and require explicit resume.
- `HarnessMetricsSink` / `InMemoryHarnessMetrics`: low-cardinality lifecycle
  metrics for admission waiting/rejection and wait duration, budget rejection,
  planner re-plan/revision, recovery pause, contract drift, failures, and
  terminal Runs; hosts can bridge this to their own telemetry system.
- `RunContractDriftPolicy` / `RunContractFingerprint`: optional resume-time
  detection of changes to the bound model config, effective limits, tool
  catalog/policy, Skill activation, planner identity, and Harness reliability
  policy. `report` records and accepts the new contract; `fail` stops before
  external work. An explicit `RebindPausedRun` establishes a fresh contract.
- `InMemoryHarnessEngine`: command queue, event replay, stop, pause/resume,
  atomic latest-turn edit-and-resend, draft queue controls, model configuration
  changes, and default tool-policy changes for pending Turns.
- `HarnessPersistence` / `PersistentEventBus`: pluggable checkpoints, event
  journal, reconnect replay, schema-version checks, recovery invariants, and
  an optional checkpoint migration hook. `EventCompactionStore` supports
  explicit event retention cutoffs and reports `EventReplayGap` for stale
  cursors. `HarnessAdapterConformance` provides reusable contract checks for
  persistence, queue, tool-receipt, and model-receipt adapters.
- `HarnessEngineLifecycle` / `HarnessDrainResult`: a graceful drain boundary
  that stops new work, leaves queued commands durable, waits for active Runs to
  reach a safe point, and reports a bounded timeout before shutdown. The
  existing immediate `dispose()` remains available for forceful teardown.
- `HarnessOperationalReader` / `HarnessOperationalSnapshot`: a non-secret
  operator snapshot of lifecycle state, active/paused/waiting Runs, queued
  commands, and unresolved receipts; the HTTP edge exposes it at
  `GET /v1/ops/snapshot` when the Engine implements the reader.
- `HarnessCheckpointMigrationChain`: contiguous, fail-closed checkpoint
  migrations with exact version checks and invariant validation. Configure the
  chain on a persistence adapter or pass it to `restoreFrom`.
- `HarnessClock` / `ManualHarnessClock`: injectable retry, queue-lease,
  admission, approval/human-input, model/tool/Planner execution, and Run
  deadline timing for deterministic schedulers and tests; production defaults
  use the system clock.
- `HarnessReliabilityProfile.strictCost` / `.strict`: opt-in fail-closed
  profiles. The former requires a `ModelInputTokenEstimator` and complete
  provider usage for hard cumulative token ceilings; the latter also requires
  atomic event/checkpoint commits, Run-lease verification, model/tool fencing,
  side-effect receipts, and strict recovery decoding. Missing capabilities
  reject execution instead of implying exactly-once.
- `EventReplayGap` / `EventStreamOverflow`: explicit errors for stale cursors
  and overrun subscribers when event history or per-subscriber buffers are
  bounded. `HarnessResultReader` supports result/snapshot lookup after a
  restored Engine is reattached. `HarnessRunSummaryReader` and
  `HarnessRunSummary` provide a durable, low-cost Run summary with step/tool/
  model counts, token totals, timing, admission wait, contract fingerprint,
  and terminal error code.
- `JsonFileHarnessPersistence` / `JsonFileCommandQueue`: atomic local
  checkpoints, JSONL events, idempotent tool/model receipts, persistent
  commands, strict event de-duplication, DLQ replay, and secret-redacted
  defaults.
- `JsonFileApprovalCoordinator`: durable approval requests and decisions that
  can be resolved from a separate local process, with expiry and optional
  request/decision binding checks.
- `FileSystemSkillCatalog` / `FileSystemSkillLoader`: local `SKILL.md`
  discovery and lazy resource loading.
- `OpenToolDaemonCatalog` / `OpenToolDaemonRuntime`: direct
  `opentool_daemon` discovery, loading, invocation, and SSE handling.
- `OpenToolControlPlane`: application-provided OpenTool list/inspect/start/stop
  operations, including Skill dependency startup.
- `ModelCapabilities` / `ModelCapabilityResolver`: application-provided
  snapshots for context window, image, Reasoning, Tool Call, and streaming
  support.
- `ModelProfile` / `ModelRegistry` / `ModelSelector` /
  `WeightedModelSelector`: optional deterministic routing over host-supplied
  model capabilities, role allow-lists, availability/load, quality,
  reliability, expected latency, relative cost multipliers, security facts,
  and rate limits. Selection and failed-model quarantine are persisted per Run
  and per Agent step, so recovery does not silently choose a different model
  for an existing call.
- `ModelRoutingPolicy` / `ModelRateController` /
  `AdaptiveModelRateController`: optional cost/latency/security/failover
  policy and process-local concurrency/rate/performance feedback. Observed
  performance can be fed back into weighted selection with an explicit sample
  threshold and degradation boundary. Provider rate limits are hints; a host
  can replace the controller for shared quota ownership.
- `ModelProviderFailure`: normalized transient, rate-limit, quota, billing,
  authentication, context, and availability outcomes. Only adapter-confirmed
  safe failures can trigger automatic failover; ambiguous model calls remain
  receipt-reconciliation boundaries.
- `AgentMessage.contentParts`: provider-neutral text and image content using
  URL, base64, or application-owned asset references.
- `HarnessEventProjector`: projection of internal events into the public
  `{type, data}` SSE event shape.
- `HarnessHttpServer`: HTTP start/command/result endpoints and Harness SSE.
- `HarnessProcessLogFormatter` / `HarnessTraceTextFormatter`: human-readable
  lifecycle logs and boundary-level send/receive logs.
- `HarnessTraceFileSink`: append-only, line-oriented `.log` output for traces.
- `DartOpenAIModelExecutor`: `dart_openai_sdk` adapter with OpenAI-compatible
  base URLs, key resolution, streaming text, Reasoning, FunctionCall
  aggregation, usage, and best-effort cancellation of owned HTTP requests.
- `HarnessUsageHook`: external usage, duration, and status observation without
  binding the core to a pricing model.
- `HarnessUsageAccumulator`: per-Run token, model/tool count, status, and
  duration summaries without price calculation. `HarnessTraceRedactor` adds a
  host-provided second redaction stage after built-in credential scrubbing.

Cancellation is intentionally honest: `CancellableModelExecutor` and
`CancellableToolRouter` can abort local/provider work when the adapter supports
it, but they cannot undo a remote side effect that was already accepted. Such
tool calls are recorded as `cancelled` with `sideEffectStatus: unknown`; a
runtime should expose an idempotent, domain-specific compensation action when
business rollback is required.

## Skills

Skills are first-class Harness capability modules, not aliases for tools. A
request expresses intent through `SkillSelectionSpec`; the Engine resolves it
at the Turn boundary into a versioned `SkillActivation`:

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
    goal: 'Research and summarize a topic',
    llmConfig: config,
    skillSelection: const SkillSelectionSpec(
      required: [SkillReference(skillId: 'research.web')],
    ),
  ),
);
```

The native `SKILL.md` catalog follows Agent Skills front matter such as
`name`, `description`, `metadata`, and `allowed-tools`. Harness OpenTool
dependencies use a namespaced key inside the standard `metadata` map; the
value is a JSON string:

```yaml
metadata:
  com.opentool-hub.dependencies: '[{"provider":"opentool","toolId":"vision-tool","functions":["describe"],"required":true,"autoStart":true}]'
```

A Skill's tool scope is intersected with the global `ToolPolicy`, tool
selection, and schema budgets; the global policy remains authoritative. Skill
versions, hashes, resources, and tool dependencies are included in events,
results, and checkpoints. A resumed Run uses its saved Skill revision rather
than silently switching to the catalog's latest revision.

## Tool selection and context windows

Tool selection occurs before a model request is built:

```text
Complete ToolCatalog
  → ToolSearchIndex / IndexedToolSelector
  → ToolPolicy and Skill tool scope
  → relevance ranking
  → schema-token budget
  → maxExposedTools
  → ModelExecutor
```

For a large catalog, the model does not need every function name in context or
need to guess an unexposed name. An open catalog also receives
`harness_search_tools` / `harness_describe_tool`. Results contain only tools
that are currently allowed and available; a match receives its full schema in
the next model request. Discovery is handled inside the Harness, never sent
through the remote `ToolRouter`, and cannot bypass allow/deny or approval
boundaries. Discovery calls and activations are recorded through the ordinary
tool lifecycle events and `ToolCallRecord`.

```text
Small meta-tool set
  → model searches/describes a capability
  → Harness filters and activates matches
  → next request exposes full schemas for activated tools
  → ordinary FunctionCall / ToolRouter / approval flow
```

`ContextManager` owns the model-window decision. When the window is too small,
history is compacted. With `ArtifactBackedContextManager`, removed content is
written to `ContextArtifactStore` and can later be requested by
`retrieveArtifactIds`. `SemanticContextManager` adds a bounded summary and
optional lexical/vector/remote retrieval adapter; the default summary is
extractive and makes no extra model call. Context budgets, artifact references,
summary/retrieval metadata, and compaction events remain part of Run state.

## Model capabilities and multimodal input

The Harness does not depend directly on `agentos_dart.modelkit`. An application
can map modelkit or its own registry into `ModelCapabilities`:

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

`ModelCapabilities.contextWindowSize` is required. Image input is accepted
only when the resolved capability snapshot contains
`AgentInputModality.image`; `DartOpenAISdkTransport` maps URL/base64 images to
OpenAI-compatible `image_url` content. Application asset IDs must be resolved
by an application-owned provider adapter. The public capability name is
`supportsReasoning`; the core does not use `supportsThinking`.

### Auxiliary vision for tool screenshots

Vision Model settings offer Automatic, a fixed model, and Off. Automatic uses
catalog order to pick the first enabled inference-pool model that accepts images
and outputs text. Auxiliary calls currently support the AgentOS Harness engine
with AgentOS models; manual endpoints and other engines do not enable them.

CUA/MCP tool images are stored as resources in the current Run checkpoint, outside
text truncation. Tool text contains image IDs instead of base64. Vision-capable
main models receive images directly. Text-only main models can call
`harness_inspect_image(imageId, question)` for textual observations from the
auxiliary model. It has no tools and inherits the account endpoint, cancellation,
timeouts, and cumulative token budget. Tool events identify the selected model
and result. Missing models produce an explicit error. Resource IDs survive Run
resume but are not a cross-thread file API. Uploaded attachments still follow
the existing main-model image capability checks.

For local paths and stored tool images above 8 MiB, still PNG and JPEG are processed
in a cancellable isolate into a PNG copy with a maximum 1600-pixel side and 4 MiB
output. This leaves room for base64 and JSON request overhead, though upstream
providers can impose smaller limits. The original is never modified and no
temporary image files are created.
Sources are limited to 128 MiB and 40 million pixels, with bounded PNG inflation,
time and concurrent processing. GIF/WebP and animated PNG cannot yet be resized;
they remain directly sent up to 20 MiB and can still exceed provider limits.
Larger unsupported or unsafe inputs return an explicit error. Workspace access checks still
apply. The result's `image` metadata identifies the submitted width, height and
coordinate space; resized images also include original dimensions and whether
orientation was applied. Coordinates refer to the submitted image, not the
original or the screen. Unreported model usage remains unknown, not zero.

## Stop, pause, resume, resend, and model changes

Control commands have higher priority than work commands:

- `StopTurn` stops a Turn at a cooperative safe point.
- `PauseRun` / `ResumeRun` preserve the current model/tool state and require an
  explicit resume.
- `EditAndResend` supersedes the original Turn and queues a replacement with
  new input.
- `EditLatestAndResend` resolves the newest pending, active, paused, or terminal
  instruction inside the Harness. Pass `expectedTurnId` when a UI needs an
  optimistic-concurrency guard against editing a newer instruction by mistake.
  A paused Run is superseded safely; a terminal Run is preserved and receives a
  new child Turn because completed external side effects cannot be rolled back.
- `SubmitTurn.queueMode` supports `append` (normal FIFO work), `insertNext`
  (dispatchable ahead of appended work), and `draft` (durable but never
  dispatched). `PromoteDraft`, `ReorderDraft`, and `DiscardDraft` manage that
  lifecycle. The built-in in-memory and JSON queues persist the draft state;
  custom host queues can implement `DraftCommandQueue` for the same controls.
- `UpdateDefaultLLMConfig` updates future Turns, pending Turns, or one specific
  pending Turn.
- `RebindPausedRun` binds a new `LLMConfig` before resume, including a new
  model, context window, and output budget.

Without a `ModelSelector`, each Run binds its own `LLMConfig` when it starts.
With a selector, that config is the initial entry binding and the Engine may
persist separate Planner, Worker, and Verifier bindings for the Run. A default
configuration update does not silently mutate a running Run; a queued Turn
resolves the latest applicable configuration when it begins. An explicit
`RebindPausedRun` clears prior role selections and starts a new selection
boundary on resume.

## Approval modes and user audit

Tool authorization is a Harness policy, independent of the model
implementation:

| Mode | Behavior |
| --- | --- |
| `ToolApprovalMode.ask` | Require an approval for every model or plan tool call. |
| `ToolApprovalMode.onRisk` | Automatically allow `safe` calls and ask for `potentiallyUnsafe` or `dangerous` calls. This is the default. |
| `ToolApprovalMode.fullAccess` | Skip the interactive approval gate. The allow/deny lists still apply. |

The catalog adapter marks each `ToolDefinition` with `ToolRiskLevel`. The
OpenTool daemon adapter keeps the legacy `isSideEffect` callback and also
accepts a more precise `riskLevel` callback. A file write, network request,
or other externally visible action should be classified at least
`potentiallyUnsafe`.

```dart
final handle = await engine.start(
  HarnessRequest(
    requestId: 'request-1',
    actorId: 'alice',
    goal: 'Update the report',
    llmConfig: config,
    toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.onRisk),
  ),
);

// The UI receives approval.required through the normal event/SSE stream.
await engine.submit(
  ResolveApproval(
    commandId: 'approval-1',
    threadId: 'thread-1',
    actorId: 'reviewer-1',
    targetRunId: handle.runId,
    callId: 'call-1',
    approved: true,
    reason: 'Approved by the user',
  ),
);
```

Use `UpdateDefaultToolPolicy` to change the session default for future or
already queued Turns. A running Turn keeps the policy snapshot it started
with. `HarnessAuditSink` receives command submissions, authorization requests
and decisions, and tool execution lifecycle records. On the HTTP edge,
configure `HarnessHttpServer.actorIdResolver` to map the authenticated token
to a stable user identity; a request-body `actorId` is overridden when that
resolver is configured.

## Events and HTTP API

Harness events include planning, context, approval, configuration, and Skill
lifecycles. The public SSE projection has this shape:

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
  "data": {"output": "done"}
}
```

The HTTP server uses the same event DTO over SSE. Clients reconnect with
`afterSequence` and can filter a Thread stream by `runId`. See the complete
route, request, command, SSE, result, and error documentation:

- [API.md](../API.md)
- [API-zh_CN.md](../API-zh_CN.md)

## Logs and observability

Process logs are a readable projection of lifecycle events. Wire traces show
what was sent and received at Harness, Model, Tool, HTTP, and SSE boundaries.
Both use conventional application-log records:

```text
2026-09-03T03:00:15.126Z DEBUG [client-wire] OUT http.request scope=run-2 payload={...}
2026-09-03T03:00:15.153Z DEBUG [server-http] IN http.request scope=thread-1 payload={...}
2026-09-03T03:00:15.176Z DEBUG [server-engine] OUT model.request scope=run-2/turn-1 payload={...}
2026-09-03T03:00:29.007Z INFO [harness-process] seq=12 scope=run-2/turn-1 type=run.completed Run completed: done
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

Audit is a separate structured sink for authorization and accountability; it
is not a replacement for the resumable event stream. Audit records contain
`actorId`, `decision`, `approvalMode`, and `riskLevel` when applicable. The
core does not persist or query an audit database, so the host chooses the
retention, redaction, and access-control policy.

Trace payloads are retained by default but long values are bounded and API
keys, authorization values, tokens, and passwords are redacted. Model token
deltas are disabled by default; enable them for development with
`HarnessTraceOptions(includeModelDeltas: true)`.

## Persistence and recovery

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

On restore, an unfinished Run that may have been calling a model or tool,
including a Run waiting for admission capacity, is conservatively changed to
`paused`; the Engine does not automatically repeat a possibly side-effecting
call. The application must send `ResumeRun`. When the
configured persistence also implements `ToolReceiptStore`,
`ModelCallReceiptStore`, and `RunLeaseStore`, the Engine replays completed
tool/model calls, blocks pending/unknown calls until reconciliation, and renews
Run ownership. The
JSON adapter uses atomic files plus local-host locks, defaults to omitting
credentials, and persists command retries/DLQ state. Use
`JsonFileApprovalCoordinator` when approval must survive a worker restart. A
multi-host deployment should provide these ports with transactional storage,
distributed leases, and an authenticated actor/approval boundary.

## OpenAI-compatible and OpenTool example

```bash
OPENAI_API_KEY='...' \
OPENAI_BASE_URL='https://api.openai.com/v1' \
OPENAI_MODEL='gpt-4o-mini' \
dart run example/openai_opentool.dart 'Use the weather OpenTool and summarize the result'
```

A local LM Studio-style endpoint can omit the API key:

```bash
OPENAI_BASE_URL='http://127.0.0.1:1234' \
OPENAI_MODEL='qwen3.5-4b' \
dart run example/openai_opentool.dart 'Run a small tool test and summarize it'
```

The example defaults to an `opentool_daemon` at `127.0.0.1:19627`; override it
with `OPENTOOL_DAEMON_HOST` and `OPENTOOL_DAEMON_PORT`. Prefer an application
key resolver or secret manager so credentials do not enter checkpoints or
logs.

## Current non-goals

- Core does not bind a model vendor, database, billing system, or OpenTool
  process manager.
- The HTTP edge is a small `dart:io` server. TLS termination, reverse proxy,
  CORS, rate limiting, and production authentication belong to deployment.
- The default Engine, event bus, and HTTP result registry are process-local;
  durable JSON or a host-provided persistence adapter must be composed
  explicitly. A restored Engine implementing `HarnessResultReader` can serve
  result/snapshot reads after reattachment. JSON file locks do not provide
  cross-host coordination.

## Development verification

```bash
dart analyze .
dart test
(cd web && pnpm build)
```

The repository is validated with the Dart SDK bundled with Flutter. Static
analysis and the WebUI production build should pass before shipping. The
Client → HTTP Server → local OpenAI-compatible model path has been exercised
end to end. The WebUI DeepSeek path has also been smoke-tested with a streamed
local final answer and a separate streamed run that emitted tool events.

### Web / Desktop skill library

AgentOS, Codex, and DeepSeek share the host skill library. Import local directories
in **Settings → Skills**, enable or disable skills, and toggle automatic matching.
Configuration persists in a `.skills.json` file alongside Harness settings.
Missing directories do not prevent host startup and are reported in Settings.

Type `$` to select a skill (arrow keys, Enter/Tab, Escape). Recognized IDs become
required skills for that turn. Automatic selection uses the shared contextual Skill Router, with bounded metadata matching as fallback;
models can discover and activate additional skills during a task through
`harness_skills_list` and `harness_skills_load`. The resource tool
`harness_skills_read_resource` reads declared resources of active skills.
Files under `references/`, `scripts/`, and `assets/` are indexed automatically.
Script execution uses existing tools and authorization.

Dynamic activation retains existing skills and enforces dependencies, exclusions,
activation limits, instruction budgets, and tool policy. Activation events drive
the UI and bindings persist with checkpoints. Codex receives current system
context on reused sessions and starts a fresh provider session with full context
when the tool schema changes.

`GET /v1/skills` lists available metadata without local paths. The app-authorized
`GET`/`PUT /admin/api/harness/skills` endpoint reads or updates
`{roots, disabledSkillIds, automatic}`, using the same authorization as tool settings.

The host compiles five built-in workflows: `harness.research`, `harness.writing`,
`harness.code-review`, `harness.debugging`, and `harness.data-analysis`. They are
available on first launch without directories or downloads, labeled **Built-in**
in Settings, and can be disabled individually. Disabled IDs and automatic-selection
preferences persist across restarts and upgrades. Built-ins provide instructions,
not external tools, credentials, or additional permissions.


### Contextual Skill Router

All three Web host backends share a metadata-only semantic preflight using the selected
model's explicit HTTP configuration. It reads bounded recent dialogue and task summaries,
considers at most 24 candidates, and selects zero to three automatic skills. Skill bodies
are loaded only after selection. Native-only configurations without an HTTP endpoint use
contextual matching instead of guessing a service endpoint.

Routing runs at task entry and host-controlled model boundaries, caches unchanged inputs
with a durable fingerprint, and can remove automatic skills as steps change. User-required
and explicitly acquired skills remain pinned. Routing metadata and pins survive checkpoints;
the UI exposes the selection reason on skill-label hover. Independent routing receipts and
usage share the Run budget and ownership boundary. The preflight has no tools, supports
pause/cancel, and uses a 1.5-second decision-model stage followed, when needed, by a five-second main-model stage. Malformed decisions and availability failures
fall back; execution controls and hard budgets still propagate. Codex rotates provider
sessions when skill context changes; DeepSeek already creates fresh ACP sessions per host
call. Provider-internal steps can acquire skills using the shared management tools.


AgentOS Harness prefers the enabled decision model for skill routing, using one
batched System One scoring request. Without a decision selection it uses the main
model; unavailable or invalid decisions fall back to main-model routing and then
contextual matching. Completed decision usage, including invalid rankings, shares
Run budgets and durable receipts. The tool-ranking switch is independent of skill
routing. This decision-model path is injected only into AgentOS Harness. Codex and
DeepSeek do not forward or consume decision-model configuration and retain their
existing skill execution paths.

# Harness Architecture

## Design principles

1. The Harness owns the Agent runtime and complex business orchestration.
2. `LLMConfig` remains the provider binding entry point. Optional
   `ModelProfile` / `ModelSelector` routing adds a host-defined model identity
   without coupling the core to a provider catalog.
3. OpenTool types define tool calls and returns; `opentool_daemon` owns tool
   process lifecycle and execution.
4. A Thread is durable conversation state. A Turn is one user command. A Run
   is one execution of a Turn. A Step is a business unit inside a Run.
5. A Skill is a first-class Harness capability module rather than a Tool alias:
   manifest, instructions, resources, tool scope, policy, and a versioned
   activation snapshot. A `SKILL.md` file is only one native packaging adapter.
6. Harness events have a stable internal envelope and a public SSE projection.

## Package and library boundaries

The repository currently uses one Dart package with role-specific public
libraries. This keeps the initial release and versioning simple while making
the dependency direction explicit:

```text
agentos_harness_native  ─┐
agentos_harness_server  ─┼──> agentos_harness_core
agentos_harness_client  ─┘
```

`agentos_harness_core.dart` exports the Harness loop, planner, context,
control, events, persistence ports, and model/tool ports. It does not export
`dart:io`, `dart_openai_sdk`, `opentool_daemon`, or the HTTP server.
`agentos_harness.dart` is the Native aggregate for applications that want the
Core runtime and native adapters from one import.
`agentos_harness_native.dart` re-exports Core and adds the OpenAI-compatible
model adapter, OpenTool daemon adapter, filesystem stores, and the local
`SKILL.md` catalog/loader.
`agentos_harness_server.dart` exports only the HTTP/SSE edge; a hosting app
composes it with Core or Native. `agentos_harness_client.dart` contains the
remote HTTP/SSE transport and decodes the public Harness event shape; it
never imports the Server implementation.

The separate `apps/harness_server` directory is for deployment composition,
not Harness business logic. If the Server later needs independent publishing
or the Client must avoid resolving native dependencies, these entrypoint
boundaries can be extracted into separate pub packages without changing the
internal Harness concepts.

## Execution boundaries

```text
CommandProcessor
  → CommandQueue
  → ThreadManager / TurnManager
  → RunController
  → AgentOrchestrator
  → SkillCoordinator
  → ComplexityPolicy / ModelSelector
  → Planner
  → AgentLoop
  → ModelExecutor
  → ToolSelector / ToolRouter
  → OpenToolRuntime
```

The current process-local implementation is `InMemoryHarnessEngine`. It owns
the command scheduler, planner, plan executor, run lifecycle, and persistence
coordination, while `HarnessAgentLoop` owns only the model/tool iteration.
`OpenToolDaemonCatalog` and `OpenToolDaemonRuntime` are adapters at the
OpenTool boundary; they are not embedded in the loop. `HarnessHttpServer` is
an optional `dart:io` edge over the same Engine boundary.

`RuleBasedPlanner` is the deterministic offline default. `LLMPlanner` sends one
tool-free model request for a strict JSON plan and fails closed unless every
step is within the current catalog, `ToolPolicy`, Skill scope, step/DAG limits,
and dependency graph. Set `adaptivePlanningEnabled` to opt into the Engine's
bounded `plan → critic → execute → observe → re-plan` loop. The critic can
accept or replace the initial plan; runtime observations can continue,
complete, fail, or replace a plan. `maxPlanRevisions` prevents an unbounded
model-controlled loop, and a replacement reuses only completed steps whose
step definitions are unchanged. The Engine still owns the final plan
execution boundary, so an LLM cannot bypass those checks by emitting a tool
name directly.

## Context boundaries

```text
RunState       complete durable business state
PlanState      dependency/attempt/result state for every Step
StepContext    state relevant to the current step
ModelContext   token-budgeted request sent to the model
```

`ContextManager` is the boundary that decides what fits in the current model
window. `BudgetedContextManager` compacts synchronously; an
`ArtifactBackedContextManager` stores omitted messages in a caller-provided
`ContextArtifactStore` and retrieves only IDs explicitly placed in
`retrieveArtifactIds`. `SemanticContextManager` adds a separate, bounded
summary budget and an optional `ContextArtifactRetriever`; its default
`ExtractiveContextSummarizer` does not make another model request. Query-based
retrieval remains explicit through `contextQuery`, and all summary/retrieval
artifact IDs are returned in the `ContextSnapshot` and compaction event.

Skill instructions enter this boundary as `ContextContribution` objects, not
as durable conversation messages. Required Skill instructions remain anchors
during compaction; optional resources are loaded separately and compete for
the same context budget when materialized.

## Event namespaces

```text
run.*
plan.*
turn.*
step.*
agent.*
tool.*
context.*
command.*
approval.*
config.*
skill.*
```

Each event has a stable envelope with IDs, a per-thread sequence, a lifecycle,
and a structured payload. `HarnessEventProjector` maps this internal event to
the public `{type, data}` notification shape; `HarnessEngine.subscribeEvents`
and `HarnessRunHandle.harnessEvents` are the convenience boundaries.

The event bus replays history before joining the live stream and buffers the
transition so a subscriber does not miss events between replay and live
delivery. A bounded history reports `EventReplayGap` for a cursor older than
the retained range; a bounded subscriber buffer reports `EventStreamOverflow`
instead of silently dropping live events. Event sequence assignment remains
an Engine concern; model adapters send events through the Engine sink.

Completed model/tool receipts can be captured in a `HarnessReplayBundle` and
played back through fail-closed replay adapters. `HarnessEvaluationRunner`
builds deterministic case reports on top of that boundary, while
`HarnessEvaluationRegression` compares correctness, event, usage, and elapsed
time aggregates against a baseline. The executor and storage remain host
provided; the core owns the assertion and regression contract.

## Control, configuration, approval, and recovery

Control commands have priority over work commands. A running AgentLoop checks
cooperative safe points for pause and cancellation. Pausing preserves the
current message/tool-call state; resuming re-enters the same Run with the
preserved state. An edit-and-resend supersedes the old Turn and queues a new
Turn with a parent reference.

`RunLimits.maxDuration`, `modelTimeout`, and `toolTimeout` are enforced at the
Engine/AgentLoop boundary. A model request receives `ExecutionControl`; stream
adapters can stop at the next chunk, `CancellableModelExecutor` can abort an
adapter-owned request, and a `CancellableToolRouter` can forward best-effort
cancellation to a runtime. Cancellation races the active operation and the
Engine records an in-flight tool as `cancelled` with
`sideEffectStatus: unknown`. A timeout or cancellation cannot undo a side
effect that a provider has already accepted, so side-effecting tools should be
idempotent and expose domain-specific compensation when necessary.

`ModelExecutionCoordinator` adds the corresponding Harness-side fence for
model calls. Each request has a stable idempotency key and a durable
`ModelCallReceipt`; a completed response is replayed without calling the
provider again. A timeout, cancellation, or process failure leaves the receipt
unknown/pending and recovery fails closed until a
`ModelCallReceiptReconciliationStore` explicitly resolves it. This prevents
the Harness from claiming provider-side idempotency that the adapter does not
actually provide.
`ModelRetryPolicy` is an opt-in bounded retry layer for adapter-marked failures
that prove the provider did not accept the request; ambiguous errors continue
to produce an unknown receipt and are never retried automatically.

Before Skill resolution and planning, the Engine asks a `ComplexityPolicy` to
classify the request. The default heuristic is deterministic and does not
consume an LLM call. Its persisted `ComplexityDecision` applies only caps to
the caller's `RunLimits`, so simple work can finish with fewer turns/tool
calls while complex work keeps a larger budget. A custom policy can replace
the heuristic. With the built-in `LLMPlanner`, the complex profile
automatically enables the bounded critic/re-plan loop; simple and standard
work remain one-shot. A custom policy can keep a strict one-request contract.
The optional `maxTotalInputTokens`, `maxTotalOutputTokens`, and
`maxTotalTokens` limits are cumulative per Run; observed usage is checkpointed
and a ceiling breach terminates the Run with `run_token_budget_exceeded`.
Before a provider call, the Engine always clamps the request's output budget
to the remaining output/total allowance. An embedding can also provide a
`ModelInputTokenEstimator` (an exact provider tokenizer or a conservative
estimate) to reject an input that cannot fit before sending it; without an
estimator, input usage is checked after the provider response. In the
`HarnessReliabilityProfile.strictCost` or `.strict` profile, a hard input or
total-token ceiling additionally requires
the estimator before the Run is admitted; otherwise composition fails closed
with `reliability_configuration_invalid`. Provider usage is validated for
non-negative and internally consistent counts before it is persisted or added
to the Run total. Strict cost mode also requires every usage field needed by a
configured hard ceiling; an omitted field produces `model_usage_incomplete`
instead of being counted as zero.

Model selection remains a host-catalog boundary with a deterministic weighted
baseline. `AdaptiveModelRateController` records bounded latency, throughput,
and success-rate samples; when `adaptToObservedPerformance` is enabled and the
sample threshold is reached, the Engine can reconsider a current binding. A
selection result and `model.selected` event include the observed snapshot used
for the decision, preserving an audit trail without turning the selector into a
provider-specific billing system.

Tool execution is fenced by `ToolExecutionCoordinator` when a
`ToolReceiptStore` is configured. Each invocation receives a stable
idempotency key. A completed receipt is replayed without calling the external
tool again; a pending or unknown receipt fails closed and requires host-side
reconciliation. The coordinator exposes an explicit reconciliation port that
finalizes a receipt without invoking the tool. A host may reconcile a receipt
to `retryable` only when the error is explicitly retryable and the side effect
is proven `not_started`/`not_applicable`; that state is the only explicit path
back into execution. `HarnessReceiptReader` and
`HarnessReceiptMaintenance` provide structured list/read/purge boundaries;
purge is caller-selected and never automatic. Cancellation and timeout record
the side-effect state as unknown when the provider may have accepted the
request. Hosts may require provider-level idempotency for state-changing
tools. Hosts may additionally require provider-level lease fencing: the
current `runLeaseId` is propagated through the model, planner, agent loop, and
tool context, and a `FencedToolRuntime` can pass it to the Provider so stale
owners are rejected. New receipts carry a canonical arguments hash, and
`ReplayModelExecutor` / `ReplayToolRouter` can play completed receipts back
without contacting a live provider or tool; a missing or mismatched record
fails closed. Compensation is an explicit, domain-specific adapter operation
and is never inferred by the Harness.

Without a model selector, each Run receives an immutable-in-practice
`LLMConfig` binding at start. With a selector, that binding is the entry model;
the Engine can additionally select and persist role/step bindings for Planner,
Worker, and Verifier execution. Selection first applies hard constraints
(capabilities, context, role, policy, availability/load, and configured
limits), then scores eligible profiles by host-supplied quality, latency,
reliability, and equivalent cost. A one-profile registry is a valid
single-model configuration. `model.selected` events and the Run result expose
the selected profile and rationale. Relative cost can use input/output token
length tiers and fixed-offset time windows; cache-hit metadata is not applied
unless the provider boundary grows a reliable cache-hit signal.

Pending Turns without an explicit override resolve the thread's latest default
config when they start. A paused Run can be explicitly rebound before resume,
including a new context window size and output budget; this clears its saved
role selections and starts a new selection boundary. Queued `SubmitTurn`
commands receive stable
`turnId`/`runId` values at acceptance, which allows a
`specificTurn` configuration update to target a command before it starts.

`HarnessPersistence` stores the latest Thread checkpoint and the ordered event
journal. `PersistentEventBus` attaches a live listener before asynchronous
replay, so reconnects do not lose events at the replay boundary. On restore,
an unfinished Run is conservatively converted to `paused` and emits a
`recovered_after_restart` notification; it only continues after an explicit
`ResumeRun`. A process that was killed (Windows has no graceful SIGTERM) leaves
its Run lease behind, and a fenced store rejects a checkpoint whose Run does
not match that lease. Restore therefore takes the lease over once the previous
owner's lease is expired, commits the pause under it and releases it again; if
the previous lease is still live, the pause is committed by a background retry
after it expires, so a stale lease never prevents the host from starting. When `RunContractDriftPolicy.report` or `.fail` is configured,
resume compares a persisted contract fingerprint covering model config,
effective limits, tool catalog/policy, Skill activation, planner identity, and
reliability policy. `report` accepts and rebinds the changed contract;
`fail` emits `run.contract_drift_detected` and stops before external work.
`RunLeaseStore` gives one worker ownership of an active Run and
renews it in the background; a failed renewal marks the Run as ownership-lost
and stops further work. `LeasedCommandQueue` keeps a command durable until
the owner acknowledges it, and expired claims can be recovered by another
worker. The optional `RetryableCommandQueue` applies persisted backoff and
`DeadLetterCommandQueue` retains poison commands after the configured delivery
attempt limit. `DeadLetterReplayQueue` requeues a retained command only with a
new command ID, leaving the original delivery auditable. The built-in JSON
queue adapters also persist `SubmitTurn.queueMode`: `append` is normal FIFO,
`insertNext` is selected ahead of appended work, and `draft` is durable but
never dispatched. `DraftCommandQueue` exposes explicit promote, reorder, and
discard operations; a custom host queue can omit that optional port when draft
management is not part of its contract. `EditLatestAndResend` resolves the
latest pending or active instruction inside the Harness and accepts an optional
`expectedTurnId` guard, so a UI does not need a non-atomic read-then-edit race.
The built-in replacement path is persisted before cancellation completes, and
terminal edits create a child Turn because external side effects are not
reversible.
They use atomic replace plus host-local file locks, and the optional
`StrictEventPersistence` port rejects duplicate
or stale event appends. A multi-host deployment must implement these ports
with a transactional store and distributed locking/lease semantics. Checkpoint,
event, command-queue, and durable-approval JSON envelopes carry a schema
version; restore validates core invariants and can invoke a host-provided
checkpoint migrator. Artifact stores expose an explicit maintenance port for
bounded listing and deletion; retention policy remains host-owned. An
`EventCompactionStore` can remove events through an explicit sequence cutoff;
the retained window then reports `EventReplayGap` for stale cursors. The
`HarnessDeadLetterReplayer` boundary requeues a poison command with a new
command ID and emits `command.replayed`.

Side-effecting tools pass through `ApprovalCoordinator`. The AgentLoop waits
for a `ResolveApproval` command, while the pending call is included in the
checkpoint. Approval requests carry an expiry and deterministic binding hash;
pausing or cancelling the Run interrupts the in-memory waiter but retains the
durable pending request for resume; deadline expiry produces an explicit
failed resolution.
strict deployments require the decision to match the exact Run/call/tool
arguments and actor context. A recovered approval can be resolved first and
then resumed, or resumed first and resolved through the newly attached
coordinator. Authentication and approver identity remain host responsibilities.

`DependencyPlanExecutor` validates the plan DAG, runs ready steps with bounded
parallelism, persists `StepAttempt` lifecycle records, applies bounded retry
backoff, resolves explicit `$steps.<stepId>` data bindings, and can skip
already completed steps after recovery. A paused or still-running attempt is
re-entered at the same attempt/idempotency boundary; an unknown terminal
state is not retried automatically. An optional `PlanStepOutputContract`
validates a completed Step's structured data or text output against a small,
serializable JSON-schema subset; invalid output becomes a structured step
failure and can participate in the normal bounded retry policy. Agent/Tool
plan steps are executed by the Harness Engine. Planning and step events are
regular internal events and are therefore projected to the public
`{type, data}` SSE shape.

Human-input steps use `HumanInputCoordinator` and the `ResolveHumanInput`
command. The request, expiry, and binding hash are checkpointed. Pausing
cancels the coordinator waiter while retaining the request for a later
resume, so a UI or workflow service can answer while the Run is paused. The
Harness owns the lifecycle and fail-closed binding check; the host owns the
actual UI, identity, and business validation.

Skill resolution happens at the Turn/Run boundary. The engine discovers
manifests, applies `SkillPolicy`, selects explicit and optional automatic
Skills, resolves dependencies, loads required resources, and persists the
result as `SkillActivation`. A resumed Run reloads the saved Skill revisions;
it does not silently switch to the catalog's latest revision.

For a large OpenTool catalog, selection happens in `ToolSelector`, before a
model request is built. `IndexedToolSelector` first uses `ToolSearchIndex` to
narrow candidates, then `BudgetedToolSelector` applies policy and schema/count
budgets. When Skills are active, the final candidate set is additionally
restricted by the union of their declared tool scopes; global `ToolPolicy`
still wins. A future vector or remote search implementation can replace that
boundary without changing AgentLoop.

`RunAdmissionController` can reject a Run before model/tool work and reserve a
conservative upper bound of active Runs, output tokens, and tool calls per
actor/global scope. When `AdmissionWaitPolicy(waitForCapacity: true)` is
enabled, a `WaitableRunAdmissionController` gives the Engine a FIFO wait
boundary with explicit `waitingForAdmission` state, control-aware pause/cancel,
bounded timeout, and `run.admission_waiting` / `run.admission_acquired` events.
Controllers without the waitable extension use bounded polling. The default
policy remains fail-fast, so existing embeddings do not change behavior unless
waiting is explicitly enabled. `HarnessMetricsSink` receives low-cardinality lifecycle
metrics including admission wait duration/attempts and rejection reason,
budget rejection, re-plan/revision, recovery, and contract-drift samples. The
core never calculates monetary cost; `HarnessUsageHook` receives
model usage and tool timing/status samples. `HarnessUsageAccumulator` provides
an in-process per-Run summary without price logic, while an application may
attach its own pricing table, tenant accounting, quota service, or tracing
exporter. `HarnessTraceOptions` always performs built-in credential redaction
and can invoke a host-provided `HarnessTraceRedactor` for a second pass.
`HarnessRunSummary` is persisted with the Run checkpoint and returned with
`HarnessResult`; it exposes counts, timing, cumulative usage, admission wait,
contract identity, and terminal error code without requiring a full event
journal replay. `HarnessReplayBundle.capture` can collect completed receipts
and a Run's event slice from the maintenance/persistence ports, then
`toJson`/`fromJson` provide a versioned export/import boundary for deterministic
replay. `HarnessOperationalReader` exposes a non-secret process snapshot for
operators and recovery workers, while `HarnessEngineLifecycle.drain` stops new
work, leaves queued commands durable, and waits for active Runs to reach a
terminal or paused safe point before shutdown. `HarnessClock` is injected into
the built-in queue, lease, admission, approval, human-input, model, tool,
Planner, and Run deadline decisions; `ManualHarnessClock` makes those waits
deterministic in tests or an embedded scheduler. `HarnessCheckpointMigrationChain` applies contiguous
version upgrades and validates each migrated checkpoint before the Engine
accepts it. Production defaults use the system clock; external adapters remain
responsible for coordinating their own distributed clocks.

`HarnessReliabilityProfile.strict` is an explicit composition choice. It
requires atomic event/checkpoint persistence, verified Run ownership, model
and tool fencing, model-call and side-effect receipt storage, provider
idempotency/fencing, strict recovery decoding, and a model input token estimator
and complete provider usage when hard cumulative token ceilings are configured.
The default compatible profile keeps optional
ports optional. Neither profile claims to provide provider-side rollback,
business compensation, billing, PII policy, or distributed transaction
semantics; those remain host/provider responsibilities.

Adapter authors can run `HarnessAdapterConformance` against a scratch adapter
to verify checkpoint/event ordering, lease ownership, queue claim/ack and DLQ
replay, plus completed/unknown receipt transitions. The repository also keeps
fault-injection tests for atomic commit conflicts, model uncertainty, and
cumulative token ceilings; these validate Harness semantics without pretending
to test a provider's external transaction system.

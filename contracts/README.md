# Remote Harness contract v3

`remote-harness-v3.schema.json` is the machine-readable registration and write
shape. `remote-harness-v3.examples.json` contains positive and negative cases
with synthetic identities. Registration uses one JSON object per line and one
`{"ok":true}` or `{"ok":false,"error":"..."}` response per line. Every
registration line contains `auth`, the per-install local key encoded as hex.
Harness checks it in constant time before interpreting the request. The
provider sends `account` on login/logout/switch and `session` on authorization
or renewal; `delete` removes a session. Harness starts with no current account
and no sessions after restart. A session is admitted only after a matching
account update. The provider must wait for `ok:true` before sending traffic.
Account identity changes require a strictly higher generation. A session
registration's absolute `expiresAt` must be in the future and no more than 62
seconds ahead; the provider renews it from fresh authorization snapshots.

## Protected local IPC

Both device editions currently run their main service as root. Root is trusted
on the device. Harness may run as root or as a dedicated service user; the
device installer must provision the private socket path and local key so the
root provider and Harness process can both access them. No separate provider
child process is required. `HARNESS_REMOTE_SOCKET` is an absolute path in a
private directory owned by Harness; Harness creates the directory as 0700 and
the Unix socket as 0600. The provider connects to that exact path. Device
installers choose the path and set the identical value for both processes; no
public TCP registration endpoint exists. The socket is removed on normal
shutdown. Stale socket files at startup fail closed and require service
manager cleanup after confirming the old process is gone. Device editions
must test a real provider-to-Harness Unix socket connection under their actual
service users, a wrong local key denied, and browser access denied. A root
provider can pass the filesystem permissions; the local key authenticates the
registration operation. The key is generated with a cryptographic random
source at installation, at least 32 bytes, hex encoded. It is stored in
`HARNESS_REMOTE_IPC_KEY_FILE`, accessible only to root and Harness, never
passed to a browser, logged, or written to task storage. On the existing root
services, mode 0600 suffices. If Harness uses another uid, the installer must
use a tightly scoped group ACL for this key file while retaining no world
access, and verify both real processes can read it. An unprivileged process
without the key must fail registration even if it can open the socket.

`HARNESS_REMOTE_LEDGER_PATH` is a private durable file path owned by Harness.
`HARNESS_REMOTE_SIGNING_KEYS_FILE` is a local JSON file of version 1 with
`keys: [{"keyId":"gateway-2026-09","publicKey":"<base64url 32-byte Ed25519 key>"}]`.
It contains public keys only. The gateway's corresponding private signing key
stays in its secret store. The gateway and device release process must deploy
matching key IDs/public keys; old and new public keys may coexist during
rotation. Unknown key IDs fail closed. The gateway signs using the current
private key and retires it after every active session signed with it expires.

## Signed HTTP identity

The gateway strips all browser-supplied `X-Harness-*` headers and injects:

- `X-Harness-Key-Id`
- `X-Harness-Session-Id`
- `X-Harness-Issued-At` (decimal Unix seconds)
- `X-Harness-Signature` (unpadded base64url Ed25519 signature)

The signed UTF-8 message is exactly
`v3\nharness\nkeyId\nMETHOD\nrequest-target\nsessionId\nissuedAtUnixSeconds\n`.
`METHOD` is uppercase. `request-target` is the origin-form path plus raw query
that the gateway forwards to Harness after its final rewrite, beginning with
`/`; the gateway must sign the exact serialized value on its upstream request
and must not subsequently rewrite it. No fragment is included. Harness checks
the signature, the 30-second timestamp skew, active local registration,
absolute expiry, device/generation/account match and the local remote switch
on every request. An SSE stream rechecks registration at least every 250 ms
and closes after revocation even when no task event arrives.
The audience is the literal `harness` line. The URL and ordinary bearer/API
key alone do not authorize a remote request.

## One WebUI and two authentication listeners

`web/server/bin/server.dart` starts one engine and one SQLite task store. In
remote mode it binds two loopback HTTP listeners to distinct installer-selected
ports. The existing `HARNESS_HOST`/`HARNESS_PORT` listener serves the local
WebUI from `HARNESS_STATIC_ROOT` with `HARNESS_STATIC_PREFIX=/apps/harness/`;
local requests authenticate with a random
Bearer token read from `HARNESS_BEARER_TOKEN_FILE` (absolute path, mode 0600,
at least 32 characters). `HARNESS_REMOTE_PORT` binds a second listener on
127.0.0.1 only and accepts signed gateway identity plus active local
registration. It serves the same `HARNESS_STATIC_ROOT` at the same
`/apps/harness/` path; `GET /v1/access-context` lets the shared page select its
local or remote API behavior. A signed remote `GET /` redirects to that shared
path so the existing gateway iframe needs no mode-specific start URL. The
gateway/provider must target this second port. Ordinary local Bearer
credentials never authorize the remote listener.
Both listeners use one engine and one revision/command ledger; local and remote
commands must supply v3 `kind`, `expectedRevision`, and `commandId`. The legacy
direct `/runs` write route is disabled in shared-workspace mode.

`tool/build_agentos_bundle.sh` emits one `ui/` directory under the bundle
output. Device editions stage that directory once and set
`HARNESS_STATIC_ROOT` to it. The example
ports 10080/10081 in the deployment JSON are illustrative, not protocol
constants. Service health is `GET /healthz` on both loopback listeners;
remote authorization must additionally be checked with a signed API request.

## Shared workspace and writes

Remote writes require `expectedRevision` and `commandId`. Revision belongs to
the device-local thread and starts at 0. The idempotency scope is thread ID
plus command ID, independent of the current SaaS account. A retry of the same canonical command returns the
recorded receipt before comparing revision; a different payload with the same
ID returns 409. A distinct command with stale revision returns 409 and the
current revision. Accepted writes increment revision exactly once. Any currently
authorized device account may list, read and continue existing device tasks,
including tasks created under a prior account. A pending receipt
after a crash remains blocked for explicit reconciliation; it is never replayed
blindly. No client supplied owner, model URL, API key or credential reference
is authoritative.

The installed Harness host must use durable task storage. The current
`agentos-api` global model configuration has no current-account guard; without
`AGENTOS_ADMIN_URL` and `HARNESS_CAPABILITY_KEY_FILE`, Harness returns
`trusted_model_resolver_unavailable` rather than letting a remote browser
supply a URL or key. With that provider, remote `submit_turn` is accepted when `modelId` is a
chat model in the current device/owner/generation catalog. Media is accepted
only when that catalog offers it. An admitted remote Run has full access to
available device ToolKit tools, without a per-tool allowlist or approval prompt.
The optional browser `toolIds` field does not restrict access. The command is
rewritten to a non-secret model id before it reaches the engine. `resume_run`
and `resolve_approval` continue a run already bound to the current generation.
A run id is persisted beside the command receipt and bound to
the generation that admitted it.
Harness checks that generation again after the model call. A changed
generation requests cancellation and prevents a late result from reaching the
Engine; this does not prove that an already issued side-effecting tool call
did not occur. Such calls require a provider receipt and may remain
outcome-unknown. Remote mode rejects `HARNESS_DB_INCLUDE_SECRETS=true`.
The Full and Embedded editions' private capability API is documented in
the remote-control repository’s `README.md`, under “Browser isolation and Harness
authorization”. Harness reads its catalog and
calls its private chat proxy with selected device ToolKit tool schemas. It
verifies owner, device and generation against the active v3 registration.
Tool calls execute through the device ToolKit and are fenced by the admitting
account generation. Until a device
edition mounts that API, a real catalog request still returns 503.
The integration must resolve the model from the device's currently verified
account and discover tools from the device ToolKit for each continuation. On A→B, old A remote
sessions must be revoked, in-flight A calls cancelled or fenced, and late A
results excluded from B's continuation. If B has no matching configuration,
the task waits for selection/authorization. A credentials must not be
persisted or reused.

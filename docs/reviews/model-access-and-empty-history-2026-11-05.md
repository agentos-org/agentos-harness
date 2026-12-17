# Recoverable model access and empty assistant repair

Local thread-8c9b75d8 event evidence: run-77 failed with an unclassified SDK RequestFailedException (502 wrapping upstream DNS lookup failure). run-79, using another model, failed with 400 Invalid assistant message: content or tool_calls must be set. The earlier reasoning-only response had been accepted as completed and its empty assistant message remained in history.

The OpenAI-compatible adapter now maps concrete provider access failures to ModelProviderFailure so the existing loop recovery path pauses the run and exposes Resume on the single primary composer button. DNS/pre-connect failures before any stream data are safe to retry; generic 5xx and partially streamed errors retain the reconciliation fence. HTTP 400 protocol validation errors are not mislabeled as transient access failures.

AgentMessage.isEmptyAssistant identifies assistant entries with no text, media or function calls; reasoning metadata alone does not make an entry valid. Both SDK transport and capability-request serialization omit these entries from outgoing history, including legacy persisted messages. The audit ledger remains intact and valid tool-only assistant/result pairs are retained.

The agent loop gives a reasoning-only/empty response one bounded follow-up with a distinct model request identity. A second empty response pauses with model_empty_response instead of reporting successful completion. The empty retry reuses its logical turn, so a one-turn limit still permits this single corrective request without rerunning a tool action.

Tests cover DNS pause -> explicit Resume -> successful answer in the same run; safe retry receipt state; gateway/partial-stream reconciliation; outgoing wire history with blank assistant and legal tool-only pairs; and empty output with/without a valid corrective response. Deployment 0.1.26, activated when AgentOS Desktop reloads its backend. Historical terminal failures remain historical records.

Validation result: 34 targeted core/native adapter/governance/persistence tests and 10 server recovery/context tests passed. Both backend copies and all three app copies verified as 0.1.26; outer Desktop signature verification passed. No live user task was restarted during this repair.

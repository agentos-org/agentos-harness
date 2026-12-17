# Completed-exchange checkpoint and recovery diagnostics

thread-8c9b75d8 did resume successfully after the 0.1.24 queue repair. The 06:13:33 run.resumed event was followed at 06:13:37 by model_receipt_reconciliation_required for logical request turn 41, whose persisted receipt was already completed, then run.paused. This is a new execution-recovery barrier, not a dropped button action.

The run checkpoint was only updated on loop exits, while model/tool receipts and streaming events were durable throughout a long loop. A restart could therefore restore messages behind completed requests. Non-deterministic tool selection and changed runtime inputs then make a reused model slot fail the request-fingerprint guard. Additionally, each blocked model attempt previously advanced the checkpoint turn count, so repeated Resume clicks silently skipped completed model slots without integrating their results.

Changes: the loop exposes onCheckpoint and awaits persistence of each completed model/tool exchange before proceeding to the next request; the engine retains progress while a later model call is streaming. A model-receipt barrier does not advance the completed-exchange cursor. Paused events carry the error, and collapsed timelines show the recovery-block reason. Existing model/tool receipt guards remain enforced; no unknown calls are replayed or receipt hashes overwritten.

Validation: 21 persistence/live-permission/governance tests, 2 targeted exchange/cursor tests, 8 SQLite pause/recovery tests and all 68 front-end tests passed; TypeScript compilation passed. A broader agent_loop_test run also reported an existing context-compaction fixture budget failure (46 tokens required vs 43 available), outside this repair; it is not claimed green.

Version 0.1.25 is preinstalled. This prevents the long completed-exchange checkpoint gap going forward; it cannot safely reconstruct all already lost legacy state or resolve an unknown provider call. The old run and queued continuation are left intact pending the user's choice about ending the old run and using the saved context for a new run.

After the user identified the runs as disposable tests and delegated cleanup, the old run was stopped through its normal UI End task action. The queued run-75 automatically dispatched and completed after 12.1 seconds; no queue entries remain. Its provider returned reasoning-only content with no visible final answer, so successful task output is not claimed. History was retained.

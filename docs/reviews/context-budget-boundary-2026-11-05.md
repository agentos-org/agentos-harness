# Context budget boundary repair

The local event log for thread-8c9b75d8 shows run-70 and the subsequent continuation run-71 failing with `Invalid argument (maxBytes): must be at least 512: 498`. This is an internal tool-selection framing error, independent of the requested tool and permission mode.

`SystemOneToolSelector._budgetedBatch` validated a preliminary context allowance against the 512-byte minimum, then deducted another 32 bytes before calling `SelectionContext.fit`. Allowances from 512 through 543 therefore passed the guard but violated the callee contract. Repeating or recovering the task can reproduce the same framing calculation.

The selector now deducts all framing reserves before validating the final context allowance. An insufficient batch returns null so the existing batch shrinking and lexical fallback paths handle it without failing the run. The input budget and SelectionContext minimum remain enforced.

Validation: 27 targeted selector, governance and live-permission tests passed. The new regression sweeps 367 context-window sizes from 1100 to 2200 with multilingual content; both ranked and fallback paths execute, every dispatched decision request fits its input budget, and every state allowance meets the minimum. Existing tests retain deadline, tiny-window, protected-tool and permission coverage.

Deployment: 0.1.23 preinstalled backend and UI/app artifacts. Restart AgentOS Desktop to load the new backend. Existing chat history and failed events are retained; this repair does not automatically replay user tasks or remove historical error records.

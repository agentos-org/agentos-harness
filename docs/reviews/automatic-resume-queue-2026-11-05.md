# Automatic resume queue repair

Observed thread-8c9b75d8: run-73 was recovered as paused with autoResumePending=true at 05:49 UTC. Its next submit (run-75) remained queued with zero delivery attempts. There was no pending resume command. The durable command receipt table already contained consumed command-1; the engine restarted its local counter and generated command-1 again. The queue returned duplicate, which automatic resume ignored. The UI interpreted autoResumePending as running and the paused run correctly blocked subsequent work forever.

Automatic resume commands now use a fresh 128-bit secure random identifier, independent of process counters and previous receipts. An unexpected duplicate causes another allocation attempt. The engine checks the enqueue receipt, journals successful automatic enqueue, and exposes a manual-resume pause if storage rejects or throws rather than silently retaining the running presentation. Existing pending resumes are reused. The repair applies to all recovery and continuous-run continuation paths, independent of tool or thread.

Validation: 21 core persistence/governance/live-permission tests and 8 server pause/recovery tests passed. Regression coverage includes consumed prior command IDs, enqueue rejection with durable manual-pause state, and SQLite close/reopen with automatic resume followed by queued work dispatch. User database was inspected read-only and historical runs were not deleted or replayed by the repair process.

Deployment version 0.1.24. AgentOS Desktop must restart to load the new backend; checkpoint recovery then retries the automatic resume and preserves queued instructions.

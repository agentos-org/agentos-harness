## 0.1.0

- Run agents in memory with model selection, multi-step plans, context limits,
  and streamed lifecycle events.
- Connect application callbacks and OpenTool tools, manage skills, and request
  approval before executing sensitive operations.
- Pause and resume runs, persist checkpoints, and replay recorded model and
  tool calls for testing.
- Use native model and filesystem adapters, host a Harness over HTTP, or
  follow remote runs from a Dart client using server-sent events.
- Release the system deadline timer when a run finishes early so command-line
  programs can exit as soon as the engine is disposed.

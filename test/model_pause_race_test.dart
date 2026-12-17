import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a model startup error racing with pause stays inside the run',
    () async {
      final control = ExecutionControl();
      final uncaught = <Object>[];
      final done = Completer<AgentLoopResult>();
      runZonedGuarded(
        () async {
          final result = await _run(control, _PauseOnStartModel());
          await Future<void>.delayed(const Duration(milliseconds: 10));
          done.complete(result);
        },
        (error, stack) {
          uncaught.add(error);
        },
      );
      final result = await done.future.timeout(const Duration(seconds: 3));
      expect(result.exitReason, AgentLoopExitReason.paused);
      expect(
        uncaught,
        isEmpty,
        reason: 'An unobserved model Future would terminate the server isolate',
      );
    },
  );
}

Future<AgentLoopResult> _run(ExecutionControl control, ModelExecutor model) =>
    const HarnessAgentLoop().run(
      AgentLoopRequest(
        threadId: 'pause-race',
        runId: 'run',
        turnId: 'turn',
        goal: 'Explain',
        llmConfig: LLMConfig(model: 'test'),
      ),
      contextManager: const BudgetedContextManager(),
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog([]),
      toolSelector: const IndexedToolSelector(),
      toolRouter: RuntimeToolRouter(_NoTools()),
      events: (_) async {},
      control: control,
    );

class _PauseOnStartModel implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) {
    request.control!.requestPause();
    return Future<ModelResponse>.error(const ExecutionPaused());
  }
}

class _NoTools implements ToolRuntime {
  @override
  Future<ToolReturn> call(String id, FunctionCall call) =>
      throw UnimplementedError();
  @override
  Future<void> streamCall(
    String id,
    FunctionCall call,
    ToolStreamEventHandler handler,
  ) => throw UnimplementedError();
}

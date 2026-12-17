import 'dart:async';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';

Future<void> main() async {
  final engine = InMemoryHarnessEngine(
    modelExecutor: _UnusedModel(),
    agentLoop: _PauseFirstLoop(),
    toolCatalog: InMemoryToolCatalog([]),
    toolRouter: RuntimeToolRouter(_UnusedTools()),
  );
  final paused = engine
      .subscribe('q')
      .firstWhere((e) => e.type == HarnessEventType.runPaused);
  final first = await engine.start(
    HarnessRequest(
      requestId: 'first',
      threadId: 'q',
      goal: 'first',
      llmConfig: LLMConfig(model: 'test'),
    ),
  );
  stdout.writeln('first started');
  await paused;
  stdout.writeln('first paused');
  final second = await engine.start(
    HarnessRequest(
      requestId: 'second',
      threadId: 'q',
      goal: 'second',
      llmConfig: LLMConfig(model: 'test'),
    ),
  );
  stdout.writeln('second queued');
  // This timer cannot fire when a blocked work item causes a microtask spin.
  await Future<void>.delayed(const Duration(milliseconds: 30));
  stdout.writeln('timer fired');
  final snapshot = await engine.readThread('q');
  if (snapshot?.hasPausedRun != true) throw StateError('Pause lost');
  final turn = (await engine.readRunSummary(first.runId))!.turnId;
  await engine.submit(
    StopTurn(commandId: 'stop', threadId: 'q', targetTurnId: turn!),
  );
  final result = await second.result.timeout(const Duration(seconds: 2));
  if (result.status != RunStatus.completed) {
    throw StateError('New work blocked');
  }
  await engine.dispose();
  stdout.writeln('timer-and-control-responsive');
  exit(0);
}

class _PauseFirstLoop implements AgentLoop {
  @override
  Future<AgentLoopResult> run(
    AgentLoopRequest request, {
    required ContextManager contextManager,
    required ModelExecutor modelExecutor,
    required ToolCatalog toolCatalog,
    required ToolSelector toolSelector,
    required ToolRouter toolRouter,
    required AgentEventSink events,
    ExecutionControl? control,
    ToolApprovalHandler? approveToolCall,
    HarnessUsageHook? usageHook,
  }) async => request.goal == 'first'
      ? AgentLoopResult(
          turns: 1,
          exitReason: AgentLoopExitReason.paused,
          error: HarnessError(
            code: 'model_receipt_reconciliation_required',
            message: 'Unknown previous response',
            source: 'test',
          ),
        )
      : AgentLoopResult(
          turns: 1,
          exitReason: AgentLoopExitReason.completed,
          finalMessage: AgentMessage(
            role: AgentMessageRole.assistant,
            content: 'Done',
          ),
        );
}

class _UnusedModel implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) => throw UnimplementedError();
}

class _UnusedTools implements ToolRuntime {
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

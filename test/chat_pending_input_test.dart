import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('pending question survives summary serialization and clears after an answer', () async {
    final engine = InMemoryHarnessEngine(
      modelExecutor: _UnusedModel(),
      toolCatalog: InMemoryToolCatalog([]),
      toolRouter: _UnusedRouter(),
      requireHumanInputBinding: true,
    );
    addTearDown(engine.dispose);
    final required = engine
        .subscribe('question')
        .firstWhere(
          (event) => event.type == HarnessEventType.humanInputRequired,
        );
    final run = await engine.start(
      HarnessRequest(
        requestId: 'question',
        threadId: 'question',
        goal: 'Ask',
        llmConfig: LLMConfig(model: 'test'),
        plan: HarnessPlan(
          planId: 'question-plan',
          version: 1,
          steps: [
            PlanStepSpec(
              stepId: 'ask',
              title: 'Choose report',
              input: 'Which report?',
              kind: PlanStepKind.humanInput,
            ),
          ],
        ),
      ),
    );
    final event = await required.timeout(const Duration(seconds: 3));
    final summary = (await engine.readRunResult(run.runId))!.summary!;
    final recovered = HarnessRunSummary.fromJson(summary.toJson());
    expect(recovered.pendingHumanInput!['prompt'], 'Which report?');
    expect(
      recovered.pendingHumanInput!['bindingHash'],
      event.payload['bindingHash'],
    );
    await engine.submit(
      ResolveHumanInput(
        commandId: 'answer',
        threadId: 'question',
        targetRunId: run.runId,
        stepId: 'ask',
        value: 'Quarterly',
        bindingHash: recovered.pendingHumanInput!['bindingHash'] as String,
      ),
    );
    expect(
      (await run.result.timeout(const Duration(seconds: 3))).status,
      RunStatus.completed,
    );
    expect(
      (await engine.readRunResult(run.runId))!.summary!.pendingHumanInput,
      isNull,
    );
  });
}

class _UnusedRouter implements ToolRouter {
  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall call) =>
      throw StateError('No tools required');
}

class _UnusedModel implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) => throw StateError('No model required');
}

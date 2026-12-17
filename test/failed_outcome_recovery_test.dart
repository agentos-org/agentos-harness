import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'editing an active turn hides the replaced prompt in snapshots',
    () async {
      final model = _BlockingModel();
      final store = InMemoryHarnessPersistence();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        persistence: store,
      );
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'active',
          threadId: 'active-thread',
          goal: 'old active prompt',
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      await model.started.future.timeout(const Duration(seconds: 3));
      final before = (await engine.readThread('active-thread'))!;
      final turnId = before.messages.single.metadata['harnessTurnId'] as String;
      final completed = engine
          .subscribe('active-thread')
          .firstWhere((event) => event.type == HarnessEventType.runCompleted);
      await engine.submit(
        EditAndResend(
          commandId: 'active-edit',
          threadId: 'active-thread',
          targetTurnId: turnId,
          newInput: 'new active prompt',
        ),
      );
      expect(
        (await handle.result.timeout(const Duration(seconds: 3))).status,
        RunStatus.cancelled,
      );
      await completed.timeout(const Duration(seconds: 3));
      final after = (await engine.readThread('active-thread'))!;
      expect(after.supersededTurnIds, contains(turnId));
      expect(
        after.messages.any((m) => m.content == 'old active prompt'),
        isFalse,
      );
      expect(
        after.messages.any((m) => m.content == 'new active prompt'),
        isTrue,
      );
      model.release.complete();
      await engine.dispose();
      // Old checkpoints can still identify a superseded active turn from its
      // status even if its event journal has already been compacted.
      final checkpoint = (await store.loadCheckpoint('active-thread'))!;
      final legacy = checkpoint.toJson(includeSecrets: true)
        ..remove('supersededTurnIds');
      final compacted = InMemoryHarnessPersistence();
      await compacted.saveCheckpoint(HarnessCheckpoint.fromJson(legacy));
      final restored = await InMemoryHarnessEngine.restoreFrom(
        persistence: compacted,
        modelExecutor: _FirstTwoFail(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );
      expect(
        (await restored.readThread('active-thread'))!.supersededTurnIds,
        contains(turnId),
      );
      await restored.dispose();
    },
  );

  test('recovery removes replaced failures and keeps genuine failures with their request', () async {
    final store = InMemoryHarnessPersistence();
    final engine = InMemoryHarnessEngine(
      modelExecutor: _FirstTwoFail(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      persistence: store,
    );
    Future<HarnessResult> start(String id, String goal) async {
      final handle = await engine.start(
        HarnessRequest(
          requestId: id,
          threadId: 'history',
          goal: goal,
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      return handle.result.timeout(const Duration(seconds: 5));
    }

    final genuine = await start('genuine', 'original failed task');
    expect(genuine.status, RunStatus.failed);
    final replaced = await start('replaced', 'edited failed task');
    expect(replaced.status, RunStatus.failed);
    final originalSnapshot = (await engine.readThread('history'))!;
    final replacedError = originalSnapshot.messages.singleWhere((message) {
      final outcome = message.metadata['harnessOutcome'];
      return outcome is Map && outcome['runId'] == replaced.runId;
    });
    final replacedTurn = replacedError.metadata['harnessTurnId'] as String;
    final replacementCompleted = engine
        .subscribe('history')
        .firstWhere((event) => event.type == HarnessEventType.runCompleted);
    await engine.submit(
      EditAndResend(
        commandId: 'edit',
        threadId: 'history',
        targetTurnId: replacedTurn,
        newInput: 'replacement task',
      ),
    );
    await replacementCompleted.timeout(const Duration(seconds: 5));
    final latest = await start('later', 'later completed task');
    expect(latest.status, RunStatus.completed);
    await engine.dispose();

    final checkpoint = (await store.loadCheckpoint('history'))!;
    final legacy = Map<String, Object?>.from(
      checkpoint.toJson(includeSecrets: true),
    );
    legacy.remove('supersededTurnIds');
    final transcript = checkpoint.transcript.toList();
    final genuineErrorIndex = transcript.indexWhere((message) {
      final outcome = message.metadata['harnessOutcome'];
      return outcome is Map && outcome['runId'] == genuine.runId;
    });
    expect(genuineErrorIndex, greaterThanOrEqualTo(0));
    final genuineError = transcript.removeAt(genuineErrorIndex);
    transcript.addAll([genuineError, replacedError]);
    legacy['transcript'] = transcript
        .map((message) => message.toJson())
        .toList();
    await store.saveCheckpoint(HarnessCheckpoint.fromJson(legacy));
    final restored = await InMemoryHarnessEngine.restoreFrom(
      persistence: store,
      modelExecutor: _FirstTwoFail(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    final snapshot = (await restored.readThread('history'))!;
    final messages = snapshot.messages;
    final genuinePromptIndex = messages.indexWhere(
      (m) => m.content == 'original failed task',
    );
    final genuineOutcomeIndex = messages.indexWhere((m) {
      final outcome = m.metadata['harnessOutcome'];
      return outcome is Map && outcome['runId'] == genuine.runId;
    });
    final replacementIndex = messages.indexWhere(
      (m) => m.content == 'replacement task',
    );
    expect(genuinePromptIndex, greaterThanOrEqualTo(0));
    expect(genuineOutcomeIndex, genuinePromptIndex + 1);
    expect(replacementIndex, greaterThan(genuineOutcomeIndex));
    expect(messages.any((m) => m.content == 'later completed task'), isTrue);
    expect(
      messages.any((m) {
        final outcome = m.metadata['harnessOutcome'];
        return outcome is Map && outcome['runId'] == replaced.runId;
      }),
      isFalse,
    );
    expect(snapshot.supersededTurnIds, contains(replacedTurn));
    expect(
      (await restored.readRunResult(replaced.runId))?.status,
      RunStatus.failed,
    );
    expect(
      (await restored.readRunResult(latest.runId))?.status,
      RunStatus.completed,
    );
    final repaired = (await store.loadCheckpoint('history'))!;
    expect(repaired.supersededTurnIds, contains(replacedTurn));
    await restored.dispose();

    // The marker survives event compaction and makes subsequent restores stable.
    final compactedStore = InMemoryHarnessPersistence();
    await compactedStore.saveCheckpoint(repaired);
    final restoredAgain = await InMemoryHarnessEngine.restoreFrom(
      persistence: compactedStore,
      modelExecutor: _FirstTwoFail(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    final again = (await restoredAgain.readThread('history'))!;
    expect(
      again.messages.map((m) => m.toJson()),
      messages.map((m) => m.toJson()),
    );
    await restoredAgain.dispose();
  });
}

final class _FirstTwoFail implements ModelExecutor {
  var calls = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    if (calls <= 2) {
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'failed',
        ),
        finishReason: ModelFinishReason.error,
      );
    }
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'completed $calls',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _BlockingModel implements ModelExecutor {
  final started = Completer<void>();
  final release = Completer<void>();
  var calls = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    if (calls == 1) {
      started.complete();
      await release.future;
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async =>
      ToolReturn(id: functionCall.id, result: const {});
  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

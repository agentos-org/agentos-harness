import 'dart:async';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('a completed run releases its system deadline timer', () async {
    final timers = <Timer>[];
    await runZoned(
      () async {
        final tools = CallbackToolProvider(const []);
        final engine = InMemoryHarnessEngine(
          modelExecutor: _CapturingModelExecutor(),
          toolCatalog: tools,
          toolRouter: tools,
        );
        try {
          final run = await engine.start(
            HarnessRequest(
              requestId: 'timer-cleanup',
              goal: 'Hello',
              llmConfig: LLMConfig(model: 'test-model'),
            ),
          );
          expect((await run.result).output, 'hello');
        } finally {
          await engine.dispose();
        }
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          if (duration > const Duration(minutes: 20)) timers.add(timer);
          return timer;
        },
      ),
    );
    expect(timers.where((timer) => timer.isActive), isEmpty);
  });

  test('thread snapshots expose each chat model without credentials', () async {
    final engine = InMemoryHarnessEngine(
      modelExecutor: _CapturingModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    addTearDown(engine.dispose);
    for (final model in ['model-a', 'model-b']) {
      final handle = await engine.start(
        HarnessRequest(
          requestId: model,
          threadId: model,
          goal: 'Hello',
          llmConfig: LLMConfig(model: model, apiKey: 'secret'),
        ),
      );
      await handle.result;
    }
    for (final model in ['model-a', 'model-b']) {
      final snapshot = (await engine.readThread(model))!;
      expect(snapshot.modelId, model);
      expect(snapshot.toJson()['modelId'], model);
      expect(snapshot.toJson().toString(), isNot(contains('secret')));
    }
  });

  for (final pause in [true, false]) {
    test(
      'stalled model responds to ${pause ? 'pause and resume' : 'stop'} commands',
      () async {
        final model = _BlockingFirstModelExecutor();
        final engine = InMemoryHarnessEngine(
          modelExecutor: model,
          toolCatalog: InMemoryToolCatalog(const []),
          toolRouter: RuntimeToolRouter(_NoopRuntime()),
        );
        final handle = await engine.start(
          HarnessRequest(
            requestId: 'stalled',
            threadId: 'stalled',
            goal: 'test network stall',
            llmConfig: LLMConfig(model: 'test-model'),
          ),
        );
        await model.firstStarted.future;
        final turnId = (engine.eventBus as InMemoryEventBus)
            .history('stalled')
            .firstWhere((event) => event.type == HarnessEventType.turnStarted)
            .turnId!;
        if (pause) {
          final paused = engine
              .subscribe('stalled')
              .firstWhere((event) => event.type == HarnessEventType.runPaused);
          await engine.submit(
            PauseRun(
              commandId: 'pause',
              threadId: 'stalled',
              targetRunId: handle.runId,
            ),
          );
          await paused.timeout(const Duration(seconds: 3));
          await engine.submit(
            ResumeRun(
              commandId: 'resume',
              threadId: 'stalled',
              targetRunId: handle.runId,
            ),
          );
          expect(
            (await handle.result.timeout(const Duration(seconds: 3))).status,
            RunStatus.completed,
          );
          expect(model.requests, hasLength(2));
        } else {
          await engine.submit(
            StopTurn(
              commandId: 'stop',
              threadId: 'stalled',
              targetTurnId: turnId,
            ),
          );
          expect(
            (await handle.result.timeout(const Duration(seconds: 3))).status,
            RunStatus.cancelled,
          );
        }
        model.releaseFirst.complete();
        await Future<void>.delayed(Duration.zero);
        await engine.dispose();
      },
    );
  }

  test(
    'short requests retain configured limits without classification',
    () async {
      final executor = _CapturingModelExecutor();
      final engine = InMemoryHarnessEngine(
        modelExecutor: executor,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );
      const limits = RunLimits(
        continuous: false,
        maxDuration: Duration(minutes: 10),
        maxAgentTurns: 24,
        maxToolCalls: 48,
        maxOutputTokens: 4096,
        maxExposedTools: 64,
      );
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'unclassified-request',
          threadId: 'unclassified-thread',
          goal: '查找本机大文件',
          llmConfig: LLMConfig(model: 'test-model'),
          limits: limits,
        ),
      );
      expect((await handle.result).status, RunStatus.completed);
      expect(executor.requests.single.limits.toJson(), limits.toJson());
      final events = (engine.eventBus as InMemoryEventBus).history(
        'unclassified-thread',
      );
      expect(
        events.map((event) => event.type),
        isNot(contains(HarnessEventType.complexityClassified)),
      );
      await engine.dispose();
    },
  );

  test(
    'InMemoryHarnessEngine starts a run and exposes its result/events',
    () async {
      final engine = InMemoryHarnessEngine(
        modelExecutor: _ImmediateModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'request-1',
          threadId: 'thread-1',
          goal: 'Say hello',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      final result = await handle.result;
      final history = (engine.eventBus as InMemoryEventBus).history('thread-1');

      expect(result.status, RunStatus.completed);
      expect(result.output, 'hello');
      expect(
        history
            .where((event) => event.runId == handle.runId)
            .map((event) => event.type),
        containsAllInOrder([
          HarnessEventType.runStarted,
          HarnessEventType.agentDone,
          HarnessEventType.runCompleted,
        ]),
      );
      expect(
        history.map((event) => event.sequence),
        orderedEquals(List<int>.generate(history.length, (index) => index + 1)),
      );

      await engine.dispose();
    },
  );

  test(
    'failed Run outcomes are retained in the durable thread transcript',
    () async {
      final persistence = InMemoryHarnessPersistence();
      final engine = InMemoryHarnessEngine(
        modelExecutor: _ErrorResponseModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        persistence: persistence,
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'failed-transcript-request',
          threadId: 'failed-transcript-thread',
          goal: 'This request should fail',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      final result = await handle.result;

      expect(result.status, RunStatus.failed);
      expect(result.error?.code, 'model_error');
      final snapshot = await engine.readThread('failed-transcript-thread');
      expect(snapshot, isNotNull);
      expect(snapshot!.messages, hasLength(2));
      expect(snapshot.messages.last.role, AgentMessageRole.assistant);
      expect(
        snapshot.messages.last.content,
        'The model executor returned an error response',
      );
      final outcome = snapshot.messages.last.metadata['harnessOutcome']! as Map;
      expect(outcome['status'], 'failed');
      expect(outcome['runId'], handle.runId);
      expect(outcome['error'], containsPair('code', 'model_error'));

      final checkpoint = await persistence.loadCheckpoint(
        'failed-transcript-thread',
      );
      expect(checkpoint, isNotNull);
      final legacyCheckpointJson = Map<String, Object?>.from(
        checkpoint!.toJson(),
      );
      legacyCheckpointJson['transcript'] = checkpoint.transcript
          .where((message) => message.role == AgentMessageRole.user)
          .map((message) => message.toJson())
          .toList(growable: false);

      await engine.dispose();
      await persistence.saveCheckpoint(
        HarnessCheckpoint.fromJson(legacyCheckpointJson),
      );

      final restored = await InMemoryHarnessEngine.restoreFrom(
        persistence: persistence,
        modelExecutor: _ImmediateModelExecutor(),
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );
      final restoredSnapshot = await restored.readThread(
        'failed-transcript-thread',
      );
      expect(restoredSnapshot, isNotNull);
      expect(
        restoredSnapshot!.messages.last.content,
        snapshot.messages.last.content,
      );
      expect(
        restoredSnapshot.messages.last.metadata['harnessOutcome'],
        snapshot.messages.last.metadata['harnessOutcome'],
      );
      final migratedCheckpoint = await persistence.loadCheckpoint(
        'failed-transcript-thread',
      );
      expect(
        migratedCheckpoint!.transcript.last.metadata['harnessOutcome'],
        snapshot.messages.last.metadata['harnessOutcome'],
      );

      await restored.dispose();
    },
  );

  test('a content-filtered response without text fails without an empty-response retry', () async {
    final model = _ErrorResponseModelExecutor(
      finishReason: ModelFinishReason.contentFilter,
    );
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    addTearDown(engine.dispose);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'filtered',
        threadId: 'filtered',
        goal: 'Read a restricted source',
        llmConfig: LLMConfig(model: 'test'),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 2));
    expect(result.status, RunStatus.failed);
    expect(result.error?.code, 'model_content_filtered');
    expect(model.calls, 1);
    expect(
      (engine.eventBus as InMemoryEventBus)
          .history('filtered')
          .where((event) => event.type == HarnessEventType.runPaused),
      isEmpty,
    );
  });

  test('failed outcomes preserve the failing tool and its reason', () async {
    final engine = InMemoryHarnessEngine(
      modelExecutor: _ToolFailureThenErrorModelExecutor(),
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'weather-tool',
          functionName: 'lookup_weather',
          description: 'Look up current weather',
          riskLevel: ToolRiskLevel.safe,
        ),
      ]),
      toolRouter: RuntimeToolRouter(_FailingRuntime()),
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'failed-tool-transcript-request',
        threadId: 'failed-tool-transcript-thread',
        goal: 'Look up the weather',
        llmConfig: LLMConfig(model: 'test-model'),
      ),
    );
    final result = await handle.result;

    expect(result.status, RunStatus.failed);
    expect(result.toolCalls.single.status, 'failed');
    final snapshot = await engine.readThread('failed-tool-transcript-thread');
    expect(snapshot, isNotNull);
    final outcome = snapshot!.messages.last.metadata['harnessOutcome']! as Map;
    final toolFailures = outcome['toolFailures']! as List;
    expect(toolFailures, hasLength(1));
    final toolFailure = toolFailures.single as Map;
    expect(toolFailure['toolId'], 'weather-tool');
    expect(toolFailure['functionName'], 'lookup_weather');
    expect(toolFailure['status'], 'failed');
    final toolError = toolFailure['error']! as Map;
    expect(toolError['message'], contains('weather provider unavailable'));

    await engine.dispose();
  });

  test(
    'a later Run refreshes a dynamic tool catalog in the same thread',
    () async {
      final catalog = _RefreshingToolCatalog();
      final model = _CapturingModelExecutor();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: catalog,
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );

      final first = await engine.start(
        HarnessRequest(
          requestId: 'refresh-request-1',
          threadId: 'refresh-thread',
          goal: 'Say hello',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      expect((await first.result).status, RunStatus.completed);
      expect(
        model.requests.single.tools.map((tool) => tool.toolId),
        isNot(contains('lookup-tool')),
      );

      catalog.includeTool = true;
      final second = await engine.start(
        HarnessRequest(
          requestId: 'refresh-request-2',
          threadId: 'refresh-thread',
          goal: 'Use the lookup tool',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      expect((await second.result).status, RunStatus.completed);
      expect(
        model.requests.last.tools.map((tool) => tool.toolId),
        contains('lookup-tool'),
      );
      expect(catalog.refreshCount, greaterThanOrEqualTo(2));

      await engine.dispose();
    },
  );

  test(
    'Thread transcript is authoritative and survives engine restoration',
    () async {
      final persistence = InMemoryHarnessPersistence();
      final model = _CapturingModelExecutor();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
        persistence: persistence,
      );

      final first = await engine.start(
        HarnessRequest(
          requestId: 'transcript-request-1',
          threadId: 'transcript-thread',
          goal: 'Remember the first instruction',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      await first.result;

      final second = await engine.start(
        HarnessRequest(
          requestId: 'transcript-request-2',
          threadId: 'transcript-thread',
          goal: 'Continue with the second instruction',
          // Deliberately stale client history. The server-side transcript
          // must win once the Thread already has durable context.
          messages: [
            AgentMessage(
              role: AgentMessageRole.user,
              content: 'stale browser-only context',
            ),
          ],
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      await second.result;

      expect(
        model.requests[1].messages
            .where(
              (message) =>
                  !message.metadata.containsKey('contextContributionId') &&
                  message.metadata['harnessOutputBudget'] != true,
            )
            .map((message) => message.content),
        [
          'Remember the first instruction',
          'hello',
          'Continue with the second instruction',
        ],
      );
      final checkpoint = await persistence.loadCheckpoint('transcript-thread');
      expect(checkpoint!.transcript.map((message) => message.content), [
        'Remember the first instruction',
        'hello',
        'Continue with the second instruction',
        'hello',
      ]);

      await engine.dispose();
      final restoredModel = _CapturingModelExecutor();
      final restored = await InMemoryHarnessEngine.restoreFrom(
        persistence: persistence,
        modelExecutor: restoredModel,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );
      final third = await restored.start(
        HarnessRequest(
          requestId: 'transcript-request-3',
          threadId: 'transcript-thread',
          goal: 'Use the restored conversation',
          messages: const [],
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      await third.result;

      expect(
        restoredModel.requests.single.messages
            .where(
              (message) =>
                  !message.metadata.containsKey('contextContributionId') &&
                  message.metadata['harnessOutputBudget'] != true,
            )
            .map((message) => message.content),
        [
          'Remember the first instruction',
          'hello',
          'Continue with the second instruction',
          'hello',
          'Use the restored conversation',
        ],
      );
      final snapshot = await restored.readThread('transcript-thread');
      expect(snapshot, isNotNull);
      expect(snapshot!.messages.map((message) => message.content), [
        'Remember the first instruction',
        'hello',
        'Continue with the second instruction',
        'hello',
        'Use the restored conversation',
        'hello',
      ]);
      await restored.dispose();
    },
  );

  test(
    'PauseRun pauses at an AgentLoop safe point and ResumeRun continues it',
    () async {
      final model = _ToolThenMessageExecutor();
      final tool = _BlockingRuntime();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'tool-1',
            functionName: 'lookup',
            description: 'Look up a value',
            riskLevel: ToolRiskLevel.safe,
            tags: {'lookup'},
          ),
        ]),
        toolRouter: RuntimeToolRouter(tool),
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'request-pause',
          threadId: 'thread-pause',
          goal: 'Look up a value',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      await tool.started.future.timeout(const Duration(seconds: 2));
      final paused = engine
          .subscribe('thread-pause')
          .firstWhere((event) => event.type == HarnessEventType.runPaused);
      await engine.submit(
        PauseRun(
          commandId: 'pause-1',
          threadId: 'thread-pause',
          targetRunId: handle.runId,
        ),
      );
      tool.release.complete();
      await paused.timeout(const Duration(seconds: 2));

      final history = (engine.eventBus as InMemoryEventBus).history(
        'thread-pause',
      );
      expect(
        history.any((event) => event.type == HarnessEventType.runPaused),
        isTrue,
      );
      await engine.submit(
        RebindPausedRun(
          commandId: 'rebind-1',
          threadId: 'thread-pause',
          targetRunId: handle.runId,
          llmConfig: LLMConfig(
            model: 'replacement-model',
            contextWindowSize: 8192,
          ),
        ),
      );
      await engine.submit(
        ResumeRun(
          commandId: 'resume-1',
          threadId: 'thread-pause',
          targetRunId: handle.runId,
        ),
      );
      final result = await handle.result;

      expect(result.status, RunStatus.completed);
      expect(result.output, 'resumed');
      expect(model.requests.length, 2);
      expect(model.requests[1].llmConfig.model, 'replacement-model');
      expect(
        (engine.eventBus as InMemoryEventBus)
            .history('thread-pause')
            .map((event) => event.type),
        containsAllInOrder([
          HarnessEventType.runPaused,
          HarnessEventType.runResumed,
          HarnessEventType.runCompleted,
        ]),
      );

      await engine.dispose();
    },
  );

  test('pending turns resolve the default LLMConfig when they start', () async {
    final model = _BlockingFirstModelExecutor();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );

    final first = await engine.start(
      HarnessRequest(
        requestId: 'request-config-1',
        threadId: 'thread-config',
        goal: 'first',
        llmConfig: LLMConfig(
          model: 'old-model',
          contextWindowSize: 2048,
          maxTokens: 512,
        ),
      ),
    );
    await model.firstStarted.future;

    final queued = await engine.submit(
      SubmitTurn(
        commandId: 'request-config-2',
        threadId: 'thread-config',
        input: 'second',
      ),
    );
    expect(queued.status, CommandStatus.queued);

    await engine.submit(
      UpdateDefaultLLMConfig(
        commandId: 'config-update-1',
        threadId: 'thread-config',
        llmConfig: LLMConfig(
          model: 'new-model',
          contextWindowSize: 8192,
          maxTokens: 512,
        ),
        scope: ConfigApplyScope.pendingTurns,
      ),
    );
    model.releaseFirst.complete();
    await first.result;
    await _waitUntil(() => model.requests.length == 2);

    expect(model.requests[0].llmConfig.model, 'old-model');
    expect(model.requests[0].llmConfig.contextWindowSize, 2048);
    expect(model.requests[1].llmConfig.model, 'new-model');
    expect(model.requests[1].llmConfig.contextWindowSize, 8192);

    await engine.dispose();
  });

  test(
    'queued turns expose stable ids and accept a specific config update',
    () async {
      final model = _BlockingFirstModelExecutor();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog(const []),
        toolRouter: RuntimeToolRouter(_NoopRuntime()),
      );

      final first = await engine.start(
        HarnessRequest(
          requestId: 'request-specific-1',
          threadId: 'thread-specific',
          goal: 'first',
          llmConfig: LLMConfig(model: 'old-model', maxTokens: 512),
        ),
      );
      await model.firstStarted.future;

      final queued = await engine.submit(
        SubmitTurn(
          commandId: 'request-specific-2',
          threadId: 'thread-specific',
          input: 'second',
        ),
      );
      expect(queued.status, CommandStatus.queued);
      expect(queued.turnId, isNotNull);
      expect(queued.runId, isNotNull);

      await engine.submit(
        UpdateDefaultLLMConfig(
          commandId: 'config-specific-1',
          threadId: 'thread-specific',
          targetTurnId: queued.turnId!,
          scope: ConfigApplyScope.specificTurn,
          llmConfig: LLMConfig(
            model: 'specific-model',
            contextWindowSize: 16384,
            maxTokens: 512,
          ),
        ),
      );
      model.releaseFirst.complete();

      await first.result;
      await _waitUntil(() => model.requests.length == 2);

      expect(model.requests[0].llmConfig.model, 'old-model');
      expect(model.requests[1].llmConfig.model, 'specific-model');
      expect(model.requests[1].llmConfig.contextWindowSize, 16384);

      await engine.dispose();
    },
  );

  test(
    'EditAndResend supersedes an active run and queues the replacement',
    () async {
      final model = _ToolThenMessageExecutor();
      final tool = _BlockingRuntime();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'tool-1',
            functionName: 'lookup',
            description: 'Look up a value',
            riskLevel: ToolRiskLevel.safe,
            tags: {'lookup'},
          ),
        ]),
        toolRouter: RuntimeToolRouter(tool),
      );

      final oldHandle = await engine.start(
        HarnessRequest(
          requestId: 'request-edit',
          threadId: 'thread-edit',
          goal: 'old goal',
          llmConfig: LLMConfig(model: 'test-model'),
        ),
      );
      await tool.started.future;
      final oldTurnId = (engine.eventBus as InMemoryEventBus)
          .history('thread-edit')
          .firstWhere((event) => event.type == HarnessEventType.turnStarted)
          .turnId!;
      final superseded = engine
          .subscribe('thread-edit')
          .firstWhere((event) => event.type == HarnessEventType.turnSuperseded);

      await engine.submit(
        EditAndResend(
          commandId: 'edit-1',
          threadId: 'thread-edit',
          targetTurnId: oldTurnId,
          newInput: 'new goal',
        ),
      );
      tool.release.complete();
      await superseded.timeout(const Duration(seconds: 2));
      final oldResult = await oldHandle.result;
      await _waitUntil(() => model.requests.length == 2);

      expect(oldResult.status, RunStatus.cancelled);
      expect(oldResult.error?.code, 'turn_superseded');
      expect(
        (engine.eventBus as InMemoryEventBus)
            .history('thread-edit')
            .where(
              (event) =>
                  event.runId == oldHandle.runId &&
                  event.type == HarnessEventType.runCompleted,
            )
            .isEmpty,
        isTrue,
      );
      expect(model.requests[1].messages.last.content, 'new goal');

      await engine.dispose();
    },
  );

  test('EditLatestAndResend edits the paused latest turn atomically', () async {
    final model = _ToolThenMessageExecutor();
    final tool = _BlockingRuntime();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'tool-1',
          functionName: 'lookup',
          description: 'Look up a value',
          riskLevel: ToolRiskLevel.safe,
          tags: {'lookup'},
        ),
      ]),
      toolRouter: RuntimeToolRouter(tool),
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'request-edit-latest',
        threadId: 'thread-edit-latest',
        goal: 'old goal',
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        llmConfig: LLMConfig(model: 'test-model'),
      ),
    );
    await tool.started.future;
    final turnId = (engine.eventBus as InMemoryEventBus)
        .history('thread-edit-latest')
        .firstWhere((event) => event.type == HarnessEventType.turnStarted)
        .turnId!;
    final paused = engine
        .subscribe('thread-edit-latest')
        .firstWhere((event) => event.type == HarnessEventType.turnPaused);

    await engine.submit(
      PauseRun(
        commandId: 'pause-latest',
        threadId: 'thread-edit-latest',
        targetRunId: handle.runId,
      ),
    );
    tool.release.complete();
    await paused.timeout(const Duration(seconds: 2));

    final receipt = await engine.submit(
      EditLatestAndResend(
        commandId: 'edit-latest',
        threadId: 'thread-edit-latest',
        expectedTurnId: turnId,
        newInput: 'new goal',
      ),
    );
    expect(receipt.status, anyOf(CommandStatus.queued, CommandStatus.accepted));

    final oldResult = await handle.result;
    await _waitUntil(() => model.requests.length == 2);
    expect(oldResult.status, RunStatus.cancelled);
    expect(oldResult.error?.code, 'turn_superseded');
    expect(model.requests[1].messages.last.content, 'new goal');
    expect(
      (engine.eventBus as InMemoryEventBus)
          .history('thread-edit-latest')
          .any((event) => event.type == HarnessEventType.turnSuperseded),
      isTrue,
    );

    await engine.dispose();
  });

  test('draft promotion inserts the turn ahead of appended work', () async {
    final model = _BlockingFirstModelExecutor();
    final queue = InMemoryCommandQueue();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
      commandQueue: queue,
    );

    final first = await engine.start(
      HarnessRequest(
        requestId: 'request-draft-first',
        threadId: 'thread-drafts',
        goal: 'first',
        llmConfig: LLMConfig(model: 'test-model'),
      ),
    );
    await model.firstStarted.future;

    final appended = await engine.submit(
      const SubmitTurn(
        commandId: 'append-after-first',
        threadId: 'thread-drafts',
        input: 'append',
      ),
    );
    final draft = await engine.submit(
      const SubmitTurn(
        commandId: 'draft-after-first',
        threadId: 'thread-drafts',
        input: 'draft',
        queueMode: TurnQueueMode.draft,
      ),
    );
    expect(appended.status, CommandStatus.queued);
    expect(draft.status, CommandStatus.queued);
    expect(draft.turnId, isNotNull);

    await engine.submit(
      PromoteDraft(
        commandId: 'promote-draft',
        threadId: 'thread-drafts',
        targetTurnId: draft.turnId!,
      ),
    );
    model.releaseFirst.complete();
    await first.result;
    await _waitUntil(() => model.requests.length == 3);

    expect(model.requests[1].messages.last.content, 'draft');
    expect(model.requests[2].messages.last.content, 'append');
    expect(
      (engine.eventBus as InMemoryEventBus)
          .history('thread-drafts')
          .any((event) => event.type == HarnessEventType.turnPromoted),
      isTrue,
    );

    await engine.dispose();
  });
}

Future<void> _waitUntil(bool Function() predicate) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Condition was not met before timeout');
}

final class _ImmediateModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(role: AgentMessageRole.assistant, content: 'hello'),
    finishReason: ModelFinishReason.stop,
  );
}

final class _ErrorResponseModelExecutor implements ModelExecutor {
  final ModelFinishReason finishReason;
  var calls = 0;
  _ErrorResponseModelExecutor({this.finishReason = ModelFinishReason.error});
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    return ModelResponse(finishReason: finishReason);
  }
}

final class _ToolFailureThenErrorModelExecutor implements ModelExecutor {
  var _callCount = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    _callCount++;
    if (_callCount == 1) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'weather-tool-call',
            name: 'lookup_weather',
            arguments: const {},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(finishReason: ModelFinishReason.error);
  }
}

final class _CapturingModelExecutor implements ModelExecutor {
  final requests = <ModelRequest>[];

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'hello'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _RefreshingToolCatalog implements ToolCatalog {
  var includeTool = false;
  var refreshCount = 0;
  List<ToolDefinition> _tools = const [];

  @override
  Future<void> refresh() async {
    refreshCount++;
    _tools = includeTool
        ? [
            ToolDefinition(
              toolId: 'lookup-tool',
              functionName: 'lookup',
              description: 'Look up a value',
              riskLevel: ToolRiskLevel.safe,
            ),
          ]
        : const [];
  }

  @override
  Future<ToolCatalogSnapshot> snapshot() async =>
      ToolCatalogSnapshot(tools: _tools, createdAt: DateTime.now().toUtc());
}

final class _ToolThenMessageExecutor implements ModelExecutor {
  final requests = <ModelRequest>[];
  var _count = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    _count++;
    if (_count == 1) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'call-pause', name: 'lookup', arguments: {}),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'resumed',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _BlockingFirstModelExecutor implements ModelExecutor {
  final firstStarted = Completer<void>();
  final releaseFirst = Completer<void>();
  final requests = <ModelRequest>[];
  var _count = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    _count++;
    if (_count == 1) {
      firstStarted.complete();
      await releaseFirst.future;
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

final class _FailingRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    throw StateError('weather provider unavailable');
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {
    throw StateError('weather provider unavailable');
  }
}

final class _BlockingRuntime implements ToolRuntime {
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    started.complete();
    await release.future;
    return ToolReturn(id: functionCall.id, result: {'value': 'ready'});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

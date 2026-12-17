import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('checkpoint JSON round-trips run state and redacts by default', () {
    final config = LLMConfig(
      model: 'checkpoint-model',
      apiKey: 'secret',
      headers: {'authorization': 'Bearer secret'},
      contextWindowSize: 8192,
      maxTokens: 512,
    );
    final checkpoint = HarnessCheckpoint(
      threadId: 'thread-checkpoint',
      defaultConfig: config,
      configVersion: 3,
      sequence: 11,
      turns: [
        HarnessTurnCheckpoint(
          turnId: 'turn-checkpoint',
          threadId: 'thread-checkpoint',
          input: 'continue',
          inputMessage: AgentMessage(
            role: AgentMessageRole.user,
            content: 'continue',
            contentParts: [
              ImageContentPart(
                source: MediaReference.base64(
                  'ZmFrZQ==',
                  mimeType: 'image/png',
                ),
                metadata: {'fileName': 'checkpoint.png'},
              ),
            ],
          ),
          status: TurnStatus.paused,
          config: config,
          configVersion: 3,
          initialMessages: [
            AgentMessage(role: AgentMessageRole.user, content: 'continue'),
          ],
        ),
      ],
      runs: [
        HarnessRunCheckpoint(
          runId: 'run-checkpoint',
          turnId: 'turn-checkpoint',
          status: RunStatus.waitingForAdmission,
          config: config,
          configVersion: 3,
          admissionWaitingSince: DateTime.utc(2026, 1, 1, 12, 0),
          admissionWaitAttempts: 3,
          contractFingerprint: 'contract-sha256',
          messages: [
            AgentMessage(role: AgentMessageRole.user, content: 'continue'),
          ],
          pendingApproval: HarnessApprovalRequest(
            threadId: 'thread-checkpoint',
            turnId: 'turn-checkpoint',
            runId: 'run-checkpoint',
            callId: 'call-checkpoint',
            toolId: 'write-tool',
            functionName: 'write_file',
            functionCall: FunctionCall(
              id: 'call-checkpoint',
              name: 'write_file',
              arguments: {'path': 'a.txt'},
            ),
          ),
          pendingApprovalDecision: false,
        ),
      ],
    );

    final redacted = checkpoint.toJson();
    expect((redacted['defaultConfig'] as Map)['apiKey'], isNull);
    expect((redacted['defaultConfig'] as Map)['headers'], '<redacted>');

    final restored = HarnessCheckpoint.fromJson(
      checkpoint.toJson(includeSecrets: true),
    );
    expect(restored.threadId, checkpoint.threadId);
    final restoredInput = restored.turns.single.inputMessage!;
    expect(restoredInput.content, 'continue');
    final restoredImage = restoredInput.contentParts
        .whereType<ImageContentPart>()
        .single;
    expect(restoredImage.metadata['fileName'], 'checkpoint.png');
    expect(restored.configVersion, 3);
    expect(restored.defaultConfig.apiKey, 'secret');
    expect(restored.runs.single.pendingApproval?.callId, 'call-checkpoint');
    expect(restored.runs.single.pendingApprovalDecision, isFalse);
    expect(restored.runs.single.status, RunStatus.waitingForAdmission);
    expect(
      restored.runs.single.admissionWaitingSince,
      DateTime.utc(2026, 1, 1, 12, 0),
    );
    expect(restored.runs.single.admissionWaitAttempts, 3);
    expect(restored.runs.single.contractFingerprint, 'contract-sha256');
    expect(
      restored.runs.single.pendingApproval?.functionCall.arguments['path'],
      'a.txt',
    );
  });

  for (final rejectResume in [false, true]) {
    test(
      'automatic recovery handles old receipts and enqueue rejection: $rejectResume',
      () async {
        final store = InMemoryHarnessPersistence();
        final queue = _RecoveryCommandQueue(rejectResume: rejectResume);
        await queue.delegate.enqueue(
          const ResumeRun(
            commandId: 'command-1',
            threadId: 'thread-restore',
            targetRunId: 'run-restore',
          ),
        );
        queue.delegate.takeNext('thread-restore');
        final config = LLMConfig(model: 'restore-model', maxTokens: 512);
        await store.saveCheckpoint(
          HarnessCheckpoint(
            threadId: 'thread-restore',
            defaultConfig: config,
            configVersion: 1,
            sequence: 0,
            turns: [
              HarnessTurnCheckpoint(
                turnId: 'turn-restore',
                threadId: 'thread-restore',
                input: 'resume this',
                status: TurnStatus.running,
                config: config,
                configVersion: 1,
                limits: const RunLimits(continuous: true),
                initialMessages: [
                  AgentMessage(
                    role: AgentMessageRole.user,
                    content: 'resume this',
                  ),
                ],
              ),
            ],
            runs: [
              HarnessRunCheckpoint(
                runId: 'run-restore',
                turnId: 'turn-restore',
                status: RunStatus.running,
                config: config,
                configVersion: 1,
                messages: [
                  AgentMessage(
                    role: AgentMessageRole.user,
                    content: 'resume this',
                  ),
                ],
              ),
            ],
            queuedTurns: [
              SubmitTurn(
                commandId: 'pending-follow-up',
                threadId: 'thread-restore',
                input: 'continue',
                turnId: 'turn-follow-up',
                runId: 'run-follow-up',
              ),
            ],
          ),
        );
        final engine = await InMemoryHarnessEngine.restoreFrom(
          persistence: store,
          commandQueue: queue,
          modelExecutor: _ImmediateModelExecutor(),
          toolCatalog: InMemoryToolCatalog(const []),
          toolRouter: RuntimeToolRouter(_NoopRuntime()),
        );
        addTearDown(engine.dispose);
        if (rejectResume) {
          final event = await engine
              .subscribeEvents('thread-restore')
              .firstWhere(
                (event) =>
                    event.type == 'run.paused' &&
                    event.data['reason'] == 'automatic_resume_enqueue_failed',
              )
              .timeout(const Duration(seconds: 2));
          expect(event.data['autoResumePending'], false);
          expect(event.data['resumeRequired'], true);
          final checkpoint = (await store.loadCheckpoints()).single;
          expect(checkpoint.runs.single.autoResumePending, false);
          expect(
            queue.pending('thread-restore').whereType<SubmitTurn>(),
            hasLength(1),
          );
        } else {
          final result = await engine
              .waitForRun('run-restore')
              .timeout(const Duration(seconds: 2));
          expect(result.status, RunStatus.completed);
          final event = await engine
              .subscribeEvents('thread-restore')
              .firstWhere(
                (event) =>
                    event.type == 'run.completed' &&
                    event.runId == 'run-follow-up',
              )
              .timeout(const Duration(seconds: 2));
          expect(event.runId, 'run-follow-up');
          expect(queue.pending('thread-restore'), isEmpty);
        }
      },
    );
  }

  test('persistent engine restores an interrupted run as paused', () async {
    final store = InMemoryHarnessPersistence();
    final config = LLMConfig(model: 'restore-model', maxTokens: 512);
    await store.saveCheckpoint(
      HarnessCheckpoint(
        threadId: 'thread-restore',
        defaultConfig: config,
        configVersion: 1,
        sequence: 1,
        turns: [
          HarnessTurnCheckpoint(
            turnId: 'turn-restore',
            threadId: 'thread-restore',
            input: 'resume this',
            status: TurnStatus.running,
            config: config,
            configVersion: 1,
            initialMessages: [
              AgentMessage(role: AgentMessageRole.user, content: 'resume this'),
            ],
          ),
        ],
        runs: [
          HarnessRunCheckpoint(
            runId: 'run-restore',
            turnId: 'turn-restore',
            status: RunStatus.running,
            config: config,
            configVersion: 1,
            messages: [
              AgentMessage(role: AgentMessageRole.user, content: 'resume this'),
            ],
          ),
        ],
      ),
    );
    await store.appendEvent(
      HarnessEvent(
        eventId: 'thread-restore:event:1',
        threadId: 'thread-restore',
        sequence: 1,
        timestamp: DateTime.utc(2026, 1, 1),
        type: HarnessEventType.runStarted,
        lifecycle: EventLifecycle.started,
      ),
    );

    final engine = await InMemoryHarnessEngine.restoreFrom(
      persistence: store,
      modelExecutor: _ImmediateModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    final recovered = engine
        .subscribeEvents('thread-restore')
        .firstWhere((event) => event.type == 'run.paused');
    final recoveredEvent = await recovered.timeout(const Duration(seconds: 2));

    expect(recoveredEvent.data['reason'], 'recovered_after_restart');

    await engine.submit(
      const ResumeRun(
        commandId: 'resume-restored',
        threadId: 'thread-restore',
        targetRunId: 'run-restore',
      ),
    );
    final result = await engine
        .waitForRun('run-restore')
        .timeout(const Duration(seconds: 2));

    expect(result.status, RunStatus.completed);
    expect(result.output, 'restored');

    await engine.dispose();
  });

  test(
    'a recovered approval can be resolved before the Run is resumed',
    () async {
      final store = InMemoryHarnessPersistence();
      final config = LLMConfig(model: 'approval-restore-model', maxTokens: 512);
      final functionCall = FunctionCall(
        id: 'recovered-call',
        name: 'write_file',
        arguments: {'path': 'a.txt'},
      );
      final approval = HarnessApprovalRequest(
        threadId: 'thread-approval-restore',
        turnId: 'turn-approval-restore',
        runId: 'run-approval-restore',
        callId: functionCall.id,
        toolId: 'write-tool',
        functionName: functionCall.name,
        functionCall: functionCall,
      );
      final userMessage = AgentMessage(
        role: AgentMessageRole.user,
        content: 'write file',
      );
      await store.saveCheckpoint(
        HarnessCheckpoint(
          threadId: 'thread-approval-restore',
          defaultConfig: config,
          configVersion: 1,
          sequence: 0,
          turns: [
            HarnessTurnCheckpoint(
              turnId: 'turn-approval-restore',
              threadId: 'thread-approval-restore',
              input: 'write file',
              status: TurnStatus.paused,
              config: config,
              configVersion: 1,
              initialMessages: [userMessage],
            ),
          ],
          runs: [
            HarnessRunCheckpoint(
              runId: 'run-approval-restore',
              turnId: 'turn-approval-restore',
              status: RunStatus.paused,
              config: config,
              configVersion: 1,
              messages: [
                userMessage,
                AgentMessage(
                  role: AgentMessageRole.assistant,
                  content: '',
                  metadata: {
                    'functionCalls': [functionCall.toJson()],
                  },
                ),
              ],
              pendingApproval: approval,
            ),
          ],
        ),
      );
      final runtime = _RecordingRuntime();
      final engine = await InMemoryHarnessEngine.restoreFrom(
        persistence: store,
        modelExecutor: _RecoveredApprovalModelExecutor(),
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'write-tool',
            functionName: 'write_file',
            description: 'Write a file',
            tags: {'write'},
            sideEffect: true,
          ),
        ]),
        toolRouter: RuntimeToolRouter(runtime),
      );

      await engine.submit(
        const ResolveApproval(
          commandId: 'resolve-recovered-approval',
          threadId: 'thread-approval-restore',
          targetRunId: 'run-approval-restore',
          callId: 'recovered-call',
          approved: true,
        ),
      );
      await engine.submit(
        const ResumeRun(
          commandId: 'resume-recovered-approval',
          threadId: 'thread-approval-restore',
          targetRunId: 'run-approval-restore',
        ),
      );
      final result = await engine
          .waitForRun('run-approval-restore')
          .timeout(const Duration(seconds: 2));

      expect(result.status, RunStatus.completed);
      expect(result.output, 'approval restored');
      expect(runtime.calls, hasLength(1));

      await engine.dispose();
    },
  );

  test('restores queued work with its original command and run ids', () async {
    final store = InMemoryHarnessPersistence();
    final config = LLMConfig(model: 'queued-restore-model');
    final queued = const SubmitTurn(
      commandId: 'queued-after-restart',
      threadId: 'thread-queued-restore',
      input: 'queued work',
      turnId: 'turn-queued-restore',
      runId: 'run-queued-restore',
    );
    await store.saveCheckpoint(
      HarnessCheckpoint(
        threadId: 'thread-queued-restore',
        defaultConfig: config,
        configVersion: 1,
        sequence: 0,
        queuedTurns: [queued],
      ),
    );

    final engine = await InMemoryHarnessEngine.restoreFrom(
      persistence: store,
      modelExecutor: _ImmediateModelExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    final completed = engine
        .subscribeEvents('thread-queued-restore')
        .firstWhere((event) => event.type == 'run.completed');
    final completedEvent = await completed.timeout(const Duration(seconds: 2));
    final result = await engine.waitForRun(completedEvent.runId!);

    expect(completedEvent.runId, 'run-queued-restore');
    expect(result.status, RunStatus.completed);

    await engine.dispose();
  });

  test('ResolveApproval releases a side-effecting OpenTool call', () async {
    final runtime = _RecordingRuntime();
    final engine = InMemoryHarnessEngine(
      modelExecutor: _ApprovalModelExecutor(),
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'write-tool',
          functionName: 'write_file',
          description: 'Write a file',
          sideEffect: true,
        ),
      ]),
      toolRouter: RuntimeToolRouter(runtime),
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'approval-request',
        threadId: 'thread-approval',
        goal: 'write a file',
        llmConfig: LLMConfig(model: 'approval-model'),
      ),
    );
    final required = handle.harnessEvents.firstWhere(
      (event) => event.type == 'approval.required',
    );
    final requiredEvent = await required.timeout(const Duration(seconds: 2));

    await engine.submit(
      ResolveApproval(
        commandId: 'approval-resolve',
        threadId: 'thread-approval',
        targetRunId: handle.runId,
        callId: requiredEvent.callId!,
        approved: true,
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 2));

    expect(result.status, RunStatus.completed);
    expect(runtime.calls, hasLength(1));

    await engine.dispose();
  });
}

final class _ImmediateModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(
      role: AgentMessageRole.assistant,
      content: 'restored',
    ),
    finishReason: ModelFinishReason.stop,
  );
}

final class _ApprovalModelExecutor implements ModelExecutor {
  var count = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    count++;
    if (count == 1) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'approval-call',
            name: 'write_file',
            arguments: {'path': 'a.txt'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'write completed',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _RecoveredApprovalModelExecutor implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(
      role: AgentMessageRole.assistant,
      content: 'approval restored',
    ),
    finishReason: ModelFinishReason.stop,
  );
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

final class _RecordingRuntime implements ToolRuntime {
  final calls = <FunctionCall>[];

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    calls.add(functionCall);
    return ToolReturn(id: functionCall.id, result: {'written': true});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

final class _RecoveryCommandQueue implements CommandQueue {
  final delegate = InMemoryCommandQueue();
  final bool rejectResume;
  _RecoveryCommandQueue({required this.rejectResume});
  @override
  Future<CommandReceipt> enqueue(HarnessCommand command) {
    if (rejectResume && command is ResumeRun) {
      return Future.value(
        CommandReceipt(
          commandId: command.commandId,
          threadId: command.threadId,
          status: CommandStatus.rejected,
          reason: 'Storage temporarily unavailable',
        ),
      );
    }
    return delegate.enqueue(command);
  }

  @override
  List<HarnessCommand> pending(String threadId) => delegate.pending(threadId);
  @override
  HarnessCommand? takeNext(String threadId) => delegate.takeNext(threadId);
}

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:test/test.dart';

void main() {
  group('LLMConfig', () {
    test('redacts secrets from diagnostics', () {
      final config = LLMConfig(
        model: 'example-model',
        apiKey: 'secret',
        headers: {'authorization': 'Bearer secret'},
      );

      final redacted = config.toRedactedMap();

      expect(redacted['model'], 'example-model');
      expect(redacted.containsKey('apiKey'), isFalse);
      expect(redacted['headers'], '<redacted>');
    });

    test('rejects invalid configuration', () {
      expect(() => LLMConfig(model: '', maxTokens: 0), throwsArgumentError);
    });
  });

  group('Harness events', () {
    test('uses a stable Harness lifecycle envelope', () {
      final event = HarnessEvent(
        eventId: 'event-1',
        threadId: 'thread-1',
        runId: 'run-1',
        sequence: 1,
        timestamp: DateTime.utc(2026, 1, 1),
        type: HarnessEventType.planStarted,
        lifecycle: EventLifecycle.started,
        payload: {'planId': 'plan-1'},
      );

      final json = event.toJson();

      expect(json['type'], 'plan.started');
      expect(json['lifecycle'], 'started');
      expect(json['payload'], {'planId': 'plan-1'});
    });
  });

  group('RunStateMachine', () {
    const machine = RunStateMachine();

    test('supports pause and resume', () {
      var status = machine.transition(RunStatus.created, RunAction.prepare);
      status = machine.transition(status, RunAction.start);
      status = machine.transition(status, RunAction.requestPause);
      status = machine.transition(status, RunAction.pause);
      status = machine.transition(status, RunAction.resume);

      expect(status, RunStatus.running);
    });

    test('rejects invalid transitions', () {
      expect(
        () => machine.transition(RunStatus.completed, RunAction.resume),
        throwsA(isA<InvalidRunTransition>()),
      );
    });
  });

  group('Command priority', () {
    test('control commands take priority over work commands', () {
      final work = SubmitTurn(
        commandId: 'command-1',
        threadId: 'thread-1',
        input: 'continue',
      );
      final control = PauseRun(
        commandId: 'command-2',
        threadId: 'thread-1',
        targetRunId: 'run-1',
      );

      expect(control.priority, CommandPriority.control);
      expect(work.priority, CommandPriority.work);
      const steer = SubmitTurn(
        commandId: 'command-steer',
        threadId: 'thread-1',
        input: 'redirect',
        queueMode: TurnQueueMode.steer,
      );
      expect(steer.priority, CommandPriority.control);
    });

    test('dequeues control commands before work commands', () async {
      final queue = InMemoryCommandQueue();
      await queue.enqueue(
        const SubmitTurn(
          commandId: 'command-1',
          threadId: 'thread-1',
          input: 'continue',
        ),
      );
      await queue.enqueue(
        const PauseRun(
          commandId: 'command-2',
          threadId: 'thread-1',
          targetRunId: 'run-1',
        ),
      );

      expect(queue.takeNext('thread-1')?.type, 'pause_run');
      expect(queue.takeNext('thread-1')?.type, 'submit_turn');
      expect(queue.takeNext('thread-1'), isNull);
    });

    test('deduplicates command ids', () async {
      final queue = InMemoryCommandQueue();
      final first = await queue.enqueue(
        const SubmitTurn(
          commandId: 'command-1',
          threadId: 'thread-1',
          input: 'once',
        ),
      );
      final second = await queue.enqueue(
        const SubmitTurn(
          commandId: 'command-1',
          threadId: 'thread-1',
          input: 'again',
        ),
      );

      expect(first.status, CommandStatus.queued);
      expect(second.status, CommandStatus.duplicate);
      expect(queue.pending('thread-1'), hasLength(1));
    });

    test(
      'turn queue modes keep drafts durable and prioritize insertNext',
      () async {
        final queue = InMemoryCommandQueue();
        await queue.enqueue(
          const SubmitTurn(
            commandId: 'append-command',
            threadId: 'thread-queue',
            turnId: 'append-turn',
            input: 'append',
          ),
        );
        await queue.enqueue(
          const SubmitTurn(
            commandId: 'draft-command',
            threadId: 'thread-queue',
            turnId: 'draft-turn',
            input: 'draft',
            queueMode: TurnQueueMode.draft,
          ),
        );
        await queue.enqueue(
          const SubmitTurn(
            commandId: 'next-command',
            threadId: 'thread-queue',
            turnId: 'next-turn',
            input: 'next',
            queueMode: TurnQueueMode.insertNext,
          ),
        );

        expect(queue.takeNext('thread-queue')?.type, 'submit_turn');
        expect(
          (queue.pending('thread-queue').first as SubmitTurn).turnId,
          'append-turn',
        );
        expect(queue.takeNext('thread-queue')?.type, 'submit_turn');
        expect(queue.takeNext('thread-queue'), isNull);
        expect(
          (queue.pending('thread-queue').single as SubmitTurn).queueMode,
          TurnQueueMode.draft,
        );
      },
    );

    test('drafts can be promoted, reordered, and discarded', () async {
      final queue = InMemoryCommandQueue();
      for (final turnId in ['draft-a', 'draft-b', 'draft-c']) {
        await queue.enqueue(
          SubmitTurn(
            commandId: 'command-$turnId',
            threadId: 'thread-drafts',
            turnId: turnId,
            input: turnId,
            queueMode: TurnQueueMode.draft,
          ),
        );
      }

      expect(
        await queue.reorderDraft(
          'thread-drafts',
          'draft-c',
          beforeTurnId: 'draft-a',
        ),
        isTrue,
      );
      expect(
        queue
            .pending('thread-drafts')
            .map((command) => (command as SubmitTurn).turnId),
        ['draft-c', 'draft-a', 'draft-b'],
      );

      expect(await queue.promoteDraft('thread-drafts', 'draft-a'), isTrue);
      final promoted = queue.takeNext('thread-drafts') as SubmitTurn;
      expect(promoted.turnId, 'draft-a');
      expect(promoted.queueMode, TurnQueueMode.insertNext);

      final discarded = await queue.discardDraft('thread-drafts', 'draft-b');
      expect(discarded?.status, CommandStatus.discarded);
      expect(queue.pending('thread-drafts').single, isA<SubmitTurn>());
    });

    test('new command fields round-trip through the wire codec', () {
      final submit = SubmitTurn(
        commandId: 'draft-command',
        threadId: 'thread-codec',
        turnId: 'draft-turn',
        runId: 'draft-run',
        input: 'draft input',
        inputContentParts: [
          ImageContentPart(
            source: MediaReference.base64('ZmFrZQ==', mimeType: 'image/png'),
            metadata: {'fileName': 'sample.png'},
          ),
        ],
        queueMode: TurnQueueMode.draft,
      );
      final restoredSubmit =
          harnessCommandFromJson(harnessCommandToJson(submit)) as SubmitTurn;
      expect(restoredSubmit.queueMode, TurnQueueMode.draft);
      expect(restoredSubmit.turnId, 'draft-turn');
      final restoredImage =
          restoredSubmit.inputContentParts.single as ImageContentPart;
      expect(restoredImage.source.value, 'ZmFrZQ==');
      expect(restoredImage.metadata['fileName'], 'sample.png');

      final steer = SubmitTurn(
        commandId: 'steer-command',
        threadId: 'thread-codec',
        input: 'redirect the current run',
        queueMode: TurnQueueMode.steer,
      );
      final restoredSteer =
          harnessCommandFromJson(harnessCommandToJson(steer)) as SubmitTurn;
      expect(restoredSteer.queueMode, TurnQueueMode.steer);

      final latest = const EditLatestAndResend(
        commandId: 'edit-latest',
        threadId: 'thread-codec',
        expectedTurnId: 'turn-1',
        newInput: 'updated',
      );
      final restoredLatest =
          harnessCommandFromJson(harnessCommandToJson(latest))
              as EditLatestAndResend;
      expect(restoredLatest.expectedTurnId, 'turn-1');
      expect(restoredLatest.newInput, 'updated');

      final reorder = const ReorderDraft(
        commandId: 'reorder',
        threadId: 'thread-codec',
        targetTurnId: 'turn-2',
        beforeTurnId: 'turn-1',
      );
      final restoredReorder =
          harnessCommandFromJson(harnessCommandToJson(reorder)) as ReorderDraft;
      expect(restoredReorder.beforeTurnId, 'turn-1');
    });

    test('an active edit replacement survives checkpoint encoding', () {
      final checkpoint = HarnessCheckpoint(
        threadId: 'thread-checkpoint',
        defaultConfig: LLMConfig(model: 'model'),
        configVersion: 1,
        sequence: 0,
        runs: [
          HarnessRunCheckpoint(
            runId: 'run-1',
            turnId: 'turn-1',
            status: RunStatus.paused,
            config: LLMConfig(model: 'model'),
            configVersion: 1,
            replacement: const SubmitTurn(
              commandId: 'replacement-command',
              threadId: 'thread-checkpoint',
              turnId: 'replacement-turn',
              runId: 'replacement-run',
              input: 'replacement',
              queueMode: TurnQueueMode.insertNext,
            ),
          ),
        ],
      );

      final restored = HarnessCheckpoint.fromJson(checkpoint.toJson());
      expect(restored.runs.single.replacement?.turnId, 'replacement-turn');
      expect(
        restored.runs.single.replacement?.queueMode,
        TurnQueueMode.insertNext,
      );
    });
  });
}

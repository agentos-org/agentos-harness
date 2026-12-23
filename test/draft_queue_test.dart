import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:test/test.dart';

void main() {
  test('JSON command queue persists the draft lifecycle', () async {
    final directory = await Directory.systemTemp.createTemp(
      'agentos-harness-drafts-',
    );
    try {
      final path = '${directory.path}/commands.json';
      final queue = await JsonFileCommandQueue.open(path);
      await queue.enqueue(
        const SubmitTurn(
          commandId: 'draft-1-command',
          threadId: 'draft-thread',
          turnId: 'draft-1',
          input: 'one',
          queueMode: TurnQueueMode.draft,
        ),
      );
      await queue.enqueue(
        const SubmitTurn(
          commandId: 'draft-2-command',
          threadId: 'draft-thread',
          turnId: 'draft-2',
          input: 'two',
          queueMode: TurnQueueMode.draft,
        ),
      );
      await queue.flush();

      final restored = await JsonFileCommandQueue.open(path);
      expect(
        await restored.reorderDraft(
          'draft-thread',
          'draft-2',
          beforeTurnId: 'draft-1',
        ),
        isTrue,
      );
      await restored.flush();

      final reordered = await JsonFileCommandQueue.open(path);
      expect(
        reordered
            .pending('draft-thread')
            .map((command) => (command as SubmitTurn).turnId),
        ['draft-2', 'draft-1'],
      );
      final discarded = await reordered.discardDraft('draft-thread', 'draft-1');
      expect(discarded?.status, CommandStatus.discarded);
      await reordered.flush();

      final afterDiscard = await JsonFileCommandQueue.open(path);
      expect(afterDiscard.pending('draft-thread').single, isA<SubmitTurn>());
      expect(
        (afterDiscard.pending('draft-thread').single as SubmitTurn).queueMode,
        TurnQueueMode.draft,
      );
      expect(
        await afterDiscard.promoteDraft('draft-thread', 'draft-2'),
        isTrue,
      );
      await afterDiscard.flush();

      final afterPromote = await JsonFileCommandQueue.open(path);
      final promoted =
          afterPromote.pending('draft-thread').single as SubmitTurn;
      expect(promoted.queueMode, TurnQueueMode.insertNext);
      final next = afterPromote.takeNext('draft-thread');
      await afterPromote.flush();
      expect((next as SubmitTurn).turnId, 'draft-2');
    } finally {
      await directory.delete(recursive: true);
    }
  });
}

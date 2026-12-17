import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:test/test.dart';

void main() {
  test(
    'JSONL receipts satisfy replay and reconciliation contracts after reopen',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'harness-jsonl-receipt-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final store = JsonlReceiptStore(dir.path);
      final tool = await HarnessAdapterConformance.toolReceiptAdapter(store);
      final model = await HarnessAdapterConformance.modelReceiptAdapter(store);
      expect(tool.passed, isTrue, reason: tool.summary);
      expect(model.passed, isTrue, reason: model.summary);
      final reopened = JsonlReceiptStore(dir.path);
      expect((await reopened.listReceipts()).length, 2);
      expect((await reopened.listModelReceipts()).length, 2);
      expect(
        (await reopened.listReceipts()).every(
          (receipt) => receipt.status == ToolReceiptStatus.completed,
        ),
        isTrue,
      );
      expect(
        (await reopened.listModelReceipts()).every(
          (receipt) => receipt.status == ModelReceiptStatus.completed,
        ),
        isTrue,
      );
    },
  );

  test('concurrent claims are atomic and retain uncertain outcomes', () async {
    final dir = await Directory.systemTemp.createTemp('harness-jsonl-claim-');
    addTearDown(() => dir.delete(recursive: true));
    final first = JsonlReceiptStore(dir.path);
    final second = JsonlReceiptStore(dir.path);
    final pending = ToolCallReceipt(
      idempotencyKey: 'same',
      callId: 'call',
      toolId: 'write',
      functionName: 'write',
      threadId: 'app-a-thread',
      runId: 'run-a',
      status: ToolReceiptStatus.pending,
      sideEffectStatus: ToolSideEffectStatus.accepted,
      startedAt: DateTime.utc(2026),
    );
    final claims = await Future.wait([
      first.claim(pending),
      second.claim(pending),
    ]);
    expect(
      claims.map((claim) => claim.status),
      unorderedEquals([
        ToolReceiptClaimStatus.claimed,
        ToolReceiptClaimStatus.reconciliationRequired,
      ]),
    );
    final conflict = await second.claim(
      ToolCallReceipt(
        idempotencyKey: 'same',
        callId: 'different',
        toolId: 'write',
        functionName: 'write',
        status: ToolReceiptStatus.pending,
        sideEffectStatus: ToolSideEffectStatus.accepted,
        startedAt: DateTime.utc(2026),
      ),
    );
    expect(conflict.status, ToolReceiptClaimStatus.conflict);
    await first.saveReceipt(
      pending.copyWith(
        status: ToolReceiptStatus.unknown,
        sideEffectStatus: ToolSideEffectStatus.unknown,
      ),
    );
    expect(
      (await second.claim(pending)).status,
      ToolReceiptClaimStatus.reconciliationRequired,
    );
    final complete = await second.reconcileReceipt(
      'same',
      status: ToolReceiptStatus.completed,
      sideEffectStatus: ToolSideEffectStatus.completed,
      result: {'text': 'saved'},
    );
    expect(complete.result, {'text': 'saved'});
    expect((await first.claim(pending)).status, ToolReceiptClaimStatus.replay);
  });

  test('recovers a torn tail without losing the prior receipt', () async {
    final dir = await Directory.systemTemp.createTemp(
      'harness-jsonl-receipt-tail-',
    );
    addTearDown(() => dir.delete(recursive: true));
    final store = JsonlReceiptStore(dir.path);
    final pending = ModelCallReceipt(
      idempotencyKey: 'model',
      requestHash: 'hash',
      model: 'test',
      status: ModelReceiptStatus.pending,
      startedAt: DateTime.utc(2026),
    );
    await store.claimModelCall(pending);
    final file = await Directory('${dir.path}/model')
        .list()
        .where((entry) => entry.path.endsWith('.jsonl'))
        .cast<File>()
        .single;
    await file.writeAsString('{"version":1', mode: FileMode.append);
    final reopened = JsonlReceiptStore(dir.path);
    expect(
      (await reopened.loadModelReceipt('model'))!.status,
      ModelReceiptStatus.pending,
    );
    await reopened.saveModelReceipt(
      pending.copyWith(
        status: ModelReceiptStatus.completed,
        response: ModelResponse(
          message: AgentMessage(
            role: AgentMessageRole.assistant,
            content: 'restored',
          ),
          finishReason: ModelFinishReason.stop,
        ),
      ),
    );
    expect(
      (await reopened.loadModelReceipt('model'))!.response!.message!.content,
      'restored',
    );
    expect(
      (await file.readAsLines()).every((line) => jsonDecode(line) is Map),
      isTrue,
    );
  });

  test('deleting one conversation removes only its own receipts', () async {
    final dir = await Directory.systemTemp.createTemp(
      'harness-jsonl-receipt-delete-',
    );
    addTearDown(() => dir.delete(recursive: true));
    final store = JsonlReceiptStore(dir.path);
    for (final thread in ['app-a', 'app-b']) {
      await store.saveModelReceipt(
        ModelCallReceipt(
          idempotencyKey: 'model-$thread',
          requestHash: 'hash',
          threadId: thread,
          runId: 'run-$thread',
          model: 'test',
          status: ModelReceiptStatus.pending,
          startedAt: DateTime.utc(2026),
        ),
      );
      await store.saveReceipt(
        ToolCallReceipt(
          idempotencyKey: 'tool-$thread',
          callId: 'call-$thread',
          toolId: 'tool',
          functionName: 'f',
          threadId: thread,
          runId: 'run-$thread',
          status: ToolReceiptStatus.pending,
          sideEffectStatus: ToolSideEffectStatus.accepted,
          startedAt: DateTime.utc(2026),
        ),
      );
    }
    await store.deleteThread('app-a', runIds: {'run-app-a'});
    expect(await store.loadModelReceipt('model-app-a'), isNull);
    expect(await store.loadReceipt('tool-app-a'), isNull);
    expect(await store.loadModelReceipt('model-app-b'), isNotNull);
    expect(await store.loadReceipt('tool-app-b'), isNotNull);
  });

  test('model claims and retention stay scoped to the requested run', () async {
    final dir = await Directory.systemTemp.createTemp('harness-jsonl-model-');
    addTearDown(() => dir.delete(recursive: true));
    final a = JsonlReceiptStore(dir.path);
    final b = JsonlReceiptStore(dir.path);
    ModelCallReceipt pending(String id, String hash, String run) =>
        ModelCallReceipt(
          idempotencyKey: id,
          requestHash: hash,
          runId: run,
          model: 'test',
          status: ModelReceiptStatus.pending,
          startedAt: DateTime.utc(2026),
        );
    final item = pending('same-key', 'hash-a', 'run-a');
    final claims = await Future.wait([
      a.claimModelCall(item),
      b.claimModelCall(item),
    ]);
    expect(
      claims.map((claim) => claim.status),
      unorderedEquals([
        ModelReceiptClaimStatus.claimed,
        ModelReceiptClaimStatus.reconciliationRequired,
      ]),
    );
    expect(
      (await b.claimModelCall(pending('same-key', 'hash-b', 'run-a'))).status,
      ModelReceiptClaimStatus.conflict,
    );
    await a.saveModelReceipt(pending('other-key', 'hash-c', 'run-b'));
    expect((await a.listModelReceipts(runId: 'run-a')), hasLength(1));
    expect(
      await a.purgeModelReceipts(before: DateTime.utc(2027), runId: 'run-a'),
      1,
    );
    expect(await b.loadModelReceipt('same-key'), isNull);
    expect(await b.loadModelReceipt('other-key'), isNotNull);
  });

  test('a corrupt committed receipt fails closed', () async {
    final dir = await Directory.systemTemp.createTemp('harness-jsonl-corrupt-');
    addTearDown(() => dir.delete(recursive: true));
    final store = JsonlReceiptStore(dir.path);
    await store.claimModelCall(
      ModelCallReceipt(
        idempotencyKey: 'key',
        requestHash: 'hash',
        model: 'test',
        status: ModelReceiptStatus.pending,
        startedAt: DateTime.utc(2026),
      ),
    );
    final file = await Directory('${dir.path}/model')
        .list()
        .where((entry) => entry.path.endsWith('.jsonl'))
        .cast<File>()
        .single;
    await file.writeAsString('{not valid json}\n', mode: FileMode.append);
    expect(
      () => store.loadModelReceipt('key'),
      throwsA(isA<FormatException>()),
    );
  });
}

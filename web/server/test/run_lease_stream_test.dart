import 'dart:io';
import 'dart:async';
import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  for (final suppressHeartbeat in [false, true]) {
    test(
      'Trust streaming survives lease periods, heartbeat suppressed=$suppressHeartbeat',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'harness-stream-lease-',
        );
        final store = await JsonlHarnessStorage.open(
          '${dir.path}/state.sqlite',
        );
        final engine = InMemoryHarnessEngine(
          persistence: store.persistence,
          commandQueue: store.commandQueue,
          runLeaseStore: store.runLeaseStore,
          modelCallReceiptStore: store.modelCallReceiptStore,
          toolReceiptStore: store.toolReceiptStore,
          modelExecutor: _StreamingModel(),
          toolCatalog: InMemoryToolCatalog([]),
          toolRouter: RuntimeToolRouter(_NoTools()),
          runLeaseDuration: const Duration(milliseconds: 300),
        );
        try {
          final handle = await runZoned(
            () => engine.start(
              HarnessRequest(
                requestId: 'stream',
                threadId: 'stream',
                goal: 'Explain',
                llmConfig: LLMConfig(model: 'test'),
                toolPolicy: ToolPolicy(
                  approvalMode: ToolApprovalMode.fullAccess,
                ),
              ),
            ),
            zoneSpecification: suppressHeartbeat
                ? ZoneSpecification(
                    createPeriodicTimer:
                        (self, parent, zone, duration, callback) =>
                            _SilentTimer(),
                  )
                : null,
          );
          final result = await handle.result.timeout(
            const Duration(seconds: 5),
          );
          expect(result.error, isNull);
          expect(result.status, RunStatus.completed);
        } finally {
          await engine.dispose();
          store.close();
          await dir.delete(recursive: true);
        }
      },
    );
  }
  test('a replaced lease is still fenced in Trust mode', () async {
    final dir = await Directory.systemTemp.createTemp(
      'harness-lease-takeover-',
    );
    final store = await JsonlHarnessStorage.open('${dir.path}/state.sqlite');
    late InMemoryHarnessEngine engine;
    RunLease? replacement;
    engine = InMemoryHarnessEngine(
      persistence: store.persistence,
      commandQueue: store.commandQueue,
      runLeaseStore: store.runLeaseStore,
      modelCallReceiptStore: store.modelCallReceiptStore,
      modelExecutor: _StreamingModel(
        onChunk: (request, index) async {
          if (index != 6) return;
          final checkpoint = (await store.persistence.loadCheckpoint(
            request.threadId!,
          ))!;
          final leaseId = checkpoint.runs
              .firstWhere((run) => run.runId == request.runId)
              .runLeaseId!;
          await store.runLeaseStore.releaseRunLease(
            RunLease(
              runId: request.runId!,
              workerId: engine.workerId,
              leaseId: leaseId,
              expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 1)),
            ),
          );
          replacement = await store.runLeaseStore.acquireRunLease(
            request.runId!,
            workerId: 'replacement-worker',
            leaseDuration: const Duration(seconds: 5),
          );
        },
      ),
      toolCatalog: InMemoryToolCatalog([]),
      toolRouter: RuntimeToolRouter(_NoTools()),
      runLeaseDuration: const Duration(milliseconds: 300),
    );
    try {
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'takeover',
          threadId: 'takeover',
          goal: 'Explain',
          llmConfig: LLMConfig(model: 'test'),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 5));
      expect(result.status, RunStatus.failed);
      expect(result.error?.code, 'run_lease_lost');
      expect(replacement, isNotNull);
      expect(
        await (store.runLeaseStore as RunLeaseVerifier).isCurrentRunLease(
          replacement!,
        ),
        isTrue,
      );
    } finally {
      await engine.dispose();
      store.close();
      await dir.delete(recursive: true);
    }
  });
}

class _SilentTimer implements Timer {
  bool _active = true;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
  @override
  void cancel() {
    _active = false;
  }
}

class _StreamingModel implements ModelExecutor {
  final Future<void> Function(ModelRequest, int)? onChunk;
  _StreamingModel({this.onChunk});
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    for (var i = 0; i < 60; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await onChunk?.call(request, i);
      await events(
        HarnessEvent(
          eventId: 'chunk-$i',
          threadId: request.threadId!,
          turnId: request.turnId,
          runId: request.runId,
          sequence: i + 1,
          timestamp: DateTime.now().toUtc(),
          type: HarnessEventType.agentChunk,
          lifecycle: EventLifecycle.delta,
          payload: {'kind': 'reasoning', 'text': 'working'},
        ),
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
      finishReason: ModelFinishReason.stop,
    );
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

import 'dart:async';

import 'package:agentos_harness/agentos_harness_client.dart';
import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:test/test.dart';

void main() {
  test(
    'HTTP result returns current state without waiting for the accepted handle',
    () async {
      final engine = _CurrentEngine();
      final server = HarnessHttpServer(engine: engine, port: 0);
      await server.start();
      final client = HarnessClient(
        baseUrl: Uri.parse('http://127.0.0.1:${server.boundPort}'),
        requestTimeout: const Duration(seconds: 1),
      );
      try {
        await client.startRun(
          threadId: 'thread',
          request: HarnessRequest(
            requestId: 'request',
            goal: 'work',
            llmConfig: LLMConfig(model: 'test'),
          ),
        );
        expect((await client.getResult('run')).status, RunStatus.created);
        engine.current = HarnessResult(runId: 'run', status: RunStatus.running);
        expect((await client.getResult('run')).status, RunStatus.running);
        engine.current = HarnessResult(runId: 'run', status: RunStatus.paused);
        expect((await client.getResult('run')).status, RunStatus.paused);
        expect(engine.terminal.isCompleted, isFalse);
      } finally {
        engine.terminal.complete(
          HarnessResult(runId: 'run', status: RunStatus.cancelled),
        );
        await client.close();
        await server.close(force: true);
      }
    },
  );
}

final class _CurrentEngine implements HarnessEngine, HarnessResultReader {
  final terminal = Completer<HarnessResult>();
  HarnessResult? current;
  @override
  Future<HarnessRunHandle> start(HarnessRequest request) async =>
      HarnessRunHandle(
        runId: 'run',
        events: const Stream.empty(),
        result: terminal.future,
        cancel: () async {},
      );
  @override
  Future<HarnessResult?> readRunResult(String runId) async => current;
  @override
  Future<CommandReceipt> submit(HarnessCommand command) =>
      throw UnimplementedError();
  @override
  Stream<HarnessEvent> subscribe(String threadId, {int afterSequence = 0}) =>
      const Stream.empty();
}

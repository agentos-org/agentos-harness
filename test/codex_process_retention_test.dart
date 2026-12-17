import 'dart:async';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:test/test.dart';

void main() {
  test('LRU eviction closes the least recently released worker; active workers survive the timer', () async {
    final dir = await Directory.systemTemp.createTemp('codex-pid-test-');
    final policy = CodexProcessRetention(
      maxIdle: 2,
      idleTimeout: const Duration(milliseconds: 700),
    );
    final executor = CodexModelExecutor(
      processRetention: policy,
      options: CodexAppServerOptions(
        executable: Platform.resolvedExecutable,
        arguments: ['test/fixtures/fake_codex_app_server.dart'],
        environment: {'HARNESS_TEST_PROCESS_DIR': dir.path},
      ),
    );
    addTearDown(() async {
      await executor.close();
      await policy.waitForClosing();
      await dir.delete(recursive: true);
    });
    Future<int> run(
      String key, {
      String? thread,
      String model = 'inspect-pid',
      AgentEventSink? events,
    }) async {
      final result = await executor.complete(
        ModelRequest(
          threadId: thread ?? key,
          messages: [AgentMessage(role: AgentMessageRole.user, content: 'pid')],
          llmConfig: LLMConfig(
            provider: 'agentos',
            model: model,
            baseUrl: 'http://example.invalid/v1',
            apiKey: key,
            providerOptions: {'modelKitEndpointProtocol': '/v1/responses'},
          ),
        ),
        events: events ?? (_) async {},
      );
      return int.parse(result.message!.content);
    }

    final a = await run('a');
    final b = await run('b');
    expect(await run('a'), a);
    final c = await run('c');
    await policy.waitForClosing();
    expect(File('${dir.path}/$b.closed').existsSync(), isTrue);
    expect(File('${dir.path}/$a.closed').existsSync(), isFalse);

    final entered = Completer<void>();
    final proceed = Completer<void>();
    final pending = run(
      'a',
      thread: 'active',
      events: (event) async {
        if (event.lifecycle == EventLifecycle.started && !entered.isCompleted) {
          entered.complete();
          await proceed.future;
        }
      },
    );
    await entered.future;
    try {
      expect(await run('a', thread: 'other'), a);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!File('${dir.path}/$c.closed').existsSync() &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(File('${dir.path}/$c.closed').existsSync(), isTrue);
      expect(File('${dir.path}/$a.closed').existsSync(), isFalse);
    } finally {
      proceed.complete();
    }
    expect(await pending, a);
    expect(await run('b'), isNot(b));
    await expectLater(
      run('b', model: 'exit-during-turn').timeout(const Duration(seconds: 5)),
      throwsA(isA<CodexProtocolException>()),
    );
    expect(await run('b'), isPositive);
  });
}

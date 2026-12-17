import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  for (final provider in ['codex', 'deepseek']) {
    test(
      '$provider resumes its persisted session after the adapter restarts',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'native-session-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final bindings = JsonFileProviderSessionStore(directory.path);
        final config = LLMConfig(
          provider: provider == 'deepseek' ? 'deepseek-official' : 'codex',
          model: 'test-model',
          baseUrl: 'http://llm.test/v1',
          apiKey: provider == 'deepseek' ? 'test-key' : null,
        );
        Future<ModelResponse> run(List<AgentMessage> messages) async {
          if (provider == 'codex') {
            final client = CodexAppServerClient(
              options: CodexAppServerOptions(
                executable: Platform.resolvedExecutable,
                arguments: [
                  path.join(
                    Directory.current.path,
                    'test/fixtures/fake_codex_app_server.dart',
                  ),
                ],
              ),
            );
            final executor = CodexModelExecutor(
              client: client,
              ephemeralThreads: false,
              sessionStore: bindings,
            );
            try {
              return await executor.complete(
                ModelRequest(
                  threadId: 'thread',
                  messages: messages,
                  llmConfig: config,
                ),
                events: (_) async {},
              );
            } finally {
              await executor.close();
              await client.close();
            }
          }
          final client = DeepSeekAcpClient(
            options: DeepSeekAcpOptions(
              executable: Platform.resolvedExecutable,
              arguments: [
                path.join(
                  Directory.current.path,
                  'test/fixtures/fake_deepseek_acp.dart',
                ),
              ],
              environment: const {'DEEPSEEK_API_KEY': 'test-key'},
              ephemeralHome: false,
            ),
          );
          final executor = DeepSeekModelExecutor(
            client: client,
            sessionStore: bindings,
          );
          try {
            return await executor.complete(
              ModelRequest(
                threadId: 'thread',
                messages: messages,
                llmConfig: config,
              ),
              events: (_) async {},
            );
          } finally {
            await executor.close();
            await client.close();
          }
        }

        final first = AgentMessage(
          role: AgentMessageRole.user,
          content: 'old RECORD_PROMPT',
        );
        final next = AgentMessage(
          role: AgentMessageRole.user,
          content: 'new RECORD_PROMPT',
        );
        final initial = await run([first]);
        expect(initial.message!.content, contains('resumed=false'));
        final otherUser = AgentMessage(
          role: AgentMessageRole.user,
          content: 'other engine question',
        );
        final otherAnswer = AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'other engine answer',
        );
        final resumed = await run([
          first,
          initial.message!,
          otherUser,
          otherAnswer,
          next,
        ]);
        expect(resumed.message!.content, contains('resumed=true'));
        expect(resumed.message!.content, contains('new RECORD_PROMPT'));
        expect(resumed.message!.content, contains('other engine question'));
        expect(resumed.message!.content, contains('other engine answer'));
        expect(resumed.message!.content, isNot(contains('old RECORD_PROMPT')));
        expect(await bindings.listForThread('thread'), hasLength(1));
        final edited = await run([
          first,
          AgentMessage(
            role: AgentMessageRole.assistant,
            content: 'edited answer',
          ),
          next,
        ]);
        expect(edited.message!.content, contains('resumed=false'));
        expect(edited.message!.content, contains('edited answer'));
        expect(
          (await bindings.listForThread('thread')).single.previousSessionIds,
          isNotEmpty,
        );
        if (provider == 'codex') {
          final current = (await bindings.listForThread('thread')).single;
          await bindings.write(
            ProviderSessionBinding(
              provider: current.provider,
              threadId: current.threadId,
              key: current.key,
              sessionId: 'missing-lazy-session',
              storageRoot: current.storageRoot,
            ),
          );
          final recovered = await run([first]);
          expect(recovered.message!.content, contains('resumed=false'));
          expect(
            (await bindings.listForThread('thread')).single.previousSessionIds,
            contains('missing-lazy-session'),
          );
        }
      },
    );
  }
}

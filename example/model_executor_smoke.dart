import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';

/// Direct native smoke test for the real ModelExecutor.
///
/// This intentionally skips HarnessClient and HarnessHttpServer so transport
/// behavior can be checked independently from the HTTP/SSE edge.
Future<void> main() async {
  final modelBaseUrl =
      Platform.environment['OPENAI_BASE_URL'] ?? 'http://192.168.2.103:1234';
  final modelName = Platform.environment['OPENAI_MODEL'] ?? 'qwen3.5-4b';
  final modelApiKey = Platform.environment['OPENAI_API_KEY'];
  final executor = DartOpenAIModelExecutor(
    transport: DartOpenAISdkTransport(apiKeyResolver: (_) => modelApiKey),
  );
  const formatter = HarnessProcessLogFormatter();

  final response = await executor.complete(
    ModelRequest(
      messages: [
        AgentMessage(
          role: AgentMessageRole.system,
          content: '只输出最终答案，不要输出思考过程或解释。',
        ),
        AgentMessage(role: AgentMessageRole.user, content: '请只回复：链路正常'),
      ],
      llmConfig: LLMConfig(
        provider: 'openai-compatible',
        baseUrl: modelBaseUrl,
        apiKey: modelApiKey,
        model: modelName,
        maxTokens: 512,
        contextWindowSize: 4096,
        supportsToolCall: false,
        providerOptions: const {'stream': false, 'useLegacyMaxTokens': true},
      ),
    ),
    events: (event) async {
      final log = formatter.format(event);
      if (log != null) stdout.writeln('[native] ${log.line}');
    },
  );

  stdout.writeln(
    '[native] response: ${response.message?.content ?? '<no content>'}',
  );
  stdout.writeln('[native] finish reason: ${response.finishReason.name}');
}

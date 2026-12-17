import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_client.dart';
import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:opentool_dart/opentool_client.dart';

/// End-to-end path:
///
///   HarnessClient
///     -> HTTP/SSE
///   HarnessHttpServer
///     -> HarnessEngine
///   DartOpenAIModelExecutor
///     -> OpenAI-compatible model endpoint
///
/// The default values target the local LM Studio setup discussed for this
/// project. Override them with OPENAI_BASE_URL, OPENAI_MODEL, and
/// OPENAI_API_KEY when needed. Model deltas are enabled by default; set
/// OPENAI_STREAM=false to use one completed model response. This example uses
/// no OpenTool functions so it only needs the model endpoint to be available.
Future<void> main() async {
  final modelBaseUrl =
      Platform.environment['OPENAI_BASE_URL'] ?? 'http://192.168.2.103:1234';
  final modelName = Platform.environment['OPENAI_MODEL'] ?? 'qwen3.5-4b';
  final modelApiKey = Platform.environment['OPENAI_API_KEY'];
  final streamResponses =
      Platform.environment['OPENAI_STREAM']?.toLowerCase() != 'false';
  final threadId = 'e2e-thread-${DateTime.now().microsecondsSinceEpoch}';
  final serverEngineTrace = HarnessConsoleTraceSink(
    formatter: const HarnessTraceTextFormatter(loggerName: 'server-engine'),
  );
  final serverHttpTrace = HarnessConsoleTraceSink(
    formatter: const HarnessTraceTextFormatter(loggerName: 'server-http'),
  );
  final clientWireTrace = HarnessConsoleTraceSink(
    formatter: const HarnessTraceTextFormatter(loggerName: 'client-wire'),
  );

  final engine = InMemoryHarnessEngine(
    modelExecutor: DartOpenAIModelExecutor(
      transport: DartOpenAISdkTransport(apiKeyResolver: (_) => modelApiKey),
    ),
    toolCatalog: InMemoryToolCatalog(const []),
    toolRouter: RuntimeToolRouter(_NoopToolRuntime()),
    traceSink: serverEngineTrace.call,
    traceOptions: const HarnessTraceOptions(includeModelDeltas: true),
  );
  final server = HarnessHttpServer(
    engine: engine,
    port: 0,
    traceSink: serverHttpTrace.call,
    traceOptions: const HarnessTraceOptions(includeModelDeltas: true),
  );
  await server.start();

  final client = HarnessClient(
    baseUrl: Uri.parse('http://127.0.0.1:${server.boundPort}'),
    traceSink: clientWireTrace.call,
    traceOptions: const HarnessTraceOptions(includeModelDeltas: true),
  );

  try {
    final accepted = await client.startRun(
      threadId: threadId,
      request: HarnessRequest(
        requestId: 'e2e-request-${DateTime.now().microsecondsSinceEpoch}',
        goal: '请只回复：链路正常',
        messages: [
          AgentMessage(
            role: AgentMessageRole.system,
            content: '只输出最终答案，不要输出思考过程或解释。',
          ),
        ],
        llmConfig: LLMConfig(
          provider: 'openai-compatible',
          baseUrl: modelBaseUrl,
          apiKey: modelApiKey,
          model: modelName,
          // qwen3.5 may spend part of the completion budget on reasoning;
          // leave enough room for its final assistant content.
          maxTokens: 512,
          contextWindowSize: 4096,
          supportsToolCall: false,
          // LM Studio's OpenAI-compatible endpoint expects max_tokens. The
          // transport keeps the standard SDK field by default and rewrites it
          // only when this explicit compatibility option is enabled.
          providerOptions: <String, Object?>{
            'stream': streamResponses,
            'useLegacyMaxTokens': true,
          },
        ),
        limits: const RunLimits(maxAgentTurns: 1),
      ),
    );
    stdout.writeln(
      '[client] run accepted: ${accepted.threadId}/${accepted.runId}',
    );

    var eventCount = 0;
    await for (final log in client.processLogs(
      threadId,
      runId: accepted.runId,
    )) {
      eventCount++;
      stdout.writeln(log.line);
      if (log.isTerminal) break;
    }

    final result = await client.getResult(accepted.runId);
    stdout.writeln('[client] process log count: $eventCount');
    stdout.writeln('[client] result: ${jsonEncode(result.toJson())}');
  } finally {
    await client.close();
    await server.close(force: true);
    await engine.dispose();
  }
}

final class _NoopToolRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    return ToolReturn(id: functionCall.id, result: const {});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

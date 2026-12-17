import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_daemon/opentool_daemon_client.dart';

/// End-to-end example:
///
///   OPENAI_API_KEY=... \
///   OPENAI_MODEL=gpt-4o-mini \
///   dart run example/openai_opentool.dart "查找并总结可用的天气工具"
///
/// `OPENAI_BASE_URL` may point to any OpenAI-compatible endpoint. The key is
/// resolved at request time and is intentionally not put in LLMConfig or a
/// Harness checkpoint.
Future<void> main(List<String> arguments) async {
  final baseUrl =
      Platform.environment['OPENAI_BASE_URL'] ?? 'https://api.openai.com/v1';
  final apiKey = Platform.environment['OPENAI_API_KEY'];
  final model = Platform.environment['OPENAI_MODEL'] ?? 'gpt-4o-mini';
  final goal = arguments.isEmpty
      ? 'Use an available OpenTool function to complete a small test and summarize the result.'
      : arguments.join(' ');

  if (apiKey == null && _isOpenAiCloudEndpoint(baseUrl)) {
    stderr.writeln(
      'OPENAI_API_KEY is required for the default OpenAI endpoint. '
      'For a local endpoint, omit it if the endpoint does not require auth.',
    );
    exitCode = 2;
    return;
  }

  final daemonHost =
      Platform.environment['OPENTOOL_DAEMON_HOST'] ?? '127.0.0.1';
  final daemonPort =
      int.tryParse(Platform.environment['OPENTOOL_DAEMON_PORT'] ?? '') ?? 19627;
  final daemonClient = DaemonClient(host: daemonHost, port: daemonPort);
  final daemonApi = DaemonClientToolApi(daemonClient);
  final toolCatalog = OpenToolDaemonCatalog(api: daemonApi);
  final trace = HarnessConsoleTraceSink(
    formatter: const HarnessTraceTextFormatter(loggerName: 'harness'),
  );

  await toolCatalog.refresh();
  final discovered = await toolCatalog.snapshot();
  stdout.writeln('Discovered ${discovered.tools.length} OpenTool functions.');

  final engine = InMemoryHarnessEngine(
    modelExecutor: DartOpenAIModelExecutor(
      transport: DartOpenAISdkTransport(apiKeyResolver: (_) => apiKey),
    ),
    toolCatalog: toolCatalog,
    toolRouter: RuntimeToolRouter(OpenToolDaemonRuntime(daemonApi)),
    processLogSink: HarnessConsoleProcessLogSink().call,
    traceSink: trace.call,
    traceOptions: const HarnessTraceOptions(includeModelDeltas: true),
  );

  try {
    final handle = await engine.start(
      HarnessRequest(
        requestId:
            'openai-opentool-example-${DateTime.now().microsecondsSinceEpoch}',
        goal: goal,
        llmConfig: LLMConfig(
          provider: 'openai-compatible',
          baseUrl: baseUrl,
          model: model,
          // The resolver above keeps the secret out of the run state.
          maxTokens: 2048,
          contextWindowSize: 128000,
        ),
        limits: const RunLimits(
          maxAgentTurns: 8,
          maxToolCalls: 16,
          maxExposedTools: 16,
        ),
      ),
    );

    final result = await handle.result;

    stdout.writeln(
      jsonEncode(<String, Object?>{
        'status': result.status.name,
        'output': result.output,
        'toolCalls': result.toolCalls.map((call) => call.toJson()).toList(),
        'error': result.error?.toJson(),
      }),
    );
  } finally {
    await engine.dispose();
  }
}

bool _isOpenAiCloudEndpoint(String baseUrl) {
  final uri = Uri.tryParse(baseUrl);
  return uri?.host == 'api.openai.com';
}

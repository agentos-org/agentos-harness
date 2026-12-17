import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('OpenAI-compatible transport dispatches a child with its own model and credentials', () async {
    final requests = <http.Request>[];
    final client = MockClient((request) async {
      requests.add(request);
      final body = jsonDecode(request.body) as Map;
      final model = body['model'];
      final firstMain =
          model == 'main' &&
          requests.where((r) => r.url.host == 'main.test').length == 1;
      final message = firstMain
          ? {
              'role': 'assistant',
              'content': null,
              'tool_calls': [
                {
                  'id': 'delegate-1',
                  'type': 'function',
                  'function': {
                    'name': 'harness_delegate_task',
                    'arguments': jsonEncode({
                      'task': 'Inspect the small isolated task',
                      'modelId': 'account-profile',
                      'reason': 'Available context is sufficient',
                    }),
                  },
                },
              ],
            }
          : {
              'role': 'assistant',
              'content': model == 'child' ? 'child result' : 'final result',
            };
      return http.Response(
        jsonEncode({
          'id': 'response',
          'created': 1,
          'choices': [
            {
              'index': 0,
              'message': message,
              'finish_reason': firstMain ? 'tool_calls' : 'stop',
            },
          ],
          'usage': {
            'prompt_tokens': 2,
            'completion_tokens': 1,
            'total_tokens': 3,
          },
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final model = DartOpenAIModelExecutor(
      transport: DartOpenAISdkTransport(httpClient: client),
      streamResponses: false,
    );
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog([]),
      toolRouter: RuntimeToolRouter(_NoopRuntime()),
    );
    final run = await engine.start(
      HarnessRequest(
        requestId: 'transport',
        threadId: 'transport',
        goal: 'Delegate a review',
        llmConfig: LLMConfig(
          model: 'main',
          provider: 'openai-compatible',
          baseUrl: 'http://main.test/v1',
          apiKey: 'main-key',
          auxiliaryCredentials: {'account-profile': 'child-key'},
          providerOptions: {
            'stream': false,
            'subagentModels': [
              {
                'id': 'account-profile',
                'name': 'Account child',
                'source': 'agentos',
                'model': 'child',
                'baseUrl': 'http://child.test/v1',
                'contextWindowSize': 32768,
                'supportsToolCall': true,
                'supportsStreaming': false,
                'supportsReasoning': false,
              },
            ],
          },
        ),
      ),
    );
    final result = await run.result.timeout(const Duration(seconds: 5));
    expect(
      result.status,
      RunStatus.completed,
      reason: '${result.error?.toJson()}',
    );
    expect(result.output, 'final result');
    expect(requests.map((r) => r.url.host), [
      'main.test',
      'child.test',
      'main.test',
    ]);
    expect(requests.map((r) => r.headers['authorization']), [
      'Bearer main-key',
      'Bearer child-key',
      'Bearer main-key',
    ]);
    final childMessages = jsonDecode(requests[1].body)['messages'].toString();
    expect(childMessages, contains('Inspect the small isolated task'));
    expect(childMessages, isNot(contains('Delegate a review')));
    expect(requests.last.body, contains('child result'));
    await engine.dispose();
    client.close();
  });
}

final class _NoopRuntime implements ToolRuntime {
  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async =>
      ToolReturn(id: functionCall.id, result: {});
  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

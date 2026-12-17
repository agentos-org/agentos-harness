import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/src/agent/dart_openai_model_executor.dart';
import 'package:dart_openai_sdk/dart_openai_sdk.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _request = ModelRequest(
  routingBindingKey: 'vision',
  llmConfig: LLMConfig(
    model: 'synthetic-vision',
    baseUrl: 'http://model.invalid/v1',
    apiKey: 'test-secret',
    providerOptions: {'stream': false},
  ),
  messages: [
    AgentMessage(
      role: AgentMessageRole.user,
      content: 'Describe the synthetic image',
    ),
  ],
);

Map<String, Object?> _completion({Object? usage}) => {
  'id': 'test',
  'created': 1,
  'choices': [
    {
      'index': 0,
      'finish_reason': 'stop',
      'message': <String, Object?>{
        'role': 'assistant',
        'content': 'A red square.',
      },
    },
  ],
  if (usage != null) 'usage': usage,
};

Future<ModelResponse> _call(
  Object body, {
  int status = 200,
  String? contentType,
}) {
  final client = MockClient(
    (request) async => http.Response(
      body is String ? body : jsonEncode(body),
      status,
      headers: {'content-type': contentType ?? 'application/json'},
    ),
  );
  return DartOpenAISdkTransport(httpClient: client).complete(_request);
}

void main() {
  test(
    'buffered vision replies use the shortest applicable deadline',
    () async {
      for (final (model, tool, transport, expected) in [
        (300, 300, null, 300),
        (240, 300, null, 240),
        (240, 90, null, 90),
        (300, 300, 120, 120),
        (60, 300, 120, 60),
      ]) {
        final timers = <Duration>[];
        final reader = DartOpenAISdkTransport(
          requestsTimeOut: transport == null
              ? null
              : Duration(seconds: transport),
          httpClient: MockClient(
            (_) async => http.Response(
              jsonEncode(_completion()),
              200,
              headers: {'content-type': 'application/json'},
            ),
          ),
        );
        final request = _request.copyWith(
          limits: RunLimits(
            modelTimeout: Duration(seconds: model),
            toolTimeout: Duration(seconds: tool),
          ),
        );
        await runZoned(
          () => reader.complete(request),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              if (duration > Duration.zero) timers.add(duration);
              return parent.createTimer(zone, duration, callback);
            },
          ),
        );
        expect(timers, contains(Duration(seconds: expected)));
        expect(timers.where((d) => d.inSeconds < expected), isEmpty);
      }
    },
  );

  test(
    'vision accepts only visible text parts and drops private metadata',
    () async {
      final body = _completion();
      final message = (body['choices'] as List).first['message'] as Map;
      message['reasoning'] = 'private-reasoning';
      message['content'] = [
        {'type': 'reasoning', 'text': 'private-thought'},
        {'type': 'text', 'text': 'Hello'},
        {'type': 'output_text', 'text': ' world'},
      ];
      final response = await _call(body);
      expect(response.message?.content, 'Hello world');
      expect(
        response.message?.metadata['reasoningChars'],
        'private-reasoning'.length + 'private-thought'.length,
      );
      expect(jsonEncode(response.toJson()), isNot(contains('private-')));
    },
  );

  test(
    'an unfinished inline thought cannot become a visual observation',
    () async {
      for (final suffix in ['', '</think>Visible']) {
        final body = _completion();
        final choice = (body['choices'] as List).first as Map;
        choice['finish_reason'] = 'length';
        choice['message']['content'] = '<think>private$suffix';
        final response = await _call(body);
        expect(response.finishReason, ModelFinishReason.length);
        expect(response.message?.content, suffix.isEmpty ? '' : 'Visible');
        expect(jsonEncode(response.toJson()), isNot(contains('private')));
      }
    },
  );

  test(
    'a provider rejection cannot switch the approved vision binding',
    () async {
      var attempts = 0;
      var fallbacks = 0;
      final client = MockClient((request) async {
        attempts++;
        return http.Response('private-error', 429);
      });
      final reader = ModelExecutionCoordinator(
        DartOpenAIModelExecutor(
          transport: DartOpenAISdkTransport(httpClient: client),
        ),
        onFailure: (request, failure) async {
          fallbacks++;
          return null;
        },
      );
      await expectLater(
        reader.complete(_request, events: (_) async {}),
        throwsA(isA<ModelProviderFailure>()),
      );
      expect(attempts, 1);
      expect(fallbacks, 0);
    },
  );

  test('reads an OpenAI response and preserves unknown token usage', () async {
    final result = await _call(_completion());
    expect(result.message?.content, 'A red square.');
    expect(result.usage.inputTokens, isNull);
    expect(result.usage.outputTokens, isNull);
    expect(result.usage.totalTokens, isNull);
  });

  test('unwraps only a successful compatible gateway envelope', () async {
    final result = await _call({
      'code': 0,
      'data': _completion(
        usage: {
          'prompt_tokens': 12,
          'completion_tokens': 3,
          'total_tokens': 15,
        },
      ),
    });
    expect(result.message?.content, 'A red square.');
    expect(result.usage.totalTokens, 15);
  });

  test(
    'compares a wrapped wire response with SDK defaults and Harness parsing',
    () async {
      final wire = {
        'code': 0,
        'data': _completion(
          usage: {
            'prompt_tokens': 12,
            'completion_tokens': 3,
            'total_tokens': 15,
          },
        ),
      };
      final sdk = OpenAIChatCompletionModel.fromMap(wire);
      expect(sdk.choices, isEmpty);
      expect(sdk.usage.promptTokens, 0);
      expect(sdk.usage.completionTokens, 0);
      final harness = await _call(wire);
      expect(harness.message?.content, 'A red square.');
      expect(harness.usage.inputTokens, 12);
      expect(harness.usage.outputTokens, 3);
    },
  );

  test('keeps individual absent usage fields unknown', () async {
    final result = await _call(_completion(usage: {'prompt_tokens': 12}));
    expect(result.usage.inputTokens, 12);
    expect(result.usage.outputTokens, isNull);
    expect(result.usage.totalTokens, isNull);
  });

  test(
    'does not misinterpret HTTP and business errors as empty completions',
    () async {
      for (final entry in [
        (
          body: <String, Object?>{'code': -100, 'message': 'private-example'},
          status: 403,
        ),
        (
          body: <String, Object?>{'code': -100, 'message': 'private-example'},
          status: 200,
        ),
      ]) {
        await expectLater(
          _call(entry.body, status: entry.status),
          throwsA(
            predicate<Object>(
              (error) => !error.toString().contains('private-example'),
            ),
          ),
        );
      }
    },
  );

  test(
    'rejects missing choices and malformed JSON without disclosing the body',
    () async {
      for (final body in [
        <String, Object?>{'unexpected': 'private-example'},
        '{private-example',
      ]) {
        await expectLater(
          _call(body),
          throwsA(
            predicate<Object>(
              (error) =>
                  error is FormatException &&
                  error.toString().contains('vision_response_invalid') &&
                  !error.toString().contains('private-example'),
            ),
          ),
        );
      }
    },
  );

  test('rejects SSE delivered to a non-streaming vision request', () async {
    await expectLater(
      _call('data: {}\n\n', contentType: 'text/event-stream'),
      throwsA(isA<FormatException>()),
    );
  });
}

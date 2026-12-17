import 'dart:convert';

import 'package:agentos_harness/agentos_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  test('sends System One questions and decodes system-one answers', () async {
    final requests = <http.BaseRequest>[];
    final httpClient = MockClient((request) async {
      requests.add(request);
      return http.Response(
        jsonEncode(<String, Object?>{
          'model': 'laya-multilingual',
          'answers': <String, Object?>{
            'route': <String, Object?>{
              'type': 'choice',
              'choice': 'fast',
              'confidence': 0.91,
              'probabilities': <String, Object?>{'fast': 0.91, 'careful': 0.09},
              'action': <String, Object?>{'act_probability': 0.91},
            },
          },
          'usage': <String, Object?>{'input_tokens': 12, 'output_tokens': 0},
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final client = SystemOneDecisionModelClient(
      baseUrl: 'http://system-one.test/',
      apiKey: 'ignored-for-local-system-one',
      httpClient: httpClient,
    );

    final result = await client.systemOne(
      state: <String, Object?>{'goal': 'route this task'},
      questions: <String, SystemOneQuestion>{
        'route': SystemOneQuestion.choice(
          instructions: 'Which execution path should be used?',
          criteria: <String, Object?>{
            'fast': 'Use the fast path',
            'careful': 'Use the careful path',
          },
        ),
      },
    );

    expect(client, isA<DecisionModel>());
    expect(client.baseUrl, 'http://system-one.test');
    expect(client.defaultModel, defaultDecisionModelId);
    expect(result.model, 'laya-multilingual');
    final route = result.answers['route']! as SystemOneChoiceAnswer;
    expect(route.choice, 'fast');
    expect(route.probabilities['careful'], 0.09);
    expect(result.usage.inputTokens, 12);

    final request = requests.single as http.Request;
    expect(request.method, 'POST');
    expect(request.url.path, '/v1/systemone');
    expect(
      request.headers['authorization'],
      'Bearer ignored-for-local-system-one',
    );
    expect(request.headers['content-type'], 'application/json');
    expect(jsonDecode(request.body), <String, Object?>{
      'state': <String, Object?>{'goal': 'route this task'},
      'questions': <String, Object?>{
        'route': <String, Object?>{
          'type': 'choice',
          'instructions': 'Which execution path should be used?',
          'criteria': <String, Object?>{
            'fast': 'Use the fast path',
            'careful': 'Use the careful path',
          },
        },
      },
      'model': defaultDecisionModelId,
    });

    client.close();
  });

  test(
    'supports the local noul answer shape and explicit model override',
    () async {
      final httpClient = MockClient((_) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'model': 'custom-laya',
            'answers': <String, Object?>{
              'safe': <String, Object?>{
                'type': 'noul',
                'noul': 0.8,
                'confidence': 0.8,
                'action': <String, Object?>{'act_probability': 0.8},
              },
            },
            'usage': <String, Object?>{'input_tokens': 2, 'output_tokens': 0},
          }),
          200,
        );
      });
      final client = SystemOneDecisionModelClient(
        baseUrl: 'http://system-one.test/',
        httpClient: httpClient,
      );

      final result = await client.systemOne(
        state: 'check this task',
        model: 'custom-laya',
        questions: <String, SystemOneQuestion>{
          'safe': SystemOneQuestion.noul(instructions: 'Is this safe?'),
        },
      );

      expect(result.model, 'custom-laya');
      expect((result.answers['safe']! as SystemOneNoulAnswer).noul, 0.8);
      client.close();
    },
  );
}

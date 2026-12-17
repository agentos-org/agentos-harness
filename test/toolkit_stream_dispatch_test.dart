import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  for (final failure in [false, true]) {
    test('stream-only functions use streamCall; failure=$failure', () async {
      final paths = <String>[];
      final client = AgentOSToolkitClient(
        bearerToken: 'test',
        httpClient: MockClient((request) async {
          paths.add(request.url.path);
          if (request.url.path.endsWith('/list')) {
            return http.Response(
              jsonEncode({
                'tools': [
                  {'id': 'tool'},
                ],
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/load')) {
            return http.Response(
              jsonEncode({
                'info': {'title': 'Generic', 'version': '1'},
                'functions': [
                  {
                    'name': 'work',
                    'description': 'streaming work',
                    'parameters': [],
                    'stream': {
                      'DATA': {
                        'name': 'output',
                        'schema': {'type': 'object'},
                      },
                    },
                  },
                ],
              }),
              200,
            );
          }
          expect(request.url.path, endsWith('/streamCall'));
          expect(jsonDecode(request.body)['name'], 'work');
          final ending = failure
              ? 'event: error\ndata: {"error":{"message":"failed"}}\n\n'
              : 'event: done\ndata: {"DONE":"work"}\n\n';
          return http.Response(
            'event: start\ndata: {"sessionId":"session"}\n\n'
            'event: data\ndata: {"id":"call","result":{"output":"ok"}}\n\n'
            '$ending',
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        }),
      );
      addTearDown(client.close);
      await client.initialize();
      expect(client.lastError, isNull);
      final progress = <ToolProgress>[];
      final call = RuntimeToolRouter(client).executeWithContext(
        const ToolRoute(toolId: 'tool', functionName: 'work'),
        FunctionCall(id: 'call', name: 'work', arguments: {}),
        context: ToolExecutionContext(
          idempotencyKey: 'key',
          callId: 'call',
          cancellation: ToolCancellationToken(),
          onProgress: progress.add,
        ),
      );
      if (failure) {
        await expectLater(call, throwsA(isA<AgentOSToolkitException>()));
      } else {
        final result = await call;
        expect(result.result['output'], 'ok');
        expect(result.result['streamEvents'], hasLength(2));
      }
      expect(progress.map((item) => item.event), ['start', 'data']);
      expect(progress.last.data['output'], 'ok');
      expect(paths.where((path) => path.endsWith('/call')), isEmpty);
    });
  }
}

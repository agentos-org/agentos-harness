import 'dart:convert';

import 'package:agentos_harness/agentos_harness_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  test(
    'client calls the HTTP boundary and decodes Harness SSE events',
    () async {
      final requests = <http.BaseRequest>[];
      final traces = <HarnessTraceEntry>[];
      final httpClient = MockClient((request) async {
        requests.add(request);
        if (request.method == 'GET' && request.url.path == '/healthz') {
          return http.Response('{"status":"ok"}', 200);
        }
        if (request.method == 'POST' &&
            request.url.path == '/v1/threads/client-thread/runs') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'status': 'accepted',
              'threadId': 'client-thread',
              'runId': 'client-run',
              'events': '/v1/threads/client-thread/events?runId=client-run',
            }),
            202,
          );
        }
        if (request.method == 'POST' &&
            request.url.path == '/v1/threads/client-thread/commands') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'commandId': 'command-1',
              'status': 'accepted',
              'threadId': 'client-thread',
            }),
            202,
          );
        }
        if (request.method == 'GET' &&
            request.url.path == '/v1/threads/client-thread/events') {
          return http.Response(
            ': harness-events\n\n'
            'id: 1\n'
            'event: run.started\n'
            'data: {"eventId":"event-1","threadId":"client-thread",'
            '"runId":"client-run","sequence":1,'
            '"timestamp":"2026-01-01T00:00:00Z",'
            '"type":"run.started","lifecycle":"started",'
            '"data":{"goal":"hello"}}\n\n',
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        }
        return http.Response('{"error":{"code":"not_found"}}', 404);
      });

      final client = HarnessClient(
        baseUrl: Uri.parse('http://harness.test'),
        apiKey: 'client-key',
        httpClient: httpClient,
        traceSink: traces.add,
      );

      expect(await client.health(), {'status': 'ok'});

      final accepted = await client.startRun(
        threadId: 'client-thread',
        request: HarnessRequest(
          requestId: 'request-1',
          goal: 'hello',
          llmConfig: LLMConfig(model: 'client-model'),
        ),
      );
      expect(accepted.runId, 'client-run');

      final receipt = await client.submitCommand(
        const StopTurn(
          commandId: 'command-1',
          threadId: 'client-thread',
          targetTurnId: 'turn-1',
        ),
      );
      expect(receipt.status, CommandStatus.accepted);

      final events = await client
          .events('client-thread', runId: 'client-run')
          .toList();
      expect(events.single.type, 'run.started');
      expect(events.single.data['goal'], 'hello');
      expect(events.single.sequence, 1);
      expect(
        traces.map((entry) => '${entry.channel.name}.${entry.operation}'),
        containsAll(['http.request', 'http.response', 'sse.event']),
      );
      final startTrace = traces.firstWhere(
        (entry) =>
            entry.channel == HarnessTraceChannel.http &&
            entry.operation == 'request' &&
            entry.payload['method'] == 'POST',
      );
      expect(
        startTrace.payload['uri'],
        'http://harness.test/v1/threads/client-thread/runs',
      );
      expect((startTrace.payload['body'] as Map)['goal'], 'hello');

      expect(
        requests.map((request) => request.headers['x-api-key']),
        everyElement('client-key'),
      );
      expect(
        requests.map((request) => request.url.path),
        containsAll([
          '/healthz',
          '/v1/threads/client-thread/runs',
          '/v1/threads/client-thread/commands',
          '/v1/threads/client-thread/events',
        ]),
      );
      await client.close();
    },
  );

  test('client exposes the four role-specific public entrypoints', () {
    expect(HarnessClient, isNotNull);
    expect(HarnessRequest, isNotNull);
    expect(HarnessEventDto, isNotNull);
  });
}

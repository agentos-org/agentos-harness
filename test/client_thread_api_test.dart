import 'dart:convert';
import 'dart:async';

import 'package:agentos_harness/agentos_harness_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  test('client entrypoint constructs decision and workspace request types', () {
    final request = HarnessRequest(
      requestId: 'request',
      goal: 'work',
      llmConfig: LLMConfig(model: 'worker'),
      decisionModelConfig: DecisionModelConfig(modelId: 'decision'),
      workspaceContext: WorkspaceExecutionContext(
        workspaceId: 'workspace',
        workspaceRevision: 1,
        canonicalRoot: '/project',
        workingDirectory: '/project',
      ),
    );
    expect(request.decisionModelConfig!.modelId, 'decision');
    expect(RunStatus.paused.name, 'paused');
    expect(PlanStepOutputContract, isNotNull);
  });

  test(
    'steering API requests a recommendation without submitting a command',
    () async {
      final requests = <http.Request>[];
      final client = HarnessClient(
        baseUrl: Uri.parse('https://example.test'),
        httpClient: MockClient((request) async {
          requests.add(request);
          return http.Response(
            '{"decision":"queue","reason":"different task","durationMs":10}',
            200,
          );
        }),
      );
      final response = await client.decideSteering(
        SteeringDecisionRequest(
          threadId: 'thread',
          runId: 'run',
          newMessage: 'do this next',
          contextRevision: '2',
        ),
      );
      expect(response.decision, 'queue');
      expect(requests.single.url.path, '/v1/threads/thread/decisions/steering');
      expect(jsonDecode(requests.single.body), {
        'threadId': 'thread',
        'runId': 'run',
        'newMessage': 'do this next',
        'contextRevision': '2',
      });
    },
  );

  test(
    'thread methods match HTTP routes and preserve remote workspace references',
    () async {
      final requests = <http.Request>[];
      final client = HarnessClient(
        baseUrl: Uri.parse('https://example.test'),
        headers: {'x-agentos-app-bundle-id': 'my.app'},
        httpClient: MockClient((request) async {
          requests.add(request);
          final thread = _thread(
            request.method == 'POST' ? 'branch' : 'thread',
          );
          if (request.method == 'GET' && request.url.path == '/v1/threads') {
            return http.Response(
              jsonEncode({
                'threads': [thread],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode(thread),
            request.method == 'POST' ? 201 : 200,
          );
        }),
      );
      final listed = await client.listThreads();
      expect(listed.single.title, 'Title');
      expect(listed.single.revision, 7);
      expect(listed.single.workspaceContext, isNull);
      expect(listed.single.workspaceReference!['workspaceId'], 'workspace');
      expect(
        (await client.readThread('thread')).messages.single.content,
        'hello',
      );
      expect(
        (await client.forkThread(
          sourceThreadId: 'thread',
          threadId: 'branch',
          throughTurnId: 'turn',
          title: 'Branch',
        )).threadId,
        'branch',
      );
      await client.renameThread('thread', 'Renamed');
      await client.deleteThread('thread');
      expect(
        requests.map((request) => '${request.method} ${request.url.path}'),
        [
          'GET /v1/threads',
          'GET /v1/threads/thread',
          'POST /v1/threads',
          'PATCH /v1/threads/thread',
          'DELETE /v1/threads/thread',
        ],
      );
      expect(jsonDecode(requests[2].body), {
        'sourceThreadId': 'thread',
        'threadId': 'branch',
        'throughTurnId': 'turn',
        'title': 'Branch',
      });
      expect(
        requests.every(
          (request) => request.headers['x-agentos-app-bundle-id'] == 'my.app',
        ),
        isTrue,
      );
    },
  );

  test('watchRun reconnects with cursor, deduplicates and refreshes terminal result', () async {
    var resultReads = 0;
    final cursors = <String?>[];
    final client = HarnessClient(
      baseUrl: Uri.parse('https://example.test'),
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/result')) {
          resultReads++;
          return http.Response(
            jsonEncode({
              'runId': 'run',
              'status': resultReads >= 3 ? 'completed' : 'running',
            }),
            200,
          );
        }
        cursors.add(request.url.queryParameters['afterSequence']);
        return http.Response(
          cursors.length == 1
              ? _event(1, 'agent.chunk')
              : '${_event(1, 'agent.chunk')}${_event(2, 'run.completed')}',
          200,
        );
      }),
    );
    final updates = await client
        .watchRun(
          threadId: 'thread',
          runId: 'run',
          reconnectDelay: Duration.zero,
        )
        .toList();
    expect(cursors, ['0', '1']);
    expect(
      updates
          .where((update) => update.event != null)
          .map((update) => update.event!.sequence),
      [1, 2],
    );
    expect(updates.last.result!.status, RunStatus.completed);
    expect(updates.last.afterSequence, 2);
  });

  test(
    'watchRun observes an accepted queued Run before a result exists',
    () async {
      var reads = 0;
      final client = HarnessClient(
        baseUrl: Uri.parse('https://example.test'),
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/result')) {
            if (++reads == 1) return http.Response('Unknown run', 404);
            return http.Response('{"runId":"run","status":"completed"}', 200);
          }
          return http.Response(_event(1, 'run.completed'), 200);
        }),
      );
      final updates = await client
          .watchRun(threadId: 'thread', runId: 'run')
          .toList();
      expect(updates.first.event!.type, 'run.completed');
      expect(updates.last.result!.status, RunStatus.completed);
    },
  );

  test('watchRun cancels an SSE connection after a terminal event even if the server leaves it open', () async {
    var resultReads = 0;
    final cancelled = Completer<void>();
    late StreamController<List<int>> stream;
    stream = StreamController<List<int>>(
      onListen: () => stream.add(utf8.encode(_event(1, 'run.completed'))),
      onCancel: () {
        if (!cancelled.isCompleted) cancelled.complete();
      },
    );
    final client = HarnessClient(
      baseUrl: Uri.parse('https://example.test'),
      httpClient: MockClient.streaming((request, body) async {
        if (request.url.path.endsWith('/result')) {
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'runId': 'run',
                  'status': ++resultReads == 1 ? 'running' : 'completed',
                }),
              ),
            ),
            200,
          );
        }
        return http.StreamedResponse(stream.stream, 200);
      }),
    );
    final updates = await client
        .watchRun(threadId: 'thread', runId: 'run')
        .toList()
        .timeout(const Duration(seconds: 1));
    expect(updates.last.result!.status, RunStatus.completed);
    await cancelled.future.timeout(const Duration(seconds: 1));
    await stream.close();
  });

  test('cancelling a watcher closes its live SSE subscription', () async {
    final cancelled = Completer<void>();
    final received = Completer<void>();
    late StreamController<List<int>> stream;
    stream = StreamController<List<int>>(
      onListen: () => stream.add(utf8.encode(_event(1, 'agent.chunk'))),
      onCancel: () {
        if (!cancelled.isCompleted) cancelled.complete();
      },
    );
    final client = HarnessClient(
      baseUrl: Uri.parse('https://example.test'),
      httpClient: MockClient.streaming(
        (request, body) async => request.url.path.endsWith('/result')
            ? http.StreamedResponse(
                Stream.value(utf8.encode('{"runId":"run","status":"running"}')),
                200,
              )
            : http.StreamedResponse(stream.stream, 200),
      ),
    );
    final subscription = client
        .watchRun(threadId: 'thread', runId: 'run')
        .listen((update) {
          if (update.event != null && !received.isCompleted) {
            received.complete();
          }
        });
    await received.future.timeout(const Duration(seconds: 1));
    await subscription.cancel().timeout(const Duration(seconds: 1));
    await cancelled.future.timeout(const Duration(seconds: 1));
    await stream.close();
  });

  test(
    'watchRun does not retry authentication and bounds empty stream reconnects',
    () async {
      var reads = 0;
      final denied = HarnessClient(
        baseUrl: Uri.parse('https://example.test'),
        httpClient: MockClient((request) async {
          reads++;
          return http.Response('denied', 401);
        }),
      );
      await expectLater(
        denied.watchRun(threadId: 'thread', runId: 'run').toList(),
        throwsA(isA<HarnessClientException>()),
      );
      expect(reads, 1);
      final empty = HarnessClient(
        baseUrl: Uri.parse('https://example.test'),
        httpClient: MockClient(
          (request) async => http.Response(
            request.url.path.endsWith('/result')
                ? '{"runId":"run","status":"running"}'
                : '',
            200,
          ),
        ),
      );
      await expectLater(
        empty
            .watchRun(
              threadId: 'thread',
              runId: 'run',
              maxReconnects: 1,
              reconnectDelay: Duration.zero,
            )
            .toList(),
        throwsStateError,
      );
    },
  );
}

Map<String, Object?> _thread(String id) => {
  'schemaVersion': 1,
  'threadId': id,
  'title': 'Title',
  'revision': 7,
  'updatedAt': '2026-01-01T00:00:00Z',
  'messages': [
    {'role': 'user', 'content': 'hello'},
  ],
  'workspaceContext': {'workspaceId': 'workspace', 'workspaceRevision': 1},
};

String _event(int sequence, String type) =>
    'data: ${jsonEncode({'eventId': 'event-$sequence', 'threadId': 'thread', 'runId': 'run', 'sequence': sequence, 'type': type, 'timestamp': '2026-01-01T00:00:00Z', 'lifecycle': 'info', 'data': <String, Object?>{}})}\n\n';

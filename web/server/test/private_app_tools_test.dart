import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness_web_host/private_app_tools.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  const token = '12345678-1234-1234-1234-123456789abc';
  const spec = {
    'opentool': '1.0.0',
    'info': {'title': 'Private workspace', 'version': '1.0.0'},
    'functions': [
      {
        'name': 'workspace_assets',
        'description': 'List assets',
        'parameters': [],
        'return': {
          'name': 'result',
          'schema': {'type': 'object'},
        },
      },
      {
        'name': 'workspace_generate_image',
        'description': 'Prepare image',
        'parameters': [],
        'stream': {
          'DATA': {
            'name': 'progress',
            'schema': {'type': 'object'},
          },
        },
      },
    ],
  };
  late PrivateAppTools provider;
  final requests = <Map<String, dynamic>>[];
  setUp(() {
    provider = PrivateAppTools(
      (thread) => thread == 'app-a-thread' ? 'app-a' : 'app-b',
      client: MockClient((request) async {
        expect(request.headers['authorization'], 'Bearer $token');
        expect(request.url.path, startsWith('/private-tools/'));
        if (request.method == 'GET') return http.Response('', 503);
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        requests.add(body);
        if (request.url.path.endsWith('streamCall')) {
          final data = jsonEncode({
            'jsonrpc': '2.0.0',
            'id': body['id'],
            'result': {'status': 'pending', 'proposalId': 'proposal'},
          });
          return http.Response(
            'event: START\ndata: {"START":"workspace_generate_image"}\n\n'
            'event: DATA\ndata: $data\n\n'
            'event: DONE\ndata: {"DONE":"workspace_generate_image"}\n\n',
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        }
        return http.Response(
          jsonEncode({
            'jsonrpc': '2.0.0',
            'id': body['id'],
            'result': [
              {'id': 'asset'},
            ],
          }),
          200,
        );
      }),
    );
    requests.clear();
  });
  tearDown(() => provider.close());

  Future<List<ToolDefinition>> inThread(String thread) async {
    return DecisionCoordinator.withContext(
      DecisionContext(threadId: thread),
      () async => (await provider.snapshot()).tools,
    );
  }

  test('binds schema and callbacks only to the registered thread', () async {
    final registration = await provider.register(
      actorId: 'app-a',
      threadId: 'app-a-thread',
      data: {
        'endpoint': 'http://127.0.0.1:8123/',
        'token': token,
        'specification': spec,
      },
    );
    expect((await provider.snapshot()).tools, isEmpty);
    expect(await inThread('app-b-thread'), isEmpty);
    final list = await inThread('app-a-thread');
    final assets = list.singleWhere(
      (tool) => tool.targetFunctionName == 'workspace_assets',
    );
    expect(assets.sideEffectKnown, isFalse);
    expect(assets.toolId, registration['toolId']);
    final route = ToolRoute(
      toolId: assets.toolId,
      functionName: assets.functionName,
      remoteFunctionName: assets.targetFunctionName,
    );
    final call = FunctionCall(
      id: 'read-1',
      name: assets.functionName,
      arguments: {'scope': 'token'},
    );
    expect(
      () => provider.executeWithContext(
        route,
        call,
        context: const ToolExecutionContext(
          idempotencyKey: 'i',
          callId: 'read-1',
          threadId: 'app-b-thread',
        ),
      ),
      throwsStateError,
    );
    final result = await provider.executeWithContext(
      route,
      call,
      context: const ToolExecutionContext(
        idempotencyKey: 'i',
        callId: 'read-1',
        threadId: 'app-a-thread',
      ),
    );
    expect(result.result['items'], [
      {'id': 'asset'},
    ]);
    expect(requests.single['method'], 'workspace_assets');
    expect(requests.single['params'], {'scope': 'token'});

    final image = list.singleWhere(
      (tool) => tool.targetFunctionName == 'workspace_generate_image',
    );
    final progress = <ToolProgress>[];
    final imageResult = await provider.executeWithContext(
      ToolRoute(
        toolId: image.toolId,
        functionName: image.functionName,
        remoteFunctionName: image.targetFunctionName,
      ),
      FunctionCall(
        id: 'stream-1',
        name: image.functionName,
        arguments: {'scope': 'token'},
      ),
      context: ToolExecutionContext(
        idempotencyKey: 'i',
        callId: 'stream-1',
        threadId: 'app-a-thread',
        onProgress: progress.add,
      ),
    );
    expect(imageResult.result['proposalId'], 'proposal');
    expect(progress.single.data['proposalId'], 'proposal');
    expect(requests.last['method'], 'workspace_generate_image');
    provider.unregister('app-a-thread');
    expect(await inThread('app-a-thread'), isEmpty);
  });

  test(
    'rejects registration across threads and non-loopback endpoints',
    () async {
      await expectLater(
        provider.register(actorId: 'app-b', threadId: 'app-a-thread', data: {}),
        throwsFormatException,
      );
      await expectLater(
        provider.register(
          actorId: 'app-a',
          threadId: 'app-a-thread',
          data: {'endpoint': 'http://example.com:80/'},
        ),
        throwsFormatException,
      );
      await expectLater(
        provider.register(
          actorId: 'app-a',
          threadId: 'app-a-thread',
          data: {
            'endpoint': 'http://127.0.0.1:8123/',
            'token': 'invalid',
            'specification': spec,
          },
        ),
        throwsFormatException,
      );
    },
  );

  test('parallel app conversations only see their own callbacks', () async {
    final a = await provider.register(
      actorId: 'app-a',
      threadId: 'app-a-thread',
      data: {
        'endpoint': 'http://127.0.0.1:8123/',
        'token': token,
        'specification': spec,
      },
    );
    final b = await provider.register(
      actorId: 'app-b',
      threadId: 'app-b-thread',
      data: {
        'endpoint': 'http://127.0.0.1:8124/',
        'token': token,
        'specification': spec,
      },
    );
    final catalogs = await Future.wait([
      inThread('app-a-thread'),
      inThread('app-b-thread'),
    ]);
    expect(catalogs[0].every((tool) => tool.toolId == a['toolId']), isTrue);
    expect(catalogs[1].every((tool) => tool.toolId == b['toolId']), isTrue);
    expect(a['toolId'], isNot(b['toolId']));
  });

  test('removes a dead app binding after two failed health checks', () async {
    await provider.register(
      actorId: 'app-a',
      threadId: 'app-a-thread',
      data: {
        'endpoint': 'http://127.0.0.1:8123/',
        'token': token,
        'specification': spec,
      },
    );
    await provider.pruneDeadBindings();
    expect(await inThread('app-a-thread'), isNotEmpty);
    await provider.pruneDeadBindings();
    expect(await inThread('app-a-thread'), isEmpty);
  });
}

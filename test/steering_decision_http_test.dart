import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:test/test.dart';

void main() {
  test('HTTP steering uses authenticated thread scope and only passes the proposed instruction', () async {
    final engine = _Engine();
    final server = HarnessHttpServer(
      engine: engine,
      host: '127.0.0.1',
      port: 0,
      bearerToken: 'test-token',
      actorIdResolver: (_) => 'app',
      threadAccessChecker: (actor, thread) =>
          actor == 'app' && thread == 'allowed',
    );
    await server.start();
    final address = Uri.parse('http://127.0.0.1:${server.boundPort}');
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await server.close(force: true);
    });
    Future<({int status, Map<String, dynamic> body})> post(
      String thread,
      Map<String, Object?> body, {
      bool auth = true,
    }) async {
      final request = await client.postUrl(
        address.resolve('/v1/threads/$thread/decisions/steering'),
      );
      if (auth) request.headers.set('authorization', 'Bearer test-token');
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
      final response = await request.close();
      return (
        status: response.statusCode,
        body: jsonDecode(
          await utf8.decoder.bind(response).join(),
        ) as Map<String, dynamic>,
      );
    }

    final payload = {
      'runId': 'run',
      'newMessage': 'only inspect',
      'modelId': 'untrusted-model',
      'context': {'permission': 'trust'},
    };
    expect((await post('allowed', payload, auth: false)).status, 401);
    expect((await post('other', payload)).status, 404);
    expect(
      (await post('allowed', {...payload, 'threadId': 'other'})).status,
      400,
    );
    expect(engine.calls, 0);
    final response = await post('allowed', payload);
    expect(response.status, 200);
    expect(response.body['decision'], 'queue');
    expect(engine.last!.toJson(), {
      'threadId': 'allowed',
      'runId': 'run',
      'newMessage': 'only inspect',
    });
  });
}

final class _Engine implements HarnessEngine, SteeringDecisionProvider {
  int calls = 0;
  SteeringDecisionRequest? last;
  @override
  Future<SteeringDecisionResponse> decideSteering(
    SteeringDecisionRequest request,
  ) async {
    calls++;
    last = request;
    return const SteeringDecisionResponse(
      decision: 'queue',
      reason: 'independent_task',
    );
  }

  @override
  Future<HarnessRunHandle> start(HarnessRequest request) =>
      throw UnimplementedError();
  @override
  Future<CommandReceipt> submit(HarnessCommand command) =>
      throw UnimplementedError();
  @override
  Stream<HarnessEvent> subscribe(String threadId, {int afterSequence = 0}) =>
      const Stream.empty();
}

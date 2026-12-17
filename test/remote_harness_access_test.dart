import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:cryptography/cryptography.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('remote grant revocation uses authoritative actor and works without model resolver', () async {
    final fixture = await _Fixture.create();
    final engine = _SharedThreadEngine();
    HarnessHttpServer? edge;
    try {
      await fixture.registerAccount('A', generation: 1);
      await fixture.registerSession('session-A', 'A', generation: 1);
      edge = HarnessHttpServer(
        engine: engine,
        port: 0,
        remoteAccess: fixture.access,
      );
      await edge.start();
      final response = await fixture.postSigned(
        edge.boundPort!,
        '/v1/threads/shared-thread/commands',
        'session-A',
        {
          'kind': 'write',
          'version': 3,
          'type': 'revoke_authorization_grants',
          'commandId': 'revoke',
          'expectedRevision': 0,
          'grantId': 'grant',
        },
      );
      expect(response.$1, HttpStatus.accepted, reason: response.$2);
      final command = engine.lastCommand as RevokeAuthorizationGrants;
      expect(command.grantId, 'grant');
      expect(command.actorId, 'https://issuer.example|A');
      expect(fixture.access.revisionFor('shared-thread'), 1);
    } finally {
      await edge?.close();
      await engine.close();
      await fixture.close();
    }
  });

  test('a slow command does not hold the ledger across threads', () async {
    final fixture = await _Fixture.create();
    final started = Completer<void>();
    final release = Completer<void>();
    Map<String, Object?> payload(String id) => {
      'kind': 'write',
      'version': 3,
      'type': 'submit_turn',
      'commandId': id,
      'expectedRevision': 0,
    };
    final slow = fixture.access.writeLocal(
      threadId: 'slow',
      payload: payload('slow-command'),
      submit: () async {
        started.complete();
        await release.future;
        return {'status': 'accepted'};
      },
    );
    try {
      await started.future.timeout(const Duration(seconds: 2));
      final steer = await fixture.access
          .writeLocal(
            threadId: 'active',
            payload: {...payload('steer-command'), 'queueMode': 'steer'},
            submit: () async => {'status': 'accepted'},
          )
          .timeout(const Duration(seconds: 2));
      expect(steer['status'], 'accepted');
      expect(fixture.access.revisionFor('active'), 1);
    } finally {
      release.complete();
      await slow;
      await fixture.close();
    }
  });

  test(
    'signed gateway identity requires active local registration and account',
    () async {
      final fixture = await _Fixture.create();
      try {
        final duplicate = (await RemoteHarnessAccess.fromEnvironment(
          fixture.env,
        ))!;
        await expectLater(duplicate.start(), throwsStateError);
        await duplicate.close();
        expect(await fixture.request(sign: false), HttpStatus.unauthorized);
        expect(await fixture.registerWithWrongKey(), isFalse);
        await fixture.registerAccount('A', generation: 1);
        expect(
          await fixture.registerRaw({
            'kind': 'account',
            'version': 3,
            'deviceId': 'device-1',
            'generation': 1,
            'remoteEnabled': true,
            'owner': {'issuer': 'https://issuer.example', 'userId': 'B'},
          }),
          isFalse,
        );
        expect(
          await fixture.registerRaw({
            'kind': 'session',
            'version': 3,
            'sessionId': 'too-long',
            'deviceId': 'device-1',
            'generation': 1,
            'owner': {'issuer': 'https://issuer.example', 'userId': 'A'},
            'expiresAt': DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 5))
                .toIso8601String(),
          }),
          isFalse,
        );
        await fixture.registerSession('session-A', 'A', generation: 1);
        expect(await fixture.request(), HttpStatus.ok);
        expect(
          await fixture.request(tamperSignature: true),
          HttpStatus.unauthorized,
        );
        expect(await fixture.request(path: '/other'), HttpStatus.ok);
        expect(
          await fixture.request(path: '/other?x=%2F&y=a+b'),
          HttpStatus.ok,
        );
        expect(
          await fixture.request(path: '/other', signedPath: '/wrong'),
          HttpStatus.unauthorized,
        );
        expect(
          await fixture.request(keyId: 'unknown'),
          HttpStatus.unauthorized,
        );

        await fixture.registerAccount('B', generation: 2);
        expect(await fixture.request(), HttpStatus.forbidden);
        await fixture.registerSession('session-B', 'B', generation: 2);
        expect(await fixture.request(sessionId: 'session-B'), HttpStatus.ok);
        await fixture.registerDelete('session-B');
        expect(
          await fixture.request(sessionId: 'session-B'),
          HttpStatus.forbidden,
        );
      } finally {
        await fixture.close();
      }
    },
  );

  test(
    'shared thread revision and command ID survive account switch and restart',
    () async {
      final fixture = await _Fixture.create();
      try {
        await fixture.registerAccount('A', generation: 1);
        await fixture.registerSession('session-A', 'A', generation: 1);
        final identity = await fixture.identity();
        var submitCount = 0;
        final payload = <String, Object?>{
          'kind': 'write',
          'version': 3,
          'type': 'submit_turn',
          'commandId': 'c1',
          'expectedRevision': 0,
          'input': 'hello',
        };
        final accepted = await fixture.access.write(
          identity: identity,
          threadId: 'thread-1',
          payload: payload,
          submit: () async {
            submitCount++;
            return {'status': 'accepted', 'runId': 'run-1'};
          },
        );
        expect(accepted['status'], 'accepted');
        expect(fixture.access.revisionFor('thread-1'), 1);
        final retry = await fixture.access.write(
          identity: identity,
          threadId: 'thread-1',
          payload: payload,
          submit: () async {
            submitCount++;
            return {'status': 'accepted'};
          },
        );
        expect(retry, accepted);
        expect(submitCount, 1);
        await expectLater(
          fixture.access.write(
            identity: identity,
            threadId: 'thread-1',
            payload: {...payload, 'input': 'different'},
            submit: () async => {},
          ),
          throwsA(
            isA<RemoteAccessException>().having(
              (e) => e.code,
              'code',
              'command_id_conflict',
            ),
          ),
        );
        await expectLater(
          fixture.access.write(
            identity: identity,
            threadId: 'thread-1',
            payload: {...payload, 'commandId': 'c2'},
            submit: () async => {},
          ),
          throwsA(
            isA<RemoteAccessException>().having(
              (e) => e.currentRevision,
              'revision',
              1,
            ),
          ),
        );
        await fixture.registerAccount('B', generation: 2);
        expect(fixture.access.isActive(identity), isFalse);
        await fixture.registerSession('session-B', 'B', generation: 2);
        final b = await fixture.identity(sessionId: 'session-B');
        expect(b.owner.userId, 'B');
        expect(fixture.access.revisionFor('thread-1'), 1);
        final bReceipt = await fixture.access.write(
          identity: b,
          threadId: 'thread-1',
          payload: {...payload, 'commandId': 'c3', 'expectedRevision': 1},
          submit: () async => {'status': 'accepted', 'runId': 'run-B'},
        );
        expect(bReceipt['status'], 'accepted');
        expect(fixture.access.revisionFor('thread-1'), 2);
        await expectLater(
          fixture.access.write(
            identity: identity,
            threadId: 'thread-1',
            payload: {...payload, 'commandId': 'c4', 'expectedRevision': 2},
            submit: () async => {'status': 'accepted'},
          ),
          throwsA(
            isA<RemoteAccessException>().having((e) => e.status, 'status', 403),
          ),
        );
        await fixture.access.close();
        fixture.access = (await RemoteHarnessAccess.fromEnvironment(
          fixture.env,
        ))!;
        expect(fixture.access.revisionFor('thread-1'), 2);
      } finally {
        await fixture.close();
      }
    },
  );

  test(
    'HTTP edge exposes the same device thread to the newly authorized account',
    () async {
      final fixture = await _Fixture.create();
      HarnessHttpServer? edge;
      HarnessHttpServer? local;
      final engine = _SharedThreadEngine();
      try {
        final sharedUi = Directory('${fixture.directory.path}/ui');
        await sharedUi.create(recursive: true);
        await File('${sharedUi.path}/index.html')
            .writeAsString('<title>Harness</title>');
        await fixture.registerAccount('A', generation: 1);
        await fixture.registerSession('session-A', 'A', generation: 1);
        edge = HarnessHttpServer(
          engine: engine,
          port: 0,
          remoteAccess: fixture.access,
          threadTitlesProvider: () async => {'shared-thread': 'Shared title'},
          bearerToken: 'local-secret',
          staticRoot: sharedUi.path,
          staticPrefix: '/apps/harness/',
        );
        local = HarnessHttpServer(
          engine: engine,
          port: 0,
          bearerToken: 'local-secret',
          sharedWriteAccess: fixture.access,
          threadTitlesProvider: () async => {'shared-thread': 'Shared title'},
          staticRoot: sharedUi.path,
          staticPrefix: '/apps/harness/',
        );
        await edge.start();
        await local.start();
        final redirectClient = HttpClient();
        try {
          final request = await redirectClient.getUrl(
            Uri.parse('http://127.0.0.1:${edge.boundPort}/'),
          );
          request.followRedirects = false;
          await fixture._sign(request, '/', 'session-A', 'test-key', false);
          final response = await request.close();
          expect(response.statusCode, HttpStatus.found);
          expect(
            response.headers.value(HttpHeaders.locationHeader),
            '/apps/harness/',
          );
          await response.drain<void>();
        } finally {
          redirectClient.close(force: true);
        }
        expect(
          (await fixture.fetchLocal(local.boundPort!, '/apps/harness/')).$2,
          contains('<title>Harness</title>'),
        );
        expect(
          (await fixture.fetchSigned(
            edge.boundPort!,
            '/apps/harness/',
            'session-A',
          )).$2,
          contains('<title>Harness</title>'),
        );
        expect(
          (await fixture.fetchLocal(local.boundPort!, '/v1/access-context')).$2,
          contains('"mode":"local"'),
        );
        expect(
          (await fixture.fetchSigned(
            edge.boundPort!,
            '/v1/access-context',
            'session-A',
          )).$2,
          contains('"mode":"remote"'),
        );
        final localList = await fixture.fetchLocal(
          local.boundPort!,
          '/v1/threads',
        );
        expect(localList.$1, 200);
        expect(localList.$2, contains('shared-thread'));
        expect(jsonDecode(localList.$2)['threads'][0]['title'], 'Shared title');
        expect(jsonDecode(localList.$2)['threads'][0]['revision'], 0);
        final unsignedClient = HttpClient();
        try {
          final unsigned = await unsignedClient.getUrl(
            Uri.parse('http://127.0.0.1:${edge.boundPort}/v1/threads'),
          );
          unsigned.headers.set('authorization', 'Bearer local-secret');
          final unsignedResponse = await unsigned.close();
          expect(unsignedResponse.statusCode, 401);
          await unsignedResponse.drain<void>();
        } finally {
          unsignedClient.close(force: true);
        }
        final aList = await fixture.fetchSigned(
          edge.boundPort!,
          '/v1/threads',
          'session-A',
        );
        expect(aList.$1, 200);
        expect(aList.$2, contains('shared-thread'));
        expect(jsonDecode(aList.$2)['threads'][0]['title'], 'Shared title');
        expect(jsonDecode(aList.$2)['threads'][0]['revision'], 0);

        await fixture.registerAccount('B', generation: 2);
        await fixture.registerSession('session-B', 'B', generation: 2);
        final bList = await fixture.fetchSigned(
          edge.boundPort!,
          '/v1/threads',
          'session-B',
        );
        final bDetail = await fixture.fetchSigned(
          edge.boundPort!,
          '/v1/threads/shared-thread',
          'session-B',
        );
        expect(bList.$1, 200);
        expect(bList.$2, contains('shared-thread'));
        expect(bDetail.$1, 200);
        expect(bDetail.$2, contains('shared-thread'));
        final unsafeResume = await fixture.postSigned(
          edge.boundPort!,
          '/v1/threads/shared-thread/commands',
          'session-B',
          {
            'kind': 'write',
            'version': 3,
            'type': 'resume_run',
            'commandId': 'unsafe-resume',
            'expectedRevision': 0,
            'targetRunId': 'run-A',
          },
        );
        expect(unsafeResume.$1, 409);
        expect(unsafeResume.$2, contains('account_generation_mismatch'));
        expect(engine.submitCount, 0);
        final write = <String, Object?>{
          'kind': 'write',
          'version': 3,
          'type': 'stop_turn',
          'commandId': 'stop-one',
          'expectedRevision': 0,
          'targetTurnId': 'turn-1',
        };
        final localWrite = await fixture.postLocal(
          local.boundPort!,
          '/v1/threads/shared-thread/commands',
          write,
        );
        expect(localWrite.$1, 202);
        expect(jsonDecode(localWrite.$2)['revision'], 1);
        final staleRemote = await fixture.postSigned(
          edge.boundPort!,
          '/v1/threads/shared-thread/commands',
          'session-B',
          {...write, 'commandId': 'remote-stale'},
        );
        expect(staleRemote.$1, 409);
        final firstWrite = await fixture.postSigned(
          edge.boundPort!,
          '/v1/threads/shared-thread/commands',
          'session-B',
          {...write, 'commandId': 'remote-one', 'expectedRevision': 1},
        );
        expect(firstWrite.$1, 202);
        expect(jsonDecode(firstWrite.$2)['revision'], 2);
        final retryWrite = await fixture.postSigned(
          edge.boundPort!,
          '/v1/threads/shared-thread/commands',
          'session-B',
          {...write, 'commandId': 'remote-one', 'expectedRevision': 1},
        );
        expect(retryWrite.$1, 202);
        expect(engine.submitCount, 2);
        final conflict = await fixture.postSigned(
          edge.boundPort!,
          '/v1/threads/shared-thread/commands',
          'session-B',
          {...write, 'commandId': 'stop-two'},
        );
        expect(conflict.$1, 409);
        expect(jsonDecode(conflict.$2)['error']['currentRevision'], 2);
        expect(
          (await fixture.fetchSigned(
            edge.boundPort!,
            '/v1/threads/shared-thread',
            'session-A',
          )).$1,
          403,
        );
        expect(
          (await fixture.fetchSigned(
            edge.boundPort!,
            '/v1/ops/snapshot',
            'session-B',
          )).$1,
          404,
        );
      } finally {
        await local?.close(force: true);
        await edge?.close(force: true);
        await engine.close();
        await fixture.close();
      }
    },
  );

  test('signed remote session can read and switch harness engine', () async {
    final fixture = await _Fixture.create();
    HarnessHttpServer? edge;
    final engine = _SharedThreadEngine();
    final switchCalls = <String>[];
    try {
      await fixture.registerAccount('A', generation: 1);
      await fixture.registerSession('session-A', 'A', generation: 1);
      edge = HarnessHttpServer(
        engine: engine,
        port: 0,
        remoteAccess: fixture.access,
        runtimeInfoProvider: () => <String, Object?>{
          'status': 'ready',
          'engine': 'agentos',
          'activeEngine': 'agentos',
          'availableEngines': <String>['agentos', 'codex', 'deepseek'],
        },
        runtimeSwitchHandler: (requested) async {
          switchCalls.add(requested);
          if (requested == 'agentos') {
            return <String, Object?>{
              'status': 'unchanged',
              'engine': 'agentos',
              'activeEngine': 'agentos',
              'requestedEngine': requested,
            };
          }
          return <String, Object?>{
            'status': 'switched',
            'engine': requested,
            'activeEngine': requested,
            'previousEngine': 'agentos',
          };
        },
      );
      await edge.start();
      final port = edge.boundPort!;

      final info = await fixture.fetchSigned(
        port,
        '/v1/runtime/harness-engine',
        'session-A',
      );
      expect(info.$1, 200, reason: info.$2);
      final infoBody = jsonDecode(info.$2) as Map<String, dynamic>;
      expect(infoBody['engine'], 'agentos');
      expect(infoBody['activeEngine'], 'agentos');
      expect(infoBody['availableEngines'], contains('agentos'));

      final switched = await fixture.postSigned(
        port,
        '/v1/runtime/harness-engine',
        'session-A',
        {'engine': 'codex'},
      );
      expect(switched.$1, 200, reason: switched.$2);
      expect(switchCalls, ['codex']);
      expect(jsonDecode(switched.$2)['status'], 'switched');

      final unchanged = await fixture.postSigned(
        port,
        '/v1/runtime/harness-engine',
        'session-A',
        {'engine': 'agentos'},
      );
      expect(unchanged.$1, 200, reason: unchanged.$2);
      expect(jsonDecode(unchanged.$2)['status'], 'unchanged');
      expect(switchCalls, ['codex', 'agentos']);

      expect((await _getRaw(port, '/v1/runtime/harness-engine')).$1, 401);
      expect(
        (await _postRaw(port, '/v1/runtime/harness-engine', {
          'engine': 'codex',
        })).$1,
        401,
      );
      expect(
        (await fixture.fetchSigned(port, '/v1/ops/snapshot', 'session-A')).$1,
        404,
      );

      await fixture.registerDelete('session-A');
      final revoked = await fixture.fetchSigned(
        port,
        '/v1/runtime/harness-engine',
        'session-A',
      );
      expect(revoked.$1, 403);
      expect(revoked.$2, contains('remote_session_inactive'));
      expect(revoked.$2, isNot(contains('"engine":"agentos"')));
    } finally {
      await edge?.close(force: true);
      await engine.close();
      await fixture.close();
    }
  });

  test(
    'revocation closes idle remote SSE without stopping the engine',
    () async {
      final fixture = await _Fixture.create();
      final engine = _SharedThreadEngine();
      HarnessHttpServer? edge;
      final client = HttpClient();
      try {
        await fixture.registerAccount('A', generation: 1);
        await fixture.registerSession('session-A', 'A', generation: 1);
        edge = HarnessHttpServer(
          engine: engine,
          port: 0,
          remoteAccess: fixture.access,
        );
        await edge.start();
        const target = '/v1/threads/shared-thread/events?afterSequence=0';
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${edge.boundPort}$target'),
        );
        await fixture._sign(request, target, 'session-A', 'test-key', false);
        final response = await request.close();
        expect(response.statusCode, 200);
        await fixture.registerAccount('B', generation: 2);
        await response.drain<void>().timeout(const Duration(seconds: 2));
        expect(engine.closed, isFalse);
        const again = '/v1/threads/shared-thread/events?afterSequence=0';
        await fixture.registerSession('session-B', 'B', generation: 2);
        final renewed = await client.getUrl(
          Uri.parse('http://127.0.0.1:${edge.boundPort}$again'),
        );
        await fixture.sign(renewed, again, 'session-B');
        final open = await renewed.close();
        expect(open.statusCode, 200);
        await fixture.registerDelete('session-B');
        await open.drain<void>().timeout(const Duration(seconds: 2));
        expect(engine.closed, isFalse);
      } finally {
        client.close(force: true);
        await edge?.close(force: true);
        await engine.close();
        await fixture.close();
      }
    },
  );

  test(
    'account switch waits for the in-flight write, then drops the old run',
    () async {
      final fixture = await _Fixture.create();
      try {
        await fixture.registerAccount('A', generation: 1);
        await fixture.registerSession('session-A', 'A', generation: 1);
        final a = await fixture.identity();
        final entered = Completer<void>();
        final finish = Completer<void>();
        final pending = fixture.access.write(
          identity: a,
          threadId: 'shared-thread',
          bindRunId: 'run-A',
          payload: {
            'kind': 'write',
            'version': 3,
            'type': 'submit_turn',
            'commandId': 'a-command',
            'expectedRevision': 0,
            'input': 'A',
          },
          submit: () async {
            entered.complete();
            await finish.future;
            return {'status': 'accepted', 'runId': 'run-A'};
          },
        );
        await entered.future;
        final switched = fixture.registerAccount('B', generation: 2);
        await Future<void>.delayed(Duration.zero);
        expect(fixture.access.currentGeneration, 1);
        expect(fixture.access.runGeneration('run-A'), 1);
        finish.complete();
        expect((await pending)['status'], 'accepted');
        await switched;
        await fixture.registerSession('session-B', 'B', generation: 2);
        final b = await fixture.identity(sessionId: 'session-B');
        expect(fixture.access.isActive(a), isFalse);
        expect(fixture.access.isCurrentGeneration(1), isFalse);
        expect(fixture.access.runGeneration('run-A'), 1);
        expect(fixture.access.revisionFor('shared-thread'), 1);
        await expectLater(
          fixture.access.write(
            identity: b,
            threadId: 'shared-thread',
            payload: {
              'kind': 'write',
              'version': 3,
              'type': 'submit_turn',
              'commandId': 'b-command',
              'expectedRevision': 0,
              'input': 'B',
            },
            submit: () async => {'status': 'accepted'},
          ),
          throwsA(
            isA<RemoteAccessException>().having(
              (e) => e.currentRevision,
              'revision',
              1,
            ),
          ),
        );
      } finally {
        await fixture.close();
      }
    },
  );

  test('unknown prior outcome blocks another command after restart', () async {
    final fixture = await _Fixture.create();
    try {
      await fixture.registerAccount('A', generation: 1);
      await fixture.registerSession('session-A', 'A', generation: 1);
      final a = await fixture.identity();
      await expectLater(
        fixture.access.write(
          identity: a,
          threadId: 'shared-thread',
          payload: {
            'kind': 'write',
            'version': 3,
            'type': 'submit_turn',
            'commandId': 'uncertain',
            'expectedRevision': 0,
            'input': 'A',
          },
          submit: () async => throw StateError('outcome unknown'),
        ),
        throwsStateError,
      );
      await fixture.access.close();
      fixture.access = (await RemoteHarnessAccess.fromEnvironment(
        fixture.env,
      ))!;
      await fixture.access.start();
      await fixture.registerAccount('B', generation: 2);
      await fixture.registerSession('session-B', 'B', generation: 2);
      final b = await fixture.identity(sessionId: 'session-B');
      await expectLater(
        fixture.access.write(
          identity: b,
          threadId: 'shared-thread',
          payload: {
            'kind': 'write',
            'version': 3,
            'type': 'submit_turn',
            'commandId': 'later',
            'expectedRevision': 0,
            'input': 'B',
          },
          submit: () async => {'status': 'accepted'},
        ),
        throwsA(
          isA<RemoteAccessException>().having(
            (e) => e.code,
            'code',
            'thread_outcome_unknown',
          ),
        ),
      );
      expect(
        await fixture.access.reconcilePending(
          (commandId) async => {
            'status': 'accepted',
            'commandId': commandId,
            'threadId': 'wrong-thread',
          },
        ),
        0,
      );
      expect(
        await fixture.access.reconcilePending(
          (commandId) async => {
            'status': 'accepted',
            'commandId': commandId,
            'threadId': 'shared-thread',
          },
        ),
        1,
      );
      expect(fixture.access.revisionFor('shared-thread'), 1);
      final recovered = await fixture.access.write(
        identity: b,
        threadId: 'shared-thread',
        payload: {
          'kind': 'write',
          'version': 3,
          'type': 'submit_turn',
          'commandId': 'later',
          'expectedRevision': 1,
          'input': 'B',
        },
        submit: () async => {'status': 'accepted'},
      );
      expect(recovered['status'], 'accepted');
      expect(fixture.access.revisionFor('shared-thread'), 2);
    } finally {
      await fixture.close();
    }
  });

  test(
    'bound Run fences a late result when the device account changes',
    () async {
      final fixture = await _Fixture.create();
      try {
        await fixture.registerAccount('A', generation: 1);
        await fixture.registerSession('session-A', 'A', generation: 1);
        final a = await fixture.identity();
        await fixture.access.bindRun('run-A', a);
        final fence = RemoteExecutionFence(fixture.access);
        final started = Completer<void>();
        final lateResult = Completer<String>();
        var cancelled = false;
        final operation = fence.protect<String>('run-A', (check) async {
          check();
          started.complete();
          final result = await lateResult.future;
          check();
          return result;
        }, cancel: () async => cancelled = true);
        await started.future;
        final outcome = expectLater(operation, throwsA(isA<ExecutionPaused>()));
        await fixture.registerAccount('B', generation: 2);
        await outcome;
        expect(cancelled, isTrue);
        lateResult.complete('old A result');

        final model = _DelayedModelExecutor();
        final fencedModel = RemoteFencedModelExecutor(model, fence);
        await fixture.registerSession('session-B', 'B', generation: 2);
        final b = await fixture.identity(sessionId: 'session-B');
        await fixture.access.bindRun('run-B', b);
        final modelOperation = fencedModel.complete(
          ModelRequest(
            runId: 'run-B',
            llmConfig: LLMConfig(baseUrl: 'http://local', model: 'm'),
            messages: const [],
          ),
          events: (_) async {},
        );
        final modelOutcome = expectLater(
          modelOperation,
          throwsA(isA<ExecutionPaused>()),
        );
        await fixture.registerAccount('C', generation: 3);
        await modelOutcome;
        expect(model.cancelled, isTrue);
        model.completeLate();

        await fixture.registerSession('session-C', 'C', generation: 3);
        final c = await fixture.identity(sessionId: 'session-C');
        await fixture.access.bindRun('run-C', c);
        final tool = _DelayedToolRouter();
        final fencedTool = RemoteFencedToolRouter(tool, fence);
        final toolOperation = fencedTool.executeWithContext(
          const ToolRoute(
            toolId: 'tool-1',
            functionName: 'act',
            sideEffect: true,
          ),
          FunctionCall(id: 'call-1', name: 'act', arguments: {}),
          context: const ToolExecutionContext(
            idempotencyKey: 'call-1',
            callId: 'call-1',
            runId: 'run-C',
            sideEffect: true,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(tool.executions, 1);
        final toolOutcome = expectLater(
          toolOperation,
          throwsA(isA<ExecutionPaused>()),
        );
        await fixture.registerAccount('D', generation: 4);
        await toolOutcome;
        expect(tool.cancelled, isTrue);
        tool.completeLate();
        final localTool = fencedTool.executeWithContext(
          const ToolRoute(toolId: 'tool-1', functionName: 'act'),
          FunctionCall(id: 'call-1', name: 'act', arguments: {}),
          context: const ToolExecutionContext(
            idempotencyKey: 'call-1',
            callId: 'call-1',
            runId: 'local-run',
          ),
        );
        await localTool;
        expect(tool.executions, 2);

        await fixture.access.close();
        fixture.access = (await RemoteHarnessAccess.fromEnvironment(
          fixture.env,
        ))!;
        expect(fixture.access.runGeneration('run-A'), 1);
        expect(
          fixture.access.bindRun('run-A', a),
          throwsA(isA<RemoteAccessException>()),
        );
      } finally {
        await fixture.close();
      }
    },
  );

  test(
    'private capability client checks catalog identity and chat epoch',
    () async {
      final fixture = await _Fixture.create();
      HttpServer? provider;
      AgentOSCurrentAccountCapabilities? capabilities;
      HarnessHttpServer? edge;
      try {
        await fixture.registerAccount('A', generation: 1);
        await fixture.registerSession('session-A', 'A', generation: 1);
        final a = await fixture.identity();
        final keyFile = File('${fixture.directory.path}/capability-key.hex');
        final key = List.filled(32, 'cd').join();
        await keyFile.writeAsString(key);
        await Process.run('chmod', ['600', keyFile.path]);
        provider = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        var calls = 0;
        var wrongOwner = false;
        provider.listen((request) async {
          calls++;
          expect(request.headers.value('X-Harness-Capability-Key'), key);
          request.response.headers.contentType = ContentType.json;
          if (request.uri.path.endsWith('/catalog')) {
            request.response.write(
              jsonEncode({
                'version': 1,
                'deviceId': 'device-1',
                'owner': {
                  'issuer': 'https://issuer.example',
                  'userId': wrongOwner ? 'B' : 'A',
                },
                'generation': 1,
                'models': [
                  {
                    'modelId': 'model-A',
                    'name': 'Model A',
                    'task': 'chat',
                    'contextWindowSize': 8192,
                    'input': ['text'],
                    'output': ['text'],
                    'capabilities': {
                      'vision': false,
                      'tool_call': false,
                      'stream': false,
                      'reasoning': false,
                    },
                    'modelEndpoints': ['/v1/chat/completions', '/v1/responses'],
                    'toolExecutionAvailable': false,
                  },
                  {
                    'modelId': 'responses-only',
                    'name': 'Responses-only model',
                    'task': 'chat',
                    'contextWindowSize': 8192,
                    'input': ['text'],
                    'output': ['text'],
                    'capabilities': {
                      'vision': false,
                      'tool_call': false,
                      'stream': false,
                      'reasoning': false,
                    },
                    'modelEndpoints': ['/v1/responses'],
                    'endpointProtocol': '/v1/chat/completions',
                    'toolExecutionAvailable': false,
                  },
                ],
                'tools': [],
              }),
            );
          } else {
            final body = jsonDecode(
              await utf8.decoder.bind(request).join(),
            ) as Map<String, dynamic>;
            expect(body['expectedGeneration'], 1);
            expect(body['modelId'], 'model-A');
            expect(body.containsKey('apiKey'), isFalse);
            expect(body.containsKey('baseUrl'), isFalse);
            final tools = body['tools'];
            request.response.write(
              jsonEncode({
                'version': 1,
                'generation': 1,
                'modelId': 'model-A',
                'result': {
                  'choices': [
                    {
                      'finish_reason': tools is List && tools.isNotEmpty
                          ? 'tool_calls'
                          : 'stop',
                      'message': tools is List && tools.isNotEmpty
                          ? {
                              'content': '',
                              'tool_calls': [
                                {
                                  'id': 'call-1',
                                  'type': 'function',
                                  'function': {
                                    'name': 'echo',
                                    'arguments': '{"text":"hi"}',
                                  },
                                },
                              ],
                            }
                          : {'content': 'ready'},
                    },
                  ],
                },
              }),
            );
          }
          await request.response.close();
        });
        capabilities = AgentOSCurrentAccountCapabilities(
          baseUri: Uri.parse('http://127.0.0.1:${provider.port}'),
          keyFile: keyFile,
          access: fixture.access,
        );
        edge = HarnessHttpServer(
          engine: _SharedThreadEngine(),
          port: 0,
          remoteAccess: fixture.access,
          currentAccountCapabilities: capabilities,
        );
        await edge.start();
        final routedCatalog = await fixture.fetchSigned(
          edge.boundPort!,
          '/v1/catalog',
          'session-A',
        );
        expect(routedCatalog.$1, 200);
        expect(routedCatalog.$2, contains('model-A'));
        final catalog = await capabilities.catalog(a);
        final model = (catalog['models'] as List).single as Map;
        expect(model['modelId'], 'model-A');
        expect(model['modelEndpoints'], ['/v1/chat/completions']);
        final chat = await capabilities.chat(
          expectedGeneration: 1,
          modelId: 'model-A',
          messages: [
            {'role': 'user', 'content': 'hello'},
          ],
        );
        expect((chat['choices'] as List).single['message']['content'], 'ready');
        await fixture.access.bindRun('provider-run-A', a);
        final localModel = _CountingModelExecutor();
        await expectLater(
          RemoteAwareModelExecutor(localModel, null, fixture.access).complete(
            ModelRequest(
              runId: 'provider-run-A',
              llmConfig: LLMConfig(baseUrl: '', model: 'model-A'),
              messages: [
                AgentMessage(role: AgentMessageRole.user, content: 'hello'),
              ],
            ),
            events: (_) async {},
          ),
          throwsA(
            isA<ModelProviderFailure>()
                .having(
                  (error) => error.details['capabilityCode'],
                  'capability code',
                  'trusted_capability_unavailable',
                )
                .having(
                  (error) => error.message,
                  'actionable message',
                  contains('Check the device model service'),
                ),
          ),
        );
        final modelResponse =
            await RemoteAwareModelExecutor(
              localModel,
              AgentOSCurrentAccountModelExecutor(capabilities, fixture.access),
              fixture.access,
            ).complete(
              ModelRequest(
                runId: 'provider-run-A',
                llmConfig: LLMConfig(baseUrl: '', model: 'model-A'),
                messages: [
                  AgentMessage(role: AgentMessageRole.user, content: 'hello'),
                ],
              ),
              events: (_) async {},
            );
        expect(modelResponse.message?.content, 'ready');
        expect(localModel.calls, 0);
        final toolResponse =
            await RemoteAwareModelExecutor(
              localModel,
              AgentOSCurrentAccountModelExecutor(capabilities, fixture.access),
              fixture.access,
            ).complete(
              ModelRequest(
                runId: 'provider-run-A',
                llmConfig: LLMConfig(baseUrl: '', model: 'model-A'),
                messages: [
                  AgentMessage(role: AgentMessageRole.user, content: 'hello'),
                ],
                tools: [
                  ToolDefinition(
                    toolId: 'echo',
                    functionName: 'echo',
                    description: 'Echo',
                  ),
                ],
              ),
              events: (_) async {},
            );
        expect(toolResponse.functionCalls.single.name, 'echo');
        expect(localModel.calls, 0);
        expect(calls, 5);
        wrongOwner = true;
        final forged = await fixture.fetchSigned(
          edge.boundPort!,
          '/v1/catalog',
          'session-A',
        );
        expect(forged.$1, 503);
        expect(forged.$2, contains('trusted_catalog_mismatch'));
        expect(calls, 6);
        await fixture.registerAccount('B', generation: 2);
        await expectLater(
          capabilities.chat(
            expectedGeneration: 1,
            modelId: 'model-A',
            messages: [
              {'role': 'user', 'content': 'late'},
            ],
          ),
          throwsA(isA<RemoteAccessException>()),
        );
        expect(calls, 6);
        await expectLater(
          capabilities.catalog(a),
          throwsA(isA<RemoteAccessException>()),
        );
      } finally {
        await edge?.close(force: true);
        capabilities?.close();
        await provider?.close(force: true);
        await fixture.close();
      }
    },
  );

  test('remote text turn uses the current-account model and shared revision', () async {
    final fixture = await _Fixture.create();
    HttpServer? provider;
    AgentOSCurrentAccountCapabilities? capabilities;
    HarnessHttpServer? blocked;
    HarnessHttpServer? edge;
    InMemoryHarnessEngine? engine;
    final localModel = _CountingModelExecutor();
    final visionPersistence = InMemoryHarnessPersistence();
    final capabilityKey = 'cd' * 32;
    const browserSecret = 'browser-secret-key';
    final chatHeld = Completer<void>();
    final releaseChat = Completer<void>();
    var chatCount = 0;
    var toolCallIssued = false;
    Map<String, dynamic>? toolFollowup;
    var holdChats = false;
    try {
      await fixture.registerAccount('A', generation: 1);
      expect(
        await fixture.registerRaw({
          'kind': 'account',
          'version': 3,
          'deviceId': 'device-1',
          'generation': 0,
          'remoteEnabled': true,
          'owner': {'issuer': 'https://issuer.example', 'userId': 'A'},
        }),
        isFalse,
      );
      await fixture.registerSession('session-A', 'A', generation: 1);
      final keyFile = File('${fixture.directory.path}/capability-key.hex');
      await keyFile.writeAsString(capabilityKey);
      await Process.run('chmod', ['600', keyFile.path]);
      provider = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      provider.listen((request) async {
        expect(
          request.headers.value('X-Harness-Capability-Key'),
          capabilityKey,
        );
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path.endsWith('/catalog')) {
          request.response.write(
            jsonEncode({
              'version': 1,
              'deviceId': 'device-1',
              'owner': {'issuer': 'https://issuer.example', 'userId': 'A'},
              'generation': 1,
              'models': [
                {
                  'modelId': 'model-A',
                  'name': 'Model A',
                  'task': 'chat',
                  'contextWindowSize': 256000,
                  'maxOutputTokens': 16000,
                  'input': ['text'],
                  'output': ['text'],
                  'capabilities': {
                    'vision': false,
                    'tool_call': false,
                    'stream': false,
                    'reasoning': false,
                  },
                  'toolExecutionAvailable': false,
                },
                {
                  'modelId': 'model-tools',
                  'name': 'Tools',
                  'task': 'chat',
                  'maxOutputTokens': 6000,
                  'contextWindowSize': 8192,
                  'input': ['text', 'image'],
                  'output': ['text'],
                  'capabilities': {
                    'vision': false,
                    'tool_call': true,
                    'stream': false,
                    'reasoning': false,
                  },
                  'toolExecutionAvailable': true,
                },
                {
                  'modelId': 'model-vision',
                  'name': 'Vision',
                  'task': 'chat',
                  'contextWindowSize': 8192,
                  'input': ['text', 'image'],
                  'output': ['text'],
                  'capabilities': {
                    'vision': true,
                    'tool_call': false,
                    'stream': false,
                    'reasoning': false,
                  },
                  'toolExecutionAvailable': false,
                },
              ],
              'tools': [
                {'id': 'echo', 'name': 'Echo'},
              ],
            }),
          );
        } else {
          final body =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          expect(body.containsKey('apiKey'), isFalse);
          expect(body.containsKey('baseUrl'), isFalse);
          if (body['modelId'] == 'model-A') {
            expect(body.containsKey('tools'), isFalse);
          }
          expect(body['modelId'], isNotNull);
          chatCount++;
          if (holdChats) {
            if (!chatHeld.isCompleted) chatHeld.complete();
            await releaseChat.future;
          }
          final issueToolCall =
              body['modelId'] == 'model-tools' && !toolCallIssued;
          if (body['modelId'] == 'model-tools' && toolCallIssued) {
            toolFollowup = body.cast<String, dynamic>();
          }
          if (issueToolCall) {
            toolCallIssued = true;
            expect(
              (body['tools'] as List).any((tool) => tool['name'] == 'echo'),
              isTrue,
            );
          }
          request.response.write(
            jsonEncode({
              'version': 1,
              'generation': body['expectedGeneration'],
              'modelId': body['modelId'],
              'result': {
                'choices': [
                  {
                    'finish_reason': issueToolCall ? 'tool_calls' : 'stop',
                    'message': {
                      'role': 'assistant',
                      'content': issueToolCall ? null : 'device-text',
                      if (issueToolCall)
                        'tool_calls': [
                          {
                            'id': 'call-echo',
                            'type': 'function',
                            'function': {'name': 'echo', 'arguments': '{}'},
                          },
                        ],
                    },
                  },
                ],
              },
            }),
          );
        }
        await request.response.close();
      });
      capabilities = AgentOSCurrentAccountCapabilities(
        baseUri: Uri.parse('http://127.0.0.1:${provider.port}'),
        keyFile: keyFile,
        access: fixture.access,
      );
      blocked = HarnessHttpServer(
        engine: _SharedThreadEngine(),
        port: 0,
        remoteAccess: fixture.access,
      );
      await blocked.start();
      final unavailable = await fixture.postSigned(
        blocked.boundPort!,
        '/v1/threads/remote-thread/commands',
        'session-A',
        _remoteTurn('blocked', 0),
      );
      expect(unavailable.$1, 503);
      expect(unavailable.$2, contains('trusted_model_resolver_unavailable'));
      expect(unavailable.$2, isNot(contains(capabilityKey)));

      final fence = RemoteExecutionFence(fixture.access);
      final toolRuntime = _NoopToolRuntime();
      final toolCatalog = InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'echo',
          functionName: 'echo',
          description: 'Echo',
        ),
      ]);
      engine = InMemoryHarnessEngine(
        persistence: visionPersistence,
        modelExecutor: RemoteFencedModelExecutor(
          RemoteAwareModelExecutor(
            localModel,
            AgentOSCurrentAccountModelExecutor(capabilities, fixture.access),
            fixture.access,
          ),
          fence,
        ),
        toolCatalog: toolCatalog,
        toolRouter: RemoteFencedToolRouter(
          RuntimeToolRouter(toolRuntime),
          fence,
        ),
      );
      edge = HarnessHttpServer(
        engine: engine,
        port: 0,
        remoteAccess: fixture.access,
        currentAccountCapabilities: capabilities,
        remoteToolCatalog: toolCatalog,
      );
      await edge.start();
      final port = edge.boundPort!;

      final unsigned = await _postRaw(
        port,
        '/v1/threads/remote-thread/commands',
        _remoteTurn('unsigned', 0),
      );
      expect(unsigned.$1, 401);
      final bearer = await _postRaw(
        port,
        '/v1/threads/remote-thread/commands',
        _remoteTurn('bearer', 0),
        headers: {'authorization': 'Bearer local-secret'},
      );
      expect(bearer.$1, 401);
      final tampered = await _postRaw(
        port,
        '/v1/threads/remote-thread/commands',
        _remoteTurn('tampered', 0),
        headers: {
          'x-harness-key-id': 'test-key',
          'x-harness-session-id': 'session-A',
          'x-harness-issued-at':
              '${DateTime.now().millisecondsSinceEpoch ~/ 1000}',
          'x-harness-signature': 'not-a-signature',
        },
      );
      expect(tampered.$1, 401);

      final missingModel = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {..._remoteTurn('missing-model', 0), 'modelId': 'model-Z'},
      );
      expect(missingModel.$1, 400);
      expect(missingModel.$2, contains('model_not_in_catalog'));
      final credential = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          ..._remoteTurn('credential', 0),
          'owner': {'issuer': 'https://issuer.example', 'userId': 'A'},
          'apiKey': browserSecret,
          'baseUrl': 'https://model.example',
        },
      );
      expect(credential.$1, 400);
      expect(credential.$2, contains('untrusted_configuration'));
      expect(credential.$2, isNot(contains(browserSecret)));
      expect(credential.$2, isNot(contains(capabilityKey)));
      final resume = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          'kind': 'write',
          'version': 3,
          'type': 'resume_run',
          'commandId': 'resume',
          'expectedRevision': 0,
          'targetRunId': 'run',
        },
      );
      expect(resume.$1, 409);
      expect(resume.$2, contains('account_generation_mismatch'));
      final approval = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          'kind': 'write',
          'version': 3,
          'type': 'resolve_approval',
          'commandId': 'approval',
          'expectedRevision': 0,
          'targetRunId': 'run',
          'callId': 'call',
          'approved': true,
        },
      );
      expect(approval.$1, 409);
      expect(approval.$2, contains('account_generation_mismatch'));

      final catalog = await fixture.fetchSigned(
        port,
        '/v1/catalog',
        'session-A',
      );
      expect(catalog.$1, 200);
      expect(catalog.$2, contains('model-A'));
      expect(catalog.$2, contains('echo'));
      expect(catalog.$2, contains('"toolExecutionAvailable":true'));
      expect(catalog.$2, isNot(contains(capabilityKey)));

      final turn = {
        ..._remoteTurn('turn-1', 0),
        'subagentModelIds': ['model-tools', 'model-vision', 'not-in-account'],
        'visionAssistance': {
          'mode': 'auto',
          'models': [
            {'id': 'model-A', 'contextWindowSize': 999999},
            {'id': 'model-tools', 'maxOutputTokens': 999999},
            {
              'id': 'model-vision',
              'contextWindowSize': 999999,
              'maxOutputTokens': 999999,
            },
            {'id': 'not-in-account', 'contextWindowSize': 999999},
          ],
        },
      };
      final accepted = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        turn,
      );
      expect(accepted.$1, 202, reason: accepted.$2);
      final receipt = jsonDecode(accepted.$2) as Map<String, dynamic>;
      expect(receipt['status'], 'queued');
      expect(receipt['revision'], 1);
      final runId = receipt['runId'] as String;
      expect(fixture.access.runGeneration(runId), 1);
      final events = await _collectSse(
        fixture,
        port,
        '/v1/threads/remote-thread/events?afterSequence=0&runId=${Uri.encodeQueryComponent(runId)}',
        'session-A',
        'run.completed',
      );
      expect(events, contains('device-text'));
      final checkpoint = await visionPersistence.loadCheckpoint(
        'remote-thread',
      );
      final visionConfig =
          checkpoint!.runs
                  .firstWhere((run) => run.runId == runId)
                  .config
                  .providerOptions!['visionAssistance']
              as Map;
      expect(visionConfig['models'], [
        {
          'id': 'model-tools',
          'contextWindowSize': 8192,
          'maxOutputTokens': 6000,
        },
        {'id': 'model-vision', 'contextWindowSize': 8192},
      ]);
      expect(
        checkpoint.runs
            .firstWhere((run) => run.runId == runId)
            .config
            .maxTokens,
        16000,
      );
      expect(checkpoint.turns.first.limits.maxOutputTokens, 16000);
      final subagentConfig =
          checkpoint.runs
                  .firstWhere((run) => run.runId == runId)
                  .config
                  .providerOptions!['subagentModels']
              as List;
      expect(subagentConfig.map((model) => model['model']), [
        'model-tools',
        'model-vision',
      ]);
      expect(
        subagentConfig.map((model) => model['source']),
        everyElement('current-account'),
      );
      expect(subagentConfig.map((model) => model['maxTokens']), [6000, 4096]);
      expect(subagentConfig.last['supportsToolCall'], isFalse);
      expect(jsonEncode(subagentConfig), isNot(contains(capabilityKey)));

      expect(events, isNot(contains(capabilityKey)));
      expect(events, isNot(contains(browserSecret)));
      final result = await fixture.fetchSigned(
        port,
        '/v1/runs/$runId/result',
        'session-A',
      );
      expect(result.$1, 200, reason: result.$2);
      expect(result.$2, contains('device-text'));
      expect(result.$2, contains('"status":"completed"'));
      expect(localModel.calls, 0);
      expect(chatCount, 1);

      final chatCountBeforeReplay = chatCount;
      final replay = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        turn,
      );
      expect(replay.$1, 202);
      expect(jsonDecode(replay.$2)['runId'], runId);
      expect(chatCount, chatCountBeforeReplay);
      final listed = await fixture.fetchSigned(
        port,
        '/v1/threads',
        'session-A',
      );
      final detail = await fixture.fetchSigned(
        port,
        '/v1/threads/remote-thread',
        'session-A',
      );
      expect(listed.$1, 200);
      expect(detail.$1, 200);
      final listedRemoteThread = (jsonDecode(listed.$2)['threads'] as List)
          .cast<Map>()
          .firstWhere((thread) => thread['threadId'] == 'remote-thread');
      expect(listedRemoteThread['revision'], 1);
      expect(jsonDecode(detail.$2)['revision'], 1);
      final stale = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        _remoteTurn('turn-stale', 0),
      );
      expect(stale.$1, 409);
      expect(jsonDecode(stale.$2)['error']['currentRevision'], 1);
      expect(stale.$2, isNot(contains(capabilityKey)));

      final resumed = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          'kind': 'write',
          'version': 3,
          'type': 'resume_run',
          'commandId': 'resume-bound',
          'expectedRevision': 1,
          'targetRunId': runId,
        },
      );
      expect(resumed.$1, 202, reason: resumed.$2);
      final approved = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          'kind': 'write',
          'version': 3,
          'type': 'resolve_approval',
          'commandId': 'approval-bound',
          'expectedRevision': 2,
          'targetRunId': runId,
          'callId': 'call',
          'approved': true,
        },
      );
      expect(approved.$1, 202, reason: approved.$2);
      final textImage = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          ..._remoteTurn('text-image', 3),
          'messages': [
            {
              'role': 'user',
              'contentParts': [
                {
                  'type': 'image',
                  'source': {
                    'kind': 'url',
                    'value': 'https://cdn.example/cat.png',
                  },
                },
              ],
            },
          ],
        },
      );
      expect(textImage.$1, 400);
      expect(textImage.$2, contains('modality_not_in_catalog'));
      final fileImage = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          ..._remoteTurn('file-image', 3),
          'modelId': 'model-vision',
          'messages': [
            {
              'role': 'user',
              'contentParts': [
                {
                  'type': 'image',
                  'source': {'kind': 'url', 'value': 'file:///etc/passwd'},
                },
              ],
            },
          ],
        },
      );
      expect(fileImage.$1, 400);
      expect(fileImage.$2, contains('untrusted_media'));
      final vision = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          ..._remoteTurn('vision', 3),
          'modelId': 'model-vision',
          'messages': [
            {
              'role': 'user',
              'contentParts': [
                {
                  'type': 'image',
                  'source': {
                    'kind': 'url',
                    'value': 'https://cdn.example/cat.png',
                  },
                },
              ],
            },
          ],
        },
      );
      expect(vision.$1, 202, reason: vision.$2);
      final tooled = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          ..._remoteTurn('tooled', 4),
          'modelId': 'model-tools',
          'toolIds': ['not-installed'],
        },
      );
      expect(tooled.$1, 202, reason: tooled.$2);
      final tooledRunId = jsonDecode(tooled.$2)['runId'] as String;
      var tooledBody = '';
      for (var attempt = 0; attempt < 60; attempt++) {
        final result = await fixture.fetchSigned(
          port,
          '/v1/runs/$tooledRunId/result',
          'session-A',
        );
        tooledBody = result.$2;
        if (tooledBody.contains('"status":"completed"')) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(tooledBody, contains('"status":"completed"'));
      expect(toolRuntime.calls, 1);
      final followupMessages = toolFollowup!['messages'] as List;
      final assistantCall =
          (followupMessages.firstWhere(
                (message) =>
                    message is Map &&
                    message['role'] == 'assistant' &&
                    message.containsKey('tool_calls'),
              ) as Map)['tool_calls']
              as List;
      expect(assistantCall.single['id'], 'call-echo');
      expect(assistantCall.single['type'], 'function');
      expect(assistantCall.single['function']['name'], 'echo');
      expect(assistantCall.single['function']['arguments'], '{}');
      expect(
        followupMessages.any(
          (message) =>
              message is Map &&
              message['role'] == 'tool' &&
              message['tool_call_id'] == 'call-echo',
        ),
        isTrue,
      );
      final visionRunId = jsonDecode(vision.$2)['runId'] as String;
      var visionBody = '';
      for (var attempt = 0; attempt < 40; attempt++) {
        final result = await fixture.fetchSigned(
          port,
          '/v1/runs/$visionRunId/result',
          'session-A',
        );
        visionBody = result.$2;
        if (result.$1 == 200 && visionBody.contains('"status":"completed"')) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(visionBody, contains('"status":"completed"'));
      expect(visionBody, isNot(contains(capabilityKey)));

      holdChats = true;
      final client = HttpClient();
      final sseRequest = await client.getUrl(
        Uri.parse(
          'http://127.0.0.1:$port/v1/threads/remote-thread/events?afterSequence=0',
        ),
      );
      await fixture.sign(
        sseRequest,
        '/v1/threads/remote-thread/events?afterSequence=0',
        'session-A',
      );
      final sse = await sseRequest.close();
      expect(sse.statusCode, 200);
      final continued = fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        _remoteTurn('turn-2', 5),
      );
      await chatHeld.future.timeout(const Duration(seconds: 5));
      final continuedReceipt = await continued.timeout(
        const Duration(seconds: 2),
      );
      expect(continuedReceipt.$1, 202, reason: continuedReceipt.$2);
      final continuedRunId = jsonDecode(continuedReceipt.$2)['runId'] as String;
      final steer = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-A',
        {
          ..._remoteTurn('steer-continued-run', 6),
          'input': 'Change direction while this run is waiting.',
          'queueMode': 'steer',
        },
      );
      expect(steer.$1, 202, reason: steer.$2);
      final steerReceipt = jsonDecode(steer.$2) as Map<String, dynamic>;
      expect(steerReceipt['status'], 'accepted');
      expect(steerReceipt['runId'], continuedRunId);
      await fixture.registerAccount('B', generation: 2);
      await sse.drain<void>().timeout(const Duration(seconds: 2));
      expect(fixture.access.runGeneration(continuedRunId), 1);
      expect(fixture.access.isCurrentGeneration(1), isFalse);
      releaseChat.complete();
      final failed = await fixture.fetchSigned(
        port,
        '/v1/runs/$continuedRunId/result',
        'session-A',
      );
      expect(failed.$1, anyOf(401, 403, 404));
      await fixture.registerSession('session-B', 'B', generation: 2);
      final replayAsB = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-B',
        turn,
      );
      expect(replayAsB.$1, 202, reason: replayAsB.$2);
      expect(jsonDecode(replayAsB.$2)['runId'], runId);
      final changedReplay = await fixture.postSigned(
        port,
        '/v1/threads/remote-thread/commands',
        'session-B',
        {...turn, 'input': 'different command'},
      );
      expect(changedReplay.$1, 409);
      expect(changedReplay.$2, contains('command_id_conflict'));
      var lateBody = '';
      for (var attempt = 0; attempt < 20; attempt++) {
        final late = await fixture.fetchSigned(
          port,
          '/v1/runs/$continuedRunId/result',
          'session-B',
        );
        lateBody = late.$2;
        if (late.$1 == 200 && lateBody.contains('"status":')) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(lateBody, isNot(contains('"status":"completed"')));
      expect(lateBody, isNot(contains(capabilityKey)));
      expect(localModel.calls, 0);
      final ledger = await File(fixture.env['HARNESS_REMOTE_LEDGER_PATH']!)
          .readAsString();
      expect(ledger, isNot(contains(capabilityKey)));
      expect(ledger, isNot(contains(browserSecret)));
      expect(ledger, contains(runId));
      client.close(force: true);
    } finally {
      if (!releaseChat.isCompleted) releaseChat.complete();
      await engine?.dispose();
      await edge?.close(force: true);
      await blocked?.close(force: true);
      capabilities?.close();
      await provider?.close(force: true);
      await fixture.close();
    }
  });

  test('restart leaves a pending run binding blocked', () async {
    final fixture = await _Fixture.create();
    try {
      await fixture.registerAccount('A', generation: 1);
      await fixture.registerSession('session-A', 'A', generation: 1);
      final a = await fixture.identity();
      await expectLater(
        fixture.access.write(
          identity: a,
          threadId: 'remote-thread',
          bindRunId: 'run-pending',
          payload: {
            'kind': 'write',
            'version': 3,
            'type': 'submit_turn',
            'commandId': 'pending',
            'expectedRevision': 0,
            'input': 'hold',
          },
          submit: () async => throw StateError('crash before receipt'),
        ),
        throwsStateError,
      );
      await fixture.access.close();
      fixture.access = (await RemoteHarnessAccess.fromEnvironment(
        fixture.env,
      ))!;
      expect(fixture.access.runGeneration('run-pending'), 1);
      expect(await fixture.access.reconcilePending((_) async => null), 0);
      await fixture.access.start();
      await fixture.registerAccount('A', generation: 1);
      await fixture.registerSession('session-A', 'A', generation: 1);
      final restored = await fixture.identity();
      await expectLater(
        fixture.access.write(
          identity: restored,
          threadId: 'remote-thread',
          payload: {
            'kind': 'write',
            'version': 3,
            'type': 'stop_turn',
            'commandId': 'later',
            'expectedRevision': 0,
            'targetTurnId': 'turn',
          },
          submit: () async => {'status': 'accepted'},
        ),
        throwsA(
          isA<RemoteAccessException>().having(
            (error) => error.code,
            'code',
            'thread_outcome_unknown',
          ),
        ),
      );
    } finally {
      await fixture.close();
    }
  });
}

Map<String, Object?> _remoteTurn(String commandId, int revision) => {
  'kind': 'write',
  'version': 3,
  'type': 'submit_turn',
  'commandId': commandId,
  'expectedRevision': revision,
  'input': 'hello',
  'modelId': 'model-A',
  'toolIds': <String>[],
};

Future<(int, String)> _getRaw(int port, String path) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:$port$path'),
    );
    final response = await request.close();
    final bytes = await response.fold<List<int>>(
      <int>[],
      (buffer, chunk) => buffer..addAll(chunk),
    );
    return (response.statusCode, utf8.decode(bytes));
  } finally {
    client.close(force: true);
  }
}

Future<(int, String)> _postRaw(
  int port,
  String path,
  Map<String, Object?> body, {
  Map<String, String> headers = const {},
}) async {
  final client = HttpClient();
  try {
    final request = await client.postUrl(
      Uri.parse('http://127.0.0.1:$port$path'),
    );
    request.headers.contentType = ContentType.json;
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    request.write(jsonEncode(body));
    final response = await request.close();
    final bytes = await response.fold<List<int>>(
      <int>[],
      (buffer, chunk) => buffer..addAll(chunk),
    );
    return (response.statusCode, utf8.decode(bytes));
  } finally {
    client.close(force: true);
  }
}

Future<String> _collectSse(
  _Fixture fixture,
  int port,
  String path,
  String sessionId,
  String marker,
) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:$port$path'),
    );
    await fixture.sign(request, path, sessionId);
    final response = await request.close();
    expect(response.statusCode, 200);
    final buffer = StringBuffer();
    try {
      await for (final chunk in response.timeout(const Duration(seconds: 8))) {
        buffer.write(utf8.decode(chunk));
        if (buffer.toString().contains(marker)) break;
      }
    } on TimeoutException {
      throw TimeoutException(buffer.toString(), const Duration(seconds: 8));
    }
    return buffer.toString();
  } finally {
    client.close(force: true);
  }
}

final class _NoopToolRuntime implements ToolRuntime {
  int calls = 0;

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    calls++;
    return ToolReturn(id: functionCall.id, result: const {});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {}
}

final class _DelayedModelExecutor
    implements ModelExecutor, CancellableModelExecutor {
  final _completion = Completer<ModelResponse>();
  bool cancelled = false;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) => _completion.future;

  @override
  Future<void> cancel(ModelRequest request) async {
    cancelled = true;
  }

  void completeLate() => _completion.complete(ModelResponse());
}

final class _CountingModelExecutor implements ModelExecutor {
  int calls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    return ModelResponse();
  }
}

final class _DelayedToolRouter
    implements ToolRouter, ContextualToolRouter, CancellableToolRouter {
  final _completion = Completer<ToolReturn>();
  bool cancelled = false;
  int executions = 0;

  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall functionCall) {
    executions++;
    return _completion.future;
  }

  @override
  Future<ToolReturn> executeWithContext(
    ToolRoute route,
    FunctionCall functionCall, {
    required ToolExecutionContext context,
  }) {
    executions++;
    return _completion.future;
  }

  @override
  Future<void> cancel(ToolRoute route, FunctionCall functionCall) async {
    cancelled = true;
  }

  void completeLate() =>
      _completion.complete(ToolReturn(id: 'call-1', result: {}));
}

final class _SharedThreadEngine implements HarnessEngine, HarnessThreadReader {
  final _events = StreamController<HarnessEvent>.broadcast();
  bool closed = false;
  int submitCount = 0;
  HarnessCommand? lastCommand;

  Future<void> close() async {
    closed = true;
    await _events.close();
  }

  @override
  Future<HarnessRunHandle> start(HarnessRequest request) async =>
      throw UnimplementedError();

  @override
  Future<CommandReceipt> submit(HarnessCommand command) async {
    submitCount++;
    lastCommand = command;
    return CommandReceipt(
      commandId: command.commandId,
      status: CommandStatus.accepted,
      threadId: command.threadId,
    );
  }

  @override
  Stream<HarnessEvent> subscribe(String threadId, {int afterSequence = 0}) =>
      _events.stream;

  @override
  Future<List<HarnessThreadSnapshot>> listThreads() async => [
    HarnessThreadSnapshot(
      threadId: 'shared-thread',
      updatedAt: DateTime.utc(2026, 9, 18),
    ),
  ];

  @override
  Future<HarnessThreadSnapshot?> readThread(String threadId) async =>
      threadId == 'shared-thread'
      ? HarnessThreadSnapshot(
          threadId: threadId,
          updatedAt: DateTime.utc(2026, 9, 18),
        )
      : null;
}

final class _Fixture {
  final Directory directory;
  final KeyPair keyPair;
  final Map<String, String> env;
  RemoteHarnessAccess access;
  HttpServer? server;

  _Fixture(this.directory, this.keyPair, this.env, this.access);

  static Future<_Fixture> create() async {
    final directory = await Directory.systemTemp.createTemp(
      'remote-harness-test-',
    );
    final keyPair = await Ed25519().newKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    final keyFile = File('${directory.path}/keys.json');
    final ipcKeyFile = File('${directory.path}/ipc-key.hex');
    await ipcKeyFile.writeAsString(List.filled(32, '01').join());
    await Process.run('chmod', ['600', ipcKeyFile.path]);
    await keyFile.writeAsString(
      jsonEncode({
        'version': 1,
        'keys': [
          {
            'keyId': 'test-key',
            'publicKey': base64UrlEncode(publicKey.bytes).replaceAll('=', ''),
          },
        ],
      }),
    );
    final env = <String, String>{
      'HARNESS_REMOTE_SOCKET': '${directory.path}/private/control.sock',
      'HARNESS_REMOTE_LEDGER_PATH': '${directory.path}/private/ledger.json',
      'HARNESS_REMOTE_SIGNING_KEYS_FILE': keyFile.path,
      'HARNESS_REMOTE_IPC_KEY_FILE': ipcKeyFile.path,
    };
    final access = (await RemoteHarnessAccess.fromEnvironment(env))!;
    await access.start();
    final fixture = _Fixture(directory, keyPair, env, access);
    fixture.server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fixture.server!.listen((request) async {
      try {
        await fixture.access.verify(request);
        request.response.statusCode = HttpStatus.ok;
      } on RemoteAccessException catch (error) {
        request.response.statusCode = error.status;
      }
      await request.response.close();
    });
    return fixture;
  }

  Future<void> registerAccount(String userId, {required int generation}) =>
      _register({
        'kind': 'account',
        'version': 3,
        'deviceId': 'device-1',
        'generation': generation,
        'remoteEnabled': true,
        'owner': {'issuer': 'https://issuer.example', 'userId': userId},
      });

  Future<void> registerSession(
    String sessionId,
    String userId, {
    required int generation,
  }) => _register({
    'kind': 'session',
    'version': 3,
    'sessionId': sessionId,
    'deviceId': 'device-1',
    'generation': generation,
    'owner': {'issuer': 'https://issuer.example', 'userId': userId},
    'expiresAt': DateTime.now()
        .toUtc()
        .add(const Duration(seconds: 60))
        .toIso8601String(),
  });

  Future<void> registerDelete(String sessionId) =>
      _register({'kind': 'delete', 'version': 3, 'sessionId': sessionId});

  Future<void> _register(Map<String, Object?> message) async {
    expect(await registerRaw(message), isTrue);
  }

  Future<bool> registerRaw(Map<String, Object?> message, {String? auth}) async {
    final socket = await Socket.connect(
      InternetAddress(
        env['HARNESS_REMOTE_SOCKET']!,
        type: InternetAddressType.unix,
      ),
      0,
    );
    try {
      socket.write(
        '${jsonEncode({...message, 'auth': auth ?? List.filled(32, '01').join()})}\n',
      );
      final line = await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      return (jsonDecode(line) as Map)['ok'] == true;
    } finally {
      await socket.close();
    }
  }

  Future<bool> registerWithWrongKey() => registerRaw({
    'kind': 'account',
    'version': 3,
  }, auth: List.filled(32, '02').join());

  Future<RemoteIdentity> identity({String sessionId = 'session-A'}) async {
    final completer = Completer<RemoteIdentity>();
    final temporary = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    temporary.listen((request) async {
      try {
        completer.complete(await access.verify(request));
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
      await request.response.close();
    });
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${temporary.port}/identity'),
      );
      await _sign(request, '/identity', sessionId, 'test-key', false);
      await (await request.close()).drain<void>();
      return await completer.future;
    } finally {
      client.close(force: true);
      await temporary.close(force: true);
    }
  }

  Future<int> request({
    String path = '/v1/threads',
    String? signedPath,
    bool sign = true,
    String sessionId = 'session-A',
    String keyId = 'test-key',
    bool tamperSignature = false,
  }) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server!.port}$path'),
      );
      if (sign) {
        await _sign(
          request,
          signedPath ?? path,
          sessionId,
          keyId,
          tamperSignature,
        );
      }
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    } finally {
      client.close(force: true);
    }
  }

  Future<(int, String)> fetchSigned(
    int port,
    String path,
    String sessionId,
  ) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port$path'),
      );
      await _sign(request, path, sessionId, 'test-key', false);
      final response = await request.close();
      final bytes = await response.fold<List<int>>(
        <int>[],
        (buffer, chunk) => buffer..addAll(chunk),
      );
      return (response.statusCode, utf8.decode(bytes));
    } finally {
      client.close(force: true);
    }
  }

  Future<(int, String)> postSigned(
    int port,
    String path,
    String sessionId,
    Map<String, Object?> body,
  ) async {
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port$path'),
      );
      request.headers.contentType = ContentType.json;
      await _sign(request, path, sessionId, 'test-key', false);
      request.write(jsonEncode(body));
      final response = await request.close();
      final bytes = await response.fold<List<int>>(
        <int>[],
        (buffer, chunk) => buffer..addAll(chunk),
      );
      return (response.statusCode, utf8.decode(bytes));
    } finally {
      client.close(force: true);
    }
  }

  Future<(int, String)> fetchLocal(int port, String path) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port$path'),
      );
      request.headers.set('authorization', 'Bearer local-secret');
      final response = await request.close();
      final bytes = await response.fold<List<int>>(
        <int>[],
        (buffer, chunk) => buffer..addAll(chunk),
      );
      return (response.statusCode, utf8.decode(bytes));
    } finally {
      client.close(force: true);
    }
  }

  Future<(int, String)> postLocal(
    int port,
    String path,
    Map<String, Object?> body,
  ) async {
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port$path'),
      );
      request.headers.contentType = ContentType.json;
      request.headers.set('authorization', 'Bearer local-secret');
      request.write(jsonEncode(body));
      final response = await request.close();
      final bytes = await response.fold<List<int>>(
        <int>[],
        (buffer, chunk) => buffer..addAll(chunk),
      );
      return (response.statusCode, utf8.decode(bytes));
    } finally {
      client.close(force: true);
    }
  }

  Future<void> sign(HttpClientRequest request, String path, String sessionId) =>
      _sign(request, path, sessionId, 'test-key', false);

  Future<void> _sign(
    HttpClientRequest request,
    String path,
    String sessionId,
    String keyId,
    bool tamper,
  ) async {
    final issuedAt = (DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000)
        .toString();
    final message =
        'v3\nharness\n$keyId\n${request.method}\n$path\n$sessionId\n$issuedAt\n';
    final signature = await Ed25519().sign(
      utf8.encode(message),
      keyPair: keyPair,
    );
    request.headers.set('X-Harness-Key-Id', keyId);
    request.headers.set('X-Harness-Session-Id', sessionId);
    request.headers.set('X-Harness-Issued-At', issuedAt);
    request.headers.set(
      'X-Harness-Signature',
      tamper ? 'wrong' : base64UrlEncode(signature.bytes).replaceAll('=', ''),
    );
  }

  Future<void> close() async {
    await server?.close(force: true);
    await access.close();
    await directory.delete(recursive: true);
  }
}

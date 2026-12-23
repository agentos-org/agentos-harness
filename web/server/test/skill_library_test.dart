import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness_web_host/cloud_harness_host.dart';
import 'package:agentos_harness_web_host/cloud_harness_router.dart';
import 'package:crypto/crypto.dart';
import 'package:agentos_harness_web_host/skill_library.dart';
import 'package:agentos_harness_web_host/sqlite_harness_store.dart';
import 'package:agentos_harness_web_host/harness_runtime.dart';
import 'package:agentos_harness_web_host/harness_backend.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

Future<Directory> fixture() async {
  final dir = await Directory.systemTemp.createTemp('harness-skills-');
  for (final name in ['base', 'specialist']) {
    final skill = Directory('${dir.path}/skills/$name');
    await skill.create(recursive: true);
    await File('${skill.path}/SKILL.md').writeAsString('''---
name: $name
description: ${name == 'base' ? 'Research reports' : 'Additional expertise'}
---
Follow $name instructions.
''');
  }
  await Directory('${dir.path}/skills/specialist/references').create();
  await File(
    '${dir.path}/skills/specialist/references/guide.md',
  ).writeAsString('RESOURCE EVIDENCE');
  return dir;
}

void main() {
  test(
    'cloud preferences are account-scoped and applied by every engine',
    () async {
      final dir = await Directory.systemTemp.createTemp('cloud-preferences-');
      addTearDown(() => dir.delete(recursive: true));
      final databasePath = '${dir.path}/harness.sqlite';
      final routePath = '${dir.path}/routes.sqlite';
      const serviceToken = 'cloud-preferences-test-service-token';
      final library = await LocalSkillLibrary.open(
        '${dir.path}/skills.json',
        bundledOnly: true,
      );
      final runtime = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => runtime.close(force: true));
      runtime.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join());
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(body));
        await request.response.close();
      });

      Future<int> start(
        String engine, [
        Map<String, String> workers = const {},
      ]) async {
        final store = await SqliteHarnessStore.open(databasePath);
        addTearDown(store.close);
        final host = CloudHarnessHost.fromEnvironment({
          'HARNESS_CLOUD_PORT': '0',
          'HARNESS_CLOUD_SERVICE_TOKEN': serviceToken,
          'HARNESS_CLOUD_AGENTOS_SERVER_URL': 'http://127.0.0.1',
          ...workers,
        }, engine)!;
        host.attachStorage(
          routePath,
          () => throw StateError('Runtime commands are captured by the test'),
          store,
          library,
        );
        addTearDown(host.close);
        return host.start(runtime.port, 'runtime-token');
      }

      final codex = await start('codex');
      final deepseek = await start('deepseek');
      final gateway = await start('agentos', {
        'HARNESS_CLOUD_CODEX_URL': 'http://127.0.0.1:$codex',
        'HARNESS_CLOUD_DEEPSEEK_URL': 'http://127.0.0.1:$deepseek',
      });
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      const skillId = 'harness.research';
      const skillPath = '/v1/preferences/skills';
      const appearancePath = '/v1/preferences/appearance';
      const runtimePath = '/v1/preferences/runtime';

      Future<({int status, Map<String, dynamic> body})> send(
        String endpoint, {
        Map<String, Object?>? body,
        String method = 'GET',
        String app = 'web-a',
        String? user = 'alice',
        int? port,
        String tokenNonce = 'initial',
      }) async {
        final request = await client.openUrl(
          method,
          Uri.parse('http://127.0.0.1:${port ?? gateway}$endpoint'),
        );
        final tokenPayload = base64Url.encode(
          utf8.encode(
            jsonEncode({
              'exp':
                  DateTime.now()
                      .add(const Duration(hours: 1))
                      .millisecondsSinceEpoch ~/
                  1000,
              'nonce': tokenNonce,
            }),
          ),
        );
        request.headers.set('Authorization', 'Bearer $serviceToken');
        request.headers.set('x-agentos-app-id', app);
        if (user != null) request.headers.set('x-agentos-user-id', user);
        request.headers.set('x-agentos-user-token', 'test.$tokenPayload.test');
        if (body != null) request.write(jsonEncode(body));
        final response = await request.close();
        return (
          status: response.statusCode,
          body:
              jsonDecode(await utf8.decoder.bind(response).join())
                  as Map<String, dynamic>,
        );
      }

      expect(
        (await send(skillPath, user: null)).status,
        HttpStatus.unauthorized,
      );
      expect(
        (await send(
          skillPath,
          method: 'PATCH',
          body: {
            'roots': ['/tmp'],
          },
        )).status,
        HttpStatus.badRequest,
      );
      expect(
        (await send(
          appearancePath,
          method: 'PATCH',
          body: {'theme': 'unknown'},
        )).status,
        HttpStatus.badRequest,
      );

      final results = await Future.wait([
        send(
          skillPath,
          method: 'PATCH',
          body: {
            'automatic': false,
            'disabledSkillIds': [skillId],
          },
        ),
        send(appearancePath, method: 'PATCH', body: {'language': 'en'}),
        send(appearancePath, method: 'PATCH', body: {'theme': 'dark'}),
      ]);
      expect(
        results.map((result) => result.status),
        everyElement(HttpStatus.ok),
      );
      expect(
        results.first.body['skills'],
        contains(containsPair('enabled', false)),
      );
      expect(
        (await send('/v1/skills')).body['skills'],
        isNot(contains(containsPair('skillId', skillId))),
      );
      expect(
        (await send('/v1/skills', user: 'bob')).body['skills'],
        contains(containsPair('skillId', skillId)),
      );
      expect((await send(skillPath, app: 'web-b')).body['automatic'], true);
      expect((await send(appearancePath, user: 'bob')).body, {
        'language': 'system',
        'theme': 'system',
      });

      expect(
        (await send(
          runtimePath,
          method: 'PATCH',
          body: {'approvalMode': 'fullAccess'},
        )).status,
        HttpStatus.badRequest,
      );
      expect(
        (await send(
          runtimePath,
          method: 'PATCH',
          body: {
            'approvalMode': 'ask',
            'decisionModelId': 'decisions',
            'systemOneToolSelectionEnabled': false,
          },
        )).status,
        HttpStatus.ok,
      );
      expect(
        (await send(runtimePath, app: 'web-b')).body['decisionModelId'],
        '',
      );
      expect(
        (await send(runtimePath, user: 'bob')).body['approvalMode'],
        'onRisk',
      );

      final restarted = await start('agentos');
      expect((await send(runtimePath, port: restarted)).body, {
        'approvalMode': 'ask',
        'decisionModelId': 'decisions',
        'systemOneToolSelectionEnabled': false,
        'visionMode': 'auto',
        'visionModelId': '',
      });
      expect(
        (await send(
          appearancePath,
          port: restarted,
          tokenNonce: 'refreshed',
        )).body,
        {'language': 'en', 'theme': 'dark'},
      );

      for (final engine in ['agentos', 'codex', 'deepseek']) {
        for (final user in ['alice', 'bob']) {
          final response = await send(
            '/v1/threads/chat-$engine/commands',
            method: 'POST',
            user: user,
            tokenNonce: 'refreshed',
            body: {
              'type': 'submit_turn',
              'harnessEngine': engine,
              'llmConfigOverride': {'model': 'model-id'},
              'toolPolicy': {'approvalMode': 'fullAccess'},
              'decisionModelConfigOverride': {'modelId': 'client-model'},
              'skillSelection': {
                'autoSelect': true,
                'required': [
                  {'skillId': skillId},
                ],
              },
            },
          );
          expect(response.status, HttpStatus.ok, reason: '$engine $user');
          expect(
            (response.body['toolPolicy'] as Map)['approvalMode'],
            user == 'alice' ? 'ask' : 'onRisk',
          );
          expect(
            response.body['decisionModelConfigOverride'],
            user == 'alice' && engine == 'agentos'
                ? {'modelId': 'decisions', 'toolSelectionEnabled': false}
                : null,
          );
          final selection = response.body['skillSelection'] as Map;
          expect(selection['autoSelect'], user == 'bob');
          expect(
            selection['excludedSkillIds'],
            user == 'alice' ? [skillId] : [],
          );
          expect(selection['required'], user == 'alice' ? isEmpty : isNotEmpty);
        }
      }

      await send(skillPath, method: 'PATCH', body: {'disabledSkillIds': []});
      expect((await send(skillPath)).body['automatic'], false);
      expect(
        (await send('/v1/skills')).body['skills'],
        contains(containsPair('skillId', skillId)),
      );
    },
  );

  test(
    'import persists, disabled skills stay hidden, failed import is atomic',
    () async {
      final dir = await fixture();
      addTearDown(() => dir.delete(recursive: true));
      final location = '${dir.path}/settings.json';
      var library = await LocalSkillLibrary.open(
        location,
        includeBundledSkills: false,
      );
      expect((await library.snapshot()).skills, isEmpty);
      await library.replace({
        'roots': ['${dir.path}/skills'],
        'disabledSkillIds': ['base'],
        'automatic': false,
      });
      library = await LocalSkillLibrary.open(
        location,
        includeBundledSkills: false,
      );
      expect((await library.snapshot()).skills.single.skillId, 'specialist');
      expect((await library.settings())['automatic'], false);
      await expectLater(
        library.replace({
          'roots': ['/does/not/exist'],
        }),
        throwsArgumentError,
      );
      expect((await library.snapshot()).skills.single.skillId, 'specialist');
      final definition = (await library.snapshot()).skills.single;
      expect(definition.resources.single.resourceId, 'references/guide.md');
    },
  );

  test('missing directories do not prevent host startup', () async {
    final dir = await fixture();
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/settings.json');
    await file.writeAsString(
      jsonEncode({
        'roots': ['${dir.path}/missing'],
        'automatic': true,
      }),
    );
    final library = await LocalSkillLibrary.open(
      file.path,
      includeBundledSkills: false,
    );
    expect((await library.snapshot()).skills, isEmpty);
    expect((await library.settings())['unavailableRoots'], [
      '${dir.path}/missing',
    ]);
  });

  test('cloud ToolKit calls use the run token across concurrent engines', () async {
    final dir = await Directory.systemTemp.createTemp('cloud-toolkit-');
    addTearDown(() => dir.delete(recursive: true));
    const serviceToken = 'cloud-toolkit-testing-service-token';
    const toolId = 'lookup';
    final invoked = <(String, String)>[];
    final visionRequests = <(String, String)>[];
    final oldCallStarted = Completer<void>();
    final releaseOldCall = Completer<void>();
    final toolkit = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      if (!releaseOldCall.isCompleted) releaseOldCall.complete();
      await toolkit.close(force: true);
    });
    toolkit.listen((request) async {
      final path = request.uri.path;
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      expect(auth, startsWith('Bearer test.'));
      final encoded = auth!.split('.')[1];
      final token =
          jsonDecode(
                utf8.decode(base64Url.decode(base64Url.normalize(encoded))),
              )
              as Map;
      final identity = token['sub'] as String;
      invoked.add((identity, path));
      request.response.headers.contentType = ContentType.json;
      if (path == '/agentos-server/modelkit/decision/v1/systemone') {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body['model'], 'decision-model');
        request.response.statusCode = HttpStatus.notFound;
        request.response.write(
          jsonEncode({'message': 'Decision route unavailable'}),
        );
      } else if (path.endsWith('/list')) {
        expect(request.uri.queryParameters['all'], '1');
        request.response.write(
          jsonEncode([
            {'id': toolId},
          ]),
        );
      } else if (path.endsWith('/load')) {
        request.response.write(
          jsonEncode({
            'info': {'title': 'Lookup', 'version': '1'},
            'functions': [
              {
                'name': 'lookup',
                'description': 'Look up information',
                'parameters': [],
                'return': {
                  'name': 'output',
                  'schema': {'type': 'object'},
                },
              },
              {
                'name': 'lookup_stream',
                'description': 'Look up information with progress',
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
        );
      } else {
        final call = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(
          path,
          '/agentos-server/toolkit/lookup/${call['name'] == 'lookup_stream' ? 'streamCall' : 'call'}',
        );
        if (identity == 'alice-old') {
          oldCallStarted.complete();
          await releaseOldCall.future;
        }
        final result = jsonEncode({
          'id': call['id'],
          'result': {
            'identity': identity,
            if (identity.endsWith('-vision'))
              'images': [
                {
                  'mime_type': 'image/png',
                  'data_base64':
                      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a1XcAAAAASUVORK5CYII=',
                },
              ],
          },
        });
        if (path.endsWith('/streamCall')) {
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          request.response.write(
            'event: start\ndata: {"sessionId":"test"}\n\n'
            'event: data\ndata: $result\n\n'
            'event: done\ndata: {"DONE":"lookup_stream"}\n\n',
          );
        } else {
          request.response.write(result);
        }
      }
      await request.response.close();
    });

    final engines = <String, InMemoryHarnessEngine>{};
    final pendingModels = <String, Completer<void>>{};
    final workers = <String, String>{};
    Future<int> start(String name) async {
      final storage = await JsonlHarnessStorage.open(
        '${dir.path}/harness.sqlite',
      );
      addTearDown(storage.close);
      final library = await LocalSkillLibrary.open(
        '${dir.path}/skills.json',
        bundledOnly: true,
      );
      final host = CloudHarnessHost.fromEnvironment({
        'HARNESS_CLOUD_PORT': '0',
        'HARNESS_CLOUD_SERVICE_TOKEN': serviceToken,
        'HARNESS_CLOUD_AGENTOS_SERVER_URL':
            'http://127.0.0.1:${toolkit.port}/agentos-server/',
        if (name == 'agentos') ...workers,
      }, name)!;
      final decision = name == 'agentos' ? host.createDecisionClient() : null;
      final model = _SkillModel(
        completeWith: (request) async {
          await pendingModels[request.threadId]?.future;
          return _completeCloudToolModel(
            request,
            router: () => engines[name]!.toolExecutionCoordinator,
            nativeCallback: name != 'agentos',
            decision: decision,
            visionRequests: visionRequests,
          );
        },
      );
      final engine = await InMemoryHarnessEngine.restoreFrom(
        persistence: storage.persistence,
        threadCatalog: storage.journal,
        modelExecutor: host
            .protect(HarnessBackend(id: name, modelExecutor: model))
            .modelExecutor,
        toolCatalog: host.toolCatalog,
        toolRouter: host.toolRouter,
        ownsSharedThread: host.ownsThread,
      );
      engines[name] = engine;
      host.attachStorage(
        '${dir.path}/routes.sqlite',
        () => engine,
        storage.control,
        library,
      );
      final server = HarnessHttpServer(
        engine: engine,
        host: '127.0.0.1',
        port: 0,
        bearerToken: 'runtime-token',
      );
      addTearDown(() async {
        await host.close();
        await server.close(force: true);
        await engine.dispose();
      });
      await server.start();
      return host.start(server.boundPort!, 'runtime-token');
    }

    for (final name in ['codex', 'deepseek']) {
      final port = await start(name);
      workers['HARNESS_CLOUD_${name.toUpperCase()}_URL'] =
          'http://127.0.0.1:$port';
    }
    final gateway = await start('agentos');
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    Future<Map<String, dynamic>> send(
      String path,
      String user,
      String identity,
      String method,
      Map<String, Object?> data,
    ) async {
      final request = await client.openUrl(
        method,
        Uri.parse('http://127.0.0.1:$gateway$path'),
      );
      final token = base64Url.encode(
        utf8.encode(
          jsonEncode({
            'exp':
                DateTime.now()
                    .add(const Duration(hours: 1))
                    .millisecondsSinceEpoch ~/
                1000,
            'sub': identity,
          }),
        ),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $serviceToken')
        ..set('x-agentos-app-id', 'agentos-web')
        ..set('x-agentos-user-id', user)
        ..set('x-agentos-user-token', 'test.$token.test')
        ..contentType = ContentType.json;
      if (method != 'GET') request.write(jsonEncode(data));
      final response = await request.close();
      final body = await utf8.decoder.bind(response).join();
      expect(response.statusCode, inInclusiveRange(200, 299), reason: body);
      return jsonDecode(body) as Map<String, dynamic>;
    }

    Future<HarnessResult> run(
      String name,
      String user,
      String identity,
      String input,
    ) async {
      final actor =
          'cloud.${sha256.convert(utf8.encode(jsonEncode(['agentos-web', user])))}';
      final threadId =
          CloudHarnessRouter.scopePrefix(actor) +
          CloudHarnessRouter.encode('chat-$identity');
      final releaseModel = pendingModels[threadId] = Completer<void>();
      final receipt = await send(
        '/v1/threads/chat-$identity/commands',
        user,
        identity,
        'POST',
        {
          'kind': 'write',
          'version': 3,
          'type': 'submit_turn',
          'commandId': 'command-$identity',
          'expectedRevision': 0,
          'input': input,
          'harnessEngine': name,
          'llmConfigOverride': {
            'model': 'mock-model',
            'supportsToolCall': true,
            if (identity.endsWith('-vision'))
              'providerOptions': {
                'visionAssistance': {
                  'allowLocalPaths': true,
                  'models': [
                    {'id': 'alice-reader', 'maxOutputTokens': 800},
                    {'id': 'bob-reader', 'maxOutputTokens': 900},
                  ],
                },
              },
          },
          'toolPolicy': ToolPolicy(
            approvalMode: ToolApprovalMode.fullAccess,
          ).toJson(),
          'skillSelection': {'autoSelect': false},
        },
      );
      final engine = engines[name]!;
      final runId = receipt['runId'] as String;
      try {
        // Other workers see the same checkpoint but must not report a recovery pause.
        final snapshot = await send(
          '/v1/runs/$runId/result',
          user,
          identity,
          'GET',
          {},
        );
        expect(
          snapshot['status'],
          isIn(['created', 'preparing', 'running']),
          reason: name,
        );
      } finally {
        releaseModel.complete();
        pendingModels.remove(threadId);
      }
      if (name == 'agentos') {
        final approval = await engine
            .subscribe(threadId)
            .firstWhere(
              (event) =>
                  event.type == HarnessEventType.approvalRequired &&
                  event.runId == runId,
            )
            .timeout(const Duration(seconds: 5));
        expect(
          approval.payload['approvalMode'],
          identity == 'alice-old' ? 'ask' : 'onRisk',
        );
        expect(
          invoked.where(
            (entry) => entry.$1 == identity && entry.$2.endsWith('/call'),
          ),
          isEmpty,
        );
        await send(
          '/v1/threads/chat-$identity/commands',
          user,
          identity,
          'POST',
          {
            'kind': 'write',
            'version': 3,
            'type': 'resolve_approval',
            'commandId': 'approve-$identity',
            'expectedRevision': 0,
            'targetRunId': runId,
            'callId': approval.callId,
            'approved': true,
          },
        );
      }
      return engine.waitForRun(runId);
    }

    await send('/v1/preferences/runtime', 'alice', 'alice-old', 'PATCH', {
      'approvalMode': 'ask',
    });
    final old = run('agentos', 'alice', 'alice-old', 'lookup information');
    await oldCallStarted.future.timeout(const Duration(seconds: 5));
    final concurrent = await Future.wait([
      run('agentos', 'bob', 'bob-agentos', 'lookup information'),
      run('codex', 'bob', 'bob', 'lookup information'),
      run('deepseek', 'alice', 'alice-new', 'lookup stream information'),
    ]);
    releaseOldCall.complete();
    expect((await old).status, RunStatus.completed);
    expect(
      concurrent.map((result) => result.status),
      everyElement(RunStatus.completed),
    );

    for (final user in ['alice', 'bob']) {
      await send('/v1/preferences/runtime', user, '$user-vision', 'PATCH', {
        'approvalMode': 'onRisk',
        'visionMode': 'model',
        'visionModelId': '$user-reader',
      });
    }
    final inspected = await Future.wait([
      run('agentos', 'alice', 'alice-vision', 'lookup and inspect the image'),
      run('agentos', 'bob', 'bob-vision', 'lookup and inspect the image'),
    ]);
    expect(
      inspected.map((result) => result.status),
      everyElement(RunStatus.completed),
    );
    expect(
      visionRequests,
      unorderedEquals([
        ('alice-vision', 'alice-reader'),
        ('bob-vision', 'bob-reader'),
      ]),
    );

    await send('/v1/preferences/tools', 'alice', 'alice-new', 'PATCH', {
      'disabledToolIds': [toolId],
    });
    final denied = await run(
      'deepseek',
      'alice',
      'alice-disabled',
      'lookup information',
    );
    expect(denied.status, RunStatus.completed);
    expect(
      invoked,
      containsAll([
        ('alice-old', '/agentos-server/modelkit/decision/v1/systemone'),
        ('bob-agentos', '/agentos-server/modelkit/decision/v1/systemone'),
        ('alice-old', '/agentos-server/toolkit/list'),
        ('alice-old', '/agentos-server/toolkit/lookup/load'),
        ('alice-old', '/agentos-server/toolkit/lookup/call'),
        ('bob-agentos', '/agentos-server/toolkit/lookup/call'),
        ('bob', '/agentos-server/toolkit/lookup/call'),
        ('alice-new', '/agentos-server/toolkit/lookup/streamCall'),
      ]),
    );
    expect(
      invoked.where(
        (entry) =>
            entry.$1 == 'alice-disabled' &&
            (entry.$2.endsWith('/call') || entry.$2.endsWith('/streamCall')),
      ),
      isEmpty,
    );
  });

  test(
    'library HTTP writes require app authorization; catalog contains no host paths',
    () async {
      final dir = await fixture();
      final library = await LocalSkillLibrary.open(
        '${dir.path}/settings.json',
        includeBundledSkills: false,
      );
      final empty = CallbackToolProvider([]);
      final engine = InMemoryHarnessEngine(
        modelExecutor: _SkillModel(),
        toolCatalog: empty,
        toolRouter: empty,
      );
      final server = HarnessHttpServer(
        engine: engine,
        host: '127.0.0.1',
        port: 0,
        bearerToken: 'test-token',
        skillCatalogProvider: () async => (await library.snapshot()).skills
            .map(
              (skill) => {
                'skillId': skill.skillId,
                'name': skill.name,
                'description': skill.description,
              },
            )
            .toList(),
        skillSettingsReader: library.settings,
        skillSettingsWriter: library.replace,
        adminApiAuthorizer: (request, _) =>
            request.headers.value('x-agentos-app-bundle-id') == 'official',
      );
      final client = HttpClient();
      try {
        await server.start();
        Future<(int, String)> request(
          String route, {
          bool admin = false,
          Map<String, Object?>? body,
        }) async {
          final request = await client.openUrl(
            body == null ? 'GET' : 'PUT',
            Uri.parse('http://127.0.0.1:${server.boundPort}$route'),
          );
          request.headers.set('authorization', 'Bearer test-token');
          if (admin) request.headers.set('x-agentos-app-bundle-id', 'official');
          if (body != null) {
            request.headers.contentType = ContentType.json;
            request.write(jsonEncode(body));
          }
          final response = await request.close();
          return (
            response.statusCode,
            await utf8.decoder.bind(response).join(),
          );
        }

        expect((await request('/admin/api/harness/skills')).$1, 403);
        expect(
          (await request(
            '/admin/api/harness/skills',
            admin: true,
            body: {
              'roots': ['${dir.path}/skills'],
            },
          )).$1,
          200,
        );
        final catalog = await request('/v1/skills');
        expect(catalog.$1, 200);
        expect(catalog.$2, contains('specialist'));
        expect(catalog.$2, isNot(contains(dir.path)));
      } finally {
        client.close(force: true);
        await server.close();
        await engine.dispose();
        await dir.delete(recursive: true);
      }
    },
  );

  test('dynamic loading preserves the Turn activation limit', () async {
    final dir = await fixture();
    final library = await LocalSkillLibrary.open(
      '${dir.path}/settings.json',
      includeBundledSkills: false,
    );
    await library.replace({
      'roots': ['${dir.path}/skills'],
    });
    final empty = CallbackToolProvider([]);
    final model = _SkillModel(expectDenied: true);
    late InMemoryHarnessEngine engine;
    final tools = library.tools(() => engine);
    engine = InMemoryHarnessEngine(
      persistence: InMemoryHarnessPersistence(),
      skillCoordinator: library,
      modelExecutor: model,
      toolCatalog: CompositeToolCatalog([empty, tools]),
      toolRouter: tools,
    );
    try {
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'limit',
          threadId: 'limit',
          goal: 'research',
          llmConfig: LLMConfig(model: 'test'),
          skillSelection: const SkillSelectionSpec(
            required: [SkillReference(skillId: 'base')],
            maxActiveSkills: 1,
          ),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 5));
      expect(result.status, RunStatus.completed);
      expect(result.skillActivation!.selectedReferences.map((r) => r.skillId), [
        'base',
      ]);
    } finally {
      await engine.dispose();
      await dir.delete(recursive: true);
    }
  });

  test(
    'provider-owned loops cannot execute tools denied by a newly loaded skill',
    () async {
      final dir = await fixture();
      final specialist = File('${dir.path}/skills/specialist/SKILL.md');
      await specialist.writeAsString(
        (await specialist.readAsString()).replaceFirst(
          'name: specialist',
          'name: specialist\ndeniedToolIds: [echo]',
        ),
      );
      final library = await LocalSkillLibrary.open(
        '${dir.path}/settings.json',
        includeBundledSkills: false,
      );
      await library.replace({
        'roots': ['${dir.path}/skills'],
      });
      var calls = 0;
      final echo = CallbackToolProvider([
        CallbackTool(
          definition: ToolDefinition(
            toolId: 'echo',
            functionName: 'echo',
            description: 'echo',
            riskLevel: ToolRiskLevel.safe,
          ),
          handler: (_) {
            calls++;
            return {};
          },
        ),
      ]);
      late InMemoryHarnessEngine engine;
      final tools = library.tools(() => engine);
      engine = InMemoryHarnessEngine(
        modelExecutor: _ProviderScopeModel(
          () => engine.toolExecutionCoordinator,
        ),
        skillCoordinator: library,
        automaticSkillSelection: true,
        toolCatalog: CompositeToolCatalog([echo, tools]),
        toolRouter: CompositeToolRouter(
          routersByToolId: {'harness.skills': tools},
          fallback: echo,
        ),
      );
      try {
        final handle = await engine.start(
          HarnessRequest(
            requestId: 'scope',
            threadId: 'scope',
            goal: 'Research reports',
            llmConfig: LLMConfig(model: 'test'),
            toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
          ),
        );
        expect(
          (await handle.result.timeout(const Duration(seconds: 5))).status,
          RunStatus.completed,
        );
        expect(calls, 0);
      } finally {
        await engine.dispose();
        await dir.delete(recursive: true);
      }
    },
  );

  for (final backend in supportedHarnessEngines) {
    test(
      '$backend runtime shares auto selection, dynamic loading, resources and checkpoint state',
      () async {
        final dir = await fixture();
        final store = await JsonlHarnessStorage.open(
          '${dir.path}/state.sqlite',
        );
        final library = await LocalSkillLibrary.open(
          '${dir.path}/settings.json',
          includeBundledSkills: false,
        );
        await library.replace({
          'roots': ['${dir.path}/skills'],
          'disabledSkillIds': [],
          'automatic': true,
        });
        final empty = CallbackToolProvider([]);
        final model = _SkillModel();
        final runtime = HarnessRuntimeManager(
          storage: store,
          toolCatalog: empty,
          toolRouter: empty,
          skillLibrary: library,
          workerId: 'test',
          backendFactory: (id) async =>
              HarnessBackend(id: id, modelExecutor: model),
        );
        try {
          await runtime.start(backend);
          final handle = await runtime.engine.start(
            HarnessRequest(
              requestId: 'request',
              threadId: 'thread',
              goal: 'Research reports',
              llmConfig: LLMConfig(model: 'test'),
              toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
            ),
          );
          final result = await handle.result.timeout(
            const Duration(seconds: 10),
          );
          expect(
            result.error,
            isNull,
            reason: result.error?.toJson().toString(),
          );
          expect(result.status, RunStatus.completed);
          expect(model.requests.length, 3);
          expect(model.verificationCalls, 0);
          final checkpoint = await store.persistence.loadCheckpoint('thread');
          expect(
            checkpoint!.runs.single.skillActivation!.selectedReferences.map(
              (r) => r.skillId,
            ),
            unorderedEquals(['base', 'specialist']),
          );
          final events = await (store.persistence as RunScopedEventJournal)
              .readRunEvents('thread', handle.runId);
          expect(
            events
                .where((event) => event.type == HarnessEventType.skillActivated)
                .length,
            greaterThanOrEqualTo(2),
          );
        } finally {
          await runtime.close();
          store.close();
          await dir.delete(recursive: true);
        }
      },
    );
  }
}

class _SkillModel implements ModelExecutor {
  final bool expectDenied;
  final Future<ModelResponse> Function(ModelRequest request)? completeWith;
  _SkillModel({this.expectDenied = false, this.completeWith});
  final requests = <ModelRequest>[];
  int verificationCalls = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final response = completeWith;
    if (response != null) return response(request);
    if (request.routingRole == ModelSelectionRole.verifier) {
      verificationCalls++;
      expect(request.tools, isEmpty);
      expect(
        request.messages.map((message) => message.content).join(),
        contains('RESOURCE EVIDENCE'),
      );
      return ModelResponse(
        finishReason: ModelFinishReason.stop,
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: jsonEncode({
            'status': 'pass',
            'checks': [
              {
                'id': 'resource-read',
                'description': 'Specialist resource was read',
                'status': 'pass',
                'evidenceRefs': ['tool:resource'],
              },
            ],
          }),
        ),
      );
    }
    requests.add(request);
    expect(
      request.tools.map((tool) => tool.functionName),
      containsAll([
        'harness_skills_list',
        'harness_skills_load',
        'harness_skills_read_resource',
      ]),
    );
    expect(
      request.messages.map((message) => message.content).join(),
      contains('Follow base instructions.'),
    );
    if (requests.length == 1) {
      expect(
        request.messages.map((m) => m.content).join(),
        isNot(contains('Follow specialist instructions.')),
      );
      return ModelResponse(
        finishReason: ModelFinishReason.toolCall,
        functionCalls: [
          FunctionCall(
            id: 'load',
            name: 'harness_skills_load',
            arguments: {'skillId': 'specialist'},
          ),
        ],
      );
    }
    if (expectDenied) {
      expect(
        request.messages.map((m) => m.content).join(),
        isNot(contains('Follow specialist instructions.')),
      );
      expect(
        request.messages.map((m) => m.content).join(),
        contains('maxActiveSkills'),
      );
      return ModelResponse(
        finishReason: ModelFinishReason.stop,
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'limit respected',
        ),
      );
    }
    expect(
      request.messages.map((m) => m.content).join(),
      contains('Follow specialist instructions.'),
    );
    if (requests.length == 2) {
      return ModelResponse(
        finishReason: ModelFinishReason.toolCall,
        functionCalls: [
          FunctionCall(
            id: 'resource',
            name: 'harness_skills_read_resource',
            arguments: {
              'skillId': 'specialist',
              'resourceId': 'references/guide.md',
            },
          ),
        ],
      );
    }
    expect(
      request.messages.map((m) => m.content).join(),
      contains('RESOURCE EVIDENCE'),
    );
    return ModelResponse(
      finishReason: ModelFinishReason.stop,
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
    );
  }
}

class _ProviderScopeModel implements ModelExecutor {
  final ToolExecutionCoordinator Function() router;
  _ProviderScopeModel(this.router);
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final context = ToolExecutionContext(
      threadId: request.threadId,
      runId: request.runId,
      idempotencyKey: 'load',
      callId: 'load',
      sideEffect: false,
    );
    await router().executeWithContext(
      const ToolRoute(
        toolId: 'harness.skills',
        functionName: 'harness_skills_load',
      ),
      FunctionCall(
        id: 'load',
        name: 'harness_skills_load',
        arguments: {'skillId': 'specialist'},
      ),
      context: context,
    );
    await expectLater(
      router().executeWithContext(
        const ToolRoute(toolId: 'echo', functionName: 'echo'),
        FunctionCall(id: 'echo', name: 'echo', arguments: {}),
        context: context,
      ),
      throwsStateError,
    );
    return ModelResponse(
      finishReason: ModelFinishReason.stop,
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'scope enforced',
      ),
    );
  }
}

Future<ModelResponse> _completeCloudToolModel(
  ModelRequest request, {
  required ToolExecutionCoordinator Function() router,
  required bool nativeCallback,
  required DecisionModel? decision,
  required List<(String, String)> visionRequests,
}) async {
  if (request.routingBindingKey == 'vision') {
    expect(
      request.llmConfig.maxTokens,
      request.llmConfig.model == 'alice-reader' ? 800 : 900,
    );
    expect(
      request.llmConfig.baseUrl,
      endsWith('/agentos-server/modelkit/chat/v1'),
    );
    expect(request.messages.last.contentParts, isNotEmpty);
    final encoded = request.llmConfig.apiKey!.split('.')[1];
    final claims =
        jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(encoded))))
            as Map;
    visionRequests.add((claims['sub'] as String, request.llmConfig.model));
    return ModelResponse(
      finishReason: ModelFinishReason.stop,
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'image inspected',
      ),
    );
  }
  final toolMessages = request.messages.where(
    (message) => message.role == AgentMessageRole.tool,
  );
  if (toolMessages.isNotEmpty) {
    final images = toolMessages.last.metadata['harnessImageResources'];
    if (images is List && images.isNotEmpty) {
      final definition = request.tools.singleWhere(
        (tool) => tool.functionName == 'harness_inspect_image',
      );
      expect(definition.inputSchema['properties'], isNot(contains('path')));
      return ModelResponse(
        finishReason: ModelFinishReason.toolCall,
        functionCalls: [
          FunctionCall(
            id: 'vision',
            name: definition.functionName,
            arguments: {
              'imageId': (images.first as Map)['imageId'],
              'question': 'What is visible?',
            },
          ),
        ],
      );
    }
    return ModelResponse(
      finishReason: ModelFinishReason.stop,
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
    );
  }
  final streaming = request.messages.any(
    (message) => message.content.contains('lookup stream'),
  );
  final tool = request.tools
      .where(
        (tool) =>
            tool.targetFunctionName == (streaming ? 'lookup_stream' : 'lookup'),
      )
      .firstOrNull;
  if (tool == null) {
    return ModelResponse(
      finishReason: ModelFinishReason.stop,
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'no tool',
      ),
    );
  }
  final call = FunctionCall(id: 'call', name: tool.functionName, arguments: {});
  if (!nativeCallback) {
    await expectLater(
      decision!.systemOne(
        state: 'test',
        questions: {
          'choice': SystemOneQuestion.choice(
            instructions: 'Choose an option.',
            criteria: const {'yes': 'Continue', 'no': 'Stop'},
          ),
        },
        model: 'decision-model',
      ),
      throwsA(isA<SystemOneException>()),
    );
    return ModelResponse(
      finishReason: ModelFinishReason.toolCall,
      functionCalls: [call],
    );
  }
  // A native process callback can arrive outside the Dart run's async scope.
  final result = await Zone.root.run(
    () => router().executeReliable(
      ToolRoute(
        toolId: tool.toolId,
        functionName: tool.functionName,
        remoteFunctionName: tool.targetFunctionName,
      ),
      call,
      context: ToolExecutionContext(
        idempotencyKey: 'key-${request.runId}',
        callId: call.id,
        threadId: request.threadId,
        runId: request.runId,
      ),
    ),
  );
  return ModelResponse(
    finishReason: ModelFinishReason.stop,
    message: AgentMessage(
      role: AgentMessageRole.assistant,
      content: jsonEncode(result.result),
    ),
  );
}

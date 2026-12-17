import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

void main() {
  test('OSS is opt-in and rejects partial configuration', () {
    OssHarnessFileStorage? configure(Map<String, String> environment) =>
        OssHarnessFileStorage.fromEnvironment(
          environment: environment,
          directoryPath: '/data',
          toolSettingsPath: '/data/settings.json',
        );
    expect(configure({}), isNull);
    expect(
      () => configure({'HARNESS_OSS_BUCKET': 'private-bucket'}),
      throwsStateError,
    );
  });

  test(
    'OSS appends journals without reading or copying local history',
    () async {
      final directory = await Directory.systemTemp.createTemp('harness-oss-');
      addTearDown(() => directory.delete(recursive: true));
      final settings = '${directory.path}/settings.json';
      final sessions = '${directory.path}/sessions';
      final local = JsonlHarnessPersistence(sessions);
      final checkpoint = HarnessCheckpoint(
        threadId: 'old-chat',
        defaultConfig: LLMConfig(model: 'test'),
        configVersion: 1,
        sequence: 1,
        savedAt: DateTime.utc(2026),
      );
      await local.saveCheckpoint(checkpoint);
      final originalFile = (await Directory(
        sessions,
      ).list().firstWhere((entry) => entry.path.endsWith('.jsonl'))) as File;
      final original = await originalFile.readAsBytes();
      final objects = <String, List<int>>{};
      final appendable = <String>{};
      final operations = <(String, String)>[];
      final client = MockClient((request) async {
        final key = request.url.pathSegments.join('/');
        final query = request.url.queryParameters;
        final body = objects[key];
        operations.add((request.method, key));
        expect(request.url.host, 'private-bucket.oss-cn-hangzhou.aliyuncs.com');
        expect(
          request.headers['authorization'],
          matches(
            r'^OSS4-HMAC-SHA256 Credential=testKey/\d{8}/cn-hangzhou/oss/aliyun_v4_request,Signature=[a-f0-9]{64}$',
          ),
        );
        switch (request.method) {
          case 'HEAD':
            if (body == null) return http.Response('', 404);
            return http.Response(
              '',
              200,
              headers: {
                'content-length': '${body.length}',
                'last-modified': 'Fri, 11 Dec 2026 04:00:00 GMT',
                'etag': '"${base64Encode(body)}"',
                'x-oss-object-type': appendable.contains(key)
                    ? 'Appendable'
                    : 'Normal',
              },
            );
          case 'GET' when query['list-type'] == '2':
            final prefix = query['prefix']!;
            final keys =
                objects.keys
                    .where(
                      (key) =>
                          key.startsWith(prefix) &&
                          !key.substring(prefix.length).contains('/'),
                    )
                    .toList()
                  ..sort();
            final builder = XmlBuilder();
            final pageTwo = query['continuation-token'] == 'next/+=';
            builder.element(
              'ListBucketResult',
              nest: () {
                builder.element(
                  'IsTruncated',
                  nest: !pageTwo && keys.length > 1,
                );
                if (!pageTwo && keys.length > 1) {
                  builder.element('NextContinuationToken', nest: 'next/+=');
                }
                for (final key in pageTwo ? keys.skip(1) : keys.take(1)) {
                  builder.element(
                    'Contents',
                    nest: () {
                      builder.element('Key', nest: key);
                    },
                  );
                }
              },
            );
            return http.Response(builder.buildDocument().toXmlString(), 200);
          case 'GET':
            return body == null
                ? http.Response('', 404)
                : http.Response.bytes(body, 200);
          case 'POST' when query.containsKey('append'):
            if (body != null && !appendable.contains(key) ||
                int.parse(query['position']!) != (body?.length ?? 0)) {
              return http.Response('', 409);
            }
            appendable.add(key);
            objects[key] = [...?body, ...request.bodyBytes];
            return http.Response('', 200);
          case 'PUT':
            final copy = request.headers['x-oss-copy-source'];
            if (copy != null) {
              final source = Uri.decodeComponent(
                copy.substring('/private-bucket/'.length),
              );
              objects[key] = objects[source]!;
              return http.Response('<CopyObjectResult/>', 200);
            }
            appendable.remove(key);
            objects[key] = request.bodyBytes;
            return http.Response('', 200);
          case 'DELETE':
            appendable.remove(key);
            objects.remove(key);
            return http.Response('', 204);
        }
        return http.Response('', 400);
      });
      final oss = OssHarnessFileStorage.fromEnvironment(
        environment: {
          'HARNESS_OSS_ENDPOINT': 'oss-cn-hangzhou.aliyuncs.com',
          'HARNESS_OSS_REGION': 'cn-hangzhou',
          'HARNESS_OSS_BUCKET': 'private-bucket',
          'HARNESS_OSS_ACCESS_KEY_ID': 'testKey',
          'HARNESS_OSS_ACCESS_KEY_SECRET': 'testSecret',
          'HARNESS_OSS_PREFIX': 'harness/test tenant',
        },
        directoryPath: directory.path,
        toolSettingsPath: settings,
        client: client,
      )!;
      addTearDown(oss.close);
      final remote = JsonlHarnessPersistence(sessions, fileStorage: oss);
      expect(await remote.listThreadEntries(), isEmpty);
      expect(await remote.loadCheckpoint('old-chat'), isNull);
      expect(objects, isEmpty);
      await remote.saveCheckpoint(checkpoint);

      final object = objects.keys.singleWhere((key) => key.endsWith('.jsonl'));
      expect(object, startsWith('harness/test tenant/sessions/'));
      expect(objects[object], original);
      expect(objects['$object.index'], isNotNull);

      expect((await remote.loadCheckpoint('old-chat'))?.sequence, 1);
      expect((await remote.listThreadEntries()).single.threadId, 'old-chat');
      expect(objects['$object.index'], isNotNull);
      await remote.renameThread('old-chat', '在 OSS 上');
      expect((await remote.loadTitles())['old-chat'], '在 OSS 上');
      expect(
        operations.where((entry) => entry == ('POST', object)),
        hasLength(2),
      );
      expect(operations, isNot(contains(('PUT', object))));
      expect(await originalFile.readAsBytes(), original);

      await remote.deleteThread('old-chat');
      final reopened = JsonlHarnessPersistence(sessions, fileStorage: oss);
      expect(await reopened.loadCheckpoint('old-chat'), isNull);
      expect(await local.loadCheckpoint('old-chat'), isNotNull);
    },
  );

  test('lists valid indexes without opening the journal lock', () async {
    final directory = await Directory.systemTemp.createTemp('harness-index-');
    addTearDown(() => directory.delete(recursive: true));
    final journal = JsonlHarnessPersistence(directory.path);
    await journal.saveCheckpoint(
      HarnessCheckpoint(
        threadId: 'chat',
        defaultConfig: LLMConfig(model: 'test'),
        configVersion: 1,
        sequence: 1,
        savedAt: DateTime.utc(2026),
      ),
    );
    final file = await directory.list().firstWhere(
      (file) => file.path.endsWith('.jsonl'),
    );
    final index = File('${file.path}.index');
    final lock = File('${file.path}.lock');
    await lock.delete();
    final inaccessibleLock = await Directory(lock.path).create();
    final reopened = JsonlHarnessPersistence(directory.path);
    expect((await reopened.listThreadEntries()).single.threadId, 'chat');

    await inaccessibleLock.delete();
    await journal.renameThread('chat', 'renamed');
    expect((await reopened.listThreadEntries()).single.threadId, 'chat');
    expect(jsonDecode(await index.readAsString())['title'], 'renamed');

    await index.delete();
    expect((await reopened.listThreadEntries()).single.threadId, 'chat');
    expect(await index.exists(), isTrue);
  });

  test(
    'opening chats after restart preserves sidebar previews and recency',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'harness-chat-list-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final journal = JsonlHarnessPersistence(directory.path);
      final config = LLMConfig(model: 'test');
      final start = DateTime.utc(2026);
      final steerAt = start.add(const Duration(hours: 1));
      for (final paused in [true, false]) {
        final id = paused ? 'paused' : 'completed';
        final prompt = '测试 🐧 $id';
        final user = AgentMessage(role: AgentMessageRole.user, content: prompt);
        final runStatus = paused ? RunStatus.paused : RunStatus.completed;
        final createdAt = paused ? start : start.add(const Duration(hours: 2));
        await journal.saveCheckpoint(
          HarnessCheckpoint(
            threadId: id,
            defaultConfig: config,
            configVersion: 1,
            sequence: 1,
            savedAt: start.add(Duration(days: paused ? 4 : 3)),
            transcript: paused ? [] : [user],
            turns: [
              HarnessTurnCheckpoint(
                turnId: id,
                threadId: id,
                input: prompt,
                inputMessage: user,
                status: paused ? TurnStatus.paused : TurnStatus.completed,
                config: config,
                configVersion: 1,
              ),
            ],
            runs: [
              HarnessRunCheckpoint(
                runId: id,
                turnId: id,
                status: runStatus,
                config: config,
                configVersion: 1,
                messages: [
                  if (paused)
                    AgentMessage(
                      role: AgentMessageRole.user,
                      content: '继续',
                      metadata: {
                        'harnessSteer': true,
                        'harnessSteeredAt': steerAt.toIso8601String(),
                      },
                    ),
                ],
                summary: HarnessRunSummary(
                  runId: id,
                  turnId: id,
                  status: runStatus,
                  createdAt: createdAt,
                ),
              ),
            ],
          ),
        );
      }
      await journal.renameThread('completed', '自定义标题 (1)');
      // Simulate valid pre-upgrade indexes whose file fingerprints still match.
      await for (final file in directory.list()) {
        if (file is! File || !file.path.endsWith('.index')) continue;
        final record = jsonDecode(await file.readAsString()) as Map;
        (record['entry'] as Map)
          ..remove('chatActivityAt')
          ..['preview'] = null;
        await file.writeAsString(jsonEncode(record));
      }
      for (var launch = 0; launch < 2; launch++) {
        final store = JsonlHarnessPersistence(directory.path);
        final tools = CallbackToolProvider([]);
        final engine = await InMemoryHarnessEngine.restoreFrom(
          persistence: store,
          threadCatalog: store,
          modelExecutor: _EchoThread(),
          toolCatalog: tools,
          toolRouter: tools,
        );
        try {
          expect(await store.loadTitles(), {'completed': '自定义标题 (1)'});
          final summaries = await engine.listThreadSummaries();
          expect(summaries, hasLength(2));
          for (final row in [...summaries, ...summaries.reversed]) {
            expect(row.messages, isEmpty);
            expect(row.preview, '测试 🐧 ${row.threadId}');
            expect(
              row.chatActivityAt,
              row.threadId == 'paused'
                  ? steerAt
                  : start.add(const Duration(hours: 2)),
            );
            final detail = (await engine.readThread(row.threadId))!;
            expect(detail.messages, isNotEmpty);
            expect(detail.preview, row.preview);
            expect(
              detail.toJson()['chatActivityAt'],
              row.toJson()['chatActivityAt'],
            );
          }
        } finally {
          await engine.dispose();
        }
      }
    },
  );

  test('new chats after lazy restore get independent run receipts', () async {
    final directory = await Directory.systemTemp.createTemp('harness-run-ids-');
    addTearDown(() => directory.delete(recursive: true));
    final tools = CallbackToolProvider([]);
    final receipts = JsonlReceiptStore('${directory.path}/receipts');
    final runIds = <String>{};
    for (final threadId in ['first-chat', 'second-chat']) {
      final journal = JsonlHarnessPersistence('${directory.path}/sessions');
      final engine = await InMemoryHarnessEngine.restoreFrom(
        persistence: journal,
        threadCatalog: journal,
        modelCallReceiptStore: receipts,
        modelExecutor: _EchoThread(),
        toolCatalog: tools,
        toolRouter: tools,
      );
      try {
        final handle = await engine.start(
          HarnessRequest(
            requestId: 'request-$threadId',
            threadId: threadId,
            goal: 'Hello',
            llmConfig: LLMConfig(model: 'test'),
          ),
        );
        expect(runIds.add(handle.runId), isTrue, reason: handle.runId);
        expect((await handle.result).output, threadId);
      } finally {
        await engine.dispose();
      }
    }
    expect(
      (await receipts.listModelReceipts()).map((r) => r.threadId),
      unorderedEquals(['first-chat', 'second-chat']),
    );
  });

  test(
    'JSONL journal implements persistence and recovers a torn tail',
    () async {
      final directory = await Directory.systemTemp.createTemp('harness-jsonl-');
      addTearDown(() => directory.delete(recursive: true));
      final store = JsonlHarnessPersistence(directory.path);
      final report = await HarnessAdapterConformance.persistenceAdapter(store);
      expect(report.passed, isTrue, reason: report.summary);

      final file =
          (await directory
                  .list()
                  .where((entry) => entry.path.endsWith('.jsonl'))
                  .single)
              as File;
      await file.writeAsString('{"type":"commit"', mode: FileMode.append);
      final reopened = JsonlHarnessPersistence(directory.path);
      final checkpoint = (await reopened.loadCheckpoints()).single;
      expect(checkpoint.sequence, 3);
      await reopened.saveCheckpoint(checkpoint);
      final lines = await file.readAsLines();
      expect(lines.every((line) => jsonDecode(line) is Map), isTrue);
      expect((await reopened.loadCheckpoints()).single.sequence, 3);
    },
  );

  test(
    'checkpoint patches preserve nested messages and history after reopen',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'harness-jsonl-patch-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = JsonlHarnessPersistence(directory.path);
      final config = LLMConfig(model: 'model');
      HarnessCheckpoint checkpoint(
        int sequence,
        List<AgentMessage> transcript,
      ) => HarnessCheckpoint(
        threadId: 'a/b',
        defaultConfig: config,
        configVersion: 1,
        sequence: sequence,
        transcript: transcript,
        savedAt: DateTime.utc(2026),
      );
      final first = AgentMessage(role: AgentMessageRole.user, content: 'one');
      final second = AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'two',
      );
      await store.saveCheckpoint(checkpoint(1, [first]));
      await store.saveCheckpoint(checkpoint(2, [first, second]));
      await store.saveCheckpoint(checkpoint(3, [second]));
      final reopened = JsonlHarnessPersistence(directory.path);
      expect(
        (await reopened.loadCheckpoint('a/b'))!.toJson(),
        checkpoint(3, [second]).toJson(),
      );
    },
  );

  test(
    'title index remains current when journal caching is disabled',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'harness-titles-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final writer = JsonlHarnessPersistence(directory.path, maxCacheBytes: 0);
      final reader = JsonlHarnessPersistence(directory.path, maxCacheBytes: 0);
      await writer.saveCheckpoint(
        HarnessCheckpoint(
          threadId: 'thread',
          defaultConfig: LLMConfig(model: 'model'),
          configVersion: 1,
          sequence: 1,
          savedAt: DateTime.utc(2026),
        ),
      );
      await writer.renameThread('thread', 'initial');
      await reader.loadCheckpoints();
      expect(await reader.loadTitles(), {'thread': 'initial'});
      await writer.renameThread('thread', 'updated');
      expect(await reader.loadTitles(), {'thread': 'updated'});
      await writer.deleteThread('thread');
      expect(await reader.loadTitles(), isEmpty);
    },
  );
}

final class _EchoThread implements ModelExecutor {
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    message: AgentMessage(
      role: AgentMessageRole.assistant,
      content: request.threadId!,
    ),
    finishReason: ModelFinishReason.stop,
  );
}

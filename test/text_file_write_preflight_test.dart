import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late WorkspaceExecutionContext workspace;
  late AgentOSToolkitClient client;
  late ToolDefinition write;
  late ToolDefinition read;
  late ToolDefinition edit;
  late File file;
  late ExecutionControl control;
  late List<FunctionCall> approvals;
  late List<Map> sent;
  late List<HarnessEvent> events;
  late List<ModelRequest> requests;
  String hash() => 'sha256:${sha256.convert(file.readAsBytesSync())}';

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('write-check-');
    addTearDown(() => temp.delete(recursive: true));
    final root = await Directory(path.join(temp.path, 'project')).create();
    final canonical = await root.resolveSymbolicLinks();
    workspace = WorkspaceExecutionContext(
      workspaceId: 'w',
      workspaceRevision: 1,
      canonicalRoot: canonical,
      workingDirectory: canonical,
    );
    file = File(path.join(canonical, 'App.tsx'));
    approvals = [];
    sent = [];
    events = [];
    requests = [];
    control = ExecutionControl();
    client = AgentOSToolkitClient(
      bearerToken: 'test',
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/list')) {
          return http.Response(
            jsonEncode({
              'tools': [
                {'id': 'editor'},
              ],
            }),
            200,
          );
        }
        if (request.url.path.endsWith('/load')) {
          return http.Response(
            jsonEncode({
              'info': {'title': 'Text File Edit', 'version': '1'},
              'functions': [
                for (final operation in ['read', 'edit'])
                  {
                    'name': operation,
                    'description': operation == 'read'
                        ? 'Read one UTF-8 file. ' * 50
                        : 'Edit an exact match.',
                    'parameters': [
                      for (final name in [
                        'path',
                        if (operation == 'edit') ...[
                          'oldText',
                          'newText',
                          'expectedHash',
                        ],
                      ])
                        {
                          'name': name,
                          'schema': {'type': 'string'},
                          'required': name != 'expectedHash',
                        },
                    ],
                  },
                {
                  'name': 'write',
                  'description': 'Write UTF-8.',
                  'parameters': [
                    for (final name in [
                      'path',
                      'content',
                      'overwrite',
                      'expectedHash',
                    ])
                      {
                        'name': name,
                        'schema': {
                          'type': name == 'overwrite' ? 'boolean' : 'string',
                        },
                        'required': name == 'path' || name == 'content',
                      },
                  ],
                },
              ],
            }),
            200,
          );
        }
        final body = jsonDecode(request.body) as Map;
        final args = body['arguments'] as Map;
        sent.add(args);
        expect(args['path'], file.path);
        if (body['name'] == 'read') {
          return http.Response(
            jsonEncode({
              'id': body['id'],
              'result': {
                'text': file.readAsStringSync(),
                'versionHash': hash(),
              },
            }),
            200,
          );
        }
        if (body['name'] == 'write' &&
            file.existsSync() &&
            args['overwrite'] != true) {
          return http.Response('FILE_EXISTS', 422);
        }
        if (args['expectedHash'] != null && args['expectedHash'] != hash()) {
          return http.Response('VERSION_CONFLICT', 422);
        }
        if (body['name'] == 'edit') {
          if (args['oldText'] != args['newText']) {
            await file.writeAsString(
              file.readAsStringSync().replaceFirst(
                args['oldText'] as String,
                args['newText'] as String,
              ),
            );
          }
        } else {
          await file.writeAsString(args['content'] as String);
        }
        return http.Response(
          jsonEncode({
            'id': body['id'],
            'result': {'versionHash': hash()},
          }),
          200,
        );
      }),
    );
    addTearDown(client.close);
    await client.initialize();
    final tools = (await client.snapshot()).tools;
    write = tools.singleWhere((tool) => tool.targetFunctionName == 'write');
    read = tools.singleWhere((tool) => tool.targetFunctionName == 'read');
    edit = tools.singleWhere((tool) => tool.targetFunctionName == 'edit');
  });

  FunctionCall call(
    String id, {
    bool? overwrite,
    String? version,
    String? target,
  }) => FunctionCall(
    id: id,
    name: write.functionName,
    arguments: {
      'path': target ?? 'App.tsx',
      'content': 'replacement',
      if (overwrite != null) 'overwrite': overwrite,
      if (version != null) 'expectedHash': version,
    },
  );

  Future<AgentLoopResult> run(
    List<FunctionCall> calls, {
    bool Function()? decide,
    String goal = 'Write App.tsx',
    RunLimits limits = const RunLimits(),
    Future<Set<String>> Function()? disabledToolIdsProvider,
    NoProgressPolicy policy = const BoundedNoProgressPolicy(),
  }) => const HarnessAgentLoop().run(
    AgentLoopRequest(
      threadId: 't',
      turnId: 'turn',
      runId: 'run',
      goal: goal,
      limits: limits,
      disabledToolIdsProvider: disabledToolIdsProvider,
      noProgressPolicy: policy,
      llmConfig: LLMConfig(model: 'test'),
      workspaceContext: workspace,
      toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
    ),
    contextManager: const BudgetedContextManager(),
    modelExecutor: _Model(calls, requests),
    toolCatalog: client,
    toolSelector: const IndexedToolSelector(),
    toolRouter: ToolExecutionCoordinator(RuntimeToolRouter(client)),
    control: control,
    events: (e) async => events.add(e),
    approveToolCall: (_, candidate) async {
      approvals.add(candidate);
      return decide?.call() ?? true;
    },
  );

  FunctionCall replace(String id, String text, {String? version}) =>
      FunctionCall(
        id: id,
        name: edit.functionName,
        arguments: {
          'path': 'App.tsx',
          'oldText': 'original',
          'newText': text,
          if (version != null) 'expectedHash': version,
        },
      );

  Iterable<String> names(int turn) =>
      requests[turn].tools.map((t) => t.functionName);

  for (final discover in [true, false]) {
    test(
      'one available slot exposes a reader after ${discover ? "search" : "FILE_EXISTS"}',
      () async {
        file.writeAsStringSync('original');
        final first = discover
            ? FunctionCall(
                id: 'search',
                name: harnessSearchToolsFunctionName,
                arguments: {
                  'query': 'list files and read files in workspace filesystem',
                },
              )
            : call('invalid');
        await run(
          [
            first,
            FunctionCall(
              id: 'inspect',
              name: read.functionName,
              arguments: {'path': 'App.tsx'},
            ),
          ],
          goal: write.functionName,
          limits: const RunLimits(maxExposedTools: 2),
        );
        expect(names(0), [harnessSearchToolsFunctionName, write.functionName]);
        expect(names(1), [harnessSearchToolsFunctionName, read.functionName]);
        final receipt = requests[1].messages.singleWhere(
          (m) => m.toolCallId == first.id,
        );
        expect(receipt.role, AgentMessageRole.tool);
        if (!discover) {
          final error = jsonDecode(receipt.content);
          expect(error['code'], 'tool_invalid_arguments');
          expect(error['details']['reason'], 'FILE_EXISTS');
          expect(error['details']['dispatched'], isFalse);
          expect(error['details']['nextAction'], contains('read'));
          expect(approvals.map((c) => c.id), ['inspect']);
        }
        expect(approvals.last.id, 'inspect');
        expect(sent.single, {'path': file.path});
        expect(file.readAsStringSync(), 'original');
      },
    );
  }

  test('two refused writes and an identical edit do not request approval or dispatch', () async {
    file.writeAsStringSync('original');
    final result = await run([
      call('a'),
      call('b'),
      replace('c', 'original'),
    ], goal: 'Write and edit a file');
    expect(result.toolCalls.map((c) => c.error?.details['reason']), [
      'FILE_EXISTS',
      'FILE_EXISTS',
      'EDIT_NO_CHANGE',
    ]);
    expect(
      result.toolCalls.map((c) => c.receiptStatus),
      everyElement('not_attempted'),
    );
    expect(
      result.toolCalls.last.error?.message,
      contains('no file contents or matches were checked'),
    );
    expect(approvals, isEmpty);
    expect(sent, isEmpty);
    expect(file.readAsStringSync(), 'original');
  });

  test(
    'identical preflight failures trigger bounded no-progress handling',
    () async {
      file.writeAsStringSync('original');
      final result = await run([
        for (var i = 0; i < 5; i++) call('invalid-$i'),
      ], policy: const BoundedNoProgressPolicy(repeatedOutcomeThreshold: 2));
      expect(result.exitReason, AgentLoopExitReason.paused);
      expect(requests, hasLength(4));
      expect(
        events
            .where((e) => e.type == HarnessEventType.toolNoProgress)
            .map((e) => e.payload['action']),
        ['changeStrategy', 'requestUser'],
      );
      expect(approvals, isEmpty);
      expect(sent, isEmpty);
    },
  );

  for (final disable in [true, false]) {
    test(
      'read preference respects ${disable ? "live policy" : "schema budget"}',
      () async {
        file.writeAsStringSync('original');
        final budget =
            ToolDiscovery.definitions().single.estimatedSchemaTokens +
            write.estimatedSchemaTokens;
        expect(
          read.estimatedSchemaTokens,
          greaterThan(write.estimatedSchemaTokens),
        );
        await run(
          [call('initial')],
          goal: write.functionName,
          limits: RunLimits(maxToolSchemaTokens: disable ? 8192 : budget),
          disabledToolIdsProvider: () async =>
              disable && requests.isNotEmpty ? {'editor'} : <String>{},
        );
        expect(names(0), contains(write.functionName));
        expect(names(1), isNot(contains(read.functionName)));
        if (disable) expect(names(1), isNot(contains(write.functionName)));
        expect(approvals, isEmpty);
        expect(sent, isEmpty);
      },
    );
  }

  for (final version in [null, 'valid', 'stale']) {
    test(
      'real changes and explicit version checks use the editor, version=$version',
      () async {
        file.writeAsStringSync('original');
        final result = await run([
          replace(
            'edit',
            version == null ? 'updated' : 'original',
            version: version == 'valid' ? hash() : version,
          ),
        ], goal: edit.functionName);
        expect(approvals.single.id, 'edit');
        expect(sent, hasLength(1));
        if (version == 'stale') {
          expect(
            result.toolCalls.single.error?.message,
            contains('VERSION_CONFLICT'),
          );
        } else {
          expect(result.toolCalls.single.status, 'completed');
        }
        expect(
          file.readAsStringSync(),
          version == null ? 'updated' : 'original',
        );
      },
    );
  }

  test(
    'create-only and replacement have distinct previews and unchanged schemas',
    () async {
      final schema = write.toModelSchema();
      expect(schema['description'], contains('overwrite=true'));
      expect(schema['description'], contains('expectedHash'));
      expect(schema['description'], contains('Never guess a hash'));
      expect((schema['parameters'] as Map)['required'], ['path', 'content']);
      final preview = write.operationPreview!;
      expect(
        (await preview(call('a').arguments, workspace))!.summary,
        'Create new file',
      );
      expect(
        (await preview(
          call('b', overwrite: true).arguments,
          workspace,
        ))!.summary,
        contains('replace'),
      );
      expect(
        (await preview(
          call('c', overwrite: true, version: 'v').arguments,
          workspace,
        ))!.change,
        contains('expectedHash'),
      );
    },
  );

  test('model wire schema describes create-only writes and optional version checks', () async {
    final transport = MockClient((request) async {
      final tools = jsonDecode(request.body)['tools'] as List;
      final function = tools.single['function'] as Map;
      expect(function['name'], write.functionName);
      expect(function['description'], contains('prefer edit'));
      expect(function['description'], contains('overwrite=true'));
      expect(function['description'], contains('versionHash as expectedHash'));
      final parameters = function['parameters'];
      expect(parameters['required'], ['path', 'content']);
      expect(parameters['properties']['overwrite']['type'], 'boolean');
      expect(parameters['properties']['expectedHash']['type'], 'string');
      return http.Response(
        jsonEncode({
          'id': 'test',
          'created': 1,
          'choices': [
            {
              'index': 0,
              'message': {'role': 'assistant', 'content': 'ok'},
              'finish_reason': 'stop',
            },
          ],
        }),
        200,
      );
    });
    addTearDown(transport.close);
    await DartOpenAISdkTransport(httpClient: transport).complete(
      ModelRequest(
        messages: [
          AgentMessage(role: AgentMessageRole.user, content: 'write file'),
        ],
        llmConfig: LLMConfig(
          model: 'test',
          baseUrl: 'http://model.test/v1',
          apiKey: 'test',
        ),
        tools: [write],
      ),
    );
  });

  test('new file submitted once, no injected overwrite or hash', () async {
    final result = await run([call('create')]);
    expect(result.toolCalls.single.status, 'completed');
    expect(approvals.single.id, 'create');
    expect(sent.single.keys, unorderedEquals(['path', 'content']));
    expect(file.readAsStringSync(), 'replacement');
  });

  for (final intent in [null, false]) {
    test(
      'existing file overwrite=$intent rejected before approval and dispatch',
      () async {
        file.writeAsStringSync('original');
        final original = call('invalid', overwrite: intent, target: file.path);
        final result = await run([original]);
        expect(result.toolCalls.single.receiptStatus, 'not_attempted');
        expect(result.toolCalls.single.error?.code, 'tool_invalid_arguments');
        expect(
          requests.last.messages
              .where((m) => m.role == AgentMessageRole.tool)
              .last
              .content,
          contains('overwrite=true'),
        );
        expect(approvals, isEmpty);
        expect(sent, isEmpty);
        expect(
          events.map((e) => e.type),
          isNot(contains(HarnessEventType.approvalRequired)),
        );
        expect(
          events.map((e) => e.type),
          isNot(contains(HarnessEventType.toolStarted)),
        );
        expect(
          result.toolCalls.single.error?.message,
          contains('read(includeHash=true)'),
        );
        expect(original.arguments['overwrite'], intent);
        expect(file.readAsStringSync(), 'original');
      },
    );
  }
  for (final approved in [false, true]) {
    test(
      'corrected call requires fresh approval, approved=$approved',
      () async {
        file.writeAsStringSync('original');
        final version = hash();
        await run([
          call('bad'),
          call('fixed', overwrite: true, version: version),
        ], decide: () => approved);
        expect(approvals.single.id, 'fixed');
        expect(approvals.single.arguments['expectedHash'], version);
        expect(
          events
              .where((e) => e.type == HarnessEventType.approvalRequired)
              .single
              .callId,
          'fixed',
        );
        expect(sent, hasLength(approved ? 1 : 0));
        if (approved) {
          expect(sent.single['overwrite'], true);
          expect(sent.single['expectedHash'], version);
        }
        expect(file.readAsStringSync(), approved ? 'replacement' : 'original');
      },
    );
  }

  for (final createRace in [true, false]) {
    test('service rejects concurrent change, createRace=$createRace', () async {
      if (!createRace) file.writeAsStringSync('original');
      final proposed = createRace
          ? call('create')
          : call('replace', overwrite: true, version: hash());
      final result = await run(
        [proposed],
        decide: () {
          file.writeAsStringSync('user edit');
          return true;
        },
      );
      expect(sent, hasLength(1));
      expect(
        result.toolCalls.single.error?.message,
        contains(createRace ? 'FILE_EXISTS' : 'VERSION_CONFLICT'),
      );
      expect(file.readAsStringSync(), 'user edit');
    });
  }

  for (final pause in [false, true]) {
    test('interrupted approval cannot write, pause=$pause', () async {
      file.writeAsStringSync('original');
      final result = await run(
        [call('replace', overwrite: true)],
        decide: () {
          if (pause) {
            control.requestPause();
          } else {
            control.requestCancel();
          }
          return true;
        },
      );
      expect(
        result.exitReason,
        pause ? AgentLoopExitReason.paused : AgentLoopExitReason.cancelled,
      );
      expect(approvals, hasLength(1));
      expect(sent, isEmpty);
      expect(file.readAsStringSync(), 'original');
    });
  }

  test(
    'outside paths and symlinks do not reveal target existence',
    () async {
      final outside = File(path.join(temp.path, 'outside'))
        ..writeAsStringSync('private');
      final link = Link(path.join(workspace.canonicalRoot, 'link'));
      await link.create(temp.path);
      final check = write.workspaceArgumentCheck!;
      for (final target in [
        outside.path,
        '../outside',
        path.join('link', 'outside'),
        '~/outside',
      ]) {
        expect(
          await check(call('untrusted', target: target).arguments, workspace),
          isNull,
        );
      }
    },
    skip: Platform.isWindows ? 'creating a symlink requires privileges' : false,
  );
}

class _Model implements ModelExecutor {
  final List<FunctionCall> calls;
  final List<ModelRequest> requests;
  _Model(this.calls, this.requests);
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    final index = requests.length;
    requests.add(request);
    if (index < calls.length) {
      return ModelResponse(
        functionCalls: [calls[index]],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

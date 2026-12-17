import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

const policy = BoundedNoProgressPolicy();
const session = 'session-a';

Map<String, dynamic> ptyResult({
  String id = session,
  bool exited = true,
  bool more = false,
  String output = 'stdout and stderr',
  int cursor = 20,
}) => {
  'session': {'sessionId': id, 'exited': exited, if (exited) 'exitCode': 0},
  'output': output,
  'cursor': cursor,
  'hasMore': more,
};

Future<
  ({
    Map<String, Object?> metadata,
    NoProgressDecision? decision,
    Map<String, Object?>? evidence,
  })
>
terminal(
  NoProgressTracker tracker, {
  String? toolId = 'pty',
  String id = session,
  int? wait = 3000,
  int? cursor,
  int? maxBytes,
  Map? result,
}) => tracker.observe(
  functionName: 'PTYServer_read',
  toolId: toolId,
  operationKind: ToolOperationKind.terminalRead,
  arguments: {
    'sessionId': id,
    if (wait != null) 'waitMs': wait,
    if (cursor != null) 'cursor': cursor,
    if (maxBytes != null) 'maxBytes': maxBytes,
  },
  result: result ?? ptyResult(id: id),
  failed: false,
  policy: policy,
);

Map<String, dynamic> fileResult(
  String path, {
  String text = 'unchanged',
  bool eof = true,
  int offset = 1,
}) => {
  'path': '/project/$path',
  'lines': [text],
  'offset': offset,
  'eof': eof,
  'truncated': false,
};

Future<
  ({
    Map<String, Object?> metadata,
    NoProgressDecision? decision,
    Map<String, Object?>? evidence,
  })
>
read(NoProgressTracker tracker, String file, {int? offset, Map? result}) =>
    tracker.observe(
      functionName: 'TextFileEdit_read',
      toolId: 'editor',
      operationKind: ToolOperationKind.textFileRead,
      arguments: {'path': file, if (offset != null) 'offset': offset},
      result: result ?? fileResult(file),
      failed: false,
      policy: policy,
    );

void main() {
  test(
    'only an exhausted verified PTY read ignores waitMs in the detector',
    () async {
      final tracker = NoProgressTracker([]);
      final first = await terminal(tracker);
      final second = await terminal(tracker, wait: 5000);
      final third = await terminal(tracker, wait: null);
      expect([first, second, third].map((o) => o.metadata['count']), [1, 2, 3]);
      expect(third.decision?.action, NoProgressAction.changeStrategy);
      expect(
        third.evidence,
        containsPair('pattern', 'terminalOutputExhausted'),
      );
      expect(third.evidence, containsPair('ignoredArguments', ['waitMs']));
      for (final separate in [
        await terminal(tracker, toolId: 'other-pty'),
        await terminal(tracker, id: 'another-session'),
        await terminal(tracker, cursor: 1),
        await terminal(tracker, maxBytes: 200),
        await terminal(tracker, result: ptyResult(output: 'different')),
      ]) {
        expect(separate.metadata['count'], 1);
      }
      for (final outcome in [
        ptyResult(more: true),
        ptyResult(id: 'mismatched-identity'),
      ]) {
        final other = NoProgressTracker([]);
        for (final wait in [1000, 2000, 3000]) {
          expect(
            (await terminal(
              other,
              wait: wait,
              result: outcome,
            )).metadata['count'],
            1,
          );
        }
      }
      final unrecognized = NoProgressTracker([]);
      for (final wait in [1000, 2000, 3000]) {
        expect(
          (await terminal(
            unrecognized,
            wait: wait,
            toolId: null,
          )).metadata['count'],
          1,
        );
      }
      final active = NoProgressTracker([]);
      for (var i = 0; i < 8; i++) {
        expect(
          (await terminal(active, result: ptyResult(exited: false))).decision,
          isNull,
        );
      }
    },
  );

  test(
    'two unchanged rounds of five files intervene then pause after resume',
    () async {
      const files = [
        'package.json',
        'index.html',
        'src/main.tsx',
        'src/App.tsx',
        'src/index.css',
      ];
      final messages = <AgentMessage>[];
      var tracker = NoProgressTracker(messages);
      expect((await read(tracker, 'read-once.md')).decision, isNull);
      for (final round in [
        files,
        [files.first, ...files.skip(1).toList().reversed],
      ]) {
        for (final file in round) {
          final observation = await read(tracker, file);
          final expected = messages.length == 9
              ? NoProgressAction.changeStrategy
              : null;
          expect(observation.decision?.action, expected);
          if (expected != null) {
            expect(observation.evidence, containsPair('distinctFiles', 5));
            expect(
              observation.evidence,
              containsPair('pattern', 'fileReadCycle'),
            );
            expect(observation.metadata['count'], 2);
          }
          messages.add(
            AgentMessage(
              role: AgentMessageRole.tool,
              content: '',
              metadata: {NoProgressTracker.metadataKey: observation.metadata},
            ),
          );
        }
      }
      tracker = NoProgressTracker(messages);
      for (var i = 0; i < files.length; i++) {
        final observation = await read(tracker, files[i]);
        expect(
          observation.decision?.action,
          i == 4 ? NoProgressAction.requestUser : null,
        );
      }
    },
  );

  test('file writes, changed results and pagination do not look like repeated scans', () async {
    final tracker = NoProgressTracker([]);
    for (final name in ['a', 'b', 'a']) {
      expect((await read(tracker, name)).decision, isNull);
    }
    expect(
      (await read(
        tracker,
        'b',
        result: fileResult('b', text: 'changed'),
      )).decision,
      isNull,
    );
    for (var i = 0; i < 8; i++) {
      expect(
        (await read(
          tracker,
          'paged',
          offset: i + 1,
          result: fileResult('paged', eof: false, offset: i + 1),
        )).decision,
        isNull,
      );
    }
    await tracker.observe(
      functionName: 'TextFileEdit_edit',
      arguments: {'path': 'a'},
      result: {'changed': true},
      failed: false,
      policy: policy,
      mayChangeFiles: true,
    );
    expect((await read(tracker, 'a')).metadata['count'], 1);
    expect((await read(tracker, 'b')).decision, isNull);
  });

  test(
    'terminal discovery puts executable output paths first within the quota',
    () {
      final spawn = _tool(
        'pty',
        'spawn',
        ToolOperationKind.terminalSpawn,
        'run shell commands in terminal',
      );
      final attached = _tool(
        'pty',
        'spawnAndAttach',
        ToolOperationKind.terminalSpawnAndAttach,
        'stream events',
      );
      final read = _tool(
        'pty',
        'read',
        ToolOperationKind.terminalRead,
        'read existing session',
      );
      final unrelated = _tool(
        'other',
        'edit',
        null,
        'run shell commands in terminal to list files and execute scripts',
      );
      final disabled = _tool(
        'another',
        'read',
        ToolOperationKind.terminalRead,
        'read',
      );
      final catalog = ToolCatalogSnapshot(
        tools: [spawn, attached, read, unrelated, disabled],
        createdAt: DateTime.utc(2026),
      );
      final result = ToolDiscovery.search(
        catalog: catalog,
        query:
            'run shell commands in terminal to list files and execute scripts',
        policy: ToolPolicy(deniedToolIds: {'another'}),
        maxResults: 2,
      );
      expect(result.matches, [attached, read]);
      expect(result.hasMore, isTrue);
      expect(
        ToolDiscovery.search(
          catalog: catalog,
          query: 'run shell commands in terminal',
          policy: ToolPolicy(allowedToolIds: {'other'}),
          maxResults: 2,
        ).matches,
        [unrelated],
      );
      expect(
        ToolDiscovery.search(
          catalog: catalog,
          query: 'read terminal output',
          policy: ToolPolicy(deniedToolIds: {'another'}),
          maxResults: 1,
        ).matches,
        [read],
      );
    },
  );

  test('the agent loop keeps PTY read alongside spawn, checks approvals, and emits terminal evidence', () async {
    final spawn = _tool(
      'pty',
      'spawn',
      ToolOperationKind.terminalSpawn,
      'spawn terminal',
    );
    final read = _tool(
      'pty',
      'read',
      ToolOperationKind.terminalRead,
      'read terminal output',
    );
    final events = <HarnessEvent>[];
    final sent = <FunctionCall>[];
    final approved = <FunctionCall>[];
    final model = _RepeatModel(read.functionName);
    final toolkit = CallbackToolProvider([
      CallbackTool(
        definition: spawn,
        handler: (call) => {'sessionId': session},
      ),
      CallbackTool(
        definition: read,
        handler: (call) {
          sent.add(call.functionCall);
          return ptyResult();
        },
      ),
    ]);
    final result = await const HarnessAgentLoop().run(
      AgentLoopRequest(
        threadId: 'thread',
        goal: 'run a terminal command',
        llmConfig: LLMConfig(model: 'fixture'),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.ask),
        toolDiscoveryPolicy: const ToolDiscoveryPolicy(enabled: false),
      ),
      contextManager: const BudgetedContextManager(),
      modelExecutor: model,
      toolCatalog: toolkit,
      toolSelector: _OnlySpawn(spawn),
      toolRouter: toolkit,
      approveToolCall: (_, call) async {
        approved.add(call);
        return true;
      },
      events: (e) async => events.add(e),
    );
    expect(result.exitReason, AgentLoopExitReason.paused);
    expect(result.error!.details['pattern'], 'terminalOutputExhausted');
    expect(sent.map((c) => c.arguments['waitMs']), [
      1000,
      2000,
      3000,
      4000,
      5000,
      6000,
    ]);
    expect(
      approved.map((c) => c.arguments['waitMs']),
      sent.map((c) => c.arguments['waitMs']),
    );
    final incidents = events
        .where((e) => e.type == HarnessEventType.toolNoProgress)
        .toList();
    expect(incidents.map((e) => e.payload['action']), [
      'changeStrategy',
      'requestUser',
    ]);
    expect(incidents.map((e) => e.payload['repetitions']), [3, 6]);
    expect(
      jsonEncode(incidents.last.payload),
      isNot(contains('stdout and stderr')),
    );
  });
  test(
    'the agent emits a change of strategy for an unchanged multi-file round',
    () async {
      final tool = _tool(
        'editor',
        'read',
        ToolOperationKind.textFileRead,
        'read project file',
      );
      final events = <HarnessEvent>[];
      final toolkit = CallbackToolProvider([
        CallbackTool(
          definition: tool,
          handler: (call) =>
              fileResult(call.functionCall.arguments['path'] as String),
        ),
      ]);
      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          threadId: 'files',
          goal: 'inspect project',
          llmConfig: LLMConfig(model: 'fixture'),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: _FileScanModel(tool.functionName),
        toolCatalog: toolkit,
        toolSelector: const BudgetedToolSelector(),
        toolRouter: toolkit,
        approveToolCall: (_, _) async => true,
        events: (e) async => events.add(e),
      );
      expect(result.exitReason, AgentLoopExitReason.paused);
      expect(result.toolCalls, hasLength(6));
      final evidence = events
          .where((e) => e.type == HarnessEventType.toolNoProgress)
          .toList();
      expect(evidence.map((e) => e.payload['action']), [
        'changeStrategy',
        'requestUser',
      ]);
      expect(evidence.first.payload, containsPair('distinctFiles', 2));
      expect(result.error!.message, contains('2 files'));
    },
  );
}

ToolDefinition _tool(
  String id,
  String op,
  ToolOperationKind? kind,
  String description,
) => ToolDefinition(
  toolId: id,
  functionName: '${id}_$op',
  remoteFunctionName: op,
  operationKind: kind,
  description: description,
);

final class _OnlySpawn implements ToolSelector {
  _OnlySpawn(this.tool);
  final ToolDefinition tool;
  @override
  Future<SelectedToolSet> select(ToolSelectionRequest request) async =>
      SelectedToolSet(
        tools: [tool],
        estimatedSchemaTokens: tool.estimatedSchemaTokens,
      );
}

final class _RepeatModel implements ModelExecutor {
  _RepeatModel(this.read);
  final String read;
  var n = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    expect(request.tools.map((t) => t.functionName), contains(read));
    return ModelResponse(
      functionCalls: [
        FunctionCall(
          id: 'call-${++n}',
          name: read,
          arguments: {'sessionId': session, 'waitMs': n * 1000},
        ),
      ],
      finishReason: ModelFinishReason.toolCall,
    );
  }
}

final class _FileScanModel implements ModelExecutor {
  _FileScanModel(this.read);
  final String read;
  var n = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async => ModelResponse(
    functionCalls: [
      FunctionCall(
        id: 'read-${++n}',
        name: read,
        arguments: {'path': n.isOdd ? 'package.json' : 'index.html'},
      ),
    ],
    finishReason: ModelFinishReason.toolCall,
  );
}

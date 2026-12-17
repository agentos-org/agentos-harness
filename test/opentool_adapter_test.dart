import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:opentool_daemon/opentool_daemon_client.dart';
import 'package:test/test.dart';

import 'package:agentos_harness/src/tools/opentool_schema_exporter.dart';

void main() {
  test(
    'OpenTool daemon catalog maps specs and disambiguates functions',
    () async {
      final api = _FakeDaemonApi(
        tools: [
          ToolDto(
            id: 'tool-1',
            alias: 'alpha',
            host: '127.0.0.1',
            port: 9010,
            status: 'running',
          ),
          ToolDto(
            id: 'tool-2',
            alias: 'beta',
            host: '127.0.0.1',
            port: 9011,
            status: 'running',
          ),
        ],
        specifications: {
          'tool-1': _searchSpecification('alpha'),
          'tool-2': _searchSpecification('beta'),
        },
      );
      final catalog = OpenToolDaemonCatalog(api: api);

      final snapshot = await catalog.snapshot();

      expect(snapshot.tools, hasLength(2));
      expect(snapshot.tools.map((tool) => tool.functionName), [
        'alpha_search',
        'beta_search',
      ]);
      expect(snapshot.tools.map((tool) => tool.targetFunctionName), [
        'search',
        'search',
      ]);
      expect(snapshot.tools.first.inputSchema['required'], ['query']);
    },
  );

  test(
    'uses a unique cleaned title and stable fallbacks for collisions',
    () async {
      final api = _FakeDaemonApi(
        tools: [_tool('tool-z'), _tool('tool-b'), _tool('tool-a')],
        specifications: {
          'tool-z': _specification('文档工具', ['search']),
          'tool-b': _specification('Doc-Tools', ['search']),
          'tool-a': _specification('Doc Tools', ['search']),
        },
      );

      final snapshot = await OpenToolDaemonCatalog(api: api).snapshot();

      expect(
        {for (final tool in snapshot.tools) tool.toolId: tool.functionName},
        {'tool-a': 's1_search', 'tool-b': 's2_search', 'tool-z': 's3_search'},
      );
      expect(snapshot.tools.map((tool) => tool.targetFunctionName), [
        'search',
        'search',
        'search',
      ]);
    },
  );

  test(
    'cleans a unique English title into the model function prefix',
    () async {
      final api = _FakeDaemonApi(
        tools: [_tool('pty')],
        specifications: {
          'pty': _specification('PTY Server服务', ['spawn']),
        },
      );

      final snapshot = await OpenToolDaemonCatalog(api: api).snapshot();

      expect(snapshot.tools.single.functionName, 'PTYServer_spawn');
      expect(snapshot.tools.single.targetFunctionName, 'spawn');
    },
  );

  test(
    'preserves a unique English title prefix and caps generated names',
    () async {
      final longTitle = 'A' * 70;
      final api = _FakeDaemonApi(
        tools: [_tool('long-a'), _tool('long-b')],
        specifications: {
          'long-a': _specification('$longTitle A', ['search']),
          'long-b': _specification('$longTitle B', ['search']),
        },
      );

      final snapshot = await OpenToolDaemonCatalog(api: api).snapshot();
      final names = snapshot.tools.map((tool) => tool.functionName).toList();

      expect(names, hasLength(2));
      expect(names.toSet(), hasLength(2));
      expect(names.every((name) => name.length <= 64), isTrue);
    },
  );

  test(
    'OpenTool daemon runtime preserves unary and terminal SSE calls',
    () async {
      final api = _FakeDaemonApi(tools: const [], specifications: const {});
      final runtime = OpenToolDaemonRuntime(api);
      final call = FunctionCall(
        id: 'call-1',
        name: 'search',
        arguments: {'query': 'dart'},
      );

      final unary = await runtime.call('tool-1', call);
      expect(unary.result, {'ok': true, 'toolId': 'tool-1'});

      final streamEvents = <String>[];
      await runtime.streamCall('tool-1', call, (event, toolReturn) {
        streamEvents.add('$event:${toolReturn.result['stage'] ?? ''}');
      });
      expect(streamEvents, ['start:started', 'data:result', 'done:']);
    },
  );

  test(
    'OpenTool daemon runtime validates unary and stream arguments',
    () async {
      final api = _FakeDaemonApi(
        tools: const [],
        specifications: {'tool-1': _validatedSpecification()},
      );
      final runtime = OpenToolDaemonRuntime(api);

      await expectLater(
        runtime.call(
          'tool-1',
          FunctionCall(id: 'missing', name: 'search', arguments: {}),
        ),
        throwsA(isA<OpenToolInputValidationException>()),
      );
      await expectLater(
        runtime.streamCall(
          'tool-1',
          FunctionCall(id: 'short', name: 'search', arguments: {'query': 'ab'}),
          (_, _) {},
        ),
        throwsA(isA<OpenToolInputValidationException>()),
      );
      expect(api.calls, isEmpty);
      expect(api.streamCallCount, 0);

      await runtime.call(
        'tool-1',
        FunctionCall(id: 'valid', name: 'search', arguments: {'query': 'dart'}),
      );
      expect(api.calls, hasLength(1));
    },
  );
}

OpenTool _searchSpecification(String title) => OpenTool(
  opentool: '1.0.0',
  info: Info(title: title, version: '1.0.0'),
  functions: _functions(['search']),
);

ToolDto _tool(String id) => ToolDto(
  id: id,
  alias: id,
  host: '127.0.0.1',
  port: 9010,
  status: 'running',
);

OpenTool _specification(String title, List<String> functionNames) => OpenTool(
  opentool: '1.0.0',
  info: Info(title: title, version: '1.0.0'),
  functions: _functions(functionNames),
);

OpenTool _validatedSpecification() => OpenTool(
  opentool: '1.0.0',
  info: Info(title: 'validated', version: '1.0.0'),
  functions: [
    FunctionModel(
      name: 'search',
      description: 'search',
      parameters: [
        Parameter(
          name: 'query',
          schema: Schema.fromJson({'type': 'string', 'minLength': 3}),
          required: true,
        ),
      ],
    ),
  ],
);

List<FunctionModel> _functions(List<String> names) => [
  for (final name in names)
    FunctionModel(
      name: name,
      description: name,
      parameters: [
        if (name == 'search')
          Parameter(
            name: 'query',
            schema: Schema(type: SchemaType.STRING),
            required: true,
          ),
      ],
    ),
];

final class _FakeDaemonApi implements OpenToolDaemonToolApi {
  final List<ToolDto> tools;
  final Map<String, OpenTool> specifications;
  final calls = <FunctionCall>[];
  var streamCallCount = 0;

  _FakeDaemonApi({required this.tools, required this.specifications});

  @override
  Future<List<ToolDto>> listTools({required bool includeUnavailable}) async =>
      tools;

  @override
  Future<OpenTool?> loadTool(String toolId) async => specifications[toolId];

  @override
  Future<ToolReturn> callTool(String toolId, FunctionCall functionCall) async {
    calls.add(functionCall);
    return ToolReturn(
      id: functionCall.id,
      result: {'ok': true, 'toolId': toolId},
    );
  }

  @override
  Future<void> streamCallTool(
    String toolId,
    FunctionCall functionCall, {
    required void Function(String event, ToolReturn toolReturn) onEvent,
    void Function(Object error, StackTrace stackTrace)? onError,
  }) async {
    streamCallCount++;
    onEvent(
      EventType.START,
      ToolReturn(id: functionCall.id, result: {'stage': 'started'}),
    );
    onEvent(
      EventType.DATA,
      ToolReturn(id: functionCall.id, result: {'stage': 'result'}),
    );
    onEvent(EventType.DONE, ToolReturn(id: functionCall.id, result: const {}));
  }
}

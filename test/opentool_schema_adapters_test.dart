import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:opentool_daemon/opentool_daemon_client.dart';
import 'package:test/test.dart';

import 'package:agentos_harness/src/tools/opentool_schema_exporter.dart';

void main() {
  test(
    'daemon catalog exports registry and parameter-local definitions',
    () async {
      final catalog = OpenToolDaemonCatalog(
        api: _FakeDaemonApi(_specification()),
      );

      final definition = (await catalog.snapshot()).tools.single;

      _expectExportedSchema(definition.inputSchema);
    },
  );

  test(
    'AgentOS catalog exports schemas and validates before calling',
    () async {
      final calls = <Map<String, dynamic>>[];
      final client = AgentOSToolkitClient(
        bearerToken: 'test-token',
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/list')) {
            return http.Response(
              jsonEncode({
                'tools': [
                  {'id': 'tool-1'},
                ],
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/load')) {
            return http.Response(jsonEncode(_specificationJson()), 200);
          }
          if (request.url.path.endsWith('/call')) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            calls.add(body);
            return http.Response(
              jsonEncode({
                'id': body['id'],
                'result': {'ok': true},
              }),
              200,
            );
          }
          return http.Response('unexpected path: ${request.url.path}', 404);
        }),
      );
      addTearDown(client.close);

      await client.refresh();
      final definition = (await client.snapshot()).tools.single;
      _expectExportedSchema(definition.inputSchema);

      await expectLater(
        client.call(
          'tool-1',
          FunctionCall(
            id: 'invalid',
            name: 'create',
            arguments: {
              'payload': {
                'address': {'postal_code': '12345'},
                'code': 'ab',
              },
            },
          ),
        ),
        throwsA(isA<OpenToolInputValidationException>()),
      );
      expect(calls, isEmpty);

      final result = await client.call(
        'tool-1',
        FunctionCall(
          id: 'valid',
          name: 'create',
          arguments: {
            'payload': {
              'address': {'postal_code': '12345'},
              'code': 'abc',
            },
          },
        ),
      );
      expect(result.result, {'ok': true});
      expect(calls, hasLength(1));
    },
  );
}

void _expectExportedSchema(Map<String, Object?> schema) {
  expect(schema['required'], ['payload']);
  final definitions = schema[r'$defs'] as Map<String, Object?>;
  expect(definitions, contains('Address'));
  expect(definitions, contains('parameter_0__Code'));

  final payload =
      (schema['properties'] as Map<String, Object?>)['payload']
          as Map<String, Object?>;
  final properties = payload['properties'] as Map<String, Object?>;
  expect(
    (properties['address'] as Map<String, Object?>)[r'$ref'],
    '#/\$defs/Address',
  );
  expect(
    (properties['code'] as Map<String, Object?>)[r'$ref'],
    '#/\$defs/parameter_0__Code',
  );
  expect(payload['description'], 'The request payload.');
}

OpenTool _specification() => OpenTool.fromJson(_specificationJson());

Map<String, dynamic> _specificationJson() => {
  'opentool': '1.0.0',
  'info': {'title': 'Schema Tools', 'version': '1.0.0'},
  'schemas': {
    'Address': {
      'type': 'object',
      'properties': {
        'postal_code': {'type': 'string', 'pattern': r'^\d{5}$'},
      },
      'required': ['postal_code'],
    },
  },
  'functions': [
    {
      'name': 'create',
      'description': 'Create a record.',
      'parameters': [
        {
          'name': 'payload',
          'description': 'The request payload.',
          'required': true,
          'schema': {
            'type': 'object',
            'properties': {
              'address': {r'$ref': '#/schemas/Address'},
              'code': {r'$ref': r'#/$defs/Code'},
            },
            'required': ['address', 'code'],
            r'$defs': {
              'Code': {'type': 'string', 'minLength': 3},
            },
          },
        },
      ],
    },
  ],
};

final class _FakeDaemonApi implements OpenToolDaemonToolApi {
  final OpenTool specification;

  const _FakeDaemonApi(this.specification);

  @override
  Future<List<ToolDto>> listTools({required bool includeUnavailable}) async => [
    ToolDto(
      id: 'tool-1',
      alias: 'schema-tool',
      host: '127.0.0.1',
      port: 9010,
      status: 'running',
    ),
  ];

  @override
  Future<OpenTool?> loadTool(String toolId) async => specification;

  @override
  Future<ToolReturn> callTool(String toolId, FunctionCall functionCall) async =>
      ToolReturn(id: functionCall.id, result: {'ok': true});

  @override
  Future<void> streamCallTool(
    String toolId,
    FunctionCall functionCall, {
    required void Function(String event, ToolReturn toolReturn) onEvent,
    void Function(Object error, StackTrace stackTrace)? onError,
  }) async {
    onEvent('DONE', ToolReturn(id: functionCall.id, result: const {}));
  }
}

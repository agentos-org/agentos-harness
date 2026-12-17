import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:system_one/system_one.dart' as system_one;
import 'package:test/test.dart';

void main() {
  final catalog = ToolCatalogSnapshot(
    tools: [
      ToolDefinition(
        toolId: 'search-provider',
        functionName: 'search',
        description: 'Search current information',
      ),
    ],
    createdAt: DateTime.utc(2026),
  );

  for (final configuredButDisabled in [false, true]) {
    test(
      'ordinary retrieval has no decision metadata: disabled=$configuredButDisabled',
      () async {
        final model = _UnexpectedDecisionModel();
        final request = ToolSelectionRequest(
          goal: 'Search current information',
          catalog: catalog,
          policy: ToolPolicy(),
          limits: const RunLimits(),
          decisionModel: configuredButDisabled
              ? DecisionModelConfig(
                  modelId: 'decision',
                  toolSelectionEnabled: false,
                )
              : null,
        );
        const ordinary = IndexedToolSelector();
        final expected = await ordinary.select(request);
        final selected = await SystemOneToolSelector(
          decisionModel: model,
          fallback: ordinary,
        ).select(request);
        expect(
          selected.tools.map((tool) => tool.functionName),
          expected.tools.map((tool) => tool.functionName),
        );
        expect(selected.selectionMetadata, expected.selectionMetadata);
        expect(model.calls, 0);
      },
    );
  }

  test(
    'no configured decision model uses ordinary complexity classification',
    () async {
      final model = _UnexpectedDecisionModel();
      final decision = await SystemOneComplexityPolicy(decisionModel: model)
          .classify(
            ComplexityRequest(
              goal: 'Research current information',
              catalog: catalog,
            ),
          );
      expect(decision.classifier, ComplexityClassifierSource.heuristic);
      expect(decision.fallbackReason, isNull);
      expect(model.calls, 0);
    },
  );

  test('slow execution is independent of the short catalog deadline', () async {
    final client = AgentOSToolkitClient(
      bearerToken: 'test-token',
      requestTimeout: const Duration(milliseconds: 20),
      httpClient: MockClient((request) async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        return http.Response(
          jsonEncode({
            'id': 'call',
            'result': {'ok': true},
          }),
          200,
        );
      }),
    );
    addTearDown(client.close);
    final result = await client.call(
      'provider',
      FunctionCall(
        id: 'call',
        name: 'search',
        arguments: {'query': 'information'},
      ),
    );
    expect(result.result, {'ok': true});
    await expectLater(client.refresh(), throwsA(isA<TimeoutException>()));
  });

  test('App gateway RPC failures reach the caller as tool failures', () async {
    final client = AgentOSToolkitClient(
      bearerToken: 'test-token',
      httpClient: MockClient((request) async => http.Response(
        jsonEncode({
          'id': 'call',
          'result': {
            'ok': false,
            'is_error': true,
            'error': {'code': 400, 'message': 'record not found'},
          },
        }),
        200,
      )),
    );
    addTearDown(client.close);
    await expectLater(
      client.call('app:example', FunctionCall(id: 'call', name: 'read', arguments: {})),
      throwsA(isA<ToolResultFailure>().having((error) => error.error.message, 'message', 'record not found')),
    );
  });

  test(
    'the separately configured execution deadline remains enforced',
    () async {
      final client = AgentOSToolkitClient(
        bearerToken: 'test-token',
        requestTimeout: const Duration(seconds: 1),
        callTimeout: const Duration(milliseconds: 20),
        httpClient: MockClient((request) async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          return http.Response('{}', 200);
        }),
      );
      addTearDown(client.close);
      await expectLater(
        client.call(
          'provider',
          FunctionCall(id: 'call', name: 'search', arguments: {}),
        ),
        throwsA(isA<TimeoutException>()),
      );
    },
  );
}

class _UnexpectedDecisionModel implements DecisionModel {
  int calls = 0;

  @override
  Future<system_one.SystemOneResult> systemOne({
    required Object? state,
    required Map<String, system_one.SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) async {
    calls++;
    throw StateError('No decision call should be made');
  }

  @override
  void close() {}
}

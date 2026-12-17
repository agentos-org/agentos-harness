import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:system_one/system_one.dart' as system_one;
import 'package:test/test.dart';

void main() {
  group('SystemOneToolAuthorizationClassifier', () {
    test('allows a clear high-confidence allow result', () async {
      final model = _FakeDecisionModel(choice: 'allow', confidence: 0.93);
      final result = await _classify(model);

      expect(result.outcome, ToolAuthorizationOutcome.allow);
      expect(result.modelId, 'decision-model');
      expect(model.state, containsPair('instruction', 'inspect files'));
      expect(model.state, isNot(contains('providerDeclarations')));
    });

    test('requires human approval when System One recommends it', () async {
      final result = await _classify(
        _FakeDecisionModel(choice: 'require_approval', confidence: 0.99),
      );

      expect(result.outcome, ToolAuthorizationOutcome.requireApproval);
    });

    test('allows the model decision even with low confidence', () async {
      final result = await _classify(
        _FakeDecisionModel(choice: 'allow', confidence: 0.79),
      );

      expect(result.outcome, ToolAuthorizationOutcome.allow);
    });

    test('fails closed when the decision model throws', () async {
      final result = await _classify(
        _FakeDecisionModel(error: StateError('offline')),
      );

      expect(result.outcome, ToolAuthorizationOutcome.uncertain);
      expect(result.reason, contains('failed'));
    });
  });
}

Future<ToolAuthorizationResult> _classify(_FakeDecisionModel model) {
  return SystemOneToolAuthorizationClassifier(decisionModel: model).classify(
    decisionModel: DecisionModelConfig(modelId: 'decision-model'),
    instruction: 'inspect files',
    tool: ToolDefinition(
      toolId: 'file-tool',
      functionName: 'read_file',
      description: 'Read a file',
      inputSchema: const <String, Object?>{'type': 'object'},
      sideEffect: false,
      riskLevel: ToolRiskLevel.safe,
    ),
    functionCall: FunctionCall(
      id: 'call-1',
      name: 'read_file',
      arguments: <String, dynamic>{'path': '/tmp/example.txt'},
    ),
    workspace: null,
  );
}

final class _FakeDecisionModel implements DecisionModel {
  final String? choice;
  final double confidence;
  final Object? error;
  Object? state;

  _FakeDecisionModel({this.choice, this.confidence = 0.9, this.error});

  @override
  Future<system_one.SystemOneResult> systemOne({
    required Object? state,
    required Map<String, system_one.SystemOneQuestion> questions,
    String? model,
    Duration? timeout,
    system_one.SystemOneRetryPolicy? retry,
    Future<void>? cancellation,
  }) async {
    this.state = state;
    if (error != null) throw error!;
    final selected = choice!;
    return system_one.SystemOneResult(
      model: model ?? 'decision-model',
      answers: <String, system_one.SystemOneAnswer>{
        'authorization': system_one.SystemOneChoiceAnswer(
          choice: selected,
          confidence: confidence,
          probabilities: <String, double>{selected: confidence},
          raw: <String, Object?>{'choice': selected},
        ),
      },
      usage: const system_one.SystemOneUsage(inputTokens: 1, outputTokens: 1),
      raw: const <String, Object?>{},
    );
  }

  @override
  void close() {}
}

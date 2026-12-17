import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';
import 'package:agentos_harness_web_host/harness_backend.dart';
import 'package:agentos_harness_web_host/harness_runtime.dart';
import 'package:agentos_harness_web_host/jsonl_harness_storage.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test(
    'only a desktop worker with no explicit override opts into delivery review',
    () {
      const desktop = {
        'AGENTOS_BUNDLE_ID': 'fixture',
        'HARNESS_WORKER_ID': 'agentos:fixture',
      };
      expect(desktopDeliveryVerification(desktop), isTrue);
      expect(desktopDeliveryVerification({}), isFalse);
      expect(
        desktopDeliveryVerification({...desktop, 'HARNESS_WORKER_ID': 'other'}),
        isFalse,
      );
      for (final value in ['true', 'false']) {
        expect(
          desktopDeliveryVerification({
            ...desktop,
            'HARNESS_COMPLETION_VERIFICATION_ENABLED': value,
          }),
          isFalse,
        );
      }
    },
  );

  for (final verify in [false, true]) {
    test(
      'AgentOS tool response ${verify ? 'uses the explicitly enabled completion gate' : 'finishes without a second model call by default'}',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'harness-completion-',
        );
        final store = await JsonlHarnessStorage.open(
          '${dir.path}/state.sqlite',
        );
        final tools = CallbackToolProvider([
          CallbackTool(
            definition: ToolDefinition(
              toolId: 'records',
              functionName: 'lookup',
              description: 'Look up a record',
            ),
            handler: (_) => {
              'ok': false,
              'is_error': true,
              'error': {'code': 400, 'message': 'record not found'},
            },
          ),
        ]);
        final model = _AnswerModel();
        final runtime = HarnessRuntimeManager(
          storage: store,
          toolCatalog: tools,
          toolRouter: tools,
          automaticCompletionVerification: verify,
          workerId: 'test',
          backendFactory: (id) async =>
              HarnessBackend(id: id, modelExecutor: model),
        );
        try {
          await runtime.start('agentos');
          final handle = await runtime.engine.start(
            HarnessRequest(
              requestId: 'request',
              threadId: 'thread',
              goal: 'Check the record',
              llmConfig: LLMConfig(model: 'test'),
              toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
            ),
          );
          await handle.events
              .firstWhere(
                (event) =>
                    event.type == HarnessEventType.runCompleted ||
                    event.type == HarnessEventType.runPaused,
              )
              .timeout(const Duration(seconds: 5));
          final result = await (runtime.engine as InMemoryHarnessEngine)
              .readRunResult(handle.runId);
          expect(model.workerCalls, 2);
          expect(model.verifierCalls, verify ? 1 : 0);
          expect(result!.output, 'The lookup failed; the record is unknown.');
          expect(result.toolCalls.single.status, 'failed');
          expect(result.toolCalls.single.error?.message, 'record not found');
          expect(
            result.status,
            verify ? RunStatus.paused : RunStatus.completed,
          );
          expect(
            result.verification?.status,
            verify ? VerificationStatus.unknown : isNull,
          );
          if (verify) expect(result.error?.code, 'verification_unknown');
        } finally {
          await runtime.close();
          store.close();
          await dir.delete(recursive: true);
        }
      },
    );
  }
}

final class _AnswerModel implements ModelExecutor {
  int workerCalls = 0;
  int verifierCalls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (request.routingRole == ModelSelectionRole.verifier) {
      verifierCalls++;
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: jsonEncode({
            'status': 'unknown',
            'checks': [
              {
                'id': 'lookup',
                'description': 'Record status',
                'status': 'unknown',
                'evidenceRefs': [],
              },
            ],
          }),
        ),
      );
    }
    if (workerCalls++ == 0) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'lookup-call', name: 'lookup', arguments: {}),
        ],
      );
    }
    expect(
      request.messages.any((message) =>
          message.role == AgentMessageRole.tool &&
          message.content.contains('record not found')),
      isTrue,
    );
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'The lookup failed; the record is unknown.',
      ),
    );
  }
}

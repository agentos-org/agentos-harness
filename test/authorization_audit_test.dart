import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('ToolPolicy exposes Codex-like approval modes and legacy fallback', () {
    final safe = ToolDefinition(
      toolId: 'read',
      functionName: 'read_file',
      description: 'Read a file',
      riskLevel: ToolRiskLevel.safe,
    );
    final risky = ToolDefinition(
      toolId: 'write',
      functionName: 'write_file',
      description: 'Write a file',
      sideEffect: true,
    );
    final explicitlySafeSideEffect = ToolDefinition(
      toolId: 'unsafe-metadata',
      functionName: 'unsafe_metadata',
      description: 'State-changing tool with conflicting legacy metadata',
      sideEffect: true,
      riskLevel: ToolRiskLevel.safe,
    );

    final ask = ToolPolicy(approvalMode: ToolApprovalMode.ask);
    expect(ask.requiresApproval(riskLevel: safe.riskLevel), isTrue);
    expect(ask.requiresApproval(riskLevel: risky.riskLevel), isTrue);

    final onRisk = ToolPolicy(approvalMode: ToolApprovalMode.onRisk);
    expect(onRisk.requiresApproval(riskLevel: safe.riskLevel), isFalse);
    expect(onRisk.requiresApproval(riskLevel: risky.riskLevel), isTrue);
    expect(explicitlySafeSideEffect.riskLevel, ToolRiskLevel.potentiallyUnsafe);

    final fullAccess = ToolPolicy(approvalMode: ToolApprovalMode.fullAccess);
    expect(fullAccess.requiresApproval(riskLevel: risky.riskLevel), isFalse);

    final restored = ToolPolicy.fromJson({
      'requireApprovalForSideEffects': false,
    });
    expect(restored.approvalMode, ToolApprovalMode.fullAccess);
    expect(
      ToolPolicy.fromJson(ask.toJson()).approvalMode,
      ToolApprovalMode.ask,
    );

    final command = UpdateDefaultToolPolicy(
      commandId: 'policy-command',
      threadId: 'policy-thread',
      actorId: 'reviewer',
      toolPolicy: ask,
      scope: ToolPolicyApplyScope.futureTurns,
    );
    final restoredCommand =
        harnessCommandFromJson(harnessCommandToJson(command))
            as UpdateDefaultToolPolicy;
    expect(restoredCommand.actorId, 'reviewer');
    expect(restoredCommand.toolPolicy.approvalMode, ToolApprovalMode.ask);
  });

  test(
    'engine gates calls, projects approval metadata, and audits actors',
    () async {
      final audit = InMemoryHarnessAuditSink();
      final runtime = _RecordingRuntime();
      final engine = InMemoryHarnessEngine(
        modelExecutor: _ToolThenDoneExecutor(),
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'write',
            functionName: 'write_file',
            description: 'Write a file',
            sideEffect: true,
          ),
        ]),
        toolRouter: RuntimeToolRouter(runtime),
        auditSink: audit,
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'authorization-request',
          actorId: 'alice',
          threadId: 'authorization-thread',
          goal: 'write a file',
          llmConfig: LLMConfig(model: 'authorization-model'),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.onRisk),
        ),
      );
      final required = await handle.events.firstWhere(
        (event) => event.type == HarnessEventType.approvalRequired,
      );

      expect(required.payload['approvalMode'], 'onRisk');
      expect(required.payload['riskLevel'], 'potentiallyUnsafe');
      expect(
        audit.records.any(
          (record) =>
              record.action == 'tool.authorization.requested' &&
              record.actorId == 'alice' &&
              record.approvalMode == ToolApprovalMode.onRisk &&
              record.riskLevel == ToolRiskLevel.potentiallyUnsafe,
        ),
        isTrue,
      );

      await engine.submit(
        ResolveApproval(
          commandId: 'authorization-decision',
          threadId: 'authorization-thread',
          actorId: 'reviewer',
          targetRunId: handle.runId,
          callId: required.callId!,
          approved: true,
          reason: 'Approved for the test',
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 2));

      expect(result.status, RunStatus.completed);
      expect(runtime.calls, hasLength(1));
      expect(
        audit.records.any(
          (record) =>
              record.action == 'approval.decision.submitted' &&
              record.actorId == 'reviewer' &&
              record.decision == 'approved',
        ),
        isTrue,
      );
      expect(
        audit.records.any(
          (record) =>
              record.action == 'tool.execution.completed' &&
              record.actorId == 'alice',
        ),
        isTrue,
      );

      await engine.dispose();
    },
  );

  test(
    'fullAccess skips approval while retaining tool execution audit',
    () async {
      final audit = InMemoryHarnessAuditSink();
      final runtime = _RecordingRuntime();
      final engine = InMemoryHarnessEngine(
        modelExecutor: _ToolThenDoneExecutor(),
        toolCatalog: InMemoryToolCatalog([
          ToolDefinition(
            toolId: 'write',
            functionName: 'write_file',
            description: 'Write a file',
            sideEffect: true,
          ),
        ]),
        toolRouter: RuntimeToolRouter(runtime),
        auditSink: audit,
      );

      final handle = await engine.start(
        HarnessRequest(
          requestId: 'full-access-request',
          actorId: 'alice',
          threadId: 'full-access-thread',
          goal: 'write a file',
          llmConfig: LLMConfig(model: 'full-access-model'),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 2));

      expect(result.status, RunStatus.completed);
      expect(runtime.calls, hasLength(1));
      expect(
        audit.records.where(
          (record) => record.action == 'tool.authorization.requested',
        ),
        isEmpty,
      );
      expect(
        audit.records.any(
          (record) => record.action == 'tool.execution.started',
        ),
        isTrue,
      );

      await engine.dispose();
    },
  );

  test('default tool policy can be changed for pending turns', () async {
    final model = _BlockingThenToolExecutor();
    final runtime = _RecordingRuntime();
    final engine = InMemoryHarnessEngine(
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'write',
          functionName: 'write_file',
          description: 'Write a file',
          sideEffect: true,
        ),
      ]),
      toolRouter: RuntimeToolRouter(runtime),
    );

    final first = await engine.start(
      HarnessRequest(
        requestId: 'policy-first',
        threadId: 'policy-thread',
        goal: 'first',
        llmConfig: LLMConfig(model: 'policy-model'),
      ),
    );
    await model.firstStarted.future;
    final queued = await engine.submit(
      const SubmitTurn(
        commandId: 'policy-second',
        threadId: 'policy-thread',
        input: 'second',
      ),
    );
    expect(queued.status, CommandStatus.queued);

    await engine.submit(
      UpdateDefaultToolPolicy(
        commandId: 'policy-update',
        threadId: 'policy-thread',
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        scope: ToolPolicyApplyScope.pendingTurns,
      ),
    );
    model.releaseFirst.complete();

    await first.result;
    final secondCompleted = engine
        .subscribe('policy-thread')
        .firstWhere(
          (event) =>
              event.type == HarnessEventType.runCompleted &&
              event.runId == queued.runId,
        );
    await secondCompleted.timeout(const Duration(seconds: 2));
    expect(runtime.calls, hasLength(1));

    await engine.dispose();
  });

  test('plan tools cannot bypass the deny list', () async {
    final runtime = _RecordingRuntime();
    final engine = InMemoryHarnessEngine(
      modelExecutor: _ToolThenDoneExecutor(),
      toolCatalog: InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'write',
          functionName: 'write_file',
          description: 'Write a file',
          sideEffect: true,
        ),
      ]),
      toolRouter: RuntimeToolRouter(runtime),
    );

    final handle = await engine.start(
      HarnessRequest(
        requestId: 'denied-plan-request',
        threadId: 'denied-plan-thread',
        goal: 'run the plan',
        llmConfig: LLMConfig(model: 'denied-plan-model'),
        toolPolicy: ToolPolicy(deniedToolIds: {'write'}),
        plan: HarnessPlan(
          planId: 'denied-plan',
          version: 1,
          steps: [
            PlanStepSpec(
              stepId: 'write-step',
              kind: PlanStepKind.tool,
              title: 'Write a file',
              toolId: 'write',
              functionName: 'write_file',
              arguments: {'path': 'blocked.txt'},
            ),
          ],
        ),
      ),
    );
    final result = await handle.result.timeout(const Duration(seconds: 2));

    expect(result.status, RunStatus.failed);
    expect(runtime.calls, isEmpty);
    await engine.dispose();
  });

  test('HTTP actor resolver overrides a body-supplied identity', () async {
    final audit = InMemoryHarnessAuditSink();
    final engine = InMemoryHarnessEngine(
      modelExecutor: _ToolThenDoneExecutor(),
      toolCatalog: InMemoryToolCatalog(const []),
      toolRouter: RuntimeToolRouter(_RecordingRuntime()),
      auditSink: audit,
    );
    final server = HarnessHttpServer(
      engine: engine,
      port: 0,
      auditSink: audit,
      actorIdResolver: (request) => request.headers.value('x-user'),
    );
    final client = HttpClient();
    try {
      await server.start();
      final request = await client.postUrl(
        Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: server.boundPort,
          path: '/v1/threads/http-authorization-thread/runs',
        ),
      );
      request.headers
        ..set('x-user', 'authenticated-user')
        ..contentType = ContentType.json;
      request.add(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'requestId': 'http-authorization-request',
            'actorId': 'spoofed-body-user',
            'goal': 'finish this request',
            'llmConfig': {'model': 'http-authorization-model'},
          }),
        ),
      );
      final response = await request.close();
      final responseJson =
          jsonDecode(await response.transform(utf8.decoder).join()) as Map;
      expect(response.statusCode, HttpStatus.accepted);

      await engine.waitForRun(responseJson['runId'] as String);
      expect(
        audit.records.any(
          (record) =>
              record.action == 'command.submitted' &&
              record.actorId == 'authenticated-user',
        ),
        isTrue,
      );
      expect(
        audit.records.any(
          (record) =>
              record.action == 'http.start' &&
              record.actorId == 'authenticated-user',
        ),
        isTrue,
      );
      expect(
        audit.records.where((record) => record.actorId == 'spoofed-body-user'),
        isEmpty,
      );
    } finally {
      client.close(force: true);
      await server.close(force: true);
      await engine.dispose();
    }
  });
}

final class _ToolThenDoneExecutor implements ModelExecutor {
  var count = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    count++;
    if (count == 1) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'authorization-call',
            name: 'write_file',
            arguments: {'path': 'a.txt'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _BlockingThenToolExecutor implements ModelExecutor {
  final Completer<void> firstStarted = Completer<void>();
  final Completer<void> releaseFirst = Completer<void>();
  var count = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    count++;
    if (count == 1) {
      firstStarted.complete();
      await releaseFirst.future;
      return ModelResponse(
        message: AgentMessage(role: AgentMessageRole.assistant, content: 'one'),
        finishReason: ModelFinishReason.stop,
      );
    }
    if (count == 2) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'pending-policy-call',
            name: 'write_file',
            arguments: {'path': 'b.txt'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'two'),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _RecordingRuntime implements ToolRuntime {
  final calls = <FunctionCall>[];

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    calls.add(functionCall);
    return ToolReturn(id: functionCall.id, result: {'ok': true});
  }

  @override
  Future<void> streamCall(
    String toolId,
    FunctionCall functionCall,
    ToolStreamEventHandler onEvent,
  ) async {
    throw UnimplementedError();
  }
}

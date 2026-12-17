import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  for (final describe in [false, true]) {
    test(
      'full discovery activation rotates oldest functions (describe=$describe)',
      () async {
        final model = _RotatingDiscoveryModel(describe);
        final result = await const HarnessAgentLoop().run(
          AgentLoopRequest(
            goal: 'find tools',
            llmConfig: LLMConfig(model: 'test'),
            limits: const RunLimits(maxExposedTools: 4),
            toolDiscoveryPolicy: ToolDiscoveryPolicy(
              maxActivatedTools: 2,
              exposeDescribeTool: describe,
            ),
          ),
          contextManager: const BudgetedContextManager(),
          modelExecutor: model,
          toolCatalog: InMemoryToolCatalog([
            for (final name in ['alpha', 'beta', 'gamma'])
              tool(name, name, description: name),
          ]),
          toolSelector: const BudgetedToolSelector(),
          toolRouter: _EnvelopeRouter(),
          events: (_) async {},
        );
        expect(result.error, isNull);
        expect(model.lastTools, contains('gamma'));
        final outputs = result.messages
            .where((m) => m.role == AgentMessageRole.tool)
            .map((m) => jsonDecode(m.content) as Map)
            .toList();
        final last = outputs.last;
        if (describe) {
          expect(last['activated'], true);
        } else {
          expect((last['matches'] as List).first['activated'], true);
          expect(last['activatedFunctionNames'], ['gamma']);
        }
      },
    );
  }

  test('context preserves complete recent pairs and excludes synthetic observations', () {
    final context = SelectionContext.fromMessages(
      [
        AgentMessage(role: AgentMessageRole.user, content: 'Old task ' * 300),
        AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'Old answer ' * 300,
        ),
        AgentMessage(role: AgentMessageRole.user, content: 'Which account?'),
        AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'Use the blue account.',
        ),
        AgentMessage(role: AgentMessageRole.user, content: 'Export its report'),
        AgentMessage(
          role: AgentMessageRole.user,
          content: 'image observation',
          metadata: {'harnessToolImages': true},
        ),
      ],
      instruction: 'Export its report',
      maxBytes: 900,
    );
    expect(context['recentConversation'], [
      {'role': 'user', 'content': 'Which account?'},
      {'role': 'assistant', 'content': 'Use the blue account.'},
      {'role': 'user', 'content': 'Export its report'},
    ]);
    expect(utf8.encode(jsonEncode(context)).length, lessThanOrEqualTo(900));
    expect((context['contextAudit'] as Map)['omittedHistoryGroups'], 1);
    expect(jsonEncode(context), isNot(contains('image observation')));
  });

  test(
    'oversized multilingual intent is explicitly truncated within byte budget',
    () {
      final context = SelectionContext.fromMessages(
        [],
        instruction: '查阅😀记录' * 1000,
        maxBytes: 512,
      );
      expect(utf8.encode(jsonEncode(context)).length, lessThanOrEqualTo(512));
      expect((context['contextAudit'] as Map)['instructionTruncated'], true);
      expect(
        (context['recentConversation'] as List).last['content'],
        context['goal'],
      );
      expect((context['goal'] as String).contains('\uFFFD'), false);
    },
  );

  test(
    'discovery admits zero results and never fills with unrelated functions',
    () {
      final catalog = ToolCatalogSnapshot(
        tools: [
          tool('one', 'weather', description: 'Forecast temperature'),
          tool('two', 'calendar', description: 'Read events'),
        ],
        createdAt: DateTime.utc(2026),
      );
      final result = ToolDiscovery.search(
        catalog: catalog,
        query: 'zzzzzz',
        policy: ToolPolicy(),
      );
      expect(result.matches, isEmpty);
      expect(result.hasMore, false);
    },
  );

  test(
    'function pinning does not pin sibling functions from the same service',
    () async {
      final catalog = ToolCatalogSnapshot(
        tools: [
          tool('shared', 'unrelated'),
          tool('shared', 'wanted'),
          tool('other', 'other'),
        ],
        createdAt: DateTime.utc(2026),
      );
      final selected = await const IndexedToolSelector().select(
        ToolSelectionRequest(
          goal: 'zzzz',
          catalog: catalog,
          policy: ToolPolicy(),
          limits: RunLimits(maxExposedTools: 1),
          pinnedFunctionNames: {'wanted'},
        ),
      );
      expect(selected.tools.single.functionName, 'wanted');
    },
  );

  test('nested conditional targets, references, arrays and numeric bounds are checked', () {
    final definition = tool(
      'generic',
      'action',
      schema: {
        'type': 'object',
        r'$defs': {
          'target': {
            'type': 'object',
            'required': ['kind'],
            'properties': {
              'kind': {
                'enum': ['resource', 'global'],
              },
              'id': {'type': 'integer', 'minimum': 1},
            },
            'if': {
              'properties': {
                'kind': {'const': 'resource'},
              },
              'required': ['kind'],
            },
            'then': {
              'required': ['id'],
            },
          },
        },
        'properties': {
          'target': {r'$ref': r'#/$defs/target'},
          'keys': {
            'type': 'array',
            'minItems': 1,
            'items': {'type': 'string'},
          },
        },
        'required': ['target', 'keys'],
      },
    );
    const validator = ToolArgumentValidator();
    expect(
      validator.validate(definition, {
        'target': {'kind': 'resource'},
        'keys': ['a'],
      }),
      contains('id'),
    );
    expect(
      validator.validate(definition, {
        'target': {'kind': 'resource', 'id': 0},
        'keys': ['a'],
      }),
      contains('minimum'),
    );
    expect(
      validator.validate(definition, {
        'target': {'kind': 'global'},
        'keys': [42],
      }),
      contains('string'),
    );
    expect(
      validator.validate(definition, {
        'target': {'kind': 'resource', 'id': 2},
        'keys': ['a'],
      }),
      isNull,
    );
  });

  test('business error envelopes fail durable receipts while ordinary error data succeeds', () async {
    final store = InMemoryToolReceiptStore();
    final coordinator = ToolExecutionCoordinator(
      _EnvelopeRouter(),
      store: store,
    );
    const route = ToolRoute(toolId: 'generic', functionName: 'action');
    await expectLater(
      coordinator.execute(
        route,
        FunctionCall(id: 'failure', name: 'action', arguments: {'fail': true}),
      ),
      throwsA(isA<ToolResultFailure>()),
    );
    final receipt = await store.loadReceipt('failure');
    expect(receipt!.status, ToolReceiptStatus.failed);
    expect(receipt.error!.code, 'invalid_resource');
    expect(receipt.error!.retryable, false);
    expect(receipt.result!['is_error'], true);
    final success = await coordinator.execute(
      route,
      FunctionCall(id: 'success', name: 'action', arguments: {}),
    );
    expect(success.result['error'], 'ordinary business field');
  });

  test('explicitly marked RPC failures retain their message; unmarked business data remains data', () {
    final payload = <String, dynamic>{
      'ok': false,
      'error': {'code': 400, 'message': 'record not found'},
    };
    expect(() => ToolResultFailure.check(payload), returnsNormally);
    try {
      ToolResultFailure.check({...payload, 'is_error': true});
      fail('Expected a marked tool failure');
    } on ToolResultFailure catch (failure) {
      expect(failure.error.message, 'record not found');
      expect(failure.error.details['response'], containsPair('is_error', true));
    }
  });

  test('host verified read contracts bypass classification without granting sibling mutations', () async {
    final classifier = _Classifier();
    final read = tool(
      'shared',
      'alpha',
      grant: TrustedReadAuthorization(
        policyId: 'bounded-resource',
        revision: '1',
        verify: (args, workspace) => args['resource'] == 'owned',
      ),
    );
    final events = InMemoryEventBus();
    final engine = InMemoryHarnessEngine(
      eventBus: events,
      modelExecutor: _CallsModel(),
      toolCatalog: InMemoryToolCatalog([read]),
      toolRouter: _EnvelopeRouter(),
      toolAuthorizationClassifier: classifier,
    );
    addTearDown(engine.dispose);
    final handle = await engine.start(
      HarnessRequest(
        requestId: 'trusted',
        threadId: 'trusted',
        goal: 'Read owned resource',
        llmConfig: LLMConfig(model: 'test'),
        toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.systemOne),
      ),
    );
    expect(
      (await handle.result.timeout(const Duration(seconds: 3))).status,
      RunStatus.completed,
    );
    expect(classifier.calls, 0);
    expect(
      events
          .history('trusted')
          .where((e) => e.type == HarnessEventType.approvalRequired),
      isEmpty,
    );
    final auth = events
        .history('trusted')
        .firstWhere((e) => e.type == HarnessEventType.toolAuthorizationDecided);
    expect(auth.payload['reason'], contains('bounded-resource@1'));
  });

  test(
    'automatic steering only applies to the bound running Trust run',
    () async {
      final model = _BlockingModel();
      final decider = _RevisionCapturingDecider();
      final engine = InMemoryHarnessEngine(
        automaticSteeringEnabled: true,
        steeringDecider: decider,
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: _EnvelopeRouter(),
      );
      addTearDown(() async {
        model.release.complete();
        await engine.dispose();
      });
      final run = await engine.start(
        HarnessRequest(
          requestId: 'auto',
          threadId: 'auto',
          goal: 'Old goal',
          llmConfig: LLMConfig(model: 'test'),
          decisionModelConfig: DecisionModelConfig(modelId: 'decision'),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        ),
      );
      await model.started.future;
      Future<CommandReceipt> steer(String id, String target) async {
        await engine.decideSteering(
          SteeringDecisionRequest(
            threadId: 'auto',
            runId: target,
            newMessage: 'New goal',
          ),
        );
        return engine.submit(
          SubmitTurn(
            commandId: id,
            threadId: 'auto',
            input: 'New goal',
            queueMode: TurnQueueMode.steer,
            runId: target,
            state: {
              'automaticSteering': true,
              'dispatchDecision': {'contextRevision': decider.revision},
            },
          ),
        );
      }

      expect(
        (await steer('stale', 'different-run')).status,
        CommandStatus.rejected,
      );
      expect(
        (await steer('stale', 'different-run')).status,
        CommandStatus.rejected,
      );
      Future<void> setMode(String id, ToolApprovalMode mode) async {
        await engine.submit(
          UpdateDefaultToolPolicy(
            commandId: id,
            threadId: 'auto',
            toolPolicy: ToolPolicy(approvalMode: mode),
            scope: ToolPolicyApplyScope.currentAndFutureTurns,
          ),
        );
      }

      await setMode('review', ToolApprovalMode.systemOne);
      expect(
        (await steer('reviewed', run.runId)).status,
        CommandStatus.rejected,
      );
      await setMode('trust', ToolApprovalMode.fullAccess);
      final accepted = await steer('correct', run.runId);
      expect(accepted.status, CommandStatus.accepted);
      expect(accepted.runId, run.runId);
      expect(
        (await run.result.timeout(const Duration(seconds: 3))).status,
        RunStatus.completed,
      );
      expect((await steer('late', run.runId)).status, CommandStatus.rejected);
      expect(
        (await steer('correct', run.runId)).status,
        CommandStatus.duplicate,
      );
    },
  );

  test(
    'manual Steer reaches a running task before its acceptance event',
    () async {
      final model = _StreamingSteerModel();
      final events = _SteerObservingBus();
      final engine = InMemoryHarnessEngine(
        eventBus: events,
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: _EnvelopeRouter(),
      );
      addTearDown(() async {
        model.finishOldRequest.complete();
        model.finishCancellation.complete();
        await engine.dispose();
      });
      final run = await engine.start(
        HarnessRequest(
          requestId: 'manual',
          threadId: 'manual',
          goal: 'Old direction',
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      await model.started.future;
      events.onSteerAccepted = () async {
        final snapshot = await engine.readThread('manual');
        expect(
          snapshot!.messages.any(
            (message) => message.content == 'New direction',
          ),
          isTrue,
        );
      };
      final receipt = await engine.submit(
        SubmitTurn(
          commandId: 'manual-steer',
          threadId: 'manual',
          input: 'New direction',
          queueMode: TurnQueueMode.steer,
          runId: run.runId,
        ),
      );
      expect(receipt.status, CommandStatus.accepted);
      expect(receipt.runId, run.runId);
      final next = await model.redirected.future.timeout(
        const Duration(seconds: 1),
      );
      expect(model.finishOldRequest.isCompleted, isFalse);
      expect(model.finishCancellation.isCompleted, isFalse);
      expect(
        next.messages.map((message) => message.content),
        containsAll([
          'Old direction',
          '[Interrupted draft from the previous direction]\nvisible partial answer',
          'New direction',
        ]),
      );
      expect(
        next.messages.any(
          (message) => message.content.contains('private reasoning'),
        ),
        isFalse,
      );
      await model.sendLateChunk!();
      expect(
        events._delegate
            .history('manual')
            .any((event) => event.payload['text'] == 'late old output'),
        isFalse,
      );
      expect(
        (await run.result.timeout(const Duration(seconds: 3))).status,
        RunStatus.completed,
      );
    },
  );

  test('steering a paused run resumes the same run and delivers the new instruction', () async {
    final model = _BlockingModel();
    final events = InMemoryEventBus();
    final engine = InMemoryHarnessEngine(
      eventBus: events,
      modelExecutor: model,
      toolCatalog: InMemoryToolCatalog([]),
      toolRouter: _EnvelopeRouter(),
    );
    addTearDown(() async {
      if (!model.release.isCompleted) model.release.complete();
      await engine.dispose();
    });
    final run = await engine.start(
      HarnessRequest(
        requestId: 'paused',
        threadId: 'paused',
        goal: 'Old direction',
        llmConfig: LLMConfig(model: 'test'),
      ),
    );
    await model.started.future;
    final paused = engine
        .subscribe('paused')
        .firstWhere((e) => e.type == HarnessEventType.runPaused);
    await engine.submit(
      PauseRun(commandId: 'pause', threadId: 'paused', targetRunId: run.runId),
    );
    await paused.timeout(const Duration(seconds: 3));
    final receipt = await engine.submit(
      SubmitTurn(
        commandId: 'steer',
        threadId: 'paused',
        input: 'New direction',
        queueMode: TurnQueueMode.steer,
      ),
    );
    expect(receipt.status, CommandStatus.accepted);
    expect(receipt.runId, run.runId);
    final snapshot = await engine.readThread('paused');
    final steered = snapshot!.messages
        .where((message) => message.content == 'New direction')
        .toList();
    expect(steered, hasLength(1));
    expect(steered.single.metadata['harnessRunId'], run.runId);
    expect(steered.single.metadata['harnessTurnId'], isNotNull);

    expect(
      (await run.result.timeout(const Duration(seconds: 3))).status,
      RunStatus.completed,
    );
    expect(
      model.requests.last.messages
          .where((message) => message.role == AgentMessageRole.user)
          .last
          .content,
      'New direction',
    );
    expect(
      model.requests.last.messages.where(
        (message) => message.metadata['harnessSteer'] == true,
      ),
      hasLength(1),
    );
    expect(
      model.requests.last.messages.any(
        (m) => m.role == AgentMessageRole.user && m.content == 'New direction',
      ),
      true,
    );
    expect(
      events
          .history('paused')
          .where((e) => e.type == HarnessEventType.runResumed),
      hasLength(1),
    );
  });

  test(
    'exhausted discovery is removed from subsequent model requests',
    () async {
      final model = _DiscoveryModel();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: InMemoryToolCatalog([]),
        toolRouter: _EnvelopeRouter(),
      );
      addTearDown(engine.dispose);
      final run = await engine.start(
        HarnessRequest(
          requestId: 'budget',
          threadId: 'budget',
          goal: 'Find a capability',
          llmConfig: LLMConfig(model: 'test'),
        ),
      );
      expect(
        (await run.result.timeout(const Duration(seconds: 3))).status,
        RunStatus.completed,
      );
      expect(model.calls, 9);
      expect(model.lastTools, isNot(contains(harnessSearchToolsFunctionName)));
    },
  );
}

ToolDefinition tool(
  String id,
  String name, {
  String description = '',
  Map<String, Object?> schema = const {},
  TrustedReadAuthorization? grant,
}) => ToolDefinition(
  toolId: id,
  functionName: name,
  description: description,
  inputSchema: schema,
  readAuthorization: grant,
);

class _EnvelopeRouter implements ToolRouter {
  @override
  Future<ToolReturn> execute(ToolRoute route, FunctionCall call) async =>
      ToolReturn(
        id: call.id,
        result: call.arguments['fail'] == true
            ? {
                'is_error': true,
                'error_code': 'invalid_resource',
                'text': 'Resource unavailable',
              }
            : {'error': 'ordinary business field'},
      );
}

class _CallsModel implements ModelExecutor {
  var calls = 0;
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (calls++ == 0)
      return ModelResponse(
        message: AgentMessage(role: AgentMessageRole.assistant),
        functionCalls: [
          FunctionCall(
            id: 'read',
            name: 'alpha',
            arguments: {'resource': 'owned'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    return done();
  }
}

class _Classifier implements ToolAuthorizationClassifier {
  var calls = 0;
  @override
  Future<ToolAuthorizationResult> classify({
    required DecisionModelConfig decisionModel,
    required String instruction,
    required ToolDefinition tool,
    required FunctionCall functionCall,
    required WorkspaceExecutionContext? workspace,
  }) async {
    calls++;
    return const ToolAuthorizationResult(
      outcome: ToolAuthorizationOutcome.uncertain,
      reason: 'unknown',
    );
  }
}

class _StreamingSteerModel implements ModelExecutor, CancellableModelExecutor {
  final started = Completer<void>();
  final redirected = Completer<ModelRequest>();
  final finishOldRequest = Completer<void>();
  final finishCancellation = Completer<void>();
  Future<void> Function()? sendLateChunk;

  @override
  Future<void> cancel(ModelRequest request) => finishCancellation.future;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (started.isCompleted) {
      redirected.complete(request);
      return done();
    }
    Future<void> chunk(String id, Map<String, Object?> payload) => events(
      HarnessEvent(
        eventId: id,
        threadId: request.threadId!,
        runId: request.runId,
        turnId: request.turnId,
        sequence: 0,
        timestamp: DateTime.now().toUtc(),
        type: HarnessEventType.agentChunk,
        lifecycle: EventLifecycle.delta,
        payload: payload,
      ),
    );
    await chunk('reasoning', {
      'kind': 'reasoning',
      'text': 'private reasoning',
    });
    await chunk('partial', {'text': 'visible partial answer'});
    sendLateChunk = () => chunk('late', {'text': 'late old output'});
    started.complete();
    await finishOldRequest.future;
    return done();
  }
}

class _BlockingModel implements ModelExecutor {
  final started = Completer<void>();
  final release = Completer<void>();
  final requests = <ModelRequest>[];
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    if (requests.length == 1) {
      started.complete();
      await release.future;
    }
    return done();
  }
}

class _DiscoveryModel implements ModelExecutor {
  var calls = 0;
  List<String> lastTools = [];
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    lastTools = request.tools.map((t) => t.functionName).toList();
    calls++;
    if (calls <= 8)
      return ModelResponse(
        message: AgentMessage(role: AgentMessageRole.assistant),
        functionCalls: [
          FunctionCall(
            id: 'search-$calls',
            name: harnessSearchToolsFunctionName,
            arguments: {'query': 'missing'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    return done();
  }
}

ModelResponse done() => ModelResponse(
  message: AgentMessage(role: AgentMessageRole.assistant, content: 'done'),
  finishReason: ModelFinishReason.stop,
);

class _RotatingDiscoveryModel implements ModelExecutor {
  final bool describe;
  _RotatingDiscoveryModel(this.describe);
  int calls = 0;
  List<String> lastTools = [];
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    lastTools = request.tools.map((t) => t.functionName).toList();
    if (calls >= 3) return done();
    final name = ['alpha', 'beta', 'gamma'][calls++];
    return ModelResponse(
      functionCalls: [
        FunctionCall(
          id: 'discover-$calls',
          name: describe
              ? harnessDescribeToolFunctionName
              : harnessSearchToolsFunctionName,
          arguments: describe
              ? {'functionName': name}
              : {'query': name, 'limit': 1},
        ),
      ],
      finishReason: ModelFinishReason.toolCall,
    );
  }
}

class _SteerObservingBus implements EventBus {
  final _delegate = InMemoryEventBus();
  Future<void> Function()? onSteerAccepted;

  @override
  Stream<HarnessEvent> subscribe(String threadId, {int afterSequence = 0}) =>
      _delegate.subscribe(threadId, afterSequence: afterSequence);

  @override
  Future<void> publish(HarnessEvent event) async {
    if (event.type == HarnessEventType.commandAccepted &&
        event.payload['queueMode'] == 'steer') {
      await onSteerAccepted?.call();
    }
    await _delegate.publish(event);
  }
}

final class _RevisionCapturingDecider implements SteeringDecider {
  String? revision;
  @override
  Future<SteeringDecisionResponse> decide(
    SteeringDecisionRequest request,
    SteeringRunContext context,
  ) async {
    revision = context.contextRevision;
    return const SteeringDecisionResponse(
      decision: 'steer',
      reason: 'explicit_current_task_change',
    );
  }
}

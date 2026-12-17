import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  final skills = [
    for (final name in ['list', 'load', 'read_resource'])
      ToolDefinition(
        toolId: 'harness.skills',
        functionName: 'harness_skills_$name',
        description: 'Manage skills: $name. ' * 16,
      ),
  ];
  final requiredTokens = skills.fold<int>(
    0,
    (total, tool) => total + tool.estimatedSchemaTokens,
  );

  test('required functions survive discovery and a persisted 继续 turn at 8192 tokens', () async {
    final video = ToolDefinition(
      toolId: 'remotion',
      functionName: 'video_create',
      description: 'Create a Remotion video',
    );
    ToolDefinition optionalTool(String padding) => ToolDefinition(
      toolId: 'templates',
      functionName: 'list_templates',
      description: 'List templates for Remotion',
      inputSchema: {'description': padding},
    );
    final searchTokens =
        ToolDiscovery.definitions().single.estimatedSchemaTokens;
    // On discovery, the old merge admitted both matches, leaving nine tokens.
    final otherTokens = searchTokens + video.estimatedSchemaTokens;
    final paddingTokens =
        8183 - otherTokens - optionalTool('').estimatedSchemaTokens;
    final templates = optionalTool('x' * (4 * paddingTokens));
    expect(otherTokens + templates.estimatedSchemaTokens, 8183);
    final catalog = InMemoryToolCatalog([...skills, video, templates]);
    final persistence = InMemoryHarnessPersistence();
    final runtime = _RecordingRuntime();
    final model = _DiscoveryModelExecutor(
      query: 'remotion',
      functionName: video.functionName,
      answer: 'Video created',
    );
    final first = InMemoryHarnessEngine(
      persistence: persistence,
      modelExecutor: model,
      toolCatalog: catalog,
      toolRouter: RuntimeToolRouter(runtime),
    );
    HarnessRequest turn(String id, String goal) => HarnessRequest(
      requestId: id,
      threadId: 'schema-budget',
      goal: goal,
      toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
      llmConfig: LLMConfig(model: 'test', contextWindowSize: 256000),
    );
    final run = await first.start(turn('first', 'Create an animation'));
    final firstResult = await run.result;
    final checkpoint = await persistence.loadCheckpoint('schema-budget');
    await first.dispose();

    final continuation = _ContinuationModelExecutor();
    final selector = _ContextRecordingSelector();
    final restored = await InMemoryHarnessEngine.restoreFrom(
      persistence: persistence,
      modelExecutor: continuation,
      toolCatalog: catalog,
      toolSelector: selector,
      toolRouter: RuntimeToolRouter(_RecordingRuntime()),
    );
    addTearDown(restored.dispose);
    final next = await restored.start(turn('next', '继续'));
    final nextResult = await next.result;
    expect(
      [firstResult.status, nextResult.status],
      [RunStatus.completed, RunStatus.completed],
      reason: '${firstResult.error?.message} / ${nextResult.error?.message}',
    );
    expect(model.requests, hasLength(3));
    expect(runtime.calls.single.name, video.functionName);
    expect(continuation.requests, hasLength(1));
    final saved =
        checkpoint!.transcript.first.metadata['harnessToolState'] as Map;
    final matches = [video.functionName, templates.functionName];
    expect(saved['activatedFunctionNames'], containsAll(matches));
    expect(selector.requests.single.pinnedFunctionNames, containsAll(matches));
    for (final request in [...model.requests, ...continuation.requests]) {
      expect(
        request.tools.map((tool) => tool.functionName),
        containsAll([
          ...skills.map((tool) => tool.functionName),
          harnessSearchToolsFunctionName,
        ]),
      );
      expect(
        request.tools.fold<int>(0, (sum, t) => sum + t.estimatedSchemaTokens),
        lessThanOrEqualTo(8192),
      );
    }
    for (final request in [
      ...model.requests.skip(1),
      ...continuation.requests,
    ]) {
      expect(
        request.tools.map((tool) => tool.functionName),
        contains(video.functionName),
      );
    }
  });

  for (final dimension in ['maxToolSchemaTokens', 'maxExposedTools']) {
    final capacity = dimension == 'maxToolSchemaTokens'
        ? requiredTokens
        : skills.length;
    Future<AgentLoopResult> runAtLimit(int limit, ModelExecutor model) =>
        const HarnessAgentLoop().run(
          AgentLoopRequest(
            goal: 'Run',
            llmConfig: LLMConfig(model: 'test'),
            limits: dimension == 'maxToolSchemaTokens'
                ? RunLimits(maxToolSchemaTokens: limit)
                : RunLimits(maxExposedTools: limit),
          ),
          contextManager: const BudgetedContextManager(),
          modelExecutor: model,
          toolCatalog: InMemoryToolCatalog(skills),
          toolSelector: const IndexedToolSelector(),
          toolRouter: RuntimeToolRouter(_RecordingRuntime()),
          events: (_) async {},
        );
    test(
      'required functions take priority over discovery at the $dimension boundary',
      () async {
        final model = _ContinuationModelExecutor();
        final result = await runAtLimit(capacity, model);
        expect(result.error, isNull);
        expect(
          model.requests.single.tools.map((tool) => tool.functionName),
          unorderedEquals(skills.map((tool) => tool.functionName)),
        );
      },
    );

    test(
      'reports missing required functions and the actual $dimension limit',
      () async {
        final model = _ContinuationModelExecutor();
        final limit = capacity - 1;
        final result = await runAtLimit(limit, model);
        final error = result.error!;
        expect(error.code, 'skill_required_tool_unavailable');
        expect(error.details['toolIds'], ['harness.skills']);
        expect(error.details['requiredSchemaTokens'], requiredTokens);
        expect(error.details['requiredFunctionCount'], skills.length);
        expect(error.details[dimension], limit);
        expect(error.message, contains(dimension));
        final missing =
            (error.details['missingFunctions'] as Map).entries.single;
        final tool = skills.singleWhere((t) => t.functionName == missing.key);
        expect(missing.value, tool.estimatedSchemaTokens);
        expect(error.message, contains(tool.functionName));
        expect(model.requests, isEmpty);
      },
    );
  }

  test(
    'discovered functions survive restart and obey current policy',
    () async {
      final persistence = InMemoryHarnessPersistence();
      final catalog = InMemoryToolCatalog([
        for (var index = 0; index < 5; index++)
          ToolDefinition(
            toolId: 'a-noise-$index',
            functionName: 'noise_$index',
            description: 'Unrelated',
          ),
        ToolDefinition(
          toolId: 'z-calendar',
          functionName: 'calendar_create_event',
          description: 'Create an event in a calendar',
          inputSchema: {
            'type': 'object',
            'properties': {
              'title': {'type': 'string'},
            },
          },
        ),
      ]);
      final engine = InMemoryHarnessEngine(
        persistence: persistence,
        modelExecutor: _DiscoveryModelExecutor(),
        toolCatalog: catalog,
        toolRouter: RuntimeToolRouter(_RecordingRuntime()),
      );
      final first = await engine.start(
        HarnessRequest(
          requestId: 'first',
          threadId: 'continuity',
          goal: 'Help with my schedule',
          llmConfig: LLMConfig(model: 'test'),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
          limits: RunLimits(maxExposedTools: 4),
        ),
      );
      expect((await first.result).status, RunStatus.completed);
      final checkpoint = await persistence.loadCheckpoint('continuity');
      expect(
        checkpoint!.transcript.first.metadata['harnessToolState'],
        isNotNull,
      );
      await engine.dispose();
      final model = _ContinuationModelExecutor();
      final selector = _ContextRecordingSelector();
      final restored = await InMemoryHarnessEngine.restoreFrom(
        persistence: persistence,
        modelExecutor: model,
        toolSelector: selector,
        toolCatalog: catalog,
        toolRouter: RuntimeToolRouter(_RecordingRuntime()),
      );
      final second = await restored.start(
        HarnessRequest(
          requestId: 'second',
          threadId: 'continuity',
          goal: '再帮我看看',
          llmConfig: LLMConfig(model: 'test'),
          limits: RunLimits(maxExposedTools: 3),
        ),
      );
      expect((await second.result).status, RunStatus.completed);
      expect(
        model.requests.last.tools.map((t) => t.functionName),
        contains('calendar_create_event'),
      );
      expect(
        selector.requests.last.context['originalTask'],
        'Help with my schedule',
      );
      expect(selector.requests.last.context['recentConversation'], isNotEmpty);
      expect(
        selector.requests.last.context['currentProgress'],
        'Calendar event created',
      );
      final third = await restored.start(
        HarnessRequest(
          requestId: 'third',
          threadId: 'continuity',
          goal: '再看看',
          llmConfig: LLMConfig(model: 'test'),
          limits: RunLimits(maxExposedTools: 3),
          toolPolicy: ToolPolicy(deniedToolIds: {'z-calendar'}),
        ),
      );
      expect((await third.result).status, RunStatus.completed);
      expect(
        model.requests.last.tools.map((t) => t.functionName),
        isNot(contains('calendar_create_event')),
      );
      await restored.dispose();
    },
  );

  test(
    'the model can search and call a tool that was not initially exposed',
    () async {
      final model = _DiscoveryModelExecutor();
      final runtime = _RecordingRuntime();
      final catalog = InMemoryToolCatalog([
        for (var index = 0; index < 4; index++)
          ToolDefinition(
            toolId: 'a-noise-$index',
            functionName: 'noise_$index',
            description: 'An unrelated capability',
          ),
        ToolDefinition(
          toolId: 'z-calendar',
          functionName: 'calendar_create_event',
          description: 'Create an event in a calendar',
          inputSchema: <String, Object?>{
            'type': 'object',
            'properties': <String, Object?>{
              'title': <String, Object?>{'type': 'string'},
            },
            'required': <String>['title'],
            'additionalProperties': false,
          },
        ),
      ]);

      final result = await const HarnessAgentLoop().run(
        AgentLoopRequest(
          threadId: 'discovery-thread',
          turnId: 'discovery-turn',
          runId: 'discovery-run',
          goal: 'Use the appropriate capability for this request',
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
          llmConfig: LLMConfig(model: 'test-model'),
          limits: const RunLimits(maxAgentTurns: 4, maxExposedTools: 4),
        ),
        contextManager: const BudgetedContextManager(),
        modelExecutor: model,
        toolCatalog: catalog,
        toolSelector: const IndexedToolSelector(),
        toolRouter: RuntimeToolRouter(runtime),
        events: (_) async {},
      );

      expect(result.error, isNull);
      expect(result.finalMessage?.content, 'Calendar event created');
      expect(runtime.calls.single.name, 'calendar_create_event');
      expect(
        model.requests.first.tools.map((tool) => tool.functionName),
        contains(harnessSearchToolsFunctionName),
      );
      expect(
        model.requests[1].tools.map((tool) => tool.functionName),
        contains('calendar_create_event'),
      );
      expect(
        result.toolCalls.map((call) => call.functionName),
        containsAll(<String>[
          harnessSearchToolsFunctionName,
          'calendar_create_event',
        ]),
      );
    },
  );

  test(
    'discovery never returns tools outside policy or Skill visibility',
    () async {
      final snapshot = await InMemoryToolCatalog([
        ToolDefinition(
          toolId: 'public',
          functionName: 'public_search',
          description: 'Search public documents',
        ),
        ToolDefinition(
          toolId: 'secret',
          functionName: 'secret_search',
          description: 'Search secret documents',
        ),
        ToolDefinition(
          toolId: 'offline',
          functionName: 'offline_search',
          description: 'Search unavailable documents',
          available: false,
        ),
      ]).snapshot();

      final result = ToolDiscovery.search(
        catalog: snapshot,
        query: 'search documents',
        policy: ToolPolicy(deniedToolIds: {'secret'}),
        allowedToolIds: {'public', 'secret', 'offline'},
      );

      expect(result.matches.map((tool) => tool.toolId), ['public']);
      expect(
        ToolDiscovery.find(
          catalog: snapshot,
          functionName: 'secret_search',
          policy: ToolPolicy(deniedToolIds: {'secret'}),
        ),
        isNull,
      );
    },
  );
}

final class _DiscoveryModelExecutor implements ModelExecutor {
  final requests = <ModelRequest>[];
  var _callCount = 0;
  final String query;
  final String functionName;
  final String answer;

  _DiscoveryModelExecutor({
    this.query = 'calendar event',
    this.functionName = 'calendar_create_event',
    this.answer = 'Calendar event created',
  });

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    _callCount++;
    if (_callCount == 1) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'discover-1',
            name: harnessSearchToolsFunctionName,
            arguments: {'query': query},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    if (_callCount == 2) {
      expect(
        request.tools.map((tool) => tool.functionName),
        contains(functionName),
      );
      return ModelResponse(
        functionCalls: [
          FunctionCall(
            id: 'calendar-1',
            name: functionName,
            arguments: {'title': 'Demo'},
          ),
        ],
        finishReason: ModelFinishReason.toolCall,
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: answer),
      finishReason: ModelFinishReason.stop,
    );
  }
}

final class _RecordingRuntime implements ToolRuntime {
  final calls = <FunctionCall>[];

  @override
  Future<ToolReturn> call(String toolId, FunctionCall functionCall) async {
    calls.add(functionCall);
    return ToolReturn(
      id: functionCall.id,
      result: <String, dynamic>{'toolId': toolId, 'ok': true},
    );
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

final class _ContextRecordingSelector implements ToolSelector {
  final requests = <ToolSelectionRequest>[];
  @override
  Future<SelectedToolSet> select(ToolSelectionRequest request) {
    requests.add(request);
    return const IndexedToolSelector().select(request);
  }
}

final class _ContinuationModelExecutor implements ModelExecutor {
  final requests = <ModelRequest>[];

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    requests.add(request);
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: 'Continued',
      ),
      finishReason: ModelFinishReason.stop,
    );
  }
}

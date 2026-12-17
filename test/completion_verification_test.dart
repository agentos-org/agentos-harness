import 'dart:async';
import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:opentool_dart/opentool_client.dart';
import 'package:test/test.dart';

void main() {
  test('verification decoder rejects prose, fabricated pass and contradictory status', () {
    expect(
      () => VerificationResult.parse('Tests failed, task incomplete.'),
      throwsFormatException,
    );
    expect(
      () => VerificationResult.parse(_jsonVerification('pass', refs: [])),
      throwsFormatException,
    );
    expect(
      () => VerificationResult.parse(
        jsonEncode({
          'status': 'pass',
          'checks': [
            {
              'id': 'test',
              'description': 'Tests pass',
              'status': 'fail',
              'evidenceRefs': [],
            },
          ],
        }),
      ),
      throwsFormatException,
    );
  });

  for (final output in [
    'Tests failed; the change is not ready.',
    _jsonVerification('pass', refs: ['tool:invented']),
    _jsonVerification('unknown', refs: []),
  ]) {
    test('completion gate pauses unverifiable outcome: $output', () async {
      final model = _ToolThenAnswer(output);
      final engine = _engine(model, verification: true);
      addTearDown(engine.dispose);
      final handle = await engine.start(_request());
      final result = await _settle(engine, handle);
      expect(result.status, RunStatus.paused);
      expect(result.error?.code, 'verification_unknown');
      expect(result.verification?.status, VerificationStatus.unknown);
      final snapshot = await engine.readThread('thread');
      expect(snapshot!.hasPausedRun, isTrue);
      expect(model.verifierCalls, 1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        model.verifierCalls,
        1,
        reason: 'Unknown verification must not auto-resume',
      );
    });
  }

  test(
    'invalid verifier output is not copied into result or event details',
    () async {
      const marker = 'synthetic-verifier-private-content';
      final store = InMemoryHarnessPersistence();
      final engine = _engine(
        _ToolThenAnswer('* Unverified: $marker'),
        verification: true,
        persistence: store,
      );
      addTearDown(engine.dispose);
      final result = await _settle(engine, await engine.start(_request()));
      expect(result.status, RunStatus.paused);
      expect(result.error?.code, 'verification_unknown');
      expect(jsonEncode(result.toJson()), isNot(contains(marker)));
      final events = await store.readEvents('thread');
      expect(
        jsonEncode(events.map((event) => event.toJson()).toList()),
        isNot(contains(marker)),
      );
    },
  );

  test('observed failure pauses and evidence-backed pass completes', () async {
    for (final status in ['fail', 'pass']) {
      final model = _ToolThenAnswer(
        _jsonVerification(status, refs: ['tool:read-evidence']),
      );
      final engine = _engine(model, verification: true);
      final result = await _settle(engine, await engine.start(_request()));
      expect(
        result.status,
        status == 'pass' ? RunStatus.completed : RunStatus.paused,
      );
      expect(result.verification!.status.name, status);
      expect(model.verifierCalls, 1);
      await engine.dispose();
    }
  });

  test('plain conversation does not add a model verification call', () async {
    final model = _AnswerModel();
    final engine = _engine(model, verification: true);
    addTearDown(engine.dispose);
    final result = await _settle(engine, await engine.start(_request()));
    expect(result.status, RunStatus.completed);
    expect(model.calls, 1);
    expect(result.verification, isNull);
  });

  test(
    'completion verifier requests JSON without weakening evidence checks',
    () async {
      final model = _ToolThenAnswer(
        _jsonVerification('pass', refs: ['tool:read-evidence']),
      );
      final engine = _engine(model, verification: true);
      addTearDown(engine.dispose);

      final result = await _settle(engine, await engine.start(_request()));
      expect(result.status, RunStatus.completed);
      final request = model.verifierRequests.single;
      expect(request.llmConfig.providerOptions!['responseFormat'], {
        'type': 'json_object',
      });
      expect(request.idempotencyKey, endsWith(':json-v2'));
      expect(request.tools, isEmpty);
    },
  );

  test('model verification checks the latest steering instruction', () async {
    final model = _SteeredVerificationModel();
    final engine = _engine(model, verification: true);
    addTearDown(engine.dispose);
    final handle = await engine.start(_request());
    await model.entered.future.timeout(const Duration(seconds: 3));
    final receipt = await engine.submit(
      SubmitTurn(
        commandId: 'steer',
        threadId: 'thread',
        input: 'Explain whether the latest record can be retrieved',
        queueMode: TurnQueueMode.steer,
      ),
    );
    expect(receipt.status, CommandStatus.accepted);
    final result = await _settle(engine, handle);
    expect(result.status, RunStatus.completed);
    final verifier = model.verifierRequests.last;
    final body = verifier.messages.last.content;
    final context = jsonDecode(body.substring(body.indexOf('\n') + 1)) as Map;
    expect(
      context['goal'],
      'Explain whether the latest record can be retrieved',
    );
    expect(context['originalGoal'], 'Check the file and report the result');
    expect(context['corrections'], [
      'Explain whether the latest record can be retrieved',
    ]);
    model.firstResult.complete(
      ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: 'old result',
        ),
      ),
    );
  });

  test(
    'completion verifier does not inherit worker reasoning options',
    () async {
      final model = _ToolThenAnswer(
        _jsonVerification('pass', refs: ['tool:read-evidence']),
        validateVerifierOptions: true,
      );
      final tools = _tools();
      final engine = InMemoryHarnessEngine(
        modelExecutor: model,
        toolCatalog: tools,
        toolRouter: tools,
        completionVerificationEnabled: true,
        modelCapabilityResolver: CallbackModelCapabilityResolver(
          (_) async => ModelCapabilities(
            supportsReasoning: true,
            supportsToolCall: true,
            supportsStreaming: true,
            contextWindowSize: 8192,
          ),
        ),
      );
      addTearDown(engine.dispose);
      final handle = await engine.start(
        HarnessRequest(
          requestId: 'reasoning-request',
          threadId: 'thread',
          goal: 'Read and report',
          llmConfig: LLMConfig(
            model: 'test',
            supportsReasoning: true,
            providerOptions: {
              'enableReasoning': true,
              'reasoning_effort': 'high',
            },
          ),
          toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
        ),
      );
      final result = await _settle(engine, handle);
      expect(result.status, RunStatus.completed, reason: result.error?.message);
      expect(model.verifierCalls, 1);
    },
  );

  test('unavailable completion verifier pauses with unknown instead of failing the run', () async {
    final engine = _engine(_UnavailableVerifier(), verification: true);
    addTearDown(engine.dispose);
    final result = await _settle(engine, await engine.start(_request()));
    expect(result.status, RunStatus.paused);
    expect(result.error?.code, 'verification_unknown');
    expect(result.verification?.status, VerificationStatus.unknown);
  });

  for (final timeout in [
    const Duration(minutes: 5),
    const Duration(seconds: 15),
  ]) {
    test(
      'stalled model verification respects the shorter of $timeout and 60 seconds',
      () async {
        final clock = ManualHarnessClock(DateTime.utc(2026, 11, 17));
        final model = _StalledVerifier();
        final engine = _engine(model, verification: true, clock: clock);
        addTearDown(engine.dispose);
        final handle = await engine.start(
          _request(limits: RunLimits(modelTimeout: timeout)),
        );
        final settled = _settle(engine, handle);
        await model.entered.future.timeout(const Duration(seconds: 3));
        await Future<void>.delayed(Duration.zero);

        final wait = timeout < const Duration(seconds: 60)
            ? timeout
            : const Duration(seconds: 60);
        clock.advance(wait - const Duration(milliseconds: 1));
        await Future<void>.delayed(Duration.zero);
        expect(
          (await engine.readRunResult(handle.runId))!.status,
          RunStatus.running,
        );
        clock.advance(const Duration(milliseconds: 1));
        final result = await settled;
        await model.cancelled.future.timeout(const Duration(seconds: 3));
        expect(result.status, RunStatus.paused);
        expect(result.error?.code, 'verification_unknown');
        expect(result.verification?.status, VerificationStatus.unknown);
        expect(
          result.verification?.checks.single.detail,
          contains('timed out'),
        );

        // A late response must not turn the unverified run into a success.
        model.response.complete(
          ModelResponse(
            message: AgentMessage(
              role: AgentMessageRole.assistant,
              content: _jsonVerification('pass', refs: ['tool:read-evidence']),
            ),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          (await engine.readRunResult(handle.runId))!.status,
          RunStatus.paused,
        );
      },
    );
  }

  test(
    'explicit verification step cannot succeed on natural-language failure',
    () async {
      final model = _AnswerModel(answer: 'Tests failed; task incomplete.');
      final engine = _engine(model);
      addTearDown(engine.dispose);
      final result = await (await engine.start(
        _request(
          plan: HarnessPlan(
            planId: 'verify',
            version: 1,
            steps: [
              PlanStepSpec(
                stepId: 'verify',
                title: 'Verify the result',
                kind: PlanStepKind.verification,
              ),
            ],
          ),
        ),
      )).result;
      expect(result.status, isNot(RunStatus.completed));
      expect(result.steps.single.status, StepStatus.failed);
      expect(result.verification?.status, VerificationStatus.unknown);
    },
  );

  test(
    'explicit step pass cannot skip host validation and manual resume rechecks',
    () async {
      var checks = 0;
      final validator = _Validator(
        (_) async => _verification(
          ++checks == 1 ? VerificationStatus.unknown : VerificationStatus.pass,
          refs: ['host:postcondition'],
        ),
      );
      final engine = _engine(
        _PlanVerificationModel(withWorker: true),
        validator: validator,
      );
      addTearDown(engine.dispose);
      final handle = await engine.start(
        _request(
          plan: HarnessPlan(
            planId: 'plan',
            version: 1,
            steps: [
              PlanStepSpec(
                stepId: 'work',
                title: 'Report result',
                kind: PlanStepKind.agent,
              ),
              PlanStepSpec(
                stepId: 'verify',
                title: 'Verify result',
                kind: PlanStepKind.verification,
                dependsOn: ['work'],
              ),
            ],
          ),
        ),
      );
      expect((await _settle(engine, handle)).status, RunStatus.paused);
      expect(validator.calls, 1);
      await engine.submit(
        ResumeRun(
          commandId: 'resume',
          threadId: 'thread',
          targetRunId: handle.runId,
        ),
      );
      final result = await handle.result.timeout(const Duration(seconds: 3));
      expect(result.status, RunStatus.completed);
      expect(validator.calls, 2);
      expect(result.output, 'User-facing worker answer');
    },
  );

  test(
    'direct tool work after explicit verification requires a fresh final gate',
    () async {
      final model = _PlanVerificationModel(withWorker: true);
      final engine = _engine(model, verification: true);
      addTearDown(engine.dispose);
      final result = await (await engine.start(
        _request(
          plan: HarnessPlan(
            planId: 'plan',
            version: 1,
            steps: [
              PlanStepSpec(
                stepId: 'work',
                title: 'Report result',
                kind: PlanStepKind.agent,
              ),
              PlanStepSpec(
                stepId: 'verify',
                title: 'Verify result',
                kind: PlanStepKind.verification,
                dependsOn: ['work'],
              ),
              PlanStepSpec(
                stepId: 'read',
                title: 'Read after verification',
                kind: PlanStepKind.tool,
                toolId: 'files',
                functionName: 'read',
                dependsOn: ['verify'],
              ),
            ],
          ),
        ),
      )).result.timeout(const Duration(seconds: 3));
      expect(result.status, RunStatus.completed);
      expect(model.verifierCalls, 2);
      expect(result.toolCalls, hasLength(1));
    },
  );

  test('host validation remains visible after persistent restore', () async {
    final persistence = InMemoryHarnessPersistence();
    final validator = _Validator(
      (_) async => _verification(VerificationStatus.unknown),
    );
    final engine = _engine(
      _AnswerModel(),
      persistence: persistence,
      validator: validator,
    );
    final handle = await engine.start(_request());
    final result = await _settle(engine, handle);
    expect(result.status, RunStatus.paused);
    expect(result.verification?.status, VerificationStatus.unknown);
    await engine.dispose();
    final tools = _tools();
    final restored = await InMemoryHarnessEngine.restoreFrom(
      persistence: persistence,
      modelExecutor: _AnswerModel(),
      toolCatalog: tools,
      toolRouter: tools,
      completionValidator: _Validator(
        (_) => throw StateError('Restore must not verify'),
      ),
    );
    addTearDown(restored.dispose);
    final recovered = await restored.readRunResult(handle.runId);
    expect(recovered!.status, RunStatus.paused);
    expect(recovered.verification?.status, VerificationStatus.unknown);
    expect(validator.calls, 1);
  });

  for (final withWorker in [true, false]) {
    test(
      'explicit verifier preserves ${withWorker ? 'worker output' : 'a readable summary'}',
      () async {
        final model = _PlanVerificationModel(withWorker: withWorker);
        final engine = _engine(model);
        addTearDown(engine.dispose);
        final result = await (await engine.start(
          _request(
            plan: HarnessPlan(
              planId: 'plan',
              version: 1,
              steps: [
                if (withWorker)
                  PlanStepSpec(
                    stepId: 'work',
                    title: 'Report the result',
                    kind: PlanStepKind.agent,
                  ),
                PlanStepSpec(
                  stepId: 'verify',
                  title: 'Check the result',
                  kind: PlanStepKind.verification,
                  dependsOn: withWorker ? ['work'] : [],
                ),
              ],
            ),
          ),
        )).result.timeout(const Duration(seconds: 3));
        expect(
          result.output,
          withWorker ? 'User-facing worker answer' : 'Verification unknown',
        );
        expect(
          result.verification?.status,
          withWorker ? VerificationStatus.pass : VerificationStatus.unknown,
        );
        if (withWorker) {
          expect(result.status, RunStatus.completed);
          final thread = (await engine.readThread('thread'))!;
          expect(thread.messages.last.content, 'User-facing worker answer');
          expect(
            thread.messages.last.metadata['harnessVerification'],
            isA<Map>(),
          );
        }
      },
    );
  }

  test('malformed host verdicts normalize to durable unknown checks', () async {
    final invalidResults = [
      VerificationResult(checks: []),
      VerificationResult(
        checks: [
          VerificationCheck(
            id: '',
            description: 'Check',
            status: VerificationStatus.pass,
            evidenceRefs: ['host:check'],
          ),
        ],
      ),
      VerificationResult(
        checks: [
          VerificationCheck(
            id: 'check',
            description: 'Check',
            status: VerificationStatus.pass,
          ),
        ],
      ),
      VerificationResult(
        checks: List.generate(
          2,
          (_) => VerificationCheck(
            id: 'same',
            description: 'Check',
            status: VerificationStatus.pass,
            evidenceRefs: ['host:check'],
          ),
        ),
      ),
    ];
    for (final invalid in invalidResults) {
      final persistence = InMemoryHarnessPersistence();
      final engine = _engine(
        _AnswerModel(),
        persistence: persistence,
        validator: _Validator((_) async => invalid),
      );
      final handle = await engine.start(_request());
      final result = await _settle(engine, handle);
      expect(result.status, RunStatus.paused);
      expect(result.verification?.status, VerificationStatus.unknown);
      expect(
        result.verification?.checks.single.detail,
        contains('Invalid verification result'),
      );
      await engine.dispose();
      final tools = _tools();
      final restored = await InMemoryHarnessEngine.restoreFrom(
        persistence: persistence,
        modelExecutor: _AnswerModel(),
        toolCatalog: tools,
        toolRouter: tools,
      );
      expect(
        (await restored.readRunResult(handle.runId))!.verification?.status,
        VerificationStatus.unknown,
      );
      await restored.dispose();
    }
  });

  test(
    'steering during host verification invalidates the old completion',
    () async {
      final entered = Completer<void>();
      final lateResult = Completer<VerificationResult>();
      final validator = _Validator((request) {
        if (!entered.isCompleted) {
          entered.complete();
          return lateResult.future;
        }
        expect(
          request.messages.any(
            (message) => message.content.contains('corrected'),
          ),
          isTrue,
        );
        expect(request.goal, 'Use the corrected target');
        return Future.value(
          _verification(VerificationStatus.pass, refs: ['host:checked']),
        );
      });
      final engine = _engine(_AnswerModel(), validator: validator);
      addTearDown(engine.dispose);
      final handle = await engine.start(_request());
      await entered.future.timeout(const Duration(seconds: 3));
      final receipt = await engine.submit(
        SubmitTurn(
          commandId: 'steer',
          threadId: 'thread',
          input: 'Use the corrected target',
          queueMode: TurnQueueMode.steer,
        ),
      );
      expect(receipt.status, CommandStatus.accepted);
      final result = await _settle(engine, handle);
      expect(result.status, RunStatus.completed);
      expect(validator.calls, 2);
      lateResult.complete(_verification(VerificationStatus.fail));
      await Future<void>.delayed(Duration.zero);
      expect(
        (await engine.readRunResult(handle.runId))!.verification!.status,
        VerificationStatus.pass,
      );
    },
  );
}

HarnessRequest _request({
  HarnessPlan? plan,
  RunLimits limits = const RunLimits(),
}) => HarnessRequest(
  requestId: 'request',
  threadId: 'thread',
  goal: 'Check the file and report the result',
  llmConfig: LLMConfig(model: 'test'),
  toolPolicy: ToolPolicy(approvalMode: ToolApprovalMode.fullAccess),
  plan: plan,
  limits: limits,
);

CallbackToolProvider _tools() => CallbackToolProvider([
  CallbackTool(
    definition: ToolDefinition(
      toolId: 'files',
      functionName: 'read',
      description: 'Read a file',
    ),
    handler: (_) => {'content': 'verified file contents'},
  ),
]);

InMemoryHarnessEngine _engine(
  ModelExecutor model, {
  bool verification = false,
  HarnessPersistence? persistence,
  HarnessCompletionValidator? validator,
  HarnessClock clock = const SystemHarnessClock(),
}) {
  final tools = _tools();
  return InMemoryHarnessEngine(
    modelExecutor: model,
    toolCatalog: tools,
    toolRouter: tools,
    persistence: persistence,
    completionVerificationEnabled: verification,
    completionValidator: validator,
    clock: clock,
  );
}

String _jsonVerification(String status, {required List<String> refs}) =>
    jsonEncode({
      'status': status,
      'summary': 'Verification $status',
      'checks': [
        {
          'id': 'test',
          'description': 'The requested condition holds',
          'status': status,
          'evidenceRefs': refs,
        },
      ],
    });

VerificationResult _verification(
  VerificationStatus status, {
  List<String> refs = const [],
}) => VerificationResult(
  checks: [
    VerificationCheck(
      id: 'host',
      description: 'Host postcondition',
      status: status,
      evidenceRefs: refs,
    ),
  ],
);

final class _Validator implements HarnessCompletionValidator {
  final Future<VerificationResult> Function(CompletionVerificationRequest)
  callback;
  int calls = 0;
  _Validator(this.callback);
  @override
  Future<VerificationResult> verify(CompletionVerificationRequest request) {
    calls++;
    return callback(request);
  }
}

final class _AnswerModel implements ModelExecutor {
  final String answer;
  int calls = 0;
  _AnswerModel({this.answer = 'Done'});
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    calls++;
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: answer),
    );
  }
}

final class _PlanVerificationModel implements ModelExecutor {
  final bool withWorker;
  int verifierCalls = 0;
  _PlanVerificationModel({required this.withWorker});

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (request.routingRole == ModelSelectionRole.verifier) verifierCalls++;
    return ModelResponse(
      message: AgentMessage(
        role: AgentMessageRole.assistant,
        content: request.routingRole == ModelSelectionRole.verifier
            ? _jsonVerification(
                withWorker ? 'pass' : 'unknown',
                refs: withWorker ? ['step:work'] : [],
              )
            : 'User-facing worker answer',
      ),
    );
  }
}

final class _ToolThenAnswer implements ModelExecutor {
  final String verification;
  final bool validateVerifierOptions;
  final verifierRequests = <ModelRequest>[];
  int workerCalls = 0;
  int verifierCalls = 0;
  _ToolThenAnswer(this.verification, {this.validateVerifierOptions = false});
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (request.routingRole == ModelSelectionRole.verifier) {
      verifierCalls++;
      verifierRequests.add(request);
      expect(request.tools, isEmpty);
      if (validateVerifierOptions) {
        ModelCapabilityGate.validateReasoning(
          providerOptions: request.llmConfig.providerOptions ?? const {},
          capabilities: request.modelCapabilities,
        );
      }
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: verification,
        ),
      );
    }
    if (workerCalls++ == 0) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'read-evidence', name: 'read', arguments: {}),
        ],
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
    );
  }
}

final class _SteeredVerificationModel implements ModelExecutor {
  final entered = Completer<void>();
  final firstResult = Completer<ModelResponse>();
  final verifierRequests = <ModelRequest>[];
  int workerCalls = 0;

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) async {
    if (request.routingRole == ModelSelectionRole.verifier) {
      verifierRequests.add(request);
      if (!entered.isCompleted) {
        entered.complete();
        return firstResult.future;
      }
      return ModelResponse(
        message: AgentMessage(
          role: AgentMessageRole.assistant,
          content: _jsonVerification('pass', refs: ['tool:read-evidence']),
        ),
      );
    }
    if (workerCalls++ == 0) {
      return ModelResponse(
        functionCalls: [
          FunctionCall(id: 'read-evidence', name: 'read', arguments: {}),
        ],
      );
    }
    return ModelResponse(
      message: AgentMessage(role: AgentMessageRole.assistant, content: 'Done'),
    );
  }
}

final class _UnavailableVerifier implements ModelExecutor {
  final _ToolThenAnswer worker = _ToolThenAnswer('');
  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) {
    if (request.routingRole == ModelSelectionRole.verifier) {
      throw StateError('synthetic unavailable verifier');
    }
    return worker.complete(request, events: events);
  }
}

final class _StalledVerifier
    implements ModelExecutor, CancellableModelExecutor {
  final worker = _ToolThenAnswer('');
  final entered = Completer<void>();
  final cancelled = Completer<void>();
  final response = Completer<ModelResponse>();

  @override
  Future<ModelResponse> complete(
    ModelRequest request, {
    required AgentEventSink events,
  }) {
    if (request.routingRole != ModelSelectionRole.verifier) {
      return worker.complete(request, events: events);
    }
    entered.complete();
    return response.future;
  }

  @override
  Future<void> cancel(ModelRequest request) async {
    if (!cancelled.isCompleted) cancelled.complete();
  }
}

Future<HarnessResult> _settle(
  InMemoryHarnessEngine engine,
  HarnessRunHandle handle,
) async {
  await handle.events
      .firstWhere(
        (event) => const {
          HarnessEventType.runPaused,
          HarnessEventType.runCompleted,
          HarnessEventType.runFailed,
          HarnessEventType.runCancelled,
        }.contains(event.type),
      )
      .timeout(const Duration(seconds: 3));
  return (await engine.readRunResult(handle.runId))!;
}

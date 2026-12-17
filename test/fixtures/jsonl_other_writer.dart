import 'package:agentos_harness/agentos_harness_native.dart';

const thread = 'journal';
final epoch = DateTime.utc(2026);

HarnessEvent event(int n, {String? id, String key = thread, int size = 256}) =>
    HarnessEvent(
      eventId: id ?? '$key:event:$n',
      threadId: key,
      runId: 'run',
      sequence: n,
      timestamp: epoch,
      type: HarnessEventType.agentChunk,
      lifecycle: EventLifecycle.delta,
      payload: {'text': 'x' * size},
    );

HarnessCheckpoint checkpoint(int n, {String? lease}) {
  final config = LLMConfig(model: 'test');
  return HarnessCheckpoint(
    threadId: thread,
    defaultConfig: config,
    configVersion: 1,
    sequence: n,
    savedAt: epoch,
    transcript: [AgentMessage(role: AgentMessageRole.user, content: 'v$n')],
    runs: [
      if (lease != null)
        HarnessRunCheckpoint(
          runId: 'run',
          turnId: 'turn',
          status: RunStatus.running,
          config: config,
          configVersion: 1,
          runLeaseId: lease,
        ),
    ],
  );
}

Future<void> main(List<String> args) async {
  final store = JsonlHarnessPersistence(args.first);
  if (args.last == 'replace') {
    await store.importSession(checkpoint(8), [event(8)], replaceExisting: true);
  } else if (!await store.commitEventAndCheckpoint(event(2), checkpoint(2))) {
    throw StateError('Append failed');
  }
}

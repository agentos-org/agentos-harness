import 'dart:io';

import 'package:agentos_harness/agentos_harness_core.dart';

/// Event types whose default log message ends with user or model text
/// (`Turn started: <input>`, `Run completed: <output>`, ...).
const _contentEventTypes = <String>{
  'turn.started',
  'run.completed',
  'agent.message',
  'agent.done',
};

/// High-frequency progress deltas of running tools. They carry tool output and
/// no lifecycle information, so they are not written to the log at all.
const _droppedEventTypes = <String>{'tool.data'};

/// Returns [entry] without conversation content.
///
/// The process log is written to a plain-text file that outlives the
/// conversation, so it keeps the lifecycle (what happened, when, to which
/// run) and failure reasons but never the text a user or a model produced.
HarnessProcessLogEntry redactProcessLogEntry(HarnessProcessLogEntry entry) {
  if (!_contentEventTypes.contains(entry.type)) return entry;
  final separator = entry.message.indexOf(': ');
  if (separator < 0) return entry;
  return HarnessProcessLogEntry(
    eventId: entry.eventId,
    threadId: entry.threadId,
    turnId: entry.turnId,
    runId: entry.runId,
    stepId: entry.stepId,
    callId: entry.callId,
    sequence: entry.sequence,
    timestamp: entry.timestamp,
    type: entry.type,
    lifecycle: entry.lifecycle,
    level: entry.level,
    message: entry.message.substring(0, separator),
    includeIdentifiers: entry.includeIdentifiers,
  );
}

/// Builds the sink the web host gives to the Harness engine.
///
/// Each event becomes one `HarnessProcessLogTextFormatter` line. Errors go to
/// stderr and everything else to stdout; the AgentOS host captures both
/// streams into `<service logs>/harness_server/harness_server_<date>.log`,
/// and mirrors stderr into its own log at warning level.
HarnessProcessLogSink createHarnessProcessLogSink({
  void Function(String line)? writeOut,
  void Function(String line)? writeError,
  HarnessProcessLogTextFormatter formatter =
      const HarnessProcessLogTextFormatter(),
}) {
  final out = writeOut ?? stdout.writeln;
  final err = writeError ?? stderr.writeln;
  return (entry) {
    if (_droppedEventTypes.contains(entry.type)) return;
    final safe = redactProcessLogEntry(entry);
    final line = formatter.format(safe);
    if (safe.level == HarnessProcessLogLevel.error) {
      err(line);
    } else {
      out(line);
    }
  };
}

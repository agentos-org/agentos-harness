import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../tools/tool_catalog.dart';
import 'agent_message.dart';

enum NoProgressAction { continueExecution, changeStrategy, requestUser }

final class NoProgressDecision {
  final NoProgressAction action;
  final String reason;
  const NoProgressDecision(this.action, this.reason);
}

enum NoProgressPattern {
  repeatedOutcome,
  terminalOutputExhausted,
  fileReadCycle,
}

/// Evidence of repeated tool outcomes.
final class NoProgressIncident {
  final String functionName;
  final int repetitions;
  final int previousInterventions;
  final bool failed;
  final NoProgressPattern pattern;
  final int distinctFiles;

  const NoProgressIncident({
    required this.functionName,
    required this.repetitions,
    required this.previousInterventions,
    required this.failed,
    this.pattern = NoProgressPattern.repeatedOutcome,
    this.distinctFiles = 0,
  });
}

/// Called only after the deterministic detector finds repeated outcomes.
/// Hosts may consult a decision model here; normal tool calls incur no review.
abstract interface class NoProgressPolicy {
  int get repeatedOutcomeThreshold;
  FutureOr<NoProgressDecision> decide(NoProgressIncident incident);
}

final class BoundedNoProgressPolicy implements NoProgressPolicy {
  @override
  final int repeatedOutcomeThreshold;
  final int maximumInterventions;
  const BoundedNoProgressPolicy({
    this.repeatedOutcomeThreshold = 3,
    this.maximumInterventions = 1,
  }) : assert(repeatedOutcomeThreshold >= 2),
       assert(maximumInterventions >= 0);

  @override
  NoProgressDecision decide(NoProgressIncident incident) {
    final observation = switch (incident.pattern) {
      NoProgressPattern.terminalOutputExhausted =>
        'The exited terminal session has been read ${incident.repetitions} times with the same output, cursor and exit status, and has no unread output.',
      NoProgressPattern.fileReadCycle =>
        'The same ${incident.distinctFiles} files were read again with unchanged results.',
      NoProgressPattern.repeatedOutcome =>
        '${incident.functionName} returned the same ${incident.failed ? "error" : "result"} '
            '${incident.repetitions} times for identical arguments.',
    };
    return incident.previousInterventions < maximumInterventions
        ? NoProgressDecision(
            NoProgressAction.changeStrategy,
            '$observation Use the results already obtained to move to the next task, '
            'choose another approach, or explain what information is missing.',
          )
        : NoProgressDecision(
            NoProgressAction.requestUser,
            '$observation Execution is paused after a strategy change was requested. '
            'Please provide new information or clarify how to proceed.',
          );
  }
}

typedef NoProgressObservation = ({
  Map<String, Object?> metadata,
  NoProgressDecision? decision,
  Map<String, Object?>? evidence,
});

typedef _Outcome = ({
  String result,
  int count,
  int interventions,
  bool fileRead,
});

/// Reconstructs bounded detection state from checkpointed tool messages.
final class NoProgressTracker {
  static const metadataKey = 'harnessProgressObservation';
  final _observed = <String, _Outcome>{};
  final _files = _FileReadCycle();

  NoProgressTracker(Iterable<AgentMessage> messages) {
    for (final message in messages) {
      if (message.role == AgentMessageRole.user &&
          message.metadata['harnessToolImages'] != true) {
        reset();
      }
      final saved = message.metadata[metadataKey];
      if (saved is! Map) continue;
      final key = saved['key'];
      final result = saved['result'];
      if (key is! String || result is! String) continue;
      if (saved['discardFileOutcomes'] == true) _discardFileOutcomes();
      final file = saved['file'];
      if (file is String) {
        _files.add(file, (key, result));
        _files.interventions =
            (saved['fileInterventions'] as num?)?.toInt() ?? 0;
      } else {
        _files.clear();
      }
      _remember(key, (
        result: result,
        count: (saved['count'] as num?)?.toInt() ?? 1,
        interventions: (saved['interventions'] as num?)?.toInt() ?? 0,
        fileRead: saved['fileRead'] == true,
      ));
    }
  }

  void reset() {
    _observed.clear();
    _files.clear();
  }

  void _discardFileOutcomes() =>
      _observed.removeWhere((_, value) => value.fileRead);

  void _remember(String key, _Outcome outcome) {
    _observed.remove(key);
    if (_observed.length >= 64) _observed.remove(_observed.keys.first);
    _observed[key] = outcome;
  }

  Future<NoProgressObservation> observe({
    required String functionName,
    required Map<String, dynamic> arguments,
    required Object? result,
    required bool failed,
    required NoProgressPolicy policy,
    String? toolId,
    ToolOperationKind? operationKind,
    bool mayChangeFiles = false,
    bool madeProgress = false,
  }) async {
    final trusted = toolId != null && operationKind != null;
    final fileRead = trusted && operationKind == ToolOperationKind.textFileRead;
    final session =
        trusted && operationKind == ToolOperationKind.terminalRead && !failed
        ? _matchingPtySession(arguments, result)
        : null;
    final terminalRead =
        session?['exited'] == true &&
        session?['exitCode'] is int &&
        result is Map &&
        result['hasMore'] == false &&
        result['cursor'] is int &&
        result['output'] is String &&
        result['timedOut'] != true &&
        result['truncated'] != true;
    final ignoreWait = terminalRead && arguments.containsKey('waitMs');
    final diagnosticArguments = ignoreWait
        ? (Map.of(arguments)..remove('waitMs'))
        : arguments;
    final identity = trusted ? '$toolId:$functionName' : functionName;
    final key = '$identity:${_fingerprint(diagnosticArguments)}';
    final outcome = _fingerprint({'failed': failed, 'result': result});

    // Leave room for a deliberate re-read after an edit or shell command.
    final discardFileOutcomes =
        !failed && !fileRead && (mayChangeFiles || session == null);
    if (discardFileOutcomes) _discardFileOutcomes();
    final file = !failed && !madeProgress && fileRead
        ? _completeFileRead(result)
        : null;
    final repeatedRound = file != null && _files.add(file, (key, outcome));
    if (file == null) _files.clear();

    final previous = _observed[key];
    final activePoll =
        !failed &&
        (session?['exited'] == false || isActiveToolPoll(functionName, result));
    final unchanged =
        !madeProgress && !activePoll && previous?.result == outcome;
    final count = unchanged ? previous!.count + 1 : 1;
    var interventions = unchanged ? previous!.interventions : 0;
    final threshold = policy.repeatedOutcomeThreshold < 2
        ? 2
        : policy.repeatedOutcomeThreshold;
    NoProgressIncident? incident;
    if (repeatedRound) {
      incident = NoProgressIncident(
        functionName: functionName,
        repetitions: _files.rounds,
        previousInterventions: _files.interventions++,
        failed: false,
        pattern: NoProgressPattern.fileReadCycle,
        distinctFiles: _files.length,
      );
    } else if (count >= threshold &&
        count % threshold == 0 &&
        !(file != null && _files.interventions > 0)) {
      incident = NoProgressIncident(
        functionName: functionName,
        repetitions: count,
        previousInterventions: interventions++,
        failed: failed,
        pattern: terminalRead
            ? NoProgressPattern.terminalOutputExhausted
            : NoProgressPattern.repeatedOutcome,
      );
    }
    NoProgressDecision? decision;
    if (incident != null) {
      final evidence = incident;
      try {
        decision = await Future<NoProgressDecision>.sync(
          () => policy.decide(evidence),
        ).timeout(const Duration(seconds: 1));
      } catch (_) {
        decision = const BoundedNoProgressPolicy().decide(evidence);
      }
    }
    _remember(key, (
      result: outcome,
      count: count,
      interventions: interventions,
      fileRead: fileRead,
    ));
    return (
      metadata: {
        'key': key,
        'result': outcome,
        'count': count,
        'interventions': interventions,
        if (fileRead) 'fileRead': true,
        if (discardFileOutcomes) 'discardFileOutcomes': true,
        if (file != null) ...{
          'file': file,
          'fileInterventions': _files.interventions,
        },
      },
      decision: decision,
      evidence: incident == null
          ? null
          : {
              'pattern': incident.pattern.name,
              'repetitions': incident.repetitions,
              'previousInterventions': incident.previousInterventions,
              if (incident.distinctFiles > 0)
                'distinctFiles': incident.distinctFiles,
              if (terminalRead) 'ignoredArguments': ['waitMs'],
            },
    );
  }
}

Map? _matchingPtySession(Map<String, dynamic> args, Object? result) {
  final id = args['sessionId'];
  final session = result is Map ? result['session'] : null;
  return id is String &&
          id.isNotEmpty &&
          session is Map &&
          session['sessionId'] == id
      ? session
      : null;
}

String? _completeFileRead(Object? result) {
  if (result is! Map ||
      result['eof'] != true ||
      result['truncated'] != false ||
      (result['offset'] ?? 1) != 1 ||
      result['nextOffset'] != null) {
    return null;
  }
  final file = result['path'];
  return file is String && file.isNotEmpty ? _fingerprint(file) : null;
}

/// A repeat round covers the same small set of complete file reads. Order
/// can differ. A new file, a different read or changed output restarts it.
final class _FileReadCycle {
  static const _maxFiles = 8;
  final _recent = <({String file, (String, String) observation})>[];
  final _cycle = <String, (String, String)>{};
  final _revisited = <String>{};
  int interventions = 0;
  int rounds = 1;
  int get length => _cycle.length;

  bool add(String file, (String, String) observation) {
    if (_cycle.isNotEmpty) {
      if (_cycle[file] == observation) {
        _revisited.add(file);
        if (_revisited.length != length) return false;
        _revisited.clear();
        rounds++;
        return true;
      }
      // Different files, arguments or results are evidence of a new strategy.
      clear();
    }
    _recent.add((file: file, observation: observation));
    if (_recent.length > 2 * _maxFiles) _recent.removeAt(0);
    final end = _recent.length;
    for (var size = end ~/ 2; size >= 2; size--) {
      final older = {
        for (final read in _recent.getRange(end - 2 * size, end - size))
          read.file: read.observation,
      };
      final latest = {
        for (final read in _recent.getRange(end - size, end))
          read.file: read.observation,
      };
      if (older.length != size ||
          latest.length != size ||
          !latest.entries.every((read) => older[read.key] == read.value)) {
        continue;
      }
      _cycle.addAll(latest);
      _recent.clear();
      rounds = 2;
      return true;
    }
    return false;
  }

  void clear() {
    _recent.clear();
    _cycle.clear();
    _revisited.clear();
    rounds = 1;
    interventions = 0;
  }
}

bool isActiveToolPoll(String function, Object? result) {
  if (!RegExp(
        r'(^|[_.])(poll|wait|status|get_status|check_status)([_.]|$)',
        caseSensitive: false,
      ).hasMatch(function) ||
      result is! Map) {
    return false;
  }
  final status = result['status'] ?? result['state'];
  return status is String &&
      const {
        'pending',
        'running',
        'queued',
        'in_progress',
        'processing',
      }.contains(status.toLowerCase());
}

String _fingerprint(Object? value) =>
    sha256.convert(utf8.encode(jsonEncode(_canonical(value)))).toString();
Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

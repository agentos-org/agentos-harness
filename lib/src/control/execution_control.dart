import 'dart:async';
import 'dart:collection';

import '../agent/agent_message.dart';

final class ExecutionCancelled implements Exception {
  const ExecutionCancelled();

  @override
  String toString() => 'Harness execution was cancelled';
}

final class ExecutionPaused implements Exception {
  const ExecutionPaused();

  @override
  String toString() => 'Harness execution was paused at a safe point';
}

final class ExecutionSteered implements Exception {
  final AgentMessage instruction;

  const ExecutionSteered(this.instruction);

  @override
  String toString() =>
      'Harness execution was redirected by a steer instruction';
}

final class ExecutionTimedOut implements Exception {
  final String operation;

  final Map<String, Object?> details;

  const ExecutionTimedOut(this.operation, {this.details = const {}});

  @override
  String toString() => 'Harness $operation execution timed out';
}

enum ExecutionSignal { pause, cancel, steer }

/// Cooperative control state observed at model/tool safe points.
final class ExecutionControl {
  bool _pauseRequested = false;
  bool _cancelRequested = false;
  final Queue<AgentMessage> _steeringInstructions = Queue<AgentMessage>();
  AgentMessage? _latestSteeringInstruction;
  int _steeringRevision = 0;
  final _interrupted = Completer<void>();
  final StreamController<ExecutionSignal> _signals =
      StreamController<ExecutionSignal>.broadcast(sync: true);

  bool get pauseRequested => _pauseRequested;

  bool get cancelRequested => _cancelRequested;

  bool get hasSteeringInstruction => _steeringInstructions.isNotEmpty;
  AgentMessage? get latestSteeringInstruction => _latestSteeringInstruction;
  int get steeringRevision => _steeringRevision;

  /// Emits control changes so an operation that is waiting on an external
  /// decision can stop waiting at the same safe boundary as model/tool I/O.
  Stream<ExecutionSignal> get signals => _signals.stream;

  void requestPause() {
    _pauseRequested = true;
    if (!_signals.isClosed) _signals.add(ExecutionSignal.pause);
  }

  void clearPause() => _pauseRequested = false;

  /// Completes as soon as cancellation is requested. Model and tool adapters
  /// can race their I/O against this signal when their transport supports it.
  Future<void> get whenCancelled => _interrupted.future;

  void requestCancel() {
    _cancelRequested = true;
    if (!_interrupted.isCompleted) _interrupted.complete();
    if (!_signals.isClosed) _signals.add(ExecutionSignal.cancel);
  }

  /// Requests a direction change at the next model-safe boundary.
  ///
  /// Steering does not cancel the Run. The active model request can be
  /// interrupted, while in-flight tools finish at their normal safe boundary.
  void requestSteer(AgentMessage instruction) {
    if (instruction.content.trim().isEmpty && !instruction.hasMedia) return;
    _latestSteeringInstruction = instruction;
    _steeringRevision++;
    _steeringInstructions.add(instruction);
    if (!_signals.isClosed) _signals.add(ExecutionSignal.steer);
  }

  AgentMessage? takeSteeringInstruction() {
    if (_steeringInstructions.isEmpty) return null;
    return _steeringInstructions.removeFirst();
  }

  void throwIfCancelled() {
    if (_cancelRequested) {
      throw const ExecutionCancelled();
    }
  }

  void throwIfInterrupted() {
    throwIfCancelled();
    if (_pauseRequested) {
      throw const ExecutionPaused();
    }
  }
}

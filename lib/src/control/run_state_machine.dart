import '../core/status.dart';

final class InvalidRunTransition implements Exception {
  final RunStatus status;
  final RunAction action;

  const InvalidRunTransition(this.status, this.action);

  @override
  String toString() => 'Cannot apply $action while run is $status';
}

final class RunStateMachine {
  const RunStateMachine();

  RunStatus transition(RunStatus status, RunAction action) {
    final next = switch ((status, action)) {
      (RunStatus.created, RunAction.prepare) => RunStatus.preparing,
      (RunStatus.preparing, RunAction.waitForAdmission) =>
        RunStatus.waitingForAdmission,
      (RunStatus.running, RunAction.waitForAdmission) =>
        RunStatus.waitingForAdmission,
      (RunStatus.paused, RunAction.waitForAdmission) =>
        RunStatus.waitingForAdmission,
      (RunStatus.preparing, RunAction.start) => RunStatus.running,
      (RunStatus.waitingForAdmission, RunAction.start) => RunStatus.running,
      (RunStatus.running, RunAction.waitForTool) => RunStatus.waitingForTool,
      (RunStatus.waitingForTool, RunAction.start) => RunStatus.running,
      (RunStatus.running, RunAction.requestApproval) =>
        RunStatus.waitingForApproval,
      (RunStatus.waitingForApproval, RunAction.start) => RunStatus.running,
      (RunStatus.running, RunAction.waitForHumanInput) =>
        RunStatus.waitingForHumanInput,
      (RunStatus.waitingForHumanInput, RunAction.start) => RunStatus.running,
      (RunStatus.running, RunAction.requestPause) => RunStatus.pausing,
      (RunStatus.waitingForTool, RunAction.requestPause) => RunStatus.pausing,
      (RunStatus.waitingForApproval, RunAction.requestPause) =>
        RunStatus.pausing,
      (RunStatus.waitingForHumanInput, RunAction.requestPause) =>
        RunStatus.pausing,
      (RunStatus.waitingForAdmission, RunAction.requestPause) =>
        RunStatus.pausing,
      (RunStatus.waitingForAdmission, RunAction.pause) => RunStatus.paused,
      (RunStatus.pausing, RunAction.pause) => RunStatus.paused,
      (RunStatus.paused, RunAction.resume) => RunStatus.running,
      (RunStatus.running, RunAction.requestCancel) => RunStatus.cancelling,
      (RunStatus.waitingForTool, RunAction.requestCancel) =>
        RunStatus.cancelling,
      (RunStatus.waitingForApproval, RunAction.requestCancel) =>
        RunStatus.cancelling,
      (RunStatus.waitingForHumanInput, RunAction.requestCancel) =>
        RunStatus.cancelling,
      (RunStatus.waitingForAdmission, RunAction.requestCancel) =>
        RunStatus.cancelling,
      (RunStatus.pausing, RunAction.requestCancel) => RunStatus.cancelling,
      (RunStatus.paused, RunAction.requestCancel) => RunStatus.cancelling,
      (RunStatus.cancelling, RunAction.cancel) => RunStatus.cancelled,
      (RunStatus.running, RunAction.complete) => RunStatus.completed,
      (RunStatus.waitingForTool, RunAction.complete) => RunStatus.completed,
      (RunStatus.waitingForApproval, RunAction.complete) => RunStatus.completed,
      (RunStatus.waitingForHumanInput, RunAction.complete) =>
        RunStatus.completed,
      (RunStatus.paused, RunAction.complete) => RunStatus.completed,
      (RunStatus.preparing, RunAction.fail) => RunStatus.failed,
      (RunStatus.running, RunAction.fail) => RunStatus.failed,
      (RunStatus.waitingForTool, RunAction.fail) => RunStatus.failed,
      (RunStatus.waitingForApproval, RunAction.fail) => RunStatus.failed,
      (RunStatus.waitingForHumanInput, RunAction.fail) => RunStatus.failed,
      (RunStatus.waitingForAdmission, RunAction.fail) => RunStatus.failed,
      (RunStatus.pausing, RunAction.fail) => RunStatus.failed,
      (RunStatus.paused, RunAction.fail) => RunStatus.failed,
      (RunStatus.cancelling, RunAction.fail) => RunStatus.failed,
      _ => throw InvalidRunTransition(status, action),
    };
    return next;
  }
}

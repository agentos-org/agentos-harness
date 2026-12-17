enum ThreadStatus { idle, running, paused, closed }

enum TurnStatus {
  queued,
  running,
  paused,
  completed,
  failed,
  cancelled,
  superseded,
  rejected,
}

enum RunStatus {
  created,
  preparing,
  waitingForAdmission,
  running,
  waitingForTool,
  waitingForApproval,
  waitingForHumanInput,
  pausing,
  paused,
  cancelling,
  completed,
  failed,
  cancelled,
}

enum StepStatus {
  pending,
  running,
  waiting,
  completed,
  failed,
  skipped,
  cancelled,
}

enum RunAction {
  prepare,
  waitForAdmission,
  start,
  waitForTool,
  requestApproval,
  waitForHumanInput,
  requestPause,
  pause,
  resume,
  requestCancel,
  cancel,
  complete,
  fail,
}

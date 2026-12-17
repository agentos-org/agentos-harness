import 'dart:async';
import 'dart:io';

/// Starts one OS signal watch; every call must return a fresh stream.
typedef ShutdownSignalWatcher = Stream<ProcessSignal> Function();

/// Signals that stop a Harness host on the current platform.
///
/// Windows only delivers Ctrl+C (SIGINT) to a Dart process. Dart cannot hold a
/// SIGTERM listener next to the SIGINT one there: the watch is reported
/// asynchronously as `SignalException ... errno = 50`, which kills the host
/// right after it started listening. Windows also has no graceful SIGTERM:
/// `Process.kill(ProcessSignal.sigterm)` terminates the process outright, so
/// there is nothing to listen for.
List<ProcessSignal> shutdownSignalsFor({required bool isWindows}) =>
    isWindows
    ? const <ProcessSignal>[ProcessSignal.sigint]
    : const <ProcessSignal>[ProcessSignal.sigint, ProcessSignal.sigterm];

/// Completes when the process receives a shutdown signal.
///
/// A signal that cannot be watched is reported through [onWarning] (default:
/// stderr) and skipped. Failing to arm a shutdown signal must never take the
/// host down; if no signal can be armed the future simply stays pending until
/// the process is terminated.
Future<void> waitForShutdownSignal({
  Iterable<ShutdownSignalWatcher>? watchers,
  void Function(String message)? onWarning,
}) async {
  final warn = onWarning ?? stderr.writeln;
  final signalWatchers =
      watchers ??
      shutdownSignalsFor(
        isWindows: Platform.isWindows,
      ).map<ShutdownSignalWatcher>((signal) => signal.watch);

  final received = Completer<void>();
  final subscriptions = <StreamSubscription<ProcessSignal>>[];
  for (final watcher in signalWatchers) {
    try {
      subscriptions.add(
        watcher().listen(
          (_) {
            if (!received.isCompleted) received.complete();
          },
          // Dart reports a failed signal watch through the stream's error
          // channel, so an unhandled error here would crash the host.
          onError: (Object error, StackTrace _) {
            warn('Shutdown signal watch failed: $error');
          },
        ),
      );
    } catch (error) {
      warn('Shutdown signal watch is unavailable: $error');
    }
  }
  await received.future;
  for (final subscription in subscriptions) {
    await subscription.cancel();
  }
}

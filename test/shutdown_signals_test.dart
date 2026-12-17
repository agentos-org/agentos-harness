import 'dart:async';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_server.dart';
import 'package:test/test.dart';

void main() {
  group('shutdownSignalsFor', () {
    test('Windows only listens for SIGINT', () {
      expect(shutdownSignalsFor(isWindows: true), [ProcessSignal.sigint]);
    });

    test('other platforms listen for SIGINT and SIGTERM', () {
      expect(shutdownSignalsFor(isWindows: false), [
        ProcessSignal.sigint,
        ProcessSignal.sigterm,
      ]);
    });
  });

  group('waitForShutdownSignal', () {
    test('completes when a signal arrives', () async {
      await waitForShutdownSignal(
        watchers: [() => Stream.value(ProcessSignal.sigint)],
        onWarning: (message) => fail('Unexpected warning: $message'),
      ).timeout(const Duration(seconds: 2));
    });

    test('survives a signal watch that fails asynchronously', () async {
      // Windows reports an unsupported SIGTERM watch through the stream's
      // error channel; an unhandled error there used to crash the host.
      final warnings = <String>[];
      final done = waitForShutdownSignal(
        watchers: [
          () => Stream<ProcessSignal>.error(
            const SignalException('Failed to listen for SIGTERM'),
          ),
          () => Stream.value(ProcessSignal.sigint),
        ],
        onWarning: warnings.add,
      );

      await done.timeout(const Duration(seconds: 2));
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('Failed to listen for SIGTERM'));
    });

    test('survives a signal watch that throws synchronously', () async {
      final warnings = <String>[];
      final done = waitForShutdownSignal(
        watchers: [
          () => throw const SignalException('SIGTERM is not supported'),
          () => Stream.value(ProcessSignal.sigint),
        ],
        onWarning: warnings.add,
      );

      await done.timeout(const Duration(seconds: 2));
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('SIGTERM is not supported'));
    });

    test('keeps waiting when no signal can be armed', () async {
      var completed = false;
      final done = waitForShutdownSignal(
        watchers: [
          () => Stream<ProcessSignal>.error(const SignalException('nope')),
        ],
        onWarning: (_) {},
      ).then((_) => completed = true);

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(completed, isFalse);
      unawaited(done);
    });

    test('arming the real platform signals raises no unhandled error', () async {
      // Windows regression: holding SIGINT and SIGTERM together fails
      // asynchronously there. package:test fails the case on any unhandled
      // error that surfaces while the signals are armed.
      final warnings = <String>[];
      final done = waitForShutdownSignal(onWarning: warnings.add);

      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(warnings, isEmpty);
      unawaited(done);
    });
  });
}

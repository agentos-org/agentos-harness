import 'dart:io';

import '../observability/process_log.dart';

/// A Dart VM console sink for [HarnessProcessLogEntry] values.
///
/// Core remains platform-neutral: applications can always pass
/// `(entry) => print(entry.line)` directly. This adapter adds an optional
/// colored terminal rendering for native Dart and server applications.
final class HarnessConsoleProcessLogSink {
  final IOSink output;
  final bool useColor;
  final HarnessProcessLogTextFormatter formatter;

  HarnessConsoleProcessLogSink({
    IOSink? output,
    this.useColor = false,
    this.formatter = const HarnessProcessLogTextFormatter(),
  }) : output = output ?? stdout;

  void call(HarnessProcessLogEntry entry) {
    final line = formatter.format(entry);
    final outputLine = useColor ? _colorize(entry, line) : line;
    output.writeln(outputLine);
  }

  String _colorize(HarnessProcessLogEntry entry, String line) {
    final color = switch (entry.level) {
      HarnessProcessLogLevel.debug => '\x1B[36m',
      HarnessProcessLogLevel.info => '\x1B[37m',
      HarnessProcessLogLevel.warning => '\x1B[33m',
      HarnessProcessLogLevel.error => '\x1B[31m',
    };
    return '$color$line\x1B[0m';
  }
}

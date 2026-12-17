import 'dart:io';

import '../observability/trace.dart';

/// A Dart VM sink that prints diagnostic boundary messages to a terminal.
final class HarnessConsoleTraceSink {
  final IOSink output;
  final bool useColor;
  final HarnessTraceTextFormatter formatter;

  HarnessConsoleTraceSink({
    IOSink? output,
    this.useColor = false,
    this.formatter = const HarnessTraceTextFormatter(),
  }) : output = output ?? stdout;

  void call(HarnessTraceEntry entry) {
    final line = formatter.format(entry);
    if (!useColor) {
      output.writeln(line);
      return;
    }
    output.writeln('\x1B[90m$line\x1B[0m');
  }
}

/// A Dart VM sink that appends trace records to a conventional text log.
///
/// Writes are serialized so multiple asynchronous Harness boundaries can use
/// the same sink without interleaving records. Credentials are already
/// redacted by [tracePayload] before an entry reaches this sink.
final class HarnessTraceFileSink {
  final File file;
  final HarnessTraceTextFormatter formatter;

  IOSink? _output;
  Future<void> _tail = Future<void>.value();
  bool _closed = false;

  HarnessTraceFileSink(
    this.file, {
    this.formatter = const HarnessTraceTextFormatter(loggerName: 'harness'),
  });

  Future<void> call(HarnessTraceEntry entry) {
    if (_closed) {
      return Future<void>.error(
        StateError('HarnessTraceFileSink has already been closed'),
      );
    }

    final operation = _tail.then((_) async {
      final output = _output ??= await _open();
      output.writeln(formatter.format(entry));
      await output.flush();
    });
    // Keep the queue usable after an individual write fails, while still
    // returning the original error to the caller that submitted that entry.
    _tail = operation.catchError((Object _, StackTrace __) {});
    return operation;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _tail;
    final output = _output;
    _output = null;
    if (output == null) return;
    await output.flush();
    await output.close();
  }

  Future<IOSink> _open() async {
    await file.parent.create(recursive: true);
    return file.openWrite(mode: FileMode.append);
  }
}

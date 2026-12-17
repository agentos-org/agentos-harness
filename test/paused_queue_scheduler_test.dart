import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test(
    'paused work does not spin and stop control releases queued work',
    () async {
      final child = await Process.start(Platform.resolvedExecutable, [
        'run',
        'test/fixtures/paused_queue_probe.dart',
      ]);
      final output = child.stdout.transform(utf8.decoder).join();
      final errors = child.stderr.transform(utf8.decoder).join();
      try {
        final code = await child.exitCode.timeout(const Duration(seconds: 8));
        expect(code, 0, reason: await errors);
        expect(await output, contains('timer-and-control-responsive'));
      } on TimeoutException {
        child.kill(ProcessSignal.sigkill);
        await child.exitCode;
      fail('Paused queue starved timers and controls: ${await output} ${await errors}');
      }
    },
  );
}

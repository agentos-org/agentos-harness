import 'dart:async';
import 'dart:io';

/// Combines an OS advisory lock with an in-process lock for the same path.
///
/// Some platforms do not make two file handles opened by the same process
/// contend reliably. The local queue therefore matters even when two Harness
/// instances share one Dart isolate; the OS lock still protects separate
/// processes using the same directory.
Future<T> withJsonFileLock<T>(File lockFile, Future<T> Function() action) {
  final key = lockFile.absolute.path;
  final previous = _jsonFileLockTails[key] ?? Future<void>.value();
  final release = Completer<void>();
  final tail = previous.then((_) => release.future);
  _jsonFileLockTails[key] = tail;

  return () async {
    RandomAccessFile? handle;
    var locked = false;
    try {
      await previous;
      handle = await lockFile.open(mode: FileMode.append);
      await handle.lock(FileLock.blockingExclusive);
      locked = true;
      return await action();
    } finally {
      try {
        if (handle != null) {
          try {
            if (locked) await handle.unlock();
          } finally {
            await handle.close();
          }
        }
      } finally {
        if (!release.isCompleted) release.complete();
        if (identical(_jsonFileLockTails[key], tail)) {
          _jsonFileLockTails.remove(key);
        }
      }
    }
  }();
}

final Map<String, Future<void>> _jsonFileLockTails = {};

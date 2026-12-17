import 'dart:io';
import 'dart:typed_data';

import 'json_file_lock.dart';

typedef HarnessFileMetadata = ({
  bool isFile,
  int size,
  DateTime modified,
  DateTime changed,
});

// ignore: slash_for_doc_comments
/**
 * File storage needed by Harness persistence adapters.
 *
 * @author uncle
 * @since 2026/12/11 15:57
 */
abstract interface class HarnessFileStorage {
  HarnessStorageFile file(String path);

  Future<void> createDirectory(String path);

  Stream<HarnessStorageFile> listFiles(String path, {bool followLinks = false});

  /// Waits for exclusive access, including across processes sharing the store.
  Future<T> withLock<T>(String path, Future<T> Function() action);
}

/// A file addressed by a persistence adapter. I/O failures use
/// [FileSystemException], including missing files on direct reads or deletion.
abstract interface class HarnessStorageFile {
  String get path;

  Future<bool> exists();

  Future<HarnessFileMetadata> stat();

  Future<int> length();

  Future<Uint8List> readAsBytes();

  Future<String> readAsString();

  Future<List<String>> readAsLines();

  Future<void> writeAsString(
    String contents, {
    bool append = false,
    bool flush = false,
  });

  Future<void> truncate(int length);

  /// Atomically publishes this file at the destination, replacing it if needed.
  Future<void> rename(String destination);

  Future<void> delete();
}

/// Local journal scans stream from disk. Backends that only expose a whole
/// object keep their existing read contract.
extension HarnessStorageFileReads on HarnessStorageFile {
  Stream<List<int>> readChunks() {
    final file = this;
    if (file is _LocalHarnessStorageFile) return file._file.openRead();
    return Stream.fromFuture(readAsBytes());
  }
}

/// The existing local filesystem and cross-process file locks.
final class LocalHarnessFileStorage implements HarnessFileStorage {
  const LocalHarnessFileStorage();

  @override
  HarnessStorageFile file(String path) => _LocalHarnessStorageFile(File(path));

  @override
  Future<void> createDirectory(String path) =>
      Directory(path).create(recursive: true);

  @override
  Stream<HarnessStorageFile> listFiles(
    String path, {
    bool followLinks = false,
  }) async* {
    final directory = Directory(path);
    if (!await directory.exists()) return;
    await for (final entry in directory.list(followLinks: followLinks)) {
      if (entry is File) yield _LocalHarnessStorageFile(entry);
    }
  }

  @override
  Future<T> withLock<T>(String path, Future<T> Function() action) =>
      withJsonFileLock(File(path), action);
}

final class _LocalHarnessStorageFile implements HarnessStorageFile {
  final File _file;

  const _LocalHarnessStorageFile(this._file);

  @override
  String get path => _file.path;

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<HarnessFileMetadata> stat() async {
    final stat = await _file.stat();
    return (
      isFile: stat.type == FileSystemEntityType.file,
      size: stat.size,
      modified: stat.modified,
      changed: stat.changed,
    );
  }

  @override
  Future<int> length() => _file.length();

  @override
  Future<Uint8List> readAsBytes() => _file.readAsBytes();

  @override
  Future<String> readAsString() => _file.readAsString();

  @override
  Future<List<String>> readAsLines() => _file.readAsLines();

  @override
  Future<void> writeAsString(
    String contents, {
    bool append = false,
    bool flush = false,
  }) => _file.writeAsString(
    contents,
    mode: append ? FileMode.append : FileMode.write,
    flush: flush,
  );

  @override
  Future<void> truncate(int length) async {
    final handle = await _file.open(mode: FileMode.append);
    try {
      await handle.truncate(length);
      await handle.flush();
    } finally {
      await handle.close();
    }
  }

  @override
  Future<void> rename(String destination) => _file.rename(destination);

  @override
  Future<void> delete() => _file.delete();
}

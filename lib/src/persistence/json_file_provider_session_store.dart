import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

import 'harness_file_storage.dart';
import 'provider_session_store.dart';

/// Durable, host-local index of engine-owned sessions.
final class JsonFileProviderSessionStore implements ProviderSessionStore {
  final String directoryPath;
  final HarnessFileStorage _fileStorage;

  const JsonFileProviderSessionStore(
    this.directoryPath, {
    this._fileStorage = const LocalHarnessFileStorage(),
  });

  @override
  Future<ProviderSessionBinding?> read(String provider, String key) => _locked(
    () async {
      final file = _file(provider, key);
      if (!await file.exists()) return null;
      final binding = _decode(await file.readAsString());
      if (binding.provider != provider || binding.key != key) {
        throw const FormatException('Provider session index identity mismatch');
      }
      return binding;
    },
  );

  @override
  Future<void> write(ProviderSessionBinding binding) => _locked(() async {
    final file = _file(binding.provider, binding.key);
    final temporary = _fileStorage.file('${file.path}.$pid.tmp');
    try {
      await temporary.writeAsString(jsonEncode(binding.toJson()), flush: true);
      await temporary.rename(file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  });

  @override
  Future<List<ProviderSessionBinding>> listForThread(String threadId) =>
      _locked(() async {
        final result = <ProviderSessionBinding>[];
        await for (final entry in _fileStorage.listFiles(directoryPath)) {
          if (!entry.path.endsWith('.json')) continue;
          final binding = _decode(await entry.readAsString());
          if (binding.threadId == threadId) result.add(binding);
        }
        return result;
      });

  @override
  Future<void> remove(ProviderSessionBinding binding) => _locked(() async {
    final file = _file(binding.provider, binding.key);
    if (!await file.exists()) return;
    final current = _decode(await file.readAsString());
    if (current.sessionId != binding.sessionId ||
        current.threadId != binding.threadId) {
      throw StateError('Provider session binding changed during deletion');
    }
    await file.delete();
  });

  Future<T> _locked<T>(Future<T> Function() action) async {
    await _fileStorage.createDirectory(directoryPath);
    return _fileStorage.withLock(path.join(directoryPath, '.lock'), action);
  }

  HarnessStorageFile _file(String provider, String key) => _fileStorage.file(
    path.join(
      directoryPath,
      '${sha256.convert(utf8.encode('$provider\u0000$key'))}.json',
    ),
  );

  ProviderSessionBinding _decode(String text) {
    final value = jsonDecode(text);
    if (value is! Map) {
      throw const FormatException('Invalid provider session index');
    }
    return ProviderSessionBinding.fromJson(
      value.map((key, value) => MapEntry(key.toString(), value)),
    );
  }
}

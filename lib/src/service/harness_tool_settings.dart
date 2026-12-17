import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../persistence/harness_file_storage.dart';

/// Machine-wide Harness tool settings managed by the official Harness app.
///
/// Only explicitly disabled IDs are persisted. Any tool that is not in this
/// set is enabled by default, including tools discovered after a refresh.
final class HarnessToolSettings {
  final Set<String> disabledToolIds;

  HarnessToolSettings({Iterable<String> disabledToolIds = const <String>[]})
    : disabledToolIds = Set.unmodifiable(
        disabledToolIds
            .where((id) => id.trim().isNotEmpty)
            .map((id) => id.trim()),
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'disabledToolIds': disabledToolIds.toList()..sort(),
  };

  factory HarnessToolSettings.fromJson(Map<String, Object?> json) {
    final value = json['disabledToolIds'];
    if (value is! List || value.any((id) => id is! String)) {
      throw const FormatException('disabledToolIds must be a list of strings');
    }
    return HarnessToolSettings(disabledToolIds: value.cast<String>());
  }
}

/// Shared source of truth for the Harness app and every client using the same
/// Harness runtime.
abstract interface class HarnessToolSettingsStore {
  Future<HarnessToolSettings> read();

  Future<HarnessToolSettings> replace(HarnessToolSettings settings);
}

final class InMemoryHarnessToolSettingsStore
    implements HarnessToolSettingsStore {
  HarnessToolSettings _settings;

  InMemoryHarnessToolSettingsStore({HarnessToolSettings? initial})
    : _settings = initial ?? HarnessToolSettings();

  @override
  Future<HarnessToolSettings> read() async => _settings;

  @override
  Future<HarnessToolSettings> replace(HarnessToolSettings settings) async {
    _settings = settings;
    return _settings;
  }
}

/// JSON-backed settings for the official Harness server composition.
///
/// The file lives alongside the selected Harness data store, so settings
/// survive app restarts and are shared by the local and remote HTTP listeners.
final class JsonFileHarnessToolSettingsStore
    implements HarnessToolSettingsStore {
  final File file;
  final HarnessFileStorage _fileStorage;
  HarnessToolSettings _settings;
  Future<void> _tail = Future<void>.value();

  JsonFileHarnessToolSettingsStore._(
    this.file,
    this._fileStorage,
    this._settings,
  );

  static Future<JsonFileHarnessToolSettingsStore> open(
    String filePath, {
    HarnessFileStorage fileStorage = const LocalHarnessFileStorage(),
  }) async {
    final file = File(filePath);
    if (!file.isAbsolute) {
      throw ArgumentError.value(filePath, 'filePath', 'absolute path required');
    }
    await fileStorage.createDirectory(file.parent.path);
    final stored = fileStorage.file(file.path);
    if (!await stored.exists()) {
      return JsonFileHarnessToolSettingsStore._(
        file,
        fileStorage,
        HarnessToolSettings(),
      );
    }
    final decoded = jsonDecode(await stored.readAsString());
    if (decoded is! Map) {
      throw const FormatException(
        'Harness tool settings must be a JSON object',
      );
    }
    return JsonFileHarnessToolSettingsStore._(
      file,
      fileStorage,
      HarnessToolSettings.fromJson(
        decoded.map((key, value) => MapEntry(key.toString(), value)),
      ),
    );
  }

  @override
  Future<HarnessToolSettings> read() async {
    await _tail;
    return _settings;
  }

  @override
  Future<HarnessToolSettings> replace(HarnessToolSettings settings) {
    final completer = Completer<HarnessToolSettings>();
    _tail = _tail.then((_) async {
      try {
        final contents = const JsonEncoder.withIndent('  ')
            .convert({'version': 1, ...settings.toJson()});
        final temporary = _fileStorage.file('${file.path}.tmp');
        await temporary.writeAsString('$contents\n', flush: true);
        await temporary.rename(file.path);
        _settings = settings;
        completer.complete(_settings);
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }
}

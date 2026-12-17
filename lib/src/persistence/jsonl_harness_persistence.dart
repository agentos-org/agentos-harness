import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

import '../events/event_bus.dart';
import '../events/harness_event.dart';
import 'harness_checkpoint.dart';
import 'harness_persistence.dart';
import 'json_file_harness_persistence.dart';
import 'harness_file_storage.dart';

/// One append-only JSONL journal per Harness conversation.
///
/// A committed event and its checkpoint patch share a physical record. A
/// partially written last record is ignored on reads and removed before the
/// next append. The file is the durable source of conversation state; SQLite
/// may still be used by the host for queues and other operational metadata.
final class JsonlHarnessPersistence
    implements
        HarnessPersistence,
        HarnessThreadPersistenceLifecycle,
        HarnessThreadCatalog,
        AtomicHarnessPersistence,
        StrictEventPersistence,
        StrictRecoveryPersistence,
        EventReplayMetadata,
        RunScopedEventJournal,
        EventCompactionStore,
        HarnessCheckpointMigrator {
  final String directoryPath;
  final bool includeSecrets;
  final bool strictDecoding;
  final JsonFileHarnessPersistence leaseStore;

  /// LRU budget for journals with replayable event bodies, in file bytes.
  /// Zero disables both journal caches.
  final int maxCacheBytes;
  final HarnessFileStorage _fileStorage;

  /// Independent, shared LRU budget for append-only state. Each entry uses
  /// a fixed membership filter and a size estimate for the current checkpoint.
  /// No event payloads are retained in this tier.
  final int maxAppendCacheBytes;

  /// Host cleanup for separately composed stores, before conversation removal.
  /// The checkpoint remains readable if cleanup fails, allowing an idempotent retry.
  final Future<void> Function(String threadId, HarnessCheckpoint? checkpoint)?
  beforeDeleteThread;
  final LinkedHashMap<String, _JournalCache> _cache = LinkedHashMap();
  // Titles are tiny compared with journals and must remain available even
  // after the event/checkpoint cache evicts a large conversation.
  final Map<String, _TitleCache> _titleCache = {};
  int _cachedBytes = 0;
  final LinkedHashMap<String, _JournalCache> _writers = LinkedHashMap();
  int _writerBytes = 0;
  int _fullReplayCount = 0;

  /// Diagnostic count of journal scans from byte zero, including cold opens.
  int get fullReplayCount => _fullReplayCount;

  JsonlHarnessPersistence(
    this.directoryPath, {
    this.includeSecrets = false,
    this.strictDecoding = true,
    this.maxCacheBytes = 64 * 1024 * 1024,
    this.maxAppendCacheBytes = 32 * 1024 * 1024,
    this.beforeDeleteThread,
    JsonFileHarnessPersistence? leaseStore,
    HarnessFileStorage fileStorage = const LocalHarnessFileStorage(),
  }) : _fileStorage = fileStorage,
       leaseStore =
           leaseStore ??
           JsonFileHarnessPersistence(
             path.join(directoryPath, '.control'),
             fileStorage: fileStorage,
           );

  @override
  bool get strictRecoveryEnabled => strictDecoding;

  @override
  Future<HarnessCheckpoint> migrateCheckpoint(
    HarnessCheckpoint checkpoint,
  ) async => checkpoint;

  @override
  Future<void> saveCheckpoint(HarnessCheckpoint checkpoint) async {
    await leaseStore.withCheckpointLeaseFence(checkpoint, () async {
      await _withJournal(checkpoint.threadId, (file, state) async {
        final next = checkpoint.toJson(includeSecrets: includeSecrets);
        await _append(
          file,
          state,
          _checkpointRecord(state.checkpoint, next),
          checkpoint: checkpoint,
        );
      });
      return true;
    });
  }

  @override
  Future<HarnessCheckpoint?> loadCheckpoint(String threadId) =>
      _withJournal(threadId, (file, state) async => _decodeCheckpoint(state));

  @override
  Future<List<HarnessCheckpoint>> loadCheckpoints() async {
    final files = await _fileStorage
        .listFiles(directoryPath)
        .where((entry) => entry.path.endsWith('.jsonl'))
        .toList();
    files.sort((left, right) => left.path.compareTo(right.path));
    final checkpoints = <HarnessCheckpoint>[];
    for (final file in files) {
      final state = await _withFile(file, (state) async => state);
      final checkpoint = _decodeCheckpoint(state);
      if (checkpoint != null) checkpoints.add(checkpoint);
    }
    return List.unmodifiable(checkpoints);
  }

  @override
  Future<List<HarnessThreadEntry>> listThreadEntries() async {
    final entries = <HarnessThreadEntry>[];
    await for (final file in _fileStorage.listFiles(directoryPath)) {
      if (!file.path.endsWith('.jsonl')) continue;
      final entry =
          await _readIndex(file, await file.stat()) ??
          await _fileStorage.withLock('${file.path}.lock', () async {
            final stat = await file.stat();
            if (!stat.isFile) return null;
            // Another process may have rebuilt the index while we waited.
            final indexed = await _readIndex(file, stat);
            if (indexed != null) return indexed;
            final state = await _load(file);
            final checkpoint = _decodeCheckpoint(state);
            if (checkpoint == null) return null;
            final entry = HarnessThreadEntry.fromCheckpoint(checkpoint);
            await _writeIndex(file, stat, entry, state.title);
            return entry;
          });
      if (entry != null) entries.add(entry);
    }
    return entries;
  }

  HarnessStorageFile _indexFile(HarnessStorageFile file) =>
      _fileStorage.file('${file.path}.index');

  Future<HarnessThreadEntry?> _readIndex(
    HarnessStorageFile file,
    HarnessFileMetadata stat,
  ) async {
    if (!stat.isFile) return null;
    try {
      final record = _map(jsonDecode(await _indexFile(file).readAsString()));
      if (record['size'] != stat.size ||
          record['modified'] != stat.modified.microsecondsSinceEpoch ||
          record['changed'] != stat.changed.microsecondsSinceEpoch) {
        return null;
      }
      final entry = HarnessThreadEntry.fromJson(_map(record['entry']));
      _titleCache[file.path] = _TitleCache(
        stat,
        entry.threadId,
        record['title'] as String?,
      );
      return entry;
    } on FileSystemException {
      // A missing index is rebuilt from the authoritative journal.
      return null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Future<void> _writeIndex(
    HarnessStorageFile file,
    HarnessFileMetadata stat,
    HarnessThreadEntry entry,
    String? title,
  ) async {
    // Writers hold the journal lock. Publish the sidecar atomically so
    // readers can use it without locking the journal.
    final index = _indexFile(file);
    final temporary = _fileStorage.file('${index.path}.tmp');
    try {
      await temporary.writeAsString(
        jsonEncode({
          'size': stat.size,
          'modified': stat.modified.microsecondsSinceEpoch,
          'changed': stat.changed.microsecondsSinceEpoch,
          'entry': entry.toJson(),
          'title': title,
        }),
      );
      await temporary.rename(index.path);
    } on FileSystemException {
      // The journal is already committed. A later read can rebuild the index.
      try {
        if (await temporary.exists()) await temporary.delete();
      } on FileSystemException {
        // A later rebuild can overwrite the temporary file.
      }
    }
  }

  @override
  Future<void> appendEvent(HarnessEvent event) async {
    await _withJournal(event.threadId, (file, state) async {
      if (event.sequence <= state.compactedThrough) return;
      await _append(file, state, {'type': 'event', 'event': event.toJson()});
    });
  }

  @override
  Future<bool> appendEventIfNext(HarnessEvent event) =>
      _withJournal(event.threadId, (file, state) async {
        if (!await _mayAppend(file, event, state)) return false;
        await _append(file, state, {'type': 'event', 'event': event.toJson()});
        return true;
      });

  @override
  Future<bool> commitEventAndCheckpoint(
    HarnessEvent event,
    HarnessCheckpoint checkpoint,
  ) async {
    if (event.threadId != checkpoint.threadId) return false;
    return leaseStore.withCheckpointLeaseFence(checkpoint, () async {
      return _withJournal(event.threadId, (file, state) async {
        if (!await _mayAppend(file, event, state)) return false;
        final next = checkpoint.toJson(includeSecrets: includeSecrets);
        final checkpointRecord = _checkpointRecord(state.checkpoint, next);
        await _append(file, state, {
          'type': 'commit',
          'event': event.toJson(),
          'checkpoint': checkpointRecord,
        }, checkpoint: checkpoint);
        return true;
      });
    });
  }

  @override
  Future<List<HarnessEvent>> readEvents(
    String threadId, {
    int afterSequence = 0,
  }) => _withJournal(
    threadId,
    (file, state) async => List.unmodifiable(
      state.events.values
          .where((event) => event.sequence > afterSequence)
          .toList()
        ..sort((left, right) => left.sequence.compareTo(right.sequence)),
    ),
    requireEvents: true,
  );

  @override
  Future<List<HarnessEvent>> readRunEvents(
    String threadId,
    String runId, {
    int afterSequence = 0,
  }) async => (await readEvents(threadId, afterSequence: afterSequence))
      .where((event) => event.runId == runId || event.payload['runId'] == runId)
      .toList(growable: false);

  @override
  Future<EventReplayWindow> eventWindow(String threadId) =>
      _withJournal(threadId, (file, state) async {
        final events = state.events.values.toList()
          ..sort((left, right) => left.sequence.compareTo(right.sequence));
        if (events.isEmpty) {
          return state.compactedThrough < 0
              ? const EventReplayWindow()
              : EventReplayWindow(earliestSequence: state.compactedThrough + 1);
        }
        return EventReplayWindow(
          earliestSequence: events.first.sequence,
          latestSequence: events.last.sequence,
        );
      }, requireEvents: true);

  @override
  Future<EventReplayWindow> runEventWindow(
    String threadId,
    String runId,
  ) async {
    final events = await readRunEvents(threadId, runId);
    return events.isEmpty
        ? const EventReplayWindow()
        : EventReplayWindow(
            earliestSequence: events.first.sequence,
            latestSequence: events.last.sequence,
          );
  }

  @override
  Future<int> compactEvents(
    String threadId, {
    required int throughSequence,
  }) async {
    if (throughSequence < 0) {
      throw ArgumentError.value(throughSequence, 'throughSequence');
    }
    return _withJournal(threadId, (file, state) async {
      final removed = state.events.values
          .where((event) => event.sequence <= throughSequence)
          .length;
      await _append(file, state, {
        'type': 'compaction',
        'throughSequence': throughSequence,
      });
      return removed;
    }, requireEvents: true);
  }

  /// Imports a complete legacy snapshot. Replacement is only appropriate
  /// while the host's exclusive migration lock is held, before its migration
  /// marker is published and before the journals can be used by the engine.
  Future<void> importSession(
    HarnessCheckpoint checkpoint,
    List<HarnessEvent> events, {
    String? title,
    int? compactedThrough,
    bool replaceExisting = false,
  }) async {
    await _withJournal(checkpoint.threadId, (file, state) async {
      if (state.checkpoint != null && !replaceExisting) return;
      final records = <Map<String, Object?>>[
        {'type': 'header', 'version': 1, 'threadId': checkpoint.threadId},
        {
          'type': 'snapshot',
          'value': checkpoint.toJson(includeSecrets: includeSecrets),
        },
        if (title != null) {'type': 'title', 'value': title},
        if (compactedThrough != null && compactedThrough >= 0)
          {'type': 'compaction', 'throughSequence': compactedThrough},
        for (final event in events) {'type': 'event', 'event': event.toJson()},
      ];
      final temporary = _fileStorage.file(
        '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
      );
      try {
        await temporary.writeAsString(
          '${records.map(jsonEncode).join('\n')}\n',
          flush: true,
        );
        await temporary.rename(file.path);
        _removeCache(file.path);
        _titleCache.remove(file.path);
      } finally {
        if (await temporary.exists()) await temporary.delete();
      }
    });
  }

  Future<Map<String, String>> loadTitles() async {
    final titles = <String, String>{};
    await for (final entry in _fileStorage.listFiles(directoryPath)) {
      if (!entry.path.endsWith('.jsonl')) continue;
      final stat = await entry.stat();
      final cached = _titleCache[entry.path];
      if (cached != null && cached.metadata == stat) {
        if (cached.threadId != null && cached.title != null) {
          titles[cached.threadId!] = cached.title!;
        }
        continue;
      }
      final state = await _withFile(entry, (state) async => state);
      if (state.threadId != null && state.title != null) {
        titles[state.threadId!] = state.title!;
      }
    }
    return titles;
  }

  Future<void> renameThread(String threadId, String title) => _withJournal(
    threadId,
    (file, state) => _append(file, state, {'type': 'title', 'value': title}),
  );

  @override
  Future<void> deleteThread(String threadId) async {
    final checkpoint = await loadCheckpoint(threadId);
    await beforeDeleteThread?.call(threadId, checkpoint);
    await leaseStore.deleteThread(
      threadId,
      additionalRunIds: {
        for (final run in checkpoint?.runs ?? <HarnessRunCheckpoint>[])
          run.runId,
      },
    );
    await _withJournal(threadId, (file, state) async {
      if (await file.exists()) await file.delete();
      try {
        await _indexFile(file).delete();
      } on FileSystemException {
        // A sidecar without its journal is ignored.
      }
      _removeCache(file.path);
      _titleCache.remove(file.path);
    });
  }

  Future<bool> _mayAppend(
    HarnessStorageFile file,
    HarnessEvent event,
    _JournalState state,
  ) async {
    if (event.sequence <= state.compactedThrough ||
        (state.highestSequence != null &&
            event.sequence <= state.highestSequence!)) {
      return false;
    }
    final filter = state.filter;
    if (filter == null) return !state.events.containsKey(event.eventId);
    if (!filter.mightContain(event)) return true;
    // A filter hit can be a collision or a compacted ID. Only an exact
    // lookup under the same file lock may reject an otherwise valid append.
    final exact = await _replay(file, _JournalState(lookupId: event.eventId));
    return !exact.events.containsKey(event.eventId);
  }

  HarnessCheckpoint? _decodeCheckpoint(_JournalState state) =>
      state.checkpoint == null
      ? null
      : HarnessCheckpoint.fromJson(state.checkpoint!, strict: strictDecoding);

  HarnessStorageFile _file(String threadId) => _fileStorage.file(
    path.join(directoryPath, '${sha256.convert(utf8.encode(threadId))}.jsonl'),
  );

  Future<T> _withJournal<T>(
    String threadId,
    Future<T> Function(HarnessStorageFile file, _JournalState state) action, {
    bool requireEvents = false,
  }) async {
    if (threadId.trim().isEmpty) {
      throw ArgumentError('threadId must not be empty');
    }
    final file = _file(threadId);
    return _withFile(
      file,
      (state) => action(file, state),
      expectedThreadId: threadId,
      requireEvents: requireEvents,
    );
  }

  Future<T> _withFile<T>(
    HarnessStorageFile file,
    Future<T> Function(_JournalState state) action, {
    String? expectedThreadId,
    bool requireEvents = false,
  }) async {
    await _fileStorage.createDirectory(directoryPath);
    return _fileStorage.withLock('${file.path}.lock', () async {
      final state = await _load(file, requireEvents: requireEvents);
      if (state.threadId != null &&
          expectedThreadId != null &&
          state.threadId != expectedThreadId) {
        throw const FormatException('JSONL thread identity mismatch');
      }
      state.threadId ??= expectedThreadId;
      return action(state);
    });
  }

  Future<_JournalState> _load(
    HarnessStorageFile file, {
    bool requireEvents = false,
  }) async {
    final stat = await file.stat();
    if (!stat.isFile) {
      _removeCache(file.path);
      _titleCache.remove(file.path);
      return _JournalState();
    }
    final cached = _cache[file.path] ?? _writers[file.path];
    if (cached != null &&
        cached.metadata == stat &&
        (!requireEvents || cached.state.filter == null)) {
      final tier = cached.state.filter == null ? _cache : _writers;
      tier.remove(file.path);
      tier[file.path] = cached;
      return cached.state;
    }
    _removeCache(file.path);
    _titleCache.remove(file.path);
    final compact =
        !requireEvents && maxCacheBytes > 0 && stat.size > maxCacheBytes;
    final state = await _replay(
      file,
      _JournalState(filter: compact ? _EventFilter() : null),
    );
    _putCache(file.path, _JournalCache(stat, state));
    return state;
  }

  // Decode only complete records. A torn tail can include half a UTF-8
  // character, so split on LF bytes before decoding and never consume it.
  Future<_JournalState> _replay(
    HarnessStorageFile file,
    _JournalState state,
  ) async {
    _fullReplayCount++;
    final pending = BytesBuilder(copy: false);
    var offset = 0;
    await for (final chunk in file.readChunks()) {
      var start = 0;
      while (true) {
        final end = chunk.indexOf(10, start);
        if (end < 0) break;
        final String line;
        if (pending.isEmpty) {
          line = utf8.decoder.convert(chunk, start, end);
        } else {
          pending.add(chunk.sublist(start, end));
          line = utf8.decode(pending.takeBytes());
        }
        start = end + 1;
        state.validBytes = offset + start;
        if (line.isEmpty || line == '\r') continue;
        _applyRecord(state, _map(jsonDecode(line)));
      }
      if (start < chunk.length) pending.add(chunk.sublist(start));
      offset += chunk.length;
    }
    if (state.threadId == null && state.validBytes > 0) {
      throw const FormatException('JSONL journal is missing its header');
    }
    return state;
  }

  Future<void> _append(
    HarnessStorageFile file,
    _JournalState state,
    Map<String, Object?> record, {
    HarnessCheckpoint? checkpoint,
  }) async {
    final exists = await file.exists();
    if (exists) {
      final length = await file.length();
      if (length != state.validBytes) {
        await file.truncate(state.validBytes);
      }
    }
    final header = state.validBytes == 0
        ? '${jsonEncode({'type': 'header', 'version': 1, 'threadId': state.threadId})}\n'
        : '';
    try {
      final encoded = jsonEncode(record);
      await file.writeAsString('$header$encoded\n', append: true, flush: true);
      _applyRecord(state, _map(jsonDecode(encoded)));
      final stat = await file.stat();
      state.validBytes = stat.size;
      _putCache(file.path, _JournalCache(stat, state));
      if (checkpoint != null) {
        await _writeIndex(
          file,
          stat,
          HarnessThreadEntry.fromCheckpoint(checkpoint),
          state.title,
        );
      }
    } catch (_) {
      _removeCache(file.path);
      _titleCache.remove(file.path);
      rethrow;
    }
  }

  void _removeCache(String path) {
    final full = _cache.remove(path);
    if (full != null) _cachedBytes -= full.metadata.size;
    final writer = _writers.remove(path);
    if (writer != null) _writerBytes -= writer.charge;
  }

  void _putCache(String path, _JournalCache entry) {
    _removeCache(path);
    _titleCache[path] = _TitleCache(
      entry.metadata,
      entry.state.threadId,
      entry.state.title,
    );
    if (maxCacheBytes <= 0) return;
    if (entry.metadata.size > maxCacheBytes || entry.state.filter != null) {
      _putWriter(path, entry);
      return;
    }
    while (_cachedBytes + entry.metadata.size > maxCacheBytes &&
        _cache.isNotEmpty) {
      final oldest = _cache.keys.first;
      final evicted = _cache.remove(oldest)!;
      _cachedBytes -= evicted.metadata.size;
      _putWriter(oldest, evicted);
    }
    _cache[path] = entry;
    _cachedBytes += entry.metadata.size;
  }

  void _putWriter(String path, _JournalCache entry) {
    if (maxAppendCacheBytes < _EventFilter.bytes) return;
    final state = entry.state;
    final charge =
        _EventFilter.bytes +
        256 +
        path.length * 2 +
        _estimateBytes(state.threadId) +
        _estimateBytes(state.title) +
        state.checkpointBytes;
    if (charge > maxAppendCacheBytes) return;
    while (_writerBytes + charge > maxAppendCacheBytes && _writers.isNotEmpty) {
      _removeCache(_writers.keys.first);
    }
    _writers[path] = _JournalCache(entry.metadata, state.forAppend(), charge);
    _writerBytes += charge;
  }

  void _applyRecord(_JournalState state, Map<String, Object?> record) {
    switch (record['type']) {
      case 'header':
        if (state.threadId != null ||
            record['version'] != 1 ||
            record['threadId'] is! String) {
          throw const FormatException('Invalid JSONL journal header');
        }
        state.threadId = record['threadId'] as String;
      case 'snapshot':
        state.checkpoint = _map(record['value']);
        state._checkpointBytes = null;
      case 'patch':
        final checkpoint = state.checkpoint;
        if (checkpoint == null || record['ops'] is! List) {
          throw const FormatException('Invalid checkpoint patch');
        }
        for (final operation in record['ops'] as List) {
          _applyOperation(state, _map(operation));
        }
      case 'commit':
        _applyRecord(state, _map(record['checkpoint']));
        _applyEvent(state, record['event']);
      case 'event':
        _applyEvent(state, record['event']);
      case 'compaction':
        final through = record['throughSequence'];
        if (through is! int || through < 0) {
          throw const FormatException('Invalid compaction');
        }
        if (through > state.compactedThrough) state.compactedThrough = through;
        state.events.removeWhere(
          (_, event) => event.sequence <= state.compactedThrough,
        );
      case 'title':
        if (record['value'] is! String) {
          throw const FormatException('Invalid title');
        }
        state.title = record['value'] as String;
      default:
        throw FormatException('Unsupported JSONL record: ${record['type']}');
    }
  }

  void _applyEvent(_JournalState state, Object? value) {
    final event = HarnessEvent.fromJson(_map(value), strict: strictDecoding);
    if (event.threadId != state.threadId) {
      throw const FormatException('Event thread identity mismatch');
    }
    if (event.sequence > state.compactedThrough) {
      if (state.filter != null) {
        state.filter!.add(event);
      } else if (state.lookupId == null || state.lookupId == event.eventId) {
        state.events[event.eventId] = event;
      }
    }
    if (state.highestSequence == null ||
        event.sequence > state.highestSequence!) {
      state.highestSequence = event.sequence;
    }
  }
}

final class _JournalState {
  _JournalState({this.filter, this.lookupId});
  final _EventFilter? filter;
  final String? lookupId;
  int? _checkpointBytes;
  int get checkpointBytes => _checkpointBytes ??= _estimateBytes(checkpoint);

  // Never discard a reader's events in place. Another thread's cache
  // insertion can evict this entry while its owner is awaiting file I/O.
  _JournalState forAppend() {
    if (filter != null) return this;
    final ids = _EventFilter();
    for (final event in events.values) {
      ids.add(event);
    }
    return _JournalState(filter: ids)
      ..threadId = threadId
      ..title = title
      ..validBytes = validBytes
      ..compactedThrough = compactedThrough
      ..highestSequence = highestSequence
      ..checkpoint = checkpoint
      .._checkpointBytes = _checkpointBytes;
  }

  String? threadId;
  String? title;
  int validBytes = 0;
  int compactedThrough = -1;
  int? highestSequence;
  Map<String, Object?>? checkpoint;
  final Map<String, HarnessEvent> events = {};
}

// Conservative cache accounting for JSON trees, not a VM heap measurement.
int _estimateBytes(Object? value) {
  if (value is String) return 32 + value.length * 2;
  if (value is List) {
    var bytes = 64;
    for (final item in value) {
      bytes += 16 + _estimateBytes(item);
    }
    return bytes;
  }
  if (value is Map) {
    var bytes = 128;
    value.forEach((key, item) {
      bytes += 64 + _estimateBytes(key) + _estimateBytes(item);
    });
    return bytes;
  }
  return 16;
}

/// Bounded negative membership test, never an authority for duplicates.
/// Engine IDs encode the sequence. If every ID has that form, the strict
/// high-water check already rules out duplicates for a new engine ID.
final class _EventFilter {
  static const bytes = 1024 * 1024;
  static const _mask = bytes * 8 - 1;
  final _bits = Uint8List(bytes);
  bool _onlyEngineIds = true;

  bool _engineId(HarnessEvent event) =>
      event.eventId == '${event.threadId}:event:${event.sequence}';

  void add(HarnessEvent event) {
    if (!_engineId(event)) _onlyEngineIds = false;
    _probe(event.eventId, insert: true);
  }

  bool mightContain(HarnessEvent event) =>
      !(_onlyEngineIds && _engineId(event)) &&
      _probe(event.eventId, insert: false);

  // Double hashing with an odd stride for a power-of-two bit count.
  bool _probe(String id, {required bool insert}) {
    var slot = id.hashCode & _mask;
    var stride = 0x811c9dc5;
    for (var i = 0; i < id.length; i++) {
      stride = ((stride ^ id.codeUnitAt(i)) * 0x01000193) & _mask;
    }
    stride |= 1;
    for (var i = 0; i < 6; i++) {
      final bit = 1 << (slot & 7);
      if (insert) {
        _bits[slot >> 3] |= bit;
      } else if ((_bits[slot >> 3] & bit) == 0) {
        return false;
      }
      slot = (slot + stride) & _mask;
    }
    return true;
  }
}

final class _JournalCache {
  final HarnessFileMetadata metadata;
  final _JournalState state;
  final int charge;
  _JournalCache(this.metadata, this.state, [this.charge = 0]);
}

final class _TitleCache {
  final HarnessFileMetadata metadata;
  final String? threadId;
  final String? title;
  _TitleCache(this.metadata, this.threadId, this.title);
}

Map<String, Object?> _map(Object? value) {
  if (value is! Map) throw const FormatException('Expected a JSON object');
  return value.map((key, value) => MapEntry(key.toString(), value));
}

Map<String, Object?> _checkpointRecord(
  Map<String, Object?>? previous,
  Map<String, Object?> next,
) {
  if (previous == null) return {'type': 'snapshot', 'value': next};
  final operations = <Map<String, Object?>>[];
  _diff(previous, next, const [], operations);
  return {'type': 'patch', 'ops': operations};
}

void _diff(
  Object? previous,
  Object? next,
  List<Object> path,
  List<Map<String, Object?>> operations,
) {
  if (previous is Map && next is Map) {
    for (final key in previous.keys) {
      if (!next.containsKey(key)) {
        operations.add({
          'op': 'remove',
          'path': [...path, key as String],
        });
      }
    }
    for (final key in next.keys) {
      final childPath = <Object>[...path, key as String];
      if (!previous.containsKey(key)) {
        operations.add({'op': 'set', 'path': childPath, 'value': next[key]});
      } else {
        _diff(previous[key], next[key], childPath, operations);
      }
    }
    return;
  }
  if (previous is List && next is List) {
    final common = previous.length < next.length
        ? previous.length
        : next.length;
    for (var i = 0; i < common; i++) {
      _diff(previous[i], next[i], [...path, i], operations);
    }
    for (var i = previous.length - 1; i >= next.length; i--) {
      operations.add({
        'op': 'remove',
        'path': [...path, i],
      });
    }
    for (var i = common; i < next.length; i++) {
      operations.add({'op': 'append', 'path': path, 'value': next[i]});
    }
    return;
  }
  if (previous != next) {
    operations.add({'op': 'set', 'path': path, 'value': next});
  }
}

void _applyOperation(_JournalState state, Map<String, Object?> operation) {
  final components = operation['path'];
  if (components is! List) {
    throw const FormatException('Invalid checkpoint patch path');
  }
  Object? node = state.checkpoint;
  final append = operation['op'] == 'append';
  final limit = append ? components.length : components.length - 1;
  if (limit < 0) throw const FormatException('Invalid checkpoint patch root');
  for (var i = 0; i < limit; i++) {
    final key = components[i];
    node = node is Map && key is String
        ? node[key]
        : node is List && key is int && key >= 0 && key < node.length
        ? node[key]
        : throw const FormatException('Invalid checkpoint patch target');
  }
  if (append) {
    if (node is! List) {
      throw const FormatException('Invalid checkpoint append target');
    }
    if (state._checkpointBytes != null) {
      state._checkpointBytes =
          state._checkpointBytes! + 16 + _estimateBytes(operation['value']);
    }
    node.add(operation['value']);
    return;
  }
  final key = components.last;
  // After the initial estimate only account for the changed subtrees.
  // Do not walk the entire transcript again for each sequence/timestamp patch.
  final bytes = state._checkpointBytes;
  if (node is Map && key is String) {
    if (bytes != null) {
      final overhead = 64 + _estimateBytes(key);
      final old = node.containsKey(key)
          ? overhead + _estimateBytes(node[key])
          : 0;
      final next = operation['op'] == 'remove'
          ? 0
          : overhead + _estimateBytes(operation['value']);
      state._checkpointBytes = bytes - old + next;
    }
    if (operation['op'] == 'remove') {
      node.remove(key);
    } else if (operation['op'] == 'set') {
      node[key] = operation['value'];
    } else {
      throw const FormatException('Unknown checkpoint patch operation');
    }
  } else if (node is List && key is int && key >= 0 && key < node.length) {
    if (bytes != null) {
      final change = operation['op'] == 'remove'
          ? -16
          : _estimateBytes(operation['value']);
      state._checkpointBytes = bytes - _estimateBytes(node[key]) + change;
    }
    if (operation['op'] == 'remove') {
      node.removeAt(key);
    } else if (operation['op'] == 'set') {
      node[key] = operation['value'];
    } else {
      throw const FormatException('Unknown checkpoint patch operation');
    }
  } else {
    throw const FormatException('Invalid checkpoint patch target');
  }
}

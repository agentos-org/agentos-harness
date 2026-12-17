import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'approval.dart';
import '../persistence/json_file_lock.dart';

/// Durable approval coordinator for a local host.
///
/// Requests and decisions are stored under one file lock. A waiting worker
/// polls the durable decision, so a UI or a second process can resolve an
/// approval without sharing memory with the worker that requested it.
final class JsonFileApprovalCoordinator implements ApprovalCoordinator {
  static const currentSchemaVersion = 1;

  final String directoryPath;
  final Duration pollInterval;
  final Map<String, HarnessApprovalRequest> _localPending = {};

  JsonFileApprovalCoordinator(
    this.directoryPath, {
    this.pollInterval = const Duration(milliseconds: 200),
  }) {
    if (pollInterval <= Duration.zero) {
      throw ArgumentError.value(
        pollInterval,
        'pollInterval',
        'must be greater than zero',
      );
    }
  }

  @override
  Future<bool> request(HarnessApprovalRequest request) async {
    final key = _key(request.runId, request.callId);
    _localPending[key] = request;
    final immediate = await _withLock(() async {
      final state = await _read();
      final decisions = _objectMap(state['decisions']);
      final pending = _objectMap(state['pending']);
      if (request.isExpired) {
        pending.remove(key);
        decisions.remove(key);
        state['pending'] = pending;
        state['decisions'] = decisions;
        await _write(state);
        return false;
      }
      final existingPending = pending[key];
      if (existingPending is Map) {
        final existingRequest = HarnessApprovalRequest.fromJson(
          _asObjectMap(existingPending),
        );
        if (existingRequest.bindingHash != request.bindingHash) return false;
      }
      if (decisions.containsKey(key)) {
        final approved = _decisionValue(decisions[key]);
        final decisionBinding = _decisionBinding(decisions[key]);
        decisions.remove(key);
        pending.remove(key);
        state['pending'] = pending;
        await _write(state);
        return approved != null &&
                (decisionBinding == null ||
                    decisionBinding == request.bindingHash)
            ? approved
            : false;
      }
      pending.putIfAbsent(key, () => request.toJson());
      state['pending'] = pending;
      await _write(state);
      return null;
    });
    if (immediate != null) {
      _localPending.remove(key);
      return immediate;
    }

    try {
      while (true) {
        await Future<void>.delayed(pollInterval);
        final decision = await _withLock(() async {
          final state = await _read();
          final pending = _objectMap(state['pending']);
          final decisions = _objectMap(state['decisions']);
          if (request.isExpired) {
            pending.remove(key);
            decisions.remove(key);
            state['pending'] = pending;
            state['decisions'] = decisions;
            await _write(state);
            return false;
          }
          if (!decisions.containsKey(key)) return null;
          final approved = _decisionValue(decisions[key]);
          final decisionBinding = _decisionBinding(decisions[key]);
          decisions.remove(key);
          pending.remove(key);
          state['pending'] = pending;
          await _write(state);
          return approved != null &&
                  (decisionBinding == null ||
                      decisionBinding == request.bindingHash)
              ? approved
              : false;
        });
        if (decision != null) return decision;
      }
    } finally {
      _localPending.remove(key);
    }
  }

  @override
  Future<bool> resolve(HarnessApprovalDecision decision) async {
    final key = _key(decision.runId, decision.callId);
    return _withLock(() async {
      final state = await _read();
      final pending = _objectMap(state['pending']);
      final pendingValue = pending[key];
      if (pendingValue is Map) {
        final request = HarnessApprovalRequest.fromJson(
          _asObjectMap(pendingValue),
        );
        if (request.isExpired) {
          pending.remove(key);
          final decisions = _objectMap(state['decisions']);
          decisions.remove(key);
          state['pending'] = pending;
          state['decisions'] = decisions;
          await _write(state);
          return false;
        }
        if (decision.bindingHash != null &&
            decision.bindingHash != request.bindingHash) {
          return false;
        }
      }
      pending.remove(key);
      final decisions = _objectMap(state['decisions']);
      decisions[key] = <String, Object?>{
        'approved': decision.approved,
        'bindingHash': decision.bindingHash,
        'reason': decision.reason,
        'actorId': decision.actorId,
      };
      state['pending'] = pending;
      state['decisions'] = decisions;
      await _write(state);
      return true;
    });
  }

  @override
  Future<void> cancelRun(String runId) async {
    await _withLock(() async {
      final state = await _read();
      final pending = _objectMap(state['pending']);
      final decisions = _objectMap(state['decisions']);
      final keys = <String>{};
      for (final entry in pending.entries) {
        if (entry.value is Map && _asObjectMap(entry.value)['runId'] == runId) {
          keys.add(entry.key);
        }
      }
      for (final entry in _localPending.entries) {
        if (entry.value.runId == runId) keys.add(entry.key);
      }
      for (final key in keys) {
        pending.remove(key);
        decisions[key] = false;
      }
      state['pending'] = pending;
      state['decisions'] = decisions;
      await _write(state);
    });
    _localPending.removeWhere((key, request) => request.runId == runId);
  }

  @override
  List<HarnessApprovalRequest> pending({String? runId}) => List.unmodifiable(
    _localPending.values.where(
      (request) => runId == null || request.runId == runId,
    ),
  );

  /// Reads the durable queue of approvals, including requests created by
  /// another process. This is the operator/UI inspection API; [pending]
  /// remains synchronous and only reflects this instance's local waiters.
  Future<List<HarnessApprovalRequest>> pendingDurable({String? runId}) async {
    return _withLock(() async {
      final state = await _read();
      final pending = _objectMap(state['pending']);
      final requests = <HarnessApprovalRequest>[];
      for (final value in pending.values) {
        if (value is! Map) continue;
        try {
          final request = HarnessApprovalRequest.fromJson(_asObjectMap(value));
          if (runId == null || request.runId == runId) requests.add(request);
        } on FormatException {
          // Ignore malformed historical entries while preserving the queue.
        }
      }
      return List.unmodifiable(requests);
    });
  }

  Future<Map<String, Object?>> _read() async {
    final file = _stateFile;
    if (!await file.exists()) {
      return <String, Object?>{'pending': <String, Object?>{}, 'decisions': {}};
    }
    final value = jsonDecode(await file.readAsString());
    if (value is! Map) throw const FormatException('Invalid approval state');
    final state = _asObjectMap(value);
    final schemaVersion =
        (state['schemaVersion'] as num?)?.toInt() ?? currentSchemaVersion;
    if (schemaVersion > currentSchemaVersion) {
      throw FormatException(
        'Unsupported approval state schema version: $schemaVersion',
      );
    }
    return state;
  }

  Future<void> _write(Map<String, Object?> state) async {
    await Directory(directoryPath).create(recursive: true);
    final temporary = File(
      '${_stateFile.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    state['schemaVersion'] = currentSchemaVersion;
    await temporary.writeAsString(jsonEncode(state), flush: true);
    await temporary.rename(_stateFile.path);
  }

  Future<T> _withLock<T>(Future<T> Function() action) async {
    await Directory(directoryPath).create(recursive: true);
    return withJsonFileLock(_lockFile, action);
  }

  File get _stateFile => File('$directoryPath/approvals.json');

  File get _lockFile => File('$directoryPath/approvals.lock');

  String _key(String runId, String callId) => '$runId:$callId';
}

Map<String, Object?> _objectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return <String, Object?>{};
}

Map<String, Object?> _asObjectMap(Object? value) => _objectMap(value);

bool? _decisionValue(Object? value) {
  if (value is bool) return value;
  if (value is Map) return _asObjectMap(value)['approved'] as bool?;
  return null;
}

String? _decisionBinding(Object? value) {
  if (value is Map) return _asObjectMap(value)['bindingHash'] as String?;
  return null;
}

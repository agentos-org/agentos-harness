import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

import '../agent/model_executor.dart';
import '../agent/model_receipts.dart';
import '../api/harness_result.dart';
import '../tools/tool_receipts.dart';
import 'json_file_lock.dart';

/// Durable, append-only JSONL receipts for model calls and tool invocations.
///
/// Each idempotency key has its own small journal. A category-wide lock makes
/// claims, transitions and maintenance atomic across local processes without
/// scanning or rewriting the entire receipt history on each model/tool call.
final class JsonlReceiptStore
    implements
        ToolReceiptStore,
        ToolReceiptMaintenanceStore,
        ToolReceiptReconciliationStore,
        ModelCallReceiptStore,
        ModelCallReceiptMaintenanceStore,
        ModelCallReceiptReconciliationStore {
  final String directoryPath;

  const JsonlReceiptStore(this.directoryPath);

  Directory _directory(String kind) =>
      Directory(path.join(directoryPath, kind));

  File _file(String kind, String key) => File(
    path.join(
      _directory(kind).path,
      '${sha256.convert(utf8.encode(key))}.jsonl',
    ),
  );

  Future<T> _locked<T>(String kind, Future<T> Function() action) async {
    final directory = _directory(kind);
    await directory.create(recursive: true);
    return withJsonFileLock(File(path.join(directory.path, '.lock')), action);
  }

  Future<_ReceiptRecord?> _read(File file, String kind, {String? key}) async {
    if (!await file.exists()) return null;
    final bytes = await file.readAsBytes();
    final lastNewline = bytes.lastIndexOf(10);
    if (lastNewline < 0) return _ReceiptRecord(null, 0);
    final text = utf8.decode(bytes.sublist(0, lastNewline + 1));
    Map<String, Object?>? latest;
    String? recordedKey;
    for (final line in const LineSplitter().convert(text)) {
      if (line.isEmpty) {
        throw const FormatException('Empty receipt journal record');
      }
      final raw = jsonDecode(line);
      if (raw is! Map ||
          raw['type'] != kind ||
          raw['version'] != 1 ||
          raw['value'] is! Map) {
        throw const FormatException('Invalid receipt journal record');
      }
      final value = (raw['value'] as Map).map<String, Object?>(
        (key, value) => MapEntry(key.toString(), value),
      );
      final id = value['idempotencyKey'];
      if (id is! String || (recordedKey != null && recordedKey != id)) {
        throw const FormatException('Receipt journal identity mismatch');
      }
      if (key != null && key != id) {
        throw const FormatException('Receipt idempotency key mismatch');
      }
      if (_file(kind, id).path != file.path) {
        throw const FormatException('Receipt journal filename mismatch');
      }
      recordedKey = id;
      latest = value;
    }
    return _ReceiptRecord(latest, lastNewline + 1);
  }

  Future<void> _append(
    String kind,
    String key,
    Map<String, Object?> value,
    _ReceiptRecord? current,
  ) async {
    final file = _file(kind, key);
    if (current != null && await file.length() != current.validBytes) {
      final handle = await file.open(mode: FileMode.append);
      try {
        await handle.truncate(current.validBytes);
        await handle.flush();
      } finally {
        await handle.close();
      }
    }
    await file.writeAsString(
      '${jsonEncode({'version': 1, 'type': kind, 'value': value})}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  Future<List<File>> _files(String kind) async {
    final files = <File>[];
    await for (final entry in _directory(kind).list(followLinks: false)) {
      if (entry is File && entry.path.endsWith('.jsonl')) files.add(entry);
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  ToolCallReceipt? _tool(_ReceiptRecord? record) =>
      record?.value == null ? null : ToolCallReceipt.fromJson(record!.value!);

  ModelCallReceipt? _model(_ReceiptRecord? record) =>
      record?.value == null ? null : ModelCallReceipt.fromJson(record!.value!);

  bool _sameToolInvocation(ToolCallReceipt left, ToolCallReceipt right) =>
      left.callId == right.callId &&
      left.toolId == right.toolId &&
      left.functionName == right.functionName &&
      (left.argumentsHash == null ||
          right.argumentsHash == null ||
          left.argumentsHash == right.argumentsHash);

  @override
  Future<ToolReceiptClaim> claim(ToolCallReceipt pending) =>
      _locked('tool', () async {
        final current = await _read(
          _file('tool', pending.idempotencyKey),
          'tool',
          key: pending.idempotencyKey,
        );
        final existing = _tool(current);
        if (existing == null ||
            (existing.status == ToolReceiptStatus.retryable &&
                _sameToolInvocation(existing, pending))) {
          await _append(
            'tool',
            pending.idempotencyKey,
            pending.toJson(),
            current,
          );
          return ToolReceiptClaim(
            status: ToolReceiptClaimStatus.claimed,
            receipt: pending,
          );
        }
        if (!_sameToolInvocation(existing, pending)) {
          return ToolReceiptClaim(
            status: ToolReceiptClaimStatus.conflict,
            receipt: existing,
          );
        }
        if (existing.status == ToolReceiptStatus.completed &&
            existing.result != null) {
          return ToolReceiptClaim(
            status: ToolReceiptClaimStatus.replay,
            receipt: existing,
          );
        }
        return ToolReceiptClaim(
          status: ToolReceiptClaimStatus.reconciliationRequired,
          receipt: existing,
        );
      });

  @override
  Future<ToolCallReceipt?> loadReceipt(String idempotencyKey) => _locked(
    'tool',
    () async => _tool(
      await _read(_file('tool', idempotencyKey), 'tool', key: idempotencyKey),
    ),
  );

  @override
  Future<void> saveReceipt(ToolCallReceipt receipt) => _locked(
    'tool',
    () async {
      final current = await _read(
        _file('tool', receipt.idempotencyKey),
        'tool',
        key: receipt.idempotencyKey,
      );
      final existing = _tool(current);
      if (existing?.status == ToolReceiptStatus.completed &&
          receipt.status != ToolReceiptStatus.compensated) {
        return;
      }
      await _append('tool', receipt.idempotencyKey, receipt.toJson(), current);
    },
  );

  @override
  Future<List<ToolCallReceipt>> listReceipts({
    String? runId,
    Set<ToolReceiptStatus> statuses = const {},
  }) => _locked('tool', () async {
    final values = <ToolCallReceipt>[];
    for (final file in await _files('tool')) {
      final receipt = _tool(await _read(file, 'tool'));
      if (receipt != null &&
          (runId == null || receipt.runId == runId) &&
          (statuses.isEmpty || statuses.contains(receipt.status))) {
        values.add(receipt);
      }
    }
    values.sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return List.unmodifiable(values);
  });

  @override
  Future<int> purgeReceipts({required DateTime before, String? runId}) =>
      _locked('tool', () async {
        var count = 0;
        for (final file in await _files('tool')) {
          final receipt = _tool(await _read(file, 'tool'));
          if (receipt != null &&
              receipt.startedAt.isBefore(before.toUtc()) &&
              (runId == null || receipt.runId == runId)) {
            await file.delete();
            count++;
          }
        }
        return count;
      });

  @override
  Future<ToolCallReceipt> reconcileReceipt(
    String idempotencyKey, {
    required ToolReceiptStatus status,
    required ToolSideEffectStatus sideEffectStatus,
    Map<String, dynamic>? result,
    HarnessError? error,
    String? compensationKey,
  }) => _locked('tool', () async {
    final current = await _read(
      _file('tool', idempotencyKey),
      'tool',
      key: idempotencyKey,
    );
    final existing = _tool(current);
    if (existing == null) {
      throw ToolReceiptReconciliationException(
        'Unknown tool receipt: $idempotencyKey',
      );
    }
    final resolved = reconcileToolReceiptState(
      existing,
      status: status,
      sideEffectStatus: sideEffectStatus,
      result: result,
      error: error,
      compensationKey: compensationKey,
    );
    await _append('tool', idempotencyKey, resolved.toJson(), current);
    return resolved;
  });

  @override
  Future<ModelReceiptClaim> claimModelCall(ModelCallReceipt pending) =>
      _locked('model', () async {
        final current = await _read(
          _file('model', pending.idempotencyKey),
          'model',
          key: pending.idempotencyKey,
        );
        final existing = _model(current);
        if (existing == null ||
            (existing.status == ModelReceiptStatus.retryable &&
                existing.requestHash == pending.requestHash)) {
          await _append(
            'model',
            pending.idempotencyKey,
            pending.toJson(),
            current,
          );
          return ModelReceiptClaim(
            status: ModelReceiptClaimStatus.claimed,
            receipt: pending,
          );
        }
        if (existing.requestHash != pending.requestHash) {
          return ModelReceiptClaim(
            status: ModelReceiptClaimStatus.conflict,
            receipt: existing,
          );
        }
        if (existing.status == ModelReceiptStatus.completed &&
            existing.response != null) {
          return ModelReceiptClaim(
            status: ModelReceiptClaimStatus.replay,
            receipt: existing,
          );
        }
        return ModelReceiptClaim(
          status: ModelReceiptClaimStatus.reconciliationRequired,
          receipt: existing,
        );
      });

  @override
  Future<ModelCallReceipt?> loadModelReceipt(String idempotencyKey) => _locked(
    'model',
    () async => _model(
      await _read(_file('model', idempotencyKey), 'model', key: idempotencyKey),
    ),
  );

  @override
  Future<void> saveModelReceipt(ModelCallReceipt receipt) => _locked(
    'model',
    () async {
      final current = await _read(
        _file('model', receipt.idempotencyKey),
        'model',
        key: receipt.idempotencyKey,
      );
      if (_model(current)?.status == ModelReceiptStatus.completed) return;
      await _append('model', receipt.idempotencyKey, receipt.toJson(), current);
    },
  );

  @override
  Future<List<ModelCallReceipt>> listModelReceipts({
    String? runId,
    Set<ModelReceiptStatus> statuses = const {},
  }) => _locked('model', () async {
    final values = <ModelCallReceipt>[];
    for (final file in await _files('model')) {
      final receipt = _model(await _read(file, 'model'));
      if (receipt != null &&
          (runId == null || receipt.runId == runId) &&
          (statuses.isEmpty || statuses.contains(receipt.status))) {
        values.add(receipt);
      }
    }
    values.sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return List.unmodifiable(values);
  });

  @override
  Future<int> purgeModelReceipts({required DateTime before, String? runId}) =>
      _locked('model', () async {
        var count = 0;
        for (final file in await _files('model')) {
          final receipt = _model(await _read(file, 'model'));
          if (receipt != null &&
              receipt.startedAt.isBefore(before.toUtc()) &&
              (runId == null || receipt.runId == runId)) {
            await file.delete();
            count++;
          }
        }
        return count;
      });

  @override
  Future<ModelCallReceipt> reconcileModelCall(
    String idempotencyKey, {
    required ModelReceiptStatus status,
    ModelResponse? response,
    HarnessError? error,
  }) => _locked('model', () async {
    final current = await _read(
      _file('model', idempotencyKey),
      'model',
      key: idempotencyKey,
    );
    final existing = _model(current);
    if (existing == null) {
      throw ModelReceiptReconciliationException(
        'Unknown model call receipt: $idempotencyKey',
      );
    }
    final resolved = reconcileModelCallState(
      existing,
      status: status,
      response: response,
      error: error,
    );
    await _append('model', idempotencyKey, resolved.toJson(), current);
    return resolved;
  });

  /// Removes resolved receipts for runs confirmed expired by durable state.
  Future<int> purgeExpiredRunReceipts({
    required DateTime before,
    required Future<bool> Function(String threadId, String runId) isExpiredRun,
  }) async {
    var removed = 0;
    for (final kind in ['tool', 'model']) {
      final directory = _directory(kind);
      if (!await directory.exists()) continue;
      await for (final file in directory.list(followLinks: false)) {
        if (file is! File || !file.path.endsWith('.jsonl')) continue;
        final run = await _locked(
          kind,
          () => _expiredReceiptRun(file, kind, before),
        );
        // Checking a checkpoint may acquire the session lock. Deleting a
        // conversation acquires that lock before its receipt locks.
        if (run == null || !await isExpiredRun(run.threadId, run.runId)) {
          continue;
        }
        await _locked(kind, () async {
          if (await _expiredReceiptRun(file, kind, before) == run) {
            await file.delete();
            removed++;
          }
        });
      }
    }
    return removed;
  }

  Future<({String threadId, String runId})?> _expiredReceiptRun(
    File file,
    String kind,
    DateTime before,
  ) async {
    Map<String, Object?>? value;
    try {
      value = (await _read(file, kind))?.value;
    } on FormatException {
      // Keep unreadable recovery data without blocking the rest of the sweep.
      return null;
    }
    if (value == null ||
        value['threadId'] is! String ||
        value['runId'] is! String ||
        value['completedAt'] is! String) {
      return null;
    }
    final completedAt = DateTime.tryParse(value['completedAt'] as String);
    if (completedAt == null || !completedAt.isBefore(before)) return null;

    final resolved = switch (kind) {
      'tool' =>
        const {
              ToolReceiptStatus.completed,
              ToolReceiptStatus.failed,
              ToolReceiptStatus.compensated,
            }.contains(ToolReceiptStatusWireName.tryParse(value['status'])) &&
            switch (ToolSideEffectStatusWireName.tryParse(
              value['sideEffectStatus'],
            )) {
              ToolSideEffectStatus.notApplicable ||
              ToolSideEffectStatus.notStarted ||
              ToolSideEffectStatus.completed ||
              ToolSideEffectStatus.compensated => true,
              _ => false,
            },
      _ => const {
        ModelReceiptStatus.completed,
        ModelReceiptStatus.failed,
      }.contains(ModelReceiptStatusWireName.tryParse(value['status'])),
    };
    if (!resolved) return null;
    return (
      threadId: value['threadId'] as String,
      runId: value['runId'] as String,
    );
  }

  /// Removes a deleted conversation's receipts, including queued run IDs.
  Future<void> deleteThread(
    String threadId, {
    Set<String> runIds = const {},
  }) async {
    await _locked('tool', () async {
      for (final file in await _files('tool')) {
        final receipt = _tool(await _read(file, 'tool'));
        if (receipt != null &&
            (receipt.threadId == threadId ||
                (receipt.runId != null && runIds.contains(receipt.runId)))) {
          await file.delete();
        }
      }
    });
    await _locked('model', () async {
      for (final file in await _files('model')) {
        final receipt = _model(await _read(file, 'model'));
        if (receipt != null &&
            (receipt.threadId == threadId ||
                (receipt.runId != null && runIds.contains(receipt.runId)))) {
          await file.delete();
        }
      }
    });
  }
}

final class _ReceiptRecord {
  final Map<String, Object?>? value;
  final int validBytes;
  const _ReceiptRecord(this.value, this.validBytes);
}

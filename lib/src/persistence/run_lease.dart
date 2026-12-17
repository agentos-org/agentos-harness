/// Cross-worker ownership for a Harness Run.
///
/// A lease is deliberately separate from the run checkpoint. Checkpoints
/// describe state; leases decide which worker is allowed to advance that
/// state and perform external side effects.
final class RunLease {
  final String runId;
  final String workerId;
  final String leaseId;
  final DateTime expiresAt;

  const RunLease({
    required this.runId,
    required this.workerId,
    required this.leaseId,
    required this.expiresAt,
  });

  bool get isExpired => isExpiredAt(DateTime.now().toUtc());

  bool isExpiredAt(DateTime now) => !expiresAt.isAfter(now.toUtc());

  Map<String, Object?> toJson() => <String, Object?>{
    'runId': runId,
    'workerId': workerId,
    'leaseId': leaseId,
    'expiresAt': expiresAt.toUtc().toIso8601String(),
  };

  factory RunLease.fromJson(Map<String, Object?> json) => RunLease(
    runId: json['runId'] as String? ?? '',
    workerId: json['workerId'] as String? ?? '',
    leaseId: json['leaseId'] as String? ?? '',
    expiresAt:
        DateTime.tryParse(json['expiresAt'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );
}

abstract interface class RunLeaseStore {
  /// Returns null when another non-expired worker owns [runId].
  Future<RunLease?> acquireRunLease(
    String runId, {
    required String workerId,
    required Duration leaseDuration,
  });

  /// Returns false when the worker no longer owns the lease.
  Future<bool> renewRunLease(RunLease lease, {required Duration leaseDuration});

  /// Releasing an already-expired or superseded lease is a no-op.
  Future<void> releaseRunLease(RunLease lease);
}

/// Optional read-side check used before Harness state mutations and external
/// calls. A store implementing this must compare the complete fencing token,
/// not only the worker id.
abstract interface class RunLeaseVerifier {
  Future<bool> isCurrentRunLease(RunLease lease);
}

Map<String, Object?> runLeaseObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

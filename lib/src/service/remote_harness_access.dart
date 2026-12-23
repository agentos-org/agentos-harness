import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as signing;
import 'package:path/path.dart' as path;

/// The issuer is part of identity: equal user IDs at different issuers differ.
final class RemoteOwner {
  final String issuer;
  final String userId;

  RemoteOwner(this.issuer, this.userId) {
    if (issuer.trim().isEmpty || userId.trim().isEmpty) {
      throw const FormatException('owner issuer and userId are required');
    }
  }

  factory RemoteOwner.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('owner is required');
    return RemoteOwner(
      value['issuer'] as String? ?? '',
      value['userId'] as String? ?? '',
    );
  }

  Map<String, Object?> toJson() => {'issuer': issuer, 'userId': userId};

  @override
  bool operator ==(Object other) =>
      other is RemoteOwner && issuer == other.issuer && userId == other.userId;

  @override
  int get hashCode => Object.hash(issuer, userId);
}

final class RemoteIdentity {
  final String sessionId;
  final String deviceId;
  final int generation;
  final RemoteOwner owner;
  final DateTime expiresAt;

  RemoteIdentity(
    this.sessionId,
    this.deviceId,
    this.generation,
    this.owner,
    this.expiresAt,
  );
}

final class RemoteAccessException implements Exception {
  final int status;
  final String code;
  final String message;
  final int? currentRevision;
  const RemoteAccessException(
    this.status,
    this.code,
    this.message, [
    this.currentRevision,
  ]);
}

/// Fail-closed remote request gate. The provider owns the protected UDS;
/// registrations are process-local, while shared-workspace revision receipts are durable.
final class RemoteHarnessAccess {
  final String socketPath;
  final File ledgerFile;
  final Map<String, signing.SimplePublicKey> _signingKeys;
  final String _ipcKey;
  final Map<String, RemoteIdentity> _sessions = {};
  final Map<String, Map<String, Object?>> _threads = {};
  final Map<String, int> _runGenerations = {};
  final StreamController<int?> _accountChanges =
      StreamController<int?>.broadcast(sync: true);
  ServerSocket? _socket;
  String? _deviceId;
  int? _generation;
  RemoteOwner? _currentOwner;
  bool _remoteEnabled = false;
  Future<void> _tail = Future<void>.value();
  final _threadWriteTails = <String, Future<void>>{};
  Future<void> _registrationTail = Future<void>.value();

  int? get currentGeneration => _currentOwner == null ? null : _generation;

  Stream<int?> get accountChanges => _accountChanges.stream;

  int? runGeneration(String? runId) =>
      runId == null ? null : _runGenerations[runId];

  bool isCurrentGeneration(int generation) =>
      _currentOwner != null && _generation == generation;

  /// Durable binding made before a remote Run can be dispatched. Rebinding a
  /// paused Run to a new account requires a trusted resolver at the caller.
  Future<void> bindRun(String runId, RemoteIdentity identity) async {
    if (runId.trim().isEmpty) throw const FormatException('runId required');
    final completer = Completer<void>();
    _tail = _tail.then((_) async {
      try {
        if (!isActive(identity)) {
          throw const RemoteAccessException(
            403,
            'remote_session_inactive',
            'Remote session inactive',
          );
        }
        _runGenerations[runId] = identity.generation;
        await _persist();
        completer.complete();
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  RemoteHarnessAccess._(
    this.socketPath,
    this.ledgerFile,
    this._signingKeys,
    this._ipcKey,
  );

  static Future<RemoteHarnessAccess?> fromEnvironment(
    Map<String, String> env,
  ) async {
    final socket = env['HARNESS_REMOTE_SOCKET'];
    final ledger = env['HARNESS_REMOTE_LEDGER_PATH'];
    final keyFile = env['HARNESS_REMOTE_SIGNING_KEYS_FILE'];
    final ipcKeyFile = env['HARNESS_REMOTE_IPC_KEY_FILE'];
    if (socket == null &&
        ledger == null &&
        keyFile == null &&
        ipcKeyFile == null) {
      return null;
    }
    if (socket == null ||
        ledger == null ||
        keyFile == null ||
        ipcKeyFile == null) {
      throw StateError(
        'remote Harness requires socket, ledger, signing public keys and IPC key files',
      );
    }
    if (!path.isAbsolute(socket) ||
        !path.isAbsolute(ledger) ||
        !path.isAbsolute(keyFile) ||
        !path.isAbsolute(ipcKeyFile)) {
      throw StateError('remote Harness paths must be absolute');
    }
    final ipcFile = File(ipcKeyFile);
    final ipcMode = (await ipcFile.stat()).mode & 0x1ff;
    if (ipcMode & 0x7 != 0) {
      throw StateError('IPC key file must not be world accessible');
    }
    final ipcKey = (await ipcFile.readAsString()).trim();
    if (!RegExp(r'^[0-9a-fA-F]{64,}$').hasMatch(ipcKey) ||
        ipcKey.length.isOdd) {
      throw StateError('IPC key must contain at least 32 random bytes as hex');
    }
    final keyDocument = jsonDecode(await File(keyFile).readAsString());
    if (keyDocument is! Map ||
        keyDocument['version'] != 1 ||
        keyDocument['keys'] is! List) {
      throw StateError('invalid remote Harness signing keys file');
    }
    final keys = <String, signing.SimplePublicKey>{};
    for (final raw in keyDocument['keys'] as List) {
      if (raw is! Map) throw StateError('invalid signing key');
      final id = _nonEmpty(raw['keyId'], 'keyId');
      final bytes = base64Url.decode(
        base64Url.normalize(_nonEmpty(raw['publicKey'], 'publicKey')),
      );
      if (bytes.length != 32 || keys.containsKey(id)) {
        throw StateError('invalid or duplicate Ed25519 public key');
      }
      keys[id] = signing.SimplePublicKey(
        bytes,
        type: signing.KeyPairType.ed25519,
      );
    }
    if (keys.isEmpty) throw StateError('at least one signing key is required');
    final access = RemoteHarnessAccess._(
      socket,
      File(ledger),
      keys,
      ipcKey.toLowerCase(),
    );
    await access._load();
    return access;
  }

  Future<void> start() async {
    if (_socket != null) {
      throw StateError('remote Harness socket already running');
    }
    final directory = Directory(File(socketPath).parent.path);
    await directory.create(recursive: true);
    await _chmod(directory.path, '700');
    if (await FileSystemEntity.type(socketPath) !=
        FileSystemEntityType.notFound) {
      throw StateError(
        'remote Harness socket path already exists: $socketPath',
      );
    }
    _socket = await ServerSocket.bind(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
    );
    await _chmod(socketPath, '600');
    _socket!.listen((client) => unawaited(_serveClient(client)));
  }

  Future<void> close() async {
    final socket = _socket;
    _socket = null;
    if (socket == null) return;
    await socket.close();
    try {
      await File(socketPath).delete();
    } on FileSystemException {
      /* already gone */
    }
  }

  Future<void> _serveClient(Socket client) async {
    try {
      await for (final line
          in client
              .cast<List<int>>()
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        try {
          final value = jsonDecode(line);
          if (value is! Map) {
            throw const FormatException('JSON object expected');
          }
          await _applyRegistration(value);
          client.write('{"ok":true}\n');
        } catch (error) {
          client.write(
            '${jsonEncode({'ok': false, 'error': error.toString()})}\n',
          );
        }
      }
    } finally {
      await client.close();
    }
  }

  Future<void> _applyRegistration(Map value) async {
    final auth = value['auth'];
    if (auth is! String || !_constantTimeEquals(_ipcKey, auth.toLowerCase())) {
      throw const FormatException('local registration authentication failed');
    }
    if (value['version'] != 3) {
      throw const FormatException('version 3 required');
    }
    // Account and session changes retain their ordering against submissions
    // already admitted by the device, even when those run on separate threads.
    final priorWrites = Future.wait(_threadWriteTails.values.toList());
    final result = _registrationTail.then((_) async {
      await priorWrites;
      await _withLedger(() async => _mutateRegistration(value));
    });
    _registrationTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }

  void _mutateRegistration(Map value) {
    switch (value['kind']) {
      case 'account':
        final priorGeneration = currentGeneration;
        final deviceId = _nonEmpty(value['deviceId'], 'deviceId');
        final generation = _nonNegative(value['generation'], 'generation');
        final enabled = value['remoteEnabled'];
        if (enabled is! bool) {
          throw const FormatException('remoteEnabled required');
        }
        final owner = value['owner'] == null
            ? null
            : RemoteOwner.fromJson(value['owner']);
        if (_deviceId != null && _deviceId != deviceId) {
          throw const FormatException('deviceId changed');
        }
        if (_generation != null && generation < _generation!) {
          throw const FormatException('stale generation');
        }
        if (_generation == generation && _currentOwner != owner) {
          throw const FormatException('account change requires new generation');
        }
        _deviceId = deviceId;
        _generation = generation;
        _currentOwner = owner;
        _remoteEnabled = enabled;
        _sessions.removeWhere((_, session) => !_active(session));
        if (currentGeneration != priorGeneration) {
          _accountChanges.add(currentGeneration);
        }
      case 'session':
        final sessionId = _nonEmpty(value['sessionId'], 'sessionId');
        final deviceId = _nonEmpty(value['deviceId'], 'deviceId');
        final generation = _nonNegative(value['generation'], 'generation');
        final owner = RemoteOwner.fromJson(value['owner']);
        final expiresAt = DateTime.tryParse(value['expiresAt'] as String? ?? '')
            ?.toUtc();
        final now = DateTime.now().toUtc();
        if (expiresAt == null ||
            !expiresAt.isAfter(now) ||
            expiresAt.isAfter(now.add(const Duration(seconds: 62)))) {
          throw const FormatException('session expiry invalid');
        }
        final session = RemoteIdentity(
          sessionId,
          deviceId,
          generation,
          owner,
          expiresAt,
        );
        if (!_active(session)) {
          throw const FormatException('session does not match current account');
        }
        _sessions[sessionId] = session;
      case 'delete':
        _sessions.remove(_nonEmpty(value['sessionId'], 'sessionId'));
        _accountChanges.add(currentGeneration);
      default:
        throw const FormatException('unknown registration kind');
    }
  }

  Future<RemoteIdentity> verify(HttpRequest request) async {
    final sessionId = request.headers.value('x-harness-session-id');
    final issuedAt = request.headers.value('x-harness-issued-at');
    final signature = request.headers.value('x-harness-signature');
    final keyId = request.headers.value('x-harness-key-id');
    if (sessionId == null ||
        issuedAt == null ||
        signature == null ||
        keyId == null) {
      throw const RemoteAccessException(
        401,
        'remote_identity_required',
        'Signed remote identity required',
      );
    }
    final timestamp = int.tryParse(issuedAt);
    final now = DateTime.now().toUtc();
    if (timestamp == null ||
        (now.millisecondsSinceEpoch ~/ 1000 - timestamp).abs() > 30) {
      throw const RemoteAccessException(
        401,
        'remote_identity_expired',
        'Remote identity timestamp expired',
      );
    }
    final target = request.uri.toString();
    final message =
        'v3\nharness\n$keyId\n${request.method}\n$target\n$sessionId\n$issuedAt\n';
    final key = _signingKeys[keyId];
    var valid = false;
    if (key != null) {
      try {
        final bytes = base64Url.decode(base64Url.normalize(signature));
        valid =
            bytes.length == 64 &&
            await signing.Ed25519().verify(
              utf8.encode(message),
              signature: signing.Signature(bytes, publicKey: key),
            );
      } on FormatException {
        valid = false;
      }
    }
    if (!valid) {
      throw const RemoteAccessException(
        401,
        'remote_signature_invalid',
        'Remote signature invalid',
      );
    }
    final session = _sessions[sessionId];
    if (session == null || !_active(session)) {
      throw const RemoteAccessException(
        403,
        'remote_session_inactive',
        'Remote session inactive',
      );
    }
    return session;
  }

  bool isActive(RemoteIdentity identity) {
    final current = _sessions[identity.sessionId];
    return current != null &&
        current.owner == identity.owner &&
        current.deviceId == identity.deviceId &&
        current.generation == identity.generation &&
        _active(current);
  }

  bool _active(RemoteIdentity identity) =>
      _remoteEnabled &&
      _currentOwner == identity.owner &&
      _deviceId == identity.deviceId &&
      _generation == identity.generation &&
      identity.expiresAt.isAfter(DateTime.now().toUtc());

  int? revisionFor(String threadId) {
    final thread = _threads[threadId];
    if (thread == null) return null;
    return thread['revision'] as int;
  }

  /// Gives an existing local task its first remote revision without changing
  /// the task itself. Call only after the engine confirms the thread exists.
  Future<void> ensureThread(String threadId) {
    final completer = Completer<void>();
    _tail = _tail.then((_) async {
      try {
        if (!_threads.containsKey(threadId)) {
          _threads[threadId] = <String, Object?>{
            'revision': 0,
            'commands': <String, Object?>{},
          };
          await _persist();
        }
        completer.complete();
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  /// Resolves crash-window reservations only from the durable engine receipt
  /// store. Missing or ambiguous receipts remain blocked for manual review.
  Future<int> reconcilePending(
    Future<Map<String, Object?>?> Function(String commandId) readReceipt,
  ) async {
    var reconciled = 0;
    for (final threadEntry in _threads.entries) {
      final threadId = threadEntry.key;
      final thread = threadEntry.value;
      final commands = thread['commands'] as Map<String, Object?>;
      for (final entry in commands.entries.toList()) {
        final value = entry.value;
        if (value is! Map || value['pending'] != true) continue;
        final receipt = await readReceipt(entry.key);
        final status = receipt?['status'];
        if (receipt?['commandId'] != entry.key ||
            receipt?['threadId'] != threadId) {
          continue;
        }
        if (status != 'accepted' &&
            status != 'queued' &&
            status != 'rejected' &&
            status != 'discarded') {
          continue;
        }
        commands[entry.key] = <String, Object?>{
          'digest': value['digest'],
          'receipt': receipt,
        };
        if (status == 'accepted' || status == 'queued') {
          thread['revision'] = (thread['revision'] as int) + 1;
        }
        reconciled++;
      }
    }
    if (reconciled > 0) await _persist();
    return reconciled;
  }

  /// Serializes permission, revision and idempotency decisions in the ledger.
  /// A slow engine submission holds its thread slot, not the ledger lock.
  /// A crash with a pending receipt remains blocked for explicit reconciliation.
  Future<Map<String, Object?>> write({
    required RemoteIdentity identity,
    required String threadId,
    required Map<String, Object?> payload,
    required Future<Map<String, Object?>> Function() submit,
    String? bindRunId,
  }) => _enqueueWrite(identity, threadId, payload, submit, bindRunId);

  /// Local bearer-authenticated writes use the same device-wide ledger.
  Future<Map<String, Object?>> writeLocal({
    required String threadId,
    required Map<String, Object?> payload,
    required Future<Map<String, Object?>> Function() submit,
  }) => _enqueueWrite(null, threadId, payload, submit, null);

  /// Returns a completed command before the caller resolves a current-account
  /// model. A newly authorized account may retry an older command even when
  /// that model is no longer in its catalog. New writes still go through
  /// [write], which repeats this check under the same serial ledger.
  Future<Map<String, Object?>?> recordedReceipt({
    required RemoteIdentity identity,
    required String threadId,
    required Map<String, Object?> payload,
  }) async {
    final completer = Completer<Map<String, Object?>?>();
    _tail = _tail.then((_) {
      try {
        final envelope = _validateWriteEnvelope(identity, payload);
        final commands = _threads[threadId]?['commands'];
        completer.complete(
          commands is Map
              ? _recordedReceipt(commands, envelope.commandId, envelope.digest)
              : null,
        );
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  Future<T> _withLedger<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<Map<String, Object?>> _enqueueWrite(
    RemoteIdentity? identity,
    String threadId,
    Map<String, Object?> payload,
    Future<Map<String, Object?>> Function() submit,
    String? bindRunId,
  ) async {
    final prior = _threadWriteTails[threadId] ?? Future<void>.value();
    final registration = _registrationTail;
    final result = prior.then((_) async {
      await registration;
      return _write(identity, threadId, payload, submit, bindRunId);
    });
    final tail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    _threadWriteTails[threadId] = tail;
    try {
      return await result;
    } finally {
      if (identical(_threadWriteTails[threadId], tail)) {
        _threadWriteTails.remove(threadId);
      }
    }
  }

  Future<Map<String, Object?>> _write(
    RemoteIdentity? identity,
    String threadId,
    Map<String, Object?> payload,
    Future<Map<String, Object?>> Function() submit,
    String? bindRunId,
  ) async {
    final reservation = await _withLedger(() async {
      final envelope = _validateWriteEnvelope(identity, payload);
      final commandId = envelope.commandId;
      final expectedRevision = envelope.expectedRevision;
      final digest = envelope.digest;
      final existing = _threads[threadId];
      if (existing == null && payload['type'] != 'submit_turn') {
        throw const RemoteAccessException(
          404,
          'thread_not_found',
          'Unknown thread',
        );
      }
      final thread =
          existing ??
          <String, Object?>{'revision': 0, 'commands': <String, Object?>{}};
      final commands = thread['commands'] as Map<String, Object?>;
      final prior = _recordedReceipt(commands, commandId, digest);
      if (prior != null) return (receipt: prior, envelope: envelope);
      if (commands.values.any(
        (entry) => entry is Map && entry['pending'] == true,
      )) {
        throw const RemoteAccessException(
          409,
          'thread_outcome_unknown',
          'A prior command outcome requires reconciliation',
        );
      }
      final current = thread['revision'] as int;
      if (current != expectedRevision) {
        throw RemoteAccessException(
          409,
          'revision_conflict',
          'Thread revision changed',
          current,
        );
      }
      if (bindRunId != null) {
        if (identity == null || !isActive(identity)) {
          throw const RemoteAccessException(
            403,
            'remote_session_inactive',
            'Remote session inactive',
          );
        }
        if (bindRunId.trim().isEmpty) {
          throw const FormatException('runId required');
        }
        final bound = _runGenerations[bindRunId];
        if (bound != null && bound != identity.generation) {
          throw const RemoteAccessException(
            409,
            'account_generation_mismatch',
            'Run is bound to another device account',
          );
        }
        _runGenerations[bindRunId] = identity.generation;
      }
      commands[commandId] = <String, Object?>{
        'digest': digest,
        'pending': true,
      };
      _threads[threadId] = thread;
      await _persist();
      return (receipt: null, envelope: envelope);
    });
    if (reservation.receipt case final previous?) return previous;
    if (identity != null && !isActive(identity)) {
      await _withLedger(() async {
        final commands =
            _threads[threadId]!['commands'] as Map<String, Object?>;
        commands.remove(reservation.envelope.commandId);
        await _persist();
      });
      throw const RemoteAccessException(
        403,
        'remote_session_inactive',
        'Remote session became inactive',
      );
    }
    final receipt = await submit();
    if (receipt['status'] == 'duplicate') {
      throw const RemoteAccessException(
        409,
        'engine_duplicate_outcome_unknown',
        'Engine reports a command outside the remote receipt ledger',
      );
    }
    await _withLedger(() async {
      final thread = _threads[threadId]!;
      final commands = thread['commands'] as Map<String, Object?>;
      final (:commandId, :digest, expectedRevision: _) = reservation.envelope;
      commands[commandId] = <String, Object?>{
        'digest': digest,
        'receipt': receipt,
      };
      if (receipt['status'] == 'accepted' || receipt['status'] == 'queued') {
        thread['revision'] = (thread['revision'] as int) + 1;
      }
      await _persist();
    });
    if (identity != null && !isActive(identity)) {
      throw const RemoteAccessException(
        403,
        'remote_session_inactive',
        'Remote session became inactive',
      );
    }
    return receipt;
  }

  ({String commandId, int expectedRevision, String digest})
  _validateWriteEnvelope(
    RemoteIdentity? identity,
    Map<String, Object?> payload,
  ) {
    if (payload['kind'] != 'write' || payload['version'] != 3) {
      throw const RemoteAccessException(
        400,
        'contract_version_required',
        'Remote write contract v3 required',
      );
    }
    if (identity != null && !isActive(identity)) {
      throw const RemoteAccessException(
        403,
        'remote_session_inactive',
        'Remote session inactive',
      );
    }
    final commandId = _nonEmpty(payload['commandId'], 'commandId');
    final expectedRevision = _nonNegative(
      payload['expectedRevision'],
      'expectedRevision',
    );
    if (payload.containsKey('owner') ||
        (identity != null &&
            (payload.containsKey('actorId') || _containsCredential(payload)))) {
      throw const RemoteAccessException(
        400,
        'untrusted_configuration',
        'Remote request contains identity or credential fields',
      );
    }
    final digestPayload = Map<String, Object?>.from(payload)
      ..remove('expectedRevision');
    final digest = sha256
        .convert(utf8.encode(jsonEncode(_canonical(digestPayload))))
        .toString();
    return (
      commandId: commandId,
      expectedRevision: expectedRevision,
      digest: digest,
    );
  }

  Map<String, Object?>? _recordedReceipt(
    Map commands,
    String commandId,
    String digest,
  ) {
    final prior = commands[commandId];
    if (prior is Map) {
      if (prior['digest'] != digest) {
        throw const RemoteAccessException(
          409,
          'command_id_conflict',
          'Command ID has different content',
        );
      }
      if (prior['receipt'] is Map) {
        return (prior['receipt'] as Map).cast<String, Object?>();
      }
      throw const RemoteAccessException(
        409,
        'command_outcome_unknown',
        'Command outcome requires reconciliation',
      );
    }
    return null;
  }

  Future<void> _load() async {
    if (!await ledgerFile.exists()) return;
    final decoded = jsonDecode(await ledgerFile.readAsString());
    if (decoded is! Map || decoded['version'] != 1) {
      throw StateError('invalid remote Harness ledger');
    }
    final threads = decoded['threads'];
    if (threads is! Map) {
      throw StateError('invalid remote Harness ledger');
    }
    for (final entry in threads.entries) {
      if (entry.key is! String || entry.value is! Map) {
        throw StateError('invalid remote Harness thread');
      }
      _threads[entry.key as String] = (entry.value as Map)
          .cast<String, Object?>();
    }
    final runs = decoded['runs'];
    if (runs != null) {
      if (runs is! Map) throw StateError('invalid remote Harness run ledger');
      for (final entry in runs.entries) {
        if (entry.key is! String || entry.value is! int || entry.value < 0) {
          throw StateError('invalid remote Harness run binding');
        }
        _runGenerations[entry.key as String] = entry.value as int;
      }
    }
  }

  Future<void> _persist() async {
    await ledgerFile.parent.create(recursive: true);
    final temp = File('${ledgerFile.path}.tmp');
    await temp.writeAsString(
      jsonEncode({'version': 1, 'threads': _threads, 'runs': _runGenerations}),
      flush: true,
    );
    await _chmod(temp.path, '600');
    await temp.rename(ledgerFile.path);
  }
}

String _nonEmpty(Object? value, String field) {
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('$field required');
  }
  return value;
}

int _nonNegative(Object? value, String field) {
  if (value is! int || value < 0) {
    throw FormatException('$field must be non-negative integer');
  }
  return value;
}

bool _constantTimeEquals(String expected, String provided) {
  var difference = expected.length ^ provided.length;
  for (var i = 0; i < expected.length; i++) {
    difference |=
        expected.codeUnitAt(i) ^
        (i < provided.length ? provided.codeUnitAt(i) : 0);
  }
  return difference == 0;
}

bool _containsCredential(Object? value) {
  if (value is Map) {
    for (final entry in value.entries) {
      final key = entry.key.toString().toLowerCase();
      if (key == 'apikey' ||
          key == 'baseurl' ||
          key == 'credentialref' ||
          key == 'accesstoken' ||
          key == 'refreshtoken') {
        return true;
      }
      if (_containsCredential(entry.value)) return true;
    }
  } else if (value is List) {
    return value.any(_containsCredential);
  }
  return false;
}

Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

Future<void> _chmod(String target, String mode) async {
  final result = await Process.run('chmod', [mode, target]);
  if (result.exitCode != 0) {
    throw StateError('Cannot protect remote Harness IPC path');
  }
}

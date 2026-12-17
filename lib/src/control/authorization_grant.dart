import 'dart:convert';

import 'package:crypto/crypto.dart';

/// An explicitly remembered approval for an exact operation in one thread.
/// Store only hashes of arguments and execution scope, not secrets or prompts.
/// Broad filesystem/domain grants require a host-specific policy; an LLM may
/// never expand this exact-call grant into a wildcard permission.
final class AuthorizationGrant {
  final String id;
  final String sourceCommandId;
  final String sourceRunId;
  final String? actorId;
  final String toolId;
  final String functionName;
  final String argumentsHash;
  final String scopeHash;
  final DateTime expiresAt;

  const AuthorizationGrant({
    required this.id,
    required this.sourceCommandId,
    required this.sourceRunId,
    required this.actorId,
    required this.toolId,
    required this.functionName,
    required this.argumentsHash,
    required this.scopeHash,
    required this.expiresAt,
  });

  bool matches({
    required DateTime now,
    required String? actorId,
    required String toolId,
    required String functionName,
    required Map<String, Object?> arguments,
    required String scopeHash,
  }) =>
      now.isBefore(expiresAt) &&
      this.actorId == actorId &&
      this.toolId == toolId &&
      this.functionName == functionName &&
      this.scopeHash == scopeHash &&
      argumentsHash == authorizationFactHash(arguments);

  Map<String, Object?> toJson() => {
    'id': id,
    'sourceCommandId': sourceCommandId,
    'sourceRunId': sourceRunId,
    'actorId': actorId,
    'toolId': toolId,
    'functionName': functionName,
    'argumentsHash': argumentsHash,
    'scopeHash': scopeHash,
    'expiresAt': expiresAt.toUtc().toIso8601String(),
  };

  factory AuthorizationGrant.fromJson(Map<String, Object?> json) {
    String read(String key) {
      final value = json[key];
      if (value is! String || value.isEmpty) {
        throw FormatException('Invalid grant $key');
      }
      return value;
    }

    return AuthorizationGrant(
      id: read('id'),
      sourceCommandId: read('sourceCommandId'),
      sourceRunId: read('sourceRunId'),
      actorId: json['actorId'] as String?,
      toolId: read('toolId'),
      functionName: read('functionName'),
      argumentsHash: read('argumentsHash'),
      scopeHash: read('scopeHash'),
      expiresAt: DateTime.parse(read('expiresAt')),
    );
  }
}

String authorizationFactHash(Object? value) {
  Object? canonical(Object? item) {
    if (item is Map) {
      final keys = item.keys.map((key) => key.toString()).toList()..sort();
      return {for (final key in keys) key: canonical(item[key])};
    }
    if (item is List) return item.map(canonical).toList();
    return item;
  }

  return sha256.convert(utf8.encode(jsonEncode(canonical(value)))).toString();
}

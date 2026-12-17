import 'dart:convert';

import 'package:agentos_harness/agentos_harness_core.dart';

/// AppKit bundle IDs are injected by the local gateway after token lookup.
/// Their trust depends on how the embedding gateway registers applications.
/// Existing unscoped conversations belong to the built-in Harness app.
final class HarnessAppScope {
  static const hostAppId = 'com.litevar.agentosHarness';
  static const _reserved = '__agentos_bundle_';
  final Map<String, String?> _owners = {};
  final Map<String, Set<String>> workspaceOwners = {};

  HarnessAppScope(Iterable<HarnessCheckpoint> checkpoints)
    : this.fromEntries(checkpoints.map(HarnessThreadEntry.fromCheckpoint));

  HarnessAppScope.fromEntries(Iterable<HarnessThreadEntry> entries) {
    for (final entry in entries) {
      final owner = _entryOwner(entry);
      _owners[entry.threadId] = owner;
      if (owner == null) continue;
      for (final workspaceId in entry.workspaceIds) {
        workspaceOwners.putIfAbsent(workspaceId, () => {}).add(owner);
      }
    }
  }

  String appId(String? actorId) =>
      actorId == null || actorId.trim().isEmpty ? hostAppId : actorId;

  bool allows(String? actorId, String threadId) {
    final actor = appId(actorId);
    if (_owners.containsKey(threadId)) return _owners[threadId] == actor;
    if (actor == hostAppId) return !threadId.startsWith(_reserved);
    final prefix = _prefixFor(actor);
    if (!threadId.startsWith(prefix) || threadId.length == prefix.length) {
      return false;
    }
    _owners[threadId] = actor;
    return true;
  }

  String? ownerForThread(String threadId) => _owners.containsKey(threadId)
      ? _owners[threadId]
      : threadId.startsWith(_reserved)
      ? null
      : hostAppId;

  bool allowsCommand(String? actorId, String commandId) {
    final actor = appId(actorId);
    return actor == hostAppId
        ? !commandId.startsWith(_reserved)
        : commandId.startsWith(_prefixFor(actor));
  }

  static String _prefixFor(String appId) =>
      '$_reserved${base64Url.encode(utf8.encode(appId)).replaceAll('=', '')}_';

  String? _entryOwner(HarnessThreadEntry entry) {
    final id = entry.threadId;
    final actors = entry.actorIds
        .where((actor) => actor.trim().isNotEmpty && !actor.contains('|'))
        .toSet();
    if (id.startsWith(_reserved)) {
      final matches = actors.where((actor) => id.startsWith(_prefixFor(actor)));
      if (actors.isNotEmpty) {
        return actors.length == 1 && matches.length == 1
            ? matches.single
            : null;
      }
      return _ownerFromPrefix(id);
    }
    if (actors.isEmpty) return hostAppId;
    return actors.length == 1 ? actors.single : null;
  }

  String? _ownerFromPrefix(String threadId) {
    final matches = <String>{};
    var separator = threadId.indexOf('_', _reserved.length);
    while (separator >= 0 && separator + 1 < threadId.length) {
      try {
        final encoded = threadId.substring(_reserved.length, separator);
        final encodedThread = threadId.substring(separator + 1);
        final owner = utf8.decode(
          base64Url.decode(base64Url.normalize(encoded)),
        );
        utf8.decode(base64Url.decode(base64Url.normalize(encodedThread)));
        if (RegExp(
              r'^[A-Za-z0-9][A-Za-z0-9._-]*\.[A-Za-z0-9._-]+$',
            ).hasMatch(owner) &&
            threadId.startsWith(_prefixFor(owner)))
          matches.add(owner);
      } on FormatException {
        // A base64url separator can occur inside either encoded component.
      }
      separator = threadId.indexOf('_', separator + 1);
    }
    return matches.length == 1 ? matches.single : null;
  }
}

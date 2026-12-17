/// An index entry pointing to a session owned by an external engine.
/// Conversation contents stay in that engine's native storage.
final class ProviderSessionBinding {
  final String provider;
  final String threadId;
  final String key;
  final String sessionId;
  final bool hasStartedTurn;
  final String? cwd;
  final String? storageRoot;
  final String? lastAssistantDigest;
  final List<String> previousSessionIds;

  const ProviderSessionBinding({
    required this.provider,
    required this.threadId,
    required this.key,
    required this.sessionId,
    this.hasStartedTurn = false,
    this.cwd,
    this.storageRoot,
    this.lastAssistantDigest,
    this.previousSessionIds = const [],
  });

  ProviderSessionBinding started({String? assistantDigest}) =>
      ProviderSessionBinding(
        provider: provider,
        threadId: threadId,
        key: key,
        sessionId: sessionId,
        hasStartedTurn: true,
        cwd: cwd,
        storageRoot: storageRoot,
        lastAssistantDigest: assistantDigest ?? lastAssistantDigest,
        previousSessionIds: previousSessionIds,
      );

  Map<String, Object?> toJson() => {
    'version': 1,
    'provider': provider,
    'threadId': threadId,
    'key': key,
    'sessionId': sessionId,
    'hasStartedTurn': hasStartedTurn,
    'cwd': cwd,
    'storageRoot': storageRoot,
    'lastAssistantDigest': lastAssistantDigest,
    'previousSessionIds': previousSessionIds,
  };

  factory ProviderSessionBinding.fromJson(Map<String, Object?> value) {
    final provider = value['provider'];
    final threadId = value['threadId'];
    final key = value['key'];
    final sessionId = value['sessionId'];
    if (value['version'] != 1 ||
        provider is! String ||
        provider.isEmpty ||
        threadId is! String ||
        threadId.isEmpty ||
        key is! String ||
        key.isEmpty ||
        sessionId is! String ||
        sessionId.isEmpty ||
        value['hasStartedTurn'] is! bool ||
        (value['cwd'] != null && value['cwd'] is! String) ||
        (value['storageRoot'] != null && value['storageRoot'] is! String) ||
        (value['lastAssistantDigest'] != null &&
            value['lastAssistantDigest'] is! String) ||
        (value['previousSessionIds'] != null &&
            (value['previousSessionIds'] is! List ||
                (value['previousSessionIds'] as List).any(
                  (item) => item is! String,
                )))) {
      throw const FormatException('Invalid provider session binding');
    }
    return ProviderSessionBinding(
      provider: provider,
      threadId: threadId,
      key: key,
      sessionId: sessionId,
      hasStartedTurn: value['hasStartedTurn'] as bool,
      cwd: value['cwd'] as String?,
      storageRoot: value['storageRoot'] as String?,
      lastAssistantDigest: value['lastAssistantDigest'] as String?,
      previousSessionIds:
          (value['previousSessionIds'] as List?)?.cast<String>() ?? const [],
    );
  }
}

abstract interface class ProviderSessionStore {
  Future<ProviderSessionBinding?> read(String provider, String key);
  Future<void> write(ProviderSessionBinding binding);
  Future<List<ProviderSessionBinding>> listForThread(String threadId);
  Future<void> remove(ProviderSessionBinding binding);
}

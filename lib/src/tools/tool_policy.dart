/// Controls when a tool invocation must wait for an external user decision.
///
/// This is deliberately separate from the allow/deny lists. [fullAccess]
/// skips the interactive approval gate, but a denied tool is still denied and
/// the invocation is still audited.
enum ToolApprovalMode { ask, onRisk, fullAccess, systemOne }

extension ToolApprovalModeWireName on ToolApprovalMode {
  String get wireName => switch (this) {
    ToolApprovalMode.ask => 'ask',
    ToolApprovalMode.onRisk => 'onRisk',
    ToolApprovalMode.fullAccess => 'fullAccess',
    ToolApprovalMode.systemOne => 'systemOne',
  };

  static ToolApprovalMode? tryParse(Object? value) {
    if (value is! String) return null;
    for (final mode in ToolApprovalMode.values) {
      if (mode.wireName == value || mode.name == value) return mode;
    }
    return null;
  }
}

/// Coarse local hint used by risk-based policy modes.
///
/// This is not an authorization source in System One mode. Missing local
/// classification is treated conservatively as potentially unsafe.
enum ToolRiskLevel { safe, potentiallyUnsafe, dangerous }

extension ToolRiskLevelWireName on ToolRiskLevel {
  String get wireName => switch (this) {
    ToolRiskLevel.safe => 'safe',
    ToolRiskLevel.potentiallyUnsafe => 'potentiallyUnsafe',
    ToolRiskLevel.dangerous => 'dangerous',
  };

  static ToolRiskLevel? tryParse(Object? value) {
    if (value is! String) return null;
    for (final level in ToolRiskLevel.values) {
      if (level.wireName == value || level.name == value) return level;
    }
    return null;
  }
}

final class ToolPolicy {
  /// `null` means no allow-list restriction. An empty set means no tools.
  final Set<String>? allowedToolIds;
  final Set<String> deniedToolIds;
  final ToolApprovalMode approvalMode;

  ToolPolicy({
    Set<String>? allowedToolIds,
    Set<String> deniedToolIds = const {},
    ToolApprovalMode? approvalMode,
    @Deprecated('Use approvalMode instead') bool? requireApprovalForSideEffects,
  }) : allowedToolIds = allowedToolIds == null
           ? null
           : Set.unmodifiable(allowedToolIds),
       deniedToolIds = Set.unmodifiable(deniedToolIds),
       approvalMode =
           approvalMode ??
           (requireApprovalForSideEffects == false
               ? ToolApprovalMode.fullAccess
               : ToolApprovalMode.onRisk);

  /// Backwards-compatible view of the former boolean policy.
  @Deprecated('Use approvalMode instead')
  bool get requireApprovalForSideEffects =>
      approvalMode != ToolApprovalMode.fullAccess;

  bool canExpose(String toolId) {
    if (deniedToolIds.contains(toolId)) {
      return false;
    }
    final allowed = allowedToolIds;
    return allowed == null || allowed.contains(toolId);
  }

  /// Returns whether a call with [riskLevel] must wait for user approval.
  bool requiresApproval({
    required ToolRiskLevel riskLevel,
    bool sideEffect = false,
    bool workspaceRequiresApprovalForSideEffects = false,
  }) {
    if (sideEffect && workspaceRequiresApprovalForSideEffects) return true;
    return switch (approvalMode) {
      ToolApprovalMode.ask => true,
      ToolApprovalMode.onRisk => riskLevel != ToolRiskLevel.safe,
      ToolApprovalMode.fullAccess => false,
      ToolApprovalMode.systemOne => true,
    };
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'allowedToolIds': allowedToolIds?.toList(),
    'deniedToolIds': deniedToolIds.toList(),
    'approvalMode': approvalMode.wireName,
    // Keep emitting the old field so older Harness peers can make the safe
    // choice when they receive a newer policy.
    'requireApprovalForSideEffects': requireApprovalForSideEffects,
  };

  factory ToolPolicy.fromJson(Map<String, Object?> json) {
    Set<String>? readSet(Object? value) {
      if (value is! List) return null;
      return value.whereType<String>().toSet();
    }

    final parsedMode = ToolApprovalModeWireName.tryParse(json['approvalMode']);
    return ToolPolicy(
      allowedToolIds: readSet(json['allowedToolIds']),
      deniedToolIds: readSet(json['deniedToolIds']) ?? const {},
      approvalMode: parsedMode,
      requireApprovalForSideEffects: parsedMode == null
          ? json['requireApprovalForSideEffects'] as bool? ?? true
          : null,
    );
  }
}

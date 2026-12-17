/// A preview produced by the trusted host for one concrete operation.
/// This is display evidence, not a replacement for dispatch-time validation.
final class ToolOperationPreview {
  final String summary;
  final List<String> affectedResources;
  final String? change;
  final bool? reversible;
  final String? diff;

  const ToolOperationPreview({
    required this.summary,
    this.affectedResources = const [],
    this.change,
    this.reversible,
    this.diff,
  });

  Map<String, Object?> toJson() => {
    'summary': summary,
    'affectedResources': affectedResources,
    if (change != null) 'change': change,
    if (reversible != null) 'reversible': reversible,
    if (diff != null) 'diff': diff,
  };

  factory ToolOperationPreview.fromJson(Map<String, Object?> json) =>
      ToolOperationPreview(
        summary: json['summary'] as String? ?? '',
        affectedResources:
            (json['affectedResources'] as List?)
                ?.whereType<String>()
                .toList() ??
            const [],
        change: json['change'] as String?,
        reversible: json['reversible'] as bool?,
        diff: json['diff'] as String?,
      );
}

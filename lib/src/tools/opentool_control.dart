import 'tool_catalog.dart';

/// Provider-neutral lifecycle state for an OpenTool exposed to a Harness.
enum OpenToolLifecycleStatus {
  running,
  stopped,
  starting,
  unavailable,
  unknown,
}

/// A safe discovery entry. Implementations should not put credentials in
/// [metadata] or [endpoint].
final class OpenToolSummary {
  final String toolId;
  final String? version;
  final String? alias;
  final OpenToolLifecycleStatus status;
  final String? endpoint;
  final Map<String, Object?> metadata;

  OpenToolSummary({
    required this.toolId,
    this.version,
    this.alias,
    this.status = OpenToolLifecycleStatus.unknown,
    this.endpoint,
    Map<String, Object?> metadata = const {},
  }) : metadata = Map.unmodifiable(metadata) {
    if (toolId.trim().isEmpty) {
      throw ArgumentError.value(toolId, 'toolId', 'must not be empty');
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'toolId': toolId,
    'version': version,
    'alias': alias,
    'status': status.name,
    'endpoint': endpoint,
    'metadata': metadata,
  };
}

/// An inspected OpenTool specification plus the normalized functions a
/// Harness selector can use. The raw specification stays available for an
/// adapter that needs fields not represented by [ToolDefinition].
final class OpenToolInspection {
  final OpenToolSummary tool;
  final Map<String, Object?> specification;
  final List<ToolDefinition> functions;

  OpenToolInspection({
    required this.tool,
    Map<String, Object?> specification = const {},
    List<ToolDefinition> functions = const [],
  }) : specification = Map.unmodifiable(specification),
       functions = List.unmodifiable(functions);

  Map<String, Object?> toJson() => <String, Object?>{
    'tool': tool.toJson(),
    'specification': specification,
    'functions': functions.map((function) => function.toModelSchema()).toList(),
  };
}

final class OpenToolStartRequest {
  final String toolId;
  final String? versionConstraint;
  final Map<String, Object?> configuration;
  final bool waitUntilReady;

  OpenToolStartRequest({
    required this.toolId,
    this.versionConstraint,
    Map<String, Object?> configuration = const {},
    this.waitUntilReady = true,
  }) : configuration = Map.unmodifiable(configuration) {
    if (toolId.trim().isEmpty) {
      throw ArgumentError.value(toolId, 'toolId', 'must not be empty');
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'toolId': toolId,
    'versionConstraint': versionConstraint,
    'configuration': configuration,
    'waitUntilReady': waitUntilReady,
  };
}

final class OpenToolHandle {
  final String toolId;
  final String? version;
  final OpenToolLifecycleStatus status;
  final Map<String, Object?> metadata;

  OpenToolHandle({
    required this.toolId,
    this.version,
    this.status = OpenToolLifecycleStatus.running,
    Map<String, Object?> metadata = const {},
  }) : metadata = Map.unmodifiable(metadata) {
    if (toolId.trim().isEmpty) {
      throw ArgumentError.value(toolId, 'toolId', 'must not be empty');
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'toolId': toolId,
    'version': version,
    'status': status.name,
    'metadata': metadata,
  };
}

/// Lifecycle/discovery port for an application-owned OpenTool daemon or
/// process manager. The Harness only calls this interface; it never imports
/// AgentOS model/toolkit implementations.
abstract interface class OpenToolControlPlane {
  Future<List<OpenToolSummary>> list({bool includeStopped = false});

  Future<OpenToolInspection?> inspect(String toolId);

  Future<OpenToolHandle> start(OpenToolStartRequest request);

  Future<void> stop(String toolId);
}

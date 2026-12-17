import 'dart:convert';
import 'dart:io';

import 'package:agentos_harness/agentos_harness_native.dart';

import 'bundled_skills.dart';

/// One host-owned library shared by all model backends. Only the admin API
/// can change roots; model tools can only read skills from those roots.
final class LocalSkillLibrary
    implements SkillCoordinator, AutomaticSkillSelectionPolicy {
  final File settingsFile;
  final HarnessFileStorage _fileStorage;
  final bool includeBundledSkills;
  List<SkillDefinition> get _bundled =>
      includeBundledSkills ? bundledHarnessSkills : const [];
  ToolCatalog? toolCatalog;
  Future<Set<String>> Function()? disabledToolIdsProvider;
  List<String> _roots = [];
  Set<String> _disabled = {};
  bool _automatic = true;
  @override
  bool get automaticSkillSelectionEnabled => _automatic;
  String? _catalogError;
  SkillCatalog _catalog = InMemorySkillCatalog(const []);
  Future<void> _writes = Future.value();

  LocalSkillLibrary._(
    this.settingsFile,
    this._fileStorage, {
    this.includeBundledSkills = true,
  });

  static Future<LocalSkillLibrary> open(
    String filePath, {
    bool includeBundledSkills = true,
    bool bundledOnly = false,
    HarnessFileStorage fileStorage = const LocalHarnessFileStorage(),
  }) async {
    final library = LocalSkillLibrary._(
      File(filePath),
      fileStorage,
      includeBundledSkills: includeBundledSkills,
    );
    final stored = fileStorage.file(library.settingsFile.path);
    if (!bundledOnly && await stored.exists()) {
      await library._configure(
        Map<String, Object?>.from(
          jsonDecode(await stored.readAsString()) as Map,
        ),
        requireExisting: false,
      );
    }
    return library;
  }

  Future<void> _configure(
    Map<String, Object?> value, {
    bool requireExisting = true,
  }) async {
    final roots = value['roots'];
    final disabled = value['disabledSkillIds'] ?? <String>[];
    if (roots is! List ||
        roots.any((v) => v is! String) ||
        disabled is! List ||
        disabled.any((v) => v is! String) ||
        (value['automatic'] != null && value['automatic'] is! bool)) {
      throw const FormatException('Invalid skill library settings');
    }
    final canonical = <String>{};
    for (final root in roots.cast<String>()) {
      final directory = Directory(root);
      final exists = await directory.exists();
      if (!directory.isAbsolute || (requireExisting && !exists)) {
        throw ArgumentError(
          'Skill directory must be an existing absolute path: $root',
        );
      }
      canonical.add(
        exists
            ? await directory.resolveSymbolicLinks()
            : directory.absolute.path,
      );
    }
    final catalog = canonical.isEmpty
        ? InMemorySkillCatalog(const [])
        : FileSystemSkillCatalog(canonical);
    try {
      await catalog.refresh();
    } catch (error) {
      if (requireExisting) rethrow;
      _catalogError = error.toString();
    }
    final keys = <SkillReference>{};
    for (final skill
        in (_catalogError == null
            ? (await catalog.snapshot()).skills
            : <SkillDefinition>[])) {
      if (_bundled.any((builtin) => builtin.skillId == skill.skillId)) {
        throw ArgumentError(
          'Skill ID ${skill.skillId} is reserved for a built-in skill',
        );
      }
      if (!keys.add(skill.reference)) {
        throw ArgumentError(
          'Duplicate skill ${skill.skillId}@${skill.version}',
        );
      }
    }
    _roots = canonical.toList();
    _disabled = disabled.cast<String>().toSet();
    _automatic = value['automatic'] as bool? ?? true;
    _catalog = catalog;
  }

  Future<SkillCatalogSnapshot> _readCatalog() async {
    try {
      await _catalog.refresh();
      final custom = await _catalog.snapshot();
      final result = SkillCatalogSnapshot(
        skills: [..._bundled, ...custom.skills],
        createdAt: custom.createdAt,
      );
      final references = <SkillReference>{};
      for (final skill in result.skills) {
        if (!references.add(skill.reference) ||
            (skill.source?.startsWith('builtin:') != true &&
                _bundled.any((builtin) => builtin.skillId == skill.skillId))) {
          throw StateError('Duplicate skill ${skill.skillId}@${skill.version}');
        }
      }
      _catalogError = null;
      return result;
    } catch (error) {
      _catalogError = error.toString();
      return SkillCatalogSnapshot(
        skills: _bundled,
        createdAt: DateTime.now().toUtc(),
      );
    }
  }

  Future<Map<String, Object?>> settings() async {
    await _writes;
    final catalog = await _readCatalog();
    final disabledTools = await disabledToolIdsProvider?.call() ?? <String>{};
    final availableTools = (await toolCatalog?.snapshot())?.tools
        .where(
          (tool) =>
              tool.available &&
              !disabledTools.contains(tool.toolId) &&
              !disabledTools.contains(tool.preferenceId),
        )
        .map((tool) => tool.toolId)
        .toSet();
    return {
      'roots': _roots,
      'catalogError': _catalogError,
      'unavailableRoots': [
        for (final root in _roots)
          if (!await Directory(root).exists()) root,
      ],
      'disabledSkillIds': _disabled.toList(),
      'automatic': _automatic,
      'skills': catalog.skills
          .map(
            (skill) => {
              'skillId': skill.skillId,
              'name': skill.name,
              'description': skill.description,
              'version': skill.version,
              'enabled': !_disabled.contains(skill.skillId),
              'source': skill.source,
              'builtin': skill.source?.startsWith('builtin:harness/') == true,
              'requiredToolIds': {
                ...skill.toolScope.requiredToolIds,
                ...skill.toolDependencies
                    .where((d) => d.required)
                    .map((d) => d.toolId),
              }.toList(),
              'missingToolIds': availableTools == null
                  ? null
                  : {
                      ...skill.toolScope.requiredToolIds,
                      ...skill.toolDependencies
                          .where((d) => d.required)
                          .map((d) => d.toolId),
                    }.difference(availableTools).toList(),
              'dependencies': skill.dependencies
                  .map((d) => d.toJson())
                  .toList(),
            },
          )
          .toList(),
    };
  }

  Future<Map<String, Object?>> replace(Map<String, Object?> settings) async {
    final operation = _writes.then((_) async {
      // Validate a candidate before changing the serving library.
      final candidate = LocalSkillLibrary._(
        settingsFile,
        _fileStorage,
        includeBundledSkills: includeBundledSkills,
      );
      await candidate._configure(settings);
      await _fileStorage.createDirectory(settingsFile.parent.path);
      final temporary = _fileStorage.file('${settingsFile.path}.tmp');
      await temporary.writeAsString(
        jsonEncode({
          'roots': candidate._roots,
          'disabledSkillIds': candidate._disabled.toList(),
          'automatic': candidate._automatic,
        }),
        flush: true,
      );
      await temporary.rename(settingsFile.path);
      _roots = candidate._roots;
      _disabled = candidate._disabled;
      _automatic = candidate._automatic;
      _catalog = candidate._catalog;
    });
    _writes = operation.catchError((Object _) {});
    await operation;
    return this.settings();
  }

  @override
  Future<SkillCatalogSnapshot> snapshot() async {
    await _writes;
    final catalog = await _readCatalog();
    return SkillCatalogSnapshot(
      skills: catalog.skills
          .where((skill) => !_disabled.contains(skill.skillId))
          .toList(),
      createdAt: DateTime.now().toUtc(),
    );
  }

  @override
  Future<SkillActivation> resolve(SkillResolutionRequest request) async {
    final selection = request.selection;
    final explicitIds = {
      ...selection.required,
      ...selection.preferred,
    }.map((reference) => reference.skillId).toSet();
    final automaticExclusions = selection.autoSelect && _automatic
        ? _bundled
              .where(
                (skill) =>
                    !explicitIds.contains(skill.skillId) &&
                    !matchesBundledSkillIntent(skill.skillId, request.goal),
              )
              .map((skill) => skill.skillId)
        : const <String>[];
    return DefaultSkillCoordinator(
      catalog: _catalog,
      loader: _roots.isEmpty
          ? const InlineSkillLoader()
          : FileSystemSkillLoader(_roots),
    ).resolve(
      SkillResolutionRequest(
        goal: request.goal,
        domain: request.domain,
        llmConfig: request.llmConfig,
        selection: SkillSelectionSpec(
          required: selection.required,
          preferred: selection.preferred,
          excludedSkillIds: {
            ...selection.excludedSkillIds,
            ...automaticExclusions,
          },
          autoSelect: selection.autoSelect && _automatic,
          maxActiveSkills: selection.maxActiveSkills,
          maxInstructionTokens: selection.maxInstructionTokens,
        ),
        policy: SkillPolicy.fromJson({
          ...request.policy.toJson(),
          'allowAutomaticSelection': true,
          if (request.policy.defaultMaxInstructionTokens == 0)
            'defaultMaxInstructionTokens': 8000,
        }),
        catalog: request.catalog,
        toolCatalog: request.toolCatalog,
        toolCatalogRef: request.toolCatalogRef,
        openToolControlPlane: request.openToolControlPlane,
        allowOpenToolStart: request.allowOpenToolStart,
        toolPolicy: request.toolPolicy,
        limits: request.limits,
      ),
    );
  }

  CallbackToolProvider tools(InMemoryHarnessEngine Function() engine) {
    return CallbackToolProvider([
      CallbackTool(
        definition: ToolDefinition(
          toolId: 'harness.skills',
          functionName: 'harness_skills_list',
          description:
              'List available skills and their descriptions. Discover relevant skills when the task changes; load the selected skill before following its workflow.',
          riskLevel: ToolRiskLevel.safe,
          inputSchema: {'type': 'object', 'properties': <String, Object?>{}},
        ),
        handler: (_) async => {
          'skills': (await snapshot()).skills
              .map(
                (s) => {
                  'skillId': s.skillId,
                  'name': s.name,
                  'description': s.description,
                },
              )
              .toList(),
        },
      ),
      CallbackTool(
        definition: ToolDefinition(
          toolId: 'harness.skills',
          functionName: 'harness_skills_load',
          description:
              'Activate a skill for the current task and read its instructions. Can be called during a task when additional expertise is needed. Does not grant additional tool permissions.',
          riskLevel: ToolRiskLevel.safe,
          inputSchema: {
            'type': 'object',
            'properties': {
              'skillId': {'type': 'string'},
            },
            'required': ['skillId'],
          },
        ),
        handler: (call) async {
          final threadId = call.execution.threadId;
          final runId = call.execution.runId;
          final id = call.functionCall.arguments['skillId'];
          if (threadId == null || runId == null || id is! String) {
            throw ArgumentError('A skillId and active run are required');
          }
          return engine().activateRunSkill(threadId, runId, id);
        },
      ),
      CallbackTool(
        definition: ToolDefinition(
          toolId: 'harness.skills',
          functionName: 'harness_skills_read_resource',
          description:
              'Read a declared resource of an active skill, by resourceId. Use only when the skill instructions require it.',
          riskLevel: ToolRiskLevel.safe,
          inputSchema: {
            'type': 'object',
            'properties': {
              'skillId': {'type': 'string'},
              'resourceId': {'type': 'string'},
            },
            'required': ['skillId', 'resourceId'],
          },
        ),
        handler: (call) async {
          final id = call.functionCall.arguments['skillId'] as String;
          final resourceId =
              call.functionCall.arguments['resourceId'] as String;
          final reference = engine().activeRunSkill(
            call.execution.threadId!,
            call.execution.runId!,
            id,
          );
          final definition = (await snapshot()).find(reference);
          if (definition == null ||
              !definition.resources.any((r) => r.resourceId == resourceId)) {
            throw ArgumentError('Unknown or disabled skill resource');
          }
          final bundle = await FileSystemSkillLoader(
            _roots,
          ).load(definition, resourceIds: {resourceId});
          return {
            'skillId': id,
            'resourceId': resourceId,
            'content': bundle.resources.single.content,
          };
        },
      ),
    ]);
  }
}

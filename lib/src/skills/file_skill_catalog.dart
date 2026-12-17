import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'skill_catalog.dart';
import 'skill_coordinator.dart';
import 'skill_definition.dart';
import 'skill_tool_dependency.dart';

/// Discovers directories containing a `SKILL.md` file.
///
/// The file format is an adapter concern. Core only sees [SkillDefinition]
/// manifests and never imports `dart:io`, YAML, or a filesystem path API.
final class FileSystemSkillCatalog implements SkillCatalog {
  final List<Directory> roots;
  final bool recursive;
  List<SkillDefinition> _skills = const [];
  var _loaded = false;

  FileSystemSkillCatalog(Iterable<String> rootPaths, {this.recursive = true})
    : roots = List.unmodifiable(rootPaths.map(Directory.new)) {
    if (roots.isEmpty) {
      throw ArgumentError.value(rootPaths, 'rootPaths', 'must not be empty');
    }
  }

  @override
  Future<void> refresh() async {
    final discovered = <SkillDefinition>[];
    for (final root in roots) {
      if (!await root.exists()) continue;
      await for (final entity in root.list(
        recursive: recursive,
        followLinks: false,
      )) {
        if (entity is! File || p.basename(entity.path) != 'SKILL.md') continue;
        discovered.add(await _parse(entity));
      }
    }
    discovered.sort((left, right) {
      final id = left.skillId.compareTo(right.skillId);
      if (id != 0) return id;
      return left.version.compareTo(right.version);
    });
    _skills = List.unmodifiable(discovered);
    _loaded = true;
  }

  @override
  Future<SkillCatalogSnapshot> snapshot() async {
    if (!_loaded) await refresh();
    return SkillCatalogSnapshot(
      skills: _skills,
      createdAt: DateTime.now().toUtc(),
    );
  }

  Future<SkillDefinition> _parse(File file) async {
    final source = await file.readAsString();
    final frontMatter = _frontMatter(source);
    final directory = p.dirname(file.path);
    final skillId =
        _stringValue(frontMatter['skillId'] ?? frontMatter['id']) ??
        _stringValue(frontMatter['name']) ??
        p.basename(directory);
    final name = _stringValue(frontMatter['name']) ?? skillId;
    final body = _body(source);
    final scopeValue = _asMap(frontMatter['toolScope']);
    final allowedTools = _strings(
      frontMatter['allowedToolIds'] ??
          scopeValue['allowedToolIds'] ??
          frontMatter['allowed-tools'] ??
          frontMatter['tools'],
    );
    final requiredTools = _strings(
      frontMatter['requiredToolIds'] ?? scopeValue['requiredToolIds'],
    );
    final deniedTools = _strings(
      frontMatter['deniedToolIds'] ?? scopeValue['deniedToolIds'],
    );
    final resourcesValue = frontMatter['resources'];
    final metadata = <String, Object?>{
      'format': 'SKILL.md',
      'path': file.absolute.path,
      if (frontMatter['license'] != null) 'license': frontMatter['license'],
      if (frontMatter['compatibility'] != null)
        'compatibility': frontMatter['compatibility'],
      if (frontMatter['allowed-tools'] != null)
        'allowed-tools': frontMatter['allowed-tools'],
      ..._asMap(frontMatter['metadata']),
    };

    final resources = resourcesValue is List
        ? resourcesValue
              .whereType<Map>()
              .map(
                (value) =>
                    _resourceFromMap(_asMap(value), baseDirectory: directory),
              )
              .toList()
        : <SkillResourceReference>[];
    // Standard skill folders can reference these files without custom YAML.
    for (final name in ['references', 'scripts', 'assets']) {
      final resourceDirectory = Directory(p.join(directory, name));
      if (await FileSystemEntity.isLink(resourceDirectory.path) ||
          !await resourceDirectory.exists()) {
        continue;
      }
      await for (final entity in resourceDirectory.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final id = p
            .relative(entity.path, from: directory)
            .replaceAll(p.separator, '/');
        if (!resources.any((resource) => resource.resourceId == id)) {
          resources.add(
            SkillResourceReference(
              resourceId: id,
              name: id,
              resourceRef: entity.absolute.path,
            ),
          );
        }
      }
    }
    resources.sort(
      (left, right) => left.resourceId.compareTo(right.resourceId),
    );
    return SkillDefinition(
      skillId: skillId,
      name: name,
      version: _stringValue(frontMatter['version']) ?? '1.0.0',
      description: _stringValue(frontMatter['description']) ?? '',
      kind: _enumValue(frontMatter['kind'], SkillKind.values),
      tags: _strings(frontMatter['tags']),
      instructionRef: file.absolute.path,
      resources: resources,
      dependencies: _references(frontMatter['dependencies']),
      toolDependencies: SkillToolDependency.fromMetadata(metadata),
      toolScope: SkillToolScope(
        allowedToolIds: allowedTools,
        requiredToolIds: requiredTools,
        deniedToolIds: deniedTools,
      ),
      trust: _enumValue(
        frontMatter['trust'],
        SkillTrustLevel.values,
        fallback: SkillTrustLevel.verified,
      ),
      source: 'file:${file.absolute.path}',
      estimatedInstructionTokens: (body.length / 4).ceil(),
      contentHash: _hash(body),
      metadata: metadata,
    );
  }
}

/// Loads a local Skill body and explicitly requested resources while keeping
/// all reads inside the configured roots.
final class FileSystemSkillLoader implements SkillLoader {
  final List<Directory> roots;

  FileSystemSkillLoader(Iterable<String> rootPaths)
    : roots = List.unmodifiable(rootPaths.map(Directory.new)) {
    if (roots.isEmpty) {
      throw ArgumentError.value(rootPaths, 'rootPaths', 'must not be empty');
    }
  }

  @override
  Future<SkillBundle> load(
    SkillDefinition definition, {
    Set<String> resourceIds = const {},
  }) async {
    final instructionRef = definition.instructionRef;
    if (instructionRef == null) {
      return SkillBundle(
        definition: definition,
        instructions: definition.inlineInstructions ?? '',
      );
    }
    final file = await _validatedFile(instructionRef);
    final source = await file.readAsString();
    final resources = <SkillResourceContent>[];
    for (final reference in definition.resources) {
      if (!resourceIds.contains(reference.resourceId)) continue;
      final resourceFile = await _validatedFile(reference.resourceRef);
      if (await resourceFile.length() > 256 * 1024) {
        throw SkillLoadException(
          'Skill resource is too large: ${reference.resourceId}',
        );
      }
      final content = await resourceFile.readAsString();
      resources.add(
        SkillResourceContent(
          reference: reference,
          content: content,
          contentHash: _hash(content),
        ),
      );
    }
    return SkillBundle(
      definition: definition,
      instructions: _body(source),
      resources: resources,
    );
  }

  Future<File> _validatedFile(String path) async {
    final target = await File(path).absolute.resolveSymbolicLinks();
    final normalizedTarget = p.normalize(target);
    for (final root in roots) {
      final resolvedRoot = await root.absolute.resolveSymbolicLinks();
      final normalizedRoot = p.normalize(resolvedRoot);
      if (normalizedTarget == normalizedRoot ||
          normalizedTarget.startsWith('$normalizedRoot${p.separator}')) {
        return File(normalizedTarget);
      }
    }
    throw SkillLoadException(
      'Skill resource is outside configured roots: $path',
    );
  }
}

Map<String, Object?> _frontMatter(String source) {
  final lines = source.split('\n');
  if (lines.isEmpty || lines.first.trim() != '---') return const {};
  var end = -1;
  for (var index = 1; index < lines.length; index++) {
    final marker = lines[index].trim();
    if (marker == '---' || marker == '...') {
      end = index;
      break;
    }
  }
  if (end < 0) {
    throw const SkillLoadException(
      'SKILL.md front matter is missing its closing marker',
    );
  }
  final value = loadYaml(lines.sublist(1, end).join('\n'));
  return _asMap(value);
}

String _body(String source) {
  final lines = source.split('\n');
  if (lines.isEmpty || lines.first.trim() != '---') return source.trim();
  for (var index = 1; index < lines.length; index++) {
    final marker = lines[index].trim();
    if (marker == '---' || marker == '...') {
      return lines.sublist(index + 1).join('\n').trim();
    }
  }
  return source.trim();
}

Map<String, Object?> _asMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is YamlMap) {
    return value.map(
      (key, value) => MapEntry(key.toString(), _yamlValue(value)),
    );
  }
  if (value is Map) {
    return value.map(
      (key, value) => MapEntry(key.toString(), _yamlValue(value)),
    );
  }
  return const {};
}

Object? _yamlValue(Object? value) {
  if (value is YamlMap) return _asMap(value);
  if (value is YamlList) return value.map(_yamlValue).toList();
  return value;
}

String? _stringValue(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim();
  return text.isEmpty ? null : text;
}

Set<String> _strings(Object? value) {
  if (value is String) {
    return value
        .split(RegExp(r'\s+'))
        .map(_stringValue)
        .whereType<String>()
        .where((value) => value.isNotEmpty)
        .toSet();
  }
  if (value is! List) return const {};
  return value
      .map(_stringValue)
      .whereType<String>()
      .where((value) => value.isNotEmpty)
      .toSet();
}

List<SkillReference> _references(Object? value) {
  if (value is! List) return const [];
  return value
      .map((item) {
        if (item is Map) {
          final map = _asMap(item);
          return SkillReference(
            skillId:
                _stringValue(map['skillId'] ?? map['id'] ?? map['name']) ?? '',
            version: _stringValue(map['version']),
          );
        }
        return SkillReference(skillId: _stringValue(item) ?? '');
      })
      .where((reference) => reference.skillId.isNotEmpty)
      .toList();
}

SkillResourceReference _resourceFromMap(
  Map<String, Object?> value, {
  required String baseDirectory,
}) {
  final rawRef =
      _stringValue(value['resourceRef'] ?? value['path'] ?? value['ref']) ?? '';
  return SkillResourceReference(
    resourceId:
        _stringValue(value['resourceId'] ?? value['id'] ?? value['name']) ?? '',
    name:
        _stringValue(value['name']) ??
        _stringValue(value['resourceId'] ?? value['id']) ??
        '',
    mediaType: _stringValue(value['mediaType']),
    resourceRef: p.normalize(
      p.isAbsolute(rawRef) ? rawRef : p.join(baseDirectory, rawRef),
    ),
    description: _stringValue(value['description']),
    required: value['required'] as bool? ?? false,
  );
}

T _enumValue<T extends Enum>(Object? value, List<T> values, {T? fallback}) {
  final name = _stringValue(value);
  return values.firstWhere(
    (candidate) => candidate.name == name,
    orElse: () => fallback ?? values.first,
  );
}

String _hash(String value) => sha256.convert(utf8.encode(value)).toString();

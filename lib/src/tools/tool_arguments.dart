import '../workspace/workspace.dart';
import 'tool_catalog.dart';

/// Validates local JSON Schema constraints before authorization or execution.
/// No schema resolution may perform network I/O.
final class ToolArgumentValidator {
  const ToolArgumentValidator();

  /// Planning and schema inspection stay pure. Check workspace state only
  /// for a selected tool about to be authorized for actual execution.
  Future<String?> validateForExecution(
    ToolDefinition definition,
    Map<String, Object?> arguments, {
    required WorkspaceExecutionContext? workspace,
    String? subject,
  }) async {
    final error = validate(definition, arguments, subject: subject);
    if (error != null) return error;
    // A version-guarded exact match still has observable validation semantics
    // at the editor. Never synthesize a successful match or inspect the file.
    final oldText = arguments['oldText'];
    if (definition.operationKind == ToolOperationKind.textFileEdit &&
        oldText is String &&
        oldText.isNotEmpty &&
        oldText == arguments['newText'] &&
        arguments.keys.every(const {'path', 'oldText', 'newText'}.contains)) {
      return 'EDIT_NO_CHANGE: oldText and newText are identical. No edit was '
          'sent and no file contents or matches were checked. Use a read '
          'operation to inspect the file, or submit a real change.';
    }
    final check = definition.workspaceArgumentCheck;
    if (check == null || workspace == null) return null;
    return check(Map.unmodifiable(arguments), workspace);
  }

  String? validate(
    ToolDefinition definition,
    Map<String, Object?> arguments, {
    String? subject,
  }) => _validate(
    definition.inputSchema,
    arguments,
    subject ?? definition.functionName,
    definition.inputSchema,
    0,
  );

  String? _validate(
    Map schema,
    Object? value,
    String path,
    Map root,
    int depth,
  ) {
    if (depth > 64) return '$path exceeds schema nesting limit';
    String? check(Map next, Object? item, String label) =>
        _validate(next, item, label, root, depth + 1);
    final ref = schema[r'$ref'];
    if (ref is String) {
      if (!ref.startsWith('#/')) {
        return '$path has unsupported external schema reference';
      }
      Object? target = root;
      for (final key in ref.substring(2).split('/')) {
        target = target is Map
            ? target[key.replaceAll('~1', '/').replaceAll('~0', '~')]
            : null;
      }
      if (target is! Map) return '$path has unresolved schema reference $ref';
      final error = check(target, value, path);
      if (error != null) return error;
    }
    for (final keyword in ['allOf', 'anyOf', 'oneOf']) {
      final branches = schema[keyword];
      if (branches is! List) continue;
      final valid = branches
          .whereType<Map>()
          .where((s) => check(s, value, path) == null)
          .length;
      if ((keyword == 'allOf' && valid != branches.length) ||
          (keyword == 'anyOf' && valid == 0) ||
          (keyword == 'oneOf' && valid != 1)) {
        return '$path does not satisfy $keyword constraints';
      }
    }
    if (schema['not'] is Map &&
        check(schema['not'] as Map, value, path) == null) {
      return '$path violates not constraint';
    }
    if (schema['if'] is Map) {
      final branch = check(schema['if'] as Map, value, path) == null
          ? schema['then']
          : schema['else'];
      if (branch is Map) {
        final error = check(branch, value, path);
        if (error != null) return error;
      }
    }
    if (schema.containsKey('const') && !_equal(value, schema['const'])) {
      return '$path does not match const';
    }
    final allowed = schema['enum'];
    if (allowed is List && !allowed.any((v) => _equal(v, value))) {
      return '$path is outside its enum';
    }
    final type = schema['type'];
    if ((type is String && !_matches(value, type)) ||
        (type is List &&
            !type.whereType<String>().any((t) => _matches(value, t)))) {
      return '$path does not match type $type';
    }
    if (value is Map) {
      final required = schema['required'];
      if (required is List) {
        for (final name in required.whereType<String>()) {
          if (!value.containsKey(name)) {
            return '$path is missing required argument: $name';
          }
        }
      }
      final properties = schema['properties'] is Map
          ? schema['properties'] as Map
          : const {};
      final patterns = schema['patternProperties'] is Map
          ? schema['patternProperties'] as Map
          : const {};
      for (final entry in value.entries) {
        var matched = false;
        if (properties[entry.key] is Map) {
          matched = true;
          final error = check(
            properties[entry.key] as Map,
            entry.value,
            '$path.${entry.key}',
          );
          if (error != null) return error;
        }
        for (final pattern in patterns.entries) {
          if (RegExp(pattern.key as String).hasMatch('${entry.key}') &&
              pattern.value is Map) {
            matched = true;
            final error = check(
              pattern.value as Map,
              entry.value,
              '$path.${entry.key}',
            );
            if (error != null) return error;
          }
        }
        if (!matched) {
          if (schema['additionalProperties'] == false) {
            return '$path contains unknown arguments: ${entry.key}';
          }
          if (schema['additionalProperties'] is Map) {
            final error = check(
              schema['additionalProperties'] as Map,
              entry.value,
              '$path.${entry.key}',
            );
            if (error != null) return error;
          }
        }
      }
      final dependencies = schema['dependentRequired'];
      if (dependencies is Map) {
        for (final key in dependencies.keys) {
          if (value.containsKey(key) && dependencies[key] is List) {
            for (final dependency in dependencies[key] as List) {
              if (!value.containsKey(dependency)) {
                return '$path.$key requires $dependency';
              }
            }
          }
        }
      }
    }
    if (value is List) {
      if (schema['minItems'] is num &&
          value.length < (schema['minItems'] as num)) {
        return '$path has too few items';
      }
      if (schema['maxItems'] is num &&
          value.length > (schema['maxItems'] as num)) {
        return '$path has too many items';
      }
      if (schema['uniqueItems'] == true) {
        for (var i = 0; i < value.length; i++) {
          if (value.skip(i + 1).any((v) => _equal(v, value[i]))) {
            return '$path requires unique items';
          }
        }
      }
      if (schema['items'] is Map) {
        for (var i = 0; i < value.length; i++) {
          final error = check(schema['items'] as Map, value[i], '$path[$i]');
          if (error != null) return error;
        }
      }
    }
    if (value is num) {
      if (!value.isFinite) return '$path must be finite';
      for (final key in [
        'minimum',
        'maximum',
        'exclusiveMinimum',
        'exclusiveMaximum',
      ]) {
        final bound = schema[key];
        if (bound is! num) continue;
        if ((key == 'minimum' && value < bound) ||
            (key == 'maximum' && value > bound) ||
            (key == 'exclusiveMinimum' && value <= bound) ||
            (key == 'exclusiveMaximum' && value >= bound)) {
          return '$path violates $key $bound';
        }
      }
    }
    if (value is String) {
      if (schema['minLength'] is num &&
          value.runes.length < (schema['minLength'] as num)) {
        return '$path is too short';
      }
      if (schema['maxLength'] is num &&
          value.runes.length > (schema['maxLength'] as num)) {
        return '$path is too long';
      }
      if (schema['pattern'] is String &&
          !RegExp(schema['pattern'] as String).hasMatch(value)) {
        return '$path does not match pattern';
      }
    }
    return null;
  }

  bool _equal(Object? a, Object? b) {
    if (a is List && b is List) {
      return a.length == b.length &&
          Iterable.generate(a.length).every((i) => _equal(a[i], b[i]));
    }
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.keys.every((k) => b.containsKey(k) && _equal(a[k], b[k]));
    }
    return a == b;
  }

  bool _matches(Object? value, String type) => switch (type) {
    'object' => value is Map,
    'array' => value is List,
    'string' => value is String,
    'number' => value is num && value.isFinite,
    'integer' => value is num && value.isFinite && value == value.truncate(),
    'boolean' => value is bool,
    'null' => value == null,
    _ => true,
  };
}

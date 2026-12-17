import 'package:opentool_dart/opentool_client.dart';

/// Builds an LLM function schema without flattening OpenTool's JSON Schemas.
///
/// OpenTool schema registry entries and per-parameter `$defs` are relocated
/// into the generated document and their local references are rewritten.
final class OpenToolSchemaExporter {
  const OpenToolSchemaExporter();

  Map<String, Object?> exportFunctionParameters(
    OpenTool specification,
    FunctionModel function,
  ) {
    final definitions = <String, Object?>{};
    for (final entry
        in specification.schemas?.entries ??
            const <MapEntry<String, Schema>>[]) {
      final name = _pointerToken(entry.key);
      final schema = _asJson(entry.value.toJson());
      definitions[name] = _relocateLocalDefinitions(
        schema,
        prefix: name,
        definitions: definitions,
        rewriteOpenToolSchemas: true,
      );
    }

    final properties = <String, Object?>{};
    final required = <String>[];
    for (var index = 0; index < function.parameters.length; index++) {
      final parameter = function.parameters[index];
      final value = _asJson(parameter.schema.toJson());
      final schema = _relocateLocalDefinitions(
        value,
        prefix: 'parameter_$index',
        definitions: definitions,
        rewriteOpenToolSchemas: true,
      );
      if (schema is Map<String, Object?> &&
          parameter.description != null &&
          !schema.containsKey('description')) {
        schema['description'] = parameter.description;
      }
      properties[parameter.name] = schema;
      if (parameter.required) required.add(parameter.name);
    }

    return <String, Object?>{
      'type': 'object',
      'properties': properties,
      if (required.isNotEmpty) 'required': required,
      if (definitions.isNotEmpty) r'$defs': definitions,
    };
  }

  void validateArguments(
    FunctionModel function,
    Map<String, dynamic> arguments,
  ) {
    for (final parameter in function.parameters) {
      if (!arguments.containsKey(parameter.name)) {
        if (parameter.required) {
          throw OpenToolInputValidationException(
            function.name,
            parameter.name,
            const ['required value is missing'],
          );
        }
        continue;
      }
      final result = parameter.schema.validate(arguments[parameter.name]);
      if (!result.isValid) {
        throw OpenToolInputValidationException(
          function.name,
          parameter.name,
          result.errors,
        );
      }
    }
  }

  Object? _relocateLocalDefinitions(
    Object? value, {
    required String prefix,
    required Map<String, Object?> definitions,
    required bool rewriteOpenToolSchemas,
  }) {
    if (value is List) {
      return value
          .map(
            (item) => _relocateLocalDefinitions(
              item,
              prefix: prefix,
              definitions: definitions,
              rewriteOpenToolSchemas: rewriteOpenToolSchemas,
            ),
          )
          .toList();
    }
    if (value is! Map) return value;

    final source = Map<String, Object?>.from(
      value.map((key, child) => MapEntry(key.toString(), child)),
    );
    final localDefinitions = source.remove(r'$defs');
    final mappedNames = <String, String>{};
    if (localDefinitions is Map) {
      for (final key in localDefinitions.keys) {
        final name = key.toString();
        mappedNames[name] = '${prefix}__${_pointerToken(name)}';
      }
      for (final entry in localDefinitions.entries) {
        final oldName = entry.key.toString();
        final newName = mappedNames[oldName]!;
        definitions[newName] = _relocateLocalDefinitions(
          entry.value,
          prefix: newName,
          definitions: definitions,
          rewriteOpenToolSchemas: rewriteOpenToolSchemas,
        );
      }
    }
    _rewriteReferences(
      source,
      mappedNames,
      rewriteOpenToolSchemas: rewriteOpenToolSchemas,
    );
    for (final key in source.keys.toList()) {
      source[key] = _relocateNested(
        source[key],
        prefix,
        definitions,
        rewriteOpenToolSchemas: rewriteOpenToolSchemas,
      );
    }
    return source;
  }

  Object? _relocateNested(
    Object? value,
    String prefix,
    Map<String, Object?> definitions, {
    required bool rewriteOpenToolSchemas,
  }) {
    if (value is Map || value is List) {
      return _relocateLocalDefinitions(
        value,
        prefix: prefix,
        definitions: definitions,
        rewriteOpenToolSchemas: rewriteOpenToolSchemas,
      );
    }
    return value;
  }

  void _rewriteReferences(
    Object? value,
    Map<String, String> localNames, {
    required bool rewriteOpenToolSchemas,
  }) {
    if (value is List) {
      for (final item in value) {
        _rewriteReferences(
          item,
          localNames,
          rewriteOpenToolSchemas: rewriteOpenToolSchemas,
        );
      }
      return;
    }
    if (value is! Map) return;
    for (final key in value.keys.toList()) {
      final child = value[key];
      if ((key == r'$ref' || key == r'$dynamicRef') && child is String) {
        if (rewriteOpenToolSchemas && child.startsWith('#/schemas/')) {
          value[key] = '#/\$defs/${child.substring('#/schemas/'.length)}';
        } else if (child.startsWith(r'#/$defs/')) {
          final rest = child.substring(r'#/$defs/'.length);
          final encodedName = rest.split('/').first;
          final name = _decodePointerToken(encodedName);
          final mapped = localNames[name];
          if (mapped != null) {
            value[key] =
                '#/\$defs/$mapped${rest.substring(encodedName.length)}';
          }
        }
      }
      _rewriteReferences(
        child,
        localNames,
        rewriteOpenToolSchemas: rewriteOpenToolSchemas,
      );
    }
  }

  Object? _asJson(Object value) {
    if (value is bool) return value;
    if (value is Map) {
      return value.map((key, child) => MapEntry(key.toString(), child));
    }
    throw FormatException(
      'Unsupported JSON Schema value: ${value.runtimeType}',
    );
  }

  String _pointerToken(String value) =>
      value.replaceAll('~', '~0').replaceAll('/', '~1');

  String _decodePointerToken(String value) =>
      value.replaceAll('~1', '/').replaceAll('~0', '~');
}

final class OpenToolInputValidationException implements Exception {
  final String functionName;
  final String parameterName;
  final List<String> errors;

  const OpenToolInputValidationException(
    this.functionName,
    this.parameterName,
    this.errors,
  );

  @override
  String toString() =>
      'Invalid argument "$parameterName" for "$functionName": '
      '${errors.join('; ')}';
}

import 'dart:convert';

/// Selects which value a [PlanStepOutputContract] validates.
enum PlanOutputSource { data, output }

extension PlanOutputSourceWireName on PlanOutputSource {
  String get wireName => name;

  static PlanOutputSource fromJson(Object? value) {
    return PlanOutputSource.values.firstWhere(
      (source) => source.name == value,
      orElse: () => throw FormatException('Unknown plan output source: $value'),
    );
  }
}

/// A small, deterministic JSON-schema subset for plan-step acceptance.
///
/// The contract is intentionally data-only and serializable so it survives a
/// checkpoint and a plan revision. It supports the common object/array/value
/// constraints needed by Harness workflows without importing a provider or a
/// full JSON-schema implementation into the core runtime.
final class PlanStepOutputContract {
  final PlanOutputSource source;
  final Map<String, Object?> schema;

  PlanStepOutputContract({
    this.source = PlanOutputSource.data,
    required Map<String, Object?> schema,
  }) : schema = Map.unmodifiable(schema);

  Map<String, Object?> toJson() => <String, Object?>{
    'source': source.wireName,
    'schema': schema,
  };

  factory PlanStepOutputContract.fromJson(Map<String, Object?> json) {
    final schemaValue = json['schema'];
    if (schemaValue is! Map) {
      throw const FormatException(
        'Plan output contract schema must be an object',
      );
    }
    return PlanStepOutputContract(
      source: PlanOutputSourceWireName.fromJson(json['source'] ?? 'data'),
      schema: _asObjectMap(schemaValue),
    );
  }

  /// Returns malformed-schema errors without inspecting a step value.
  List<String> validateDefinition() {
    final errors = <String>[];
    _validateSchema(schema, r'$', errors);
    return List.unmodifiable(errors);
  }

  /// Validates a step's selected output and returns stable JSON paths for all
  /// violations. An empty list means the output is accepted.
  List<String> validateValue(Object? value) {
    final definitionErrors = validateDefinition();
    if (definitionErrors.isNotEmpty) return definitionErrors;
    final errors = <String>[];
    _validateValue(value, schema, r'$', errors);
    return List.unmodifiable(errors);
  }

  void _validateSchema(
    Map<String, Object?> definition,
    String path,
    List<String> errors,
  ) {
    final type = definition['type'];
    if (type != null &&
        type is! String &&
        !(type is List && type.every((value) => value is String))) {
      errors.add('$path.type must be a string or an array of strings');
    }
    final required = definition['required'];
    if (required != null &&
        !(required is List && required.every((value) => value is String))) {
      errors.add('$path.required must be an array of strings');
    }
    final properties = definition['properties'];
    if (properties != null && properties is! Map) {
      errors.add('$path.properties must be an object');
    } else if (properties is Map) {
      for (final entry in properties.entries) {
        if (entry.value is! Map) {
          errors.add('$path.properties.${entry.key} must be an object');
        } else {
          _validateSchema(
            _asObjectMap(entry.value),
            '$path.properties.${entry.key}',
            errors,
          );
        }
      }
    }
    final items = definition['items'];
    if (items != null && items is! Map) {
      errors.add('$path.items must be an object');
    } else if (items is Map) {
      _validateSchema(_asObjectMap(items), '$path.items', errors);
    }
    final enumValues = definition['enum'];
    if (enumValues != null && enumValues is! List) {
      errors.add('$path.enum must be an array');
    }
    for (final field in const [
      'minLength',
      'maxLength',
      'minItems',
      'maxItems',
    ]) {
      final value = definition[field];
      if (value != null && (value is! num || !value.isFinite || value < 0)) {
        errors.add('$path.$field must be a non-negative number');
      }
    }
    for (final field in const ['minimum', 'maximum']) {
      final value = definition[field];
      if (value != null && (value is! num || !value.isFinite)) {
        errors.add('$path.$field must be a finite number');
      }
    }
    final anyOf = definition['anyOf'];
    if (anyOf != null &&
        !(anyOf is List && anyOf.every((value) => value is Map))) {
      errors.add('$path.anyOf must be an array of objects');
    } else if (anyOf is List) {
      for (var index = 0; index < anyOf.length; index++) {
        _validateSchema(
          _asObjectMap(anyOf[index]),
          '$path.anyOf[$index]',
          errors,
        );
      }
    }
  }

  void _validateValue(
    Object? value,
    Map<String, Object?> definition,
    String path,
    List<String> errors,
  ) {
    final type = definition['type'];
    if (type != null && !_matchesType(value, type)) {
      errors.add('$path has type ${_typeName(value)}, expected $type');
      return;
    }
    final enumValues = definition['enum'];
    if (enumValues is List &&
        !enumValues.any((candidate) => _sameJson(candidate, value))) {
      errors.add('$path is not one of the allowed enum values');
    }
    if (definition.containsKey('const') &&
        !_sameJson(definition['const'], value)) {
      errors.add('$path does not match const');
    }

    if (value is String) {
      _validateLength(value, definition, path, errors);
    }
    if (value is num && value.isFinite) {
      final minimum = definition['minimum'];
      final maximum = definition['maximum'];
      if (minimum is num && value < minimum) {
        errors.add('$path is below minimum $minimum');
      }
      if (maximum is num && value > maximum) {
        errors.add('$path is above maximum $maximum');
      }
    }
    if (value is List) {
      _validateCollectionLength(
        value.length,
        definition,
        path,
        errors,
        'Items',
      );
      final items = definition['items'];
      if (items is Map) {
        for (var index = 0; index < value.length; index++) {
          _validateValue(
            value[index],
            _asObjectMap(items),
            '$path[$index]',
            errors,
          );
        }
      }
    }
    if (value is Map) {
      final properties = definition['properties'];
      final propertyMap = properties is Map ? properties : const {};
      final required = definition['required'];
      if (required is List) {
        for (final key in required.whereType<String>()) {
          if (!value.containsKey(key)) {
            errors.add('$path is missing required property $key');
          }
        }
      }
      for (final entry in propertyMap.entries) {
        if (value.containsKey(entry.key) && entry.value is Map) {
          _validateValue(
            value[entry.key],
            _asObjectMap(entry.value),
            '$path.${entry.key}',
            errors,
          );
        }
      }
      if (definition['additionalProperties'] == false) {
        final allowed = propertyMap.keys.map((key) => key.toString()).toSet();
        for (final key in value.keys) {
          if (!allowed.contains(key.toString())) {
            errors.add('$path contains unexpected property $key');
          }
        }
      }
    }

    final anyOf = definition['anyOf'];
    if (anyOf is List && anyOf.isNotEmpty) {
      final branchErrors = <List<String>>[];
      for (final branch in anyOf.whereType<Map>()) {
        final branchViolations = <String>[];
        _validateValue(value, _asObjectMap(branch), path, branchViolations);
        branchErrors.add(branchViolations);
      }
      if (!branchErrors.any((branch) => branch.isEmpty)) {
        errors.add('$path does not match any anyOf branch');
      }
    }
  }

  void _validateLength(
    String value,
    Map<String, Object?> definition,
    String path,
    List<String> errors,
  ) {
    _validateCollectionLength(value.length, definition, path, errors, 'Length');
  }

  void _validateCollectionLength(
    int length,
    Map<String, Object?> definition,
    String path,
    List<String> errors,
    String label,
  ) {
    final min = (definition['minLength'] ?? definition['minItems']) as num?;
    final max = (definition['maxLength'] ?? definition['maxItems']) as num?;
    if (min != null && length < min) errors.add('$path $label is below $min');
    if (max != null && length > max) errors.add('$path $label exceeds $max');
  }

  bool _matchesType(Object? value, Object type) {
    final types = type is String
        ? <String>[type]
        : type is List
        ? type.whereType<String>().toList(growable: false)
        : const <String>[];
    return types.any((candidate) {
      return switch (candidate) {
        'object' => value is Map,
        'array' => value is List,
        'string' => value is String,
        'number' => value is num && value.isFinite,
        'integer' =>
          value is num && value.isFinite && value == value.truncate(),
        'boolean' => value is bool,
        'null' => value == null,
        _ => false,
      };
    });
  }

  String _typeName(Object? value) {
    if (value == null) return 'null';
    if (value is Map) return 'object';
    if (value is List) return 'array';
    if (value is String) return 'string';
    if (value is bool) return 'boolean';
    if (value is num) return value == value.truncate() ? 'integer' : 'number';
    return value.runtimeType.toString();
  }
}

bool _sameJson(Object? left, Object? right) =>
    jsonEncode(_canonicalize(left)) == jsonEncode(_canonicalize(right));

Object? _canonicalize(Object? value) {
  if (value is Map) {
    final entries =
        value.entries
            .map(
              (entry) =>
                  MapEntry(entry.key.toString(), _canonicalize(entry.value)),
            )
            .toList()
          ..sort((left, right) => left.key.compareTo(right.key));
    return <String, Object?>{
      for (final entry in entries) entry.key: entry.value,
    };
  }
  if (value is Iterable) {
    return value.map(_canonicalize).toList(growable: false);
  }
  return value;
}

Map<String, Object?> _asObjectMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const {};
}

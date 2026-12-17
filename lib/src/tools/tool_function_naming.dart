/// A function discovered from one tool set that needs a model-visible name.
final class ToolFunctionNameInput {
  final String toolId;
  final String title;
  final String functionName;
  final String fallbackSourcePrefix;

  const ToolFunctionNameInput({
    required this.toolId,
    required this.title,
    required this.functionName,
    required this.fallbackSourcePrefix,
  });
}

/// Allocates stable, unique model-visible names for a catalog snapshot.
///
/// A cleaned OpenTool title is used when it identifies one tool set. Empty or
/// repeated title prefixes fall back to a stable source prefix and index.
Map<ToolFunctionNameInput, String> allocateToolFunctionNames(
  Iterable<ToolFunctionNameInput> inputs,
) {
  final requests = List<ToolFunctionNameInput>.from(inputs);
  final titlesByToolId = <String, Set<String>>{};
  final sourcesByToolId = <String, Set<String>>{};
  for (final request in requests) {
    titlesByToolId
        .putIfAbsent(request.toolId, () => <String>{})
        .add(_titlePrefix(request.title));
    sourcesByToolId
        .putIfAbsent(request.toolId, () => <String>{})
        .add(request.fallbackSourcePrefix);
  }

  final candidateTitleByToolId = <String, String>{};
  final titleOwners = <String, Set<String>>{};
  for (final entry in titlesByToolId.entries) {
    if (entry.value.length != 1) continue;
    final prefix = entry.value.single;
    if (prefix.isEmpty) continue;
    candidateTitleByToolId[entry.key] = prefix;
    titleOwners.putIfAbsent(prefix, () => <String>{}).add(entry.key);
  }

  final prefixesByToolId = <String, String>{};
  final fallbackToolIds = <String>[];
  for (final toolId in titlesByToolId.keys) {
    final titlePrefix = candidateTitleByToolId[toolId];
    if (titlePrefix != null && titleOwners[titlePrefix]!.length == 1) {
      prefixesByToolId[toolId] = titlePrefix;
    } else {
      fallbackToolIds.add(toolId);
    }
  }

  String fallbackSource(String toolId) {
    final sources = sourcesByToolId[toolId]!.toList()..sort();
    return sources.first;
  }

  fallbackToolIds.sort((left, right) {
    final sourceOrder = fallbackSource(left).compareTo(fallbackSource(right));
    return sourceOrder != 0 ? sourceOrder : left.compareTo(right);
  });
  final fallbackIndexes = <String, int>{};
  for (final toolId in fallbackToolIds) {
    final source = fallbackSource(toolId);
    final index = (fallbackIndexes[source] ?? 0) + 1;
    fallbackIndexes[source] = index;
    prefixesByToolId[toolId] = '$source${index.toRadixString(36)}';
  }

  final functionNames = <ToolFunctionNameInput, String>{};
  for (final request in requests) {
    final safeFunctionName = _safeFunctionName(request.functionName);
    functionNames[request] = _composeName(
      prefixesByToolId[request.toolId]!,
      safeFunctionName,
    );
  }

  final nameCounts = <String, int>{};
  for (final name in functionNames.values) {
    nameCounts[name] = (nameCounts[name] ?? 0) + 1;
  }
  final allocated = <ToolFunctionNameInput, String>{};
  final usedNames = <String>{};
  for (final entry in functionNames.entries) {
    if (nameCounts[entry.value] == 1) {
      allocated[entry.key] = entry.value;
      usedNames.add(entry.value);
    }
  }

  final unresolved =
      requests.where((request) => !allocated.containsKey(request)).toList()
        ..sort((left, right) {
          final toolOrder = left.toolId.compareTo(right.toolId);
          if (toolOrder != 0) return toolOrder;
          final functionOrder = left.functionName.compareTo(right.functionName);
          if (functionOrder != 0) return functionOrder;
          final titleOrder = left.title.compareTo(right.title);
          if (titleOrder != 0) return titleOrder;
          return left.fallbackSourcePrefix.compareTo(
            right.fallbackSourcePrefix,
          );
        });

  for (final request in unresolved) {
    final prefix = prefixesByToolId[request.toolId]!;
    final functionName = _safeFunctionName(request.functionName);
    var candidate = _composeName(prefix, functionName);
    var suffixIndex = 2;
    while (usedNames.contains(candidate)) {
      candidate = _composeName(
        prefix,
        functionName,
        suffix: '_${suffixIndex++}',
      );
    }
    allocated[request] = candidate;
    usedNames.add(candidate);
  }

  return Map.unmodifiable(allocated);
}

String _titlePrefix(String title) => title.replaceAll(RegExp(r'[^A-Za-z]'), '');

String _safeFunctionName(String functionName) {
  final safeName = functionName.trim().replaceAll(
    RegExp(r'[^A-Za-z0-9_-]+'),
    '_',
  );
  return safeName.isEmpty ? 'function' : safeName;
}

String _composeName(String prefix, String functionName, {String suffix = ''}) {
  const maxLength = 64;
  final maxCoreLength = maxLength - suffix.length;
  // Keep at least one character from both the prefix and function name.
  final maxPrefixLength = maxCoreLength - 2;
  final safePrefix = prefix.length <= maxPrefixLength
      ? prefix
      : prefix.substring(0, maxPrefixLength);
  final maxFunctionLength = maxCoreLength - safePrefix.length - 1;
  final safeFunctionName = functionName.length <= maxFunctionLength
      ? functionName
      : functionName.substring(0, maxFunctionLength);
  return '${safePrefix}_$safeFunctionName$suffix';
}
